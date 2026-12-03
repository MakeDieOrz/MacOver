//
//  PTFrameworkCompatCloud.m
//  PlayTools
//
//  Shared entitlement helpers plus Tier 1 crash-prevention and cloud/storage
//  compatibility shims: CloudKit, CoreData CloudKit, iCloud KVS & Ubiquity,
//  HealthKit, PushKit, and BackgroundTasks.
//

#import "PTFrameworkCompatInternal.h"

typedef struct __SecTask *pt_compat_sec_task_ref_t;
extern pt_compat_sec_task_ref_t pt_compat_raw_SecTaskCreateFromSelf(CFAllocatorRef allocator)
    __asm__("_SecTaskCreateFromSelf") __attribute__((weak_import));
extern CFTypeRef pt_compat_raw_SecTaskCopyValueForEntitlement(pt_compat_sec_task_ref_t task,
                                                              CFStringRef entitlement,
                                                              CFErrorRef *error)
    __asm__("_SecTaskCopyValueForEntitlement") __attribute__((weak_import));

@protocol PTCompatCloudSelectors <NSObject>
@optional
+ (id)defaultContainer;
+ (id)containerWithIdentifier:(NSString *)identifier;
- (NSString *)containerIdentifier;
- (id)privateCloudDatabase;
- (id)publicCloudDatabase;
- (id)sharedCloudDatabase;
- (id)databaseWithDatabaseScope:(NSInteger)databaseScope;
- (void)accountStatusWithCompletionHandler:(void (^)(NSInteger accountStatus, NSError *error))completionHandler;
- (void)accountInfoWithCompletionHandler:(void (^)(id accountInfo, NSError *error))completionHandler;
- (void)fetchUserRecordIDWithCompletionHandler:(void (^)(id recordID, NSError *error))completionHandler;
- (void)statusForApplicationPermission:(NSUInteger)applicationPermission
                     completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler;
- (void)requestApplicationPermission:(NSUInteger)applicationPermission
                   completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler;
- (void)addOperation:(id)operation;
- (NSArray *)persistentStoreDescriptions;
- (void)setCloudKitContainerOptions:(id)options;
- (id)modifyRecordsCompletionBlock;
- (id)fetchRecordsCompletionBlock;
- (id)queryCompletionBlock;
- (id)fetchRecordZonesCompletionBlock;
- (id)modifyRecordZonesCompletionBlock;
- (id)modifySubscriptionsCompletionBlock;
- (id)fetchSubscriptionCompletionBlock;
- (id)fetchDatabaseChangesCompletionBlock;
- (id)fetchRecordZoneChangesCompletionBlock;
- (id)acceptSharesCompletionBlock;
- (id)fetchShareMetadataCompletionBlock;
- (id)fetchShareParticipantsCompletionBlock;
- (id)discoverUserIdentitiesCompletionBlock;
- (id)discoverAllUserIdentitiesCompletionBlock;
- (id)fetchWebAuthTokenCompletionBlock;
- (id)fetchRecordChangesCompletionBlock;
- (id)shareRequestAccessCompletionBlock;
- (id)completionBlock;
- (id)resultHandler;
- (id)resultsHandler;
- (id)completionHandler;
- (id)initialResultsHandler;
- (id)updateHandler;
@end

#define PT_COMPAT_ENT_CACHE_CAP 32

typedef struct {
    char key[128];
    BOOL requireArrayOrString;
    BOOL value;
    BOOL valid;
} pt_compat_ent_cache_entry_t;

static _Atomic bool s_pt_compat_hooks_ready = false;
static os_unfair_lock s_pt_compat_ent_lock = OS_UNFAIR_LOCK_INIT;
static pt_compat_ent_cache_entry_t s_pt_compat_ent_cache[PT_COMPAT_ENT_CACHE_CAP];
static size_t s_pt_compat_ent_next = 0;

static void *s_compat_pushkit_desired_types_key = &s_compat_pushkit_desired_types_key;

__attribute__((visibility("hidden"))) BOOL pt_compat_is_enabled(void) {
    if ([PTSafeMode isActive]) {
        return NO;
    }
    const char *disableEnv = pt_raw_getenv("PLAYTOOLS_DISABLE_FRAMEWORK_COMPAT");
    if (disableEnv != NULL && strcmp(disableEnv, "1") == 0) {
        return NO;
    }
    return YES;
}

__attribute__((visibility("hidden"))) void pt_compat_mark_hooks_ready(void) {
    atomic_store_explicit(&s_pt_compat_hooks_ready, true, memory_order_release);
}

__attribute__((visibility("hidden"))) BOOL pt_compat_hooks_are_ready(void) {
    return atomic_load_explicit(&s_pt_compat_hooks_ready, memory_order_acquire) ? YES : NO;
}

static BOOL pt_compat_probe_raw_entitlement(CFStringRef key, BOOL requireArrayOrString) {
    if (key == NULL ||
        &pt_compat_raw_SecTaskCreateFromSelf == NULL ||
        &pt_compat_raw_SecTaskCopyValueForEntitlement == NULL) {
        return NO;
    }
    char keyBuf[128];
    keyBuf[0] = '\0';
    Boolean gotCStr = CFStringGetCString(key, keyBuf, (CFIndex)sizeof(keyBuf), kCFStringEncodingUTF8);
    if (gotCStr && keyBuf[0] != '\0') {
        os_unfair_lock_lock(&s_pt_compat_ent_lock);
        for (size_t i = 0; i < PT_COMPAT_ENT_CACHE_CAP; i++) {
            if (s_pt_compat_ent_cache[i].valid &&
                s_pt_compat_ent_cache[i].requireArrayOrString == requireArrayOrString &&
                strcmp(s_pt_compat_ent_cache[i].key, keyBuf) == 0) {
                BOOL cached = s_pt_compat_ent_cache[i].value;
                os_unfair_lock_unlock(&s_pt_compat_ent_lock);
                return cached;
            }
        }
        os_unfair_lock_unlock(&s_pt_compat_ent_lock);
    }

    BOOL result = NO;
    pt_compat_sec_task_ref_t task = pt_compat_raw_SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task != NULL) {
        CFTypeRef val = pt_compat_raw_SecTaskCopyValueForEntitlement(task, key, NULL);
        if (val != NULL) {
            CFTypeID tid = CFGetTypeID(val);
            if (tid == CFArrayGetTypeID()) {
                result = CFArrayGetCount((CFArrayRef)val) > 0;
            } else if (tid == CFStringGetTypeID()) {
                result = CFStringGetLength((CFStringRef)val) > 0;
            } else if (!requireArrayOrString) {
                if (tid == CFBooleanGetTypeID()) {
                    result = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
                } else if (tid == CFDictionaryGetTypeID()) {
                    result = CFDictionaryGetCount((CFDictionaryRef)val) > 0;
                }
            }
            CFRelease(val);
        }
        CFRelease(task);
    }

    if (gotCStr && keyBuf[0] != '\0') {
        os_unfair_lock_lock(&s_pt_compat_ent_lock);
        size_t slot = s_pt_compat_ent_next % PT_COMPAT_ENT_CACHE_CAP;
        s_pt_compat_ent_next++;
        strlcpy(s_pt_compat_ent_cache[slot].key, keyBuf, sizeof(s_pt_compat_ent_cache[slot].key));
        s_pt_compat_ent_cache[slot].requireArrayOrString = requireArrayOrString;
        s_pt_compat_ent_cache[slot].value = result;
        s_pt_compat_ent_cache[slot].valid = YES;
        os_unfair_lock_unlock(&s_pt_compat_ent_lock);
    }
    return result;
}

__attribute__((visibility("hidden"))) BOOL pt_compat_process_has_live_entitlement(CFStringRef key) {
    return pt_compat_probe_raw_entitlement(key, NO);
}

__attribute__((visibility("hidden"))) BOOL pt_compat_process_has_live_array_entitlement(CFStringRef key) {
    return pt_compat_probe_raw_entitlement(key, YES);
}

__attribute__((visibility("hidden"))) NSString *pt_compat_resolve_error_domain(const char *symbolName,
                                                                              NSString *fallback) {
    if (symbolName != NULL && symbolName[0] != '\0') {
        void *sym = dlsym(RTLD_DEFAULT, symbolName);
        if (sym != NULL) {
            NSString * __unsafe_unretained *ptr = (NSString * __unsafe_unretained *)sym;
            if (*ptr != nil && [*ptr isKindOfClass:[NSString class]] && [*ptr length] > 0) {
                return [*ptr copy];
            }
        }
    }
    return fallback ?: @"PTFrameworkCompatErrorDomain";
}

__attribute__((visibility("hidden"))) NSError *pt_compat_make_error(const char *domainSymbol,
                                                                    NSString *fallbackDomain,
                                                                    NSInteger code,
                                                                    NSString *description) {
    NSString *domain = pt_compat_resolve_error_domain(domainSymbol, fallbackDomain);
    NSDictionary *info = (description.length > 0) ? @{ NSLocalizedDescriptionKey : description } : nil;
    return [NSError errorWithDomain:domain code:code userInfo:info];
}

__attribute__((visibility("hidden"))) void pt_compat_swizzle_instance_if_defined(Class cls,
                                                                                 SEL origSel,
                                                                                 SEL hookSel) {
    if (cls == Nil || origSel == NULL || hookSel == NULL) {
        return;
    }
    if (class_getInstanceMethod(cls, origSel) != NULL) {
        ps_swizzle_instance_method(cls, origSel, hookSel);
    }
}

__attribute__((visibility("hidden"))) void pt_compat_swizzle_class_if_defined(Class cls,
                                                                              SEL origSel,
                                                                              SEL hookSel) {
    if (cls == Nil || origSel == NULL || hookSel == NULL) {
        return;
    }
    if (class_getClassMethod(cls, origSel) != NULL) {
        ps_swizzle_class_method(cls, origSel, hookSel);
    }
}

#pragma mark - CloudKit Fallback Stubs (CKContainer / CKDatabase)

static NSError *pt_compat_ck_not_authenticated_error(void) {
    return pt_compat_make_error("CKErrorDomain",
                                @"CKErrorDomain",
                                9, // CKErrorNotAuthenticated
                                @"Account unavailable.");
}

static id pt_compat_copy_block_for_selector(id target, SEL sel) {
    if (target == nil || sel == NULL || ![target respondsToSelector:sel]) {
        return nil;
    }
    id blk = ((id (*)(id, SEL))objc_msgSend)(target, sel);
    return (blk != nil) ? [blk copy] : nil;
}

static void pt_compat_complete_ck_operation(id operation) {
    if (operation == nil) {
        return;
    }
    id modRecBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("modifyRecordsCompletionBlock"));
    id fetchRecBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordsCompletionBlock"));
    id queryBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("queryCompletionBlock"));
    id fetchZonesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordZonesCompletionBlock"));
    id modZonesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("modifyRecordZonesCompletionBlock"));
    id modSubsBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("modifySubscriptionsCompletionBlock"));
    id fetchSubsBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchSubscriptionCompletionBlock"));
    if (fetchSubsBlk == nil) {
        fetchSubsBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchSubscriptionsCompletionBlock"));
    }
    id dbChangesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchDatabaseChangesCompletionBlock"));
    id zoneChangesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordZoneChangesCompletionBlock"));
    id acceptSharesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("acceptSharesCompletionBlock"));
    id fetchShareMetaBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchShareMetadataCompletionBlock"));
    id fetchSharePartBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchShareParticipantsCompletionBlock"));
    id discoverUsersBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("discoverUserIdentitiesCompletionBlock"));
    id discoverAllBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("discoverAllUserIdentitiesCompletionBlock"));
    id fetchTokenBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchWebAuthTokenCompletionBlock"));
    id fetchRecChangesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordChangesCompletionBlock"));
    id shareAccessBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("shareRequestAccessCompletionBlock"));
    id leaveSharesBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("leaveSharesCompletionBlock"));

    // iOS 15+ *ResultBlock fallbacks for operations or mock objects exposing ResultBlock selectors directly
    id modRecResBlk = (modRecBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("modifyRecordsResultBlock")) : nil;
    id fetchRecResBlk = (fetchRecBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordsResultBlock")) : nil;
    id queryResBlk = (queryBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("queryResultBlock")) : nil;
    id fetchZonesResBlk = (fetchZonesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordZonesResultBlock")) : nil;
    id modZonesResBlk = (modZonesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("modifyRecordZonesResultBlock")) : nil;
    id modSubsResBlk = (modSubsBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("modifySubscriptionsResultBlock")) : nil;
    id fetchSubsResBlk = nil;
    if (fetchSubsBlk == nil) {
        fetchSubsResBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchSubscriptionsResultBlock"));
        if (fetchSubsResBlk == nil) {
            fetchSubsResBlk = pt_compat_copy_block_for_selector(operation, sel_registerName("fetchSubscriptionResultBlock"));
        }
    }
    id dbChangesResBlk = (dbChangesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchDatabaseChangesResultBlock")) : nil;
    id zoneChangesResBlk = (zoneChangesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordZoneChangesResultBlock")) : nil;
    id acceptSharesResBlk = (acceptSharesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("acceptSharesResultBlock")) : nil;
    id fetchShareMetaResBlk = (fetchShareMetaBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchShareMetadataResultBlock")) : nil;
    id fetchSharePartResBlk = (fetchSharePartBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchShareParticipantsResultBlock")) : nil;
    id discoverUsersResBlk = (discoverUsersBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("discoverUserIdentitiesResultBlock")) : nil;
    id discoverAllResBlk = (discoverAllBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("discoverAllUserIdentitiesResultBlock")) : nil;
    id fetchTokenResBlk = (fetchTokenBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchWebAuthTokenResultBlock")) : nil;
    id fetchRecChangesResBlk = (fetchRecChangesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("fetchRecordChangesResultBlock")) : nil;
    id shareAccessResBlk = (shareAccessBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("shareRequestAccessResultBlock")) : nil;
    id leaveSharesResBlk = (leaveSharesBlk == nil)
        ? pt_compat_copy_block_for_selector(operation, sel_registerName("leaveSharesResultBlock")) : nil;

    void (^baseCompletion)(void) = [operation respondsToSelector:@selector(completionBlock)]
        ? [[operation completionBlock] copy]
        : nil;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *err = pt_compat_ck_not_authenticated_error();
        if (modRecBlk != nil) {
            ((void (^)(id, id, NSError *))modRecBlk)(nil, nil, err);
        } else if (modRecResBlk != nil) {
            ((void (^)(NSError *))modRecResBlk)(err);
        }
        if (fetchRecBlk != nil) {
            ((void (^)(id, NSError *))fetchRecBlk)(nil, err);
        } else if (fetchRecResBlk != nil) {
            ((void (^)(NSError *))fetchRecResBlk)(err);
        }
        if (queryBlk != nil) {
            ((void (^)(id, NSError *))queryBlk)(nil, err);
        } else if (queryResBlk != nil) {
            ((void (^)(id, NSError *))queryResBlk)(nil, err);
        }
        if (fetchZonesBlk != nil) {
            ((void (^)(id, NSError *))fetchZonesBlk)(nil, err);
        } else if (fetchZonesResBlk != nil) {
            ((void (^)(NSError *))fetchZonesResBlk)(err);
        }
        if (modZonesBlk != nil) {
            ((void (^)(id, id, NSError *))modZonesBlk)(nil, nil, err);
        } else if (modZonesResBlk != nil) {
            ((void (^)(NSError *))modZonesResBlk)(err);
        }
        if (modSubsBlk != nil) {
            ((void (^)(id, id, NSError *))modSubsBlk)(nil, nil, err);
        } else if (modSubsResBlk != nil) {
            ((void (^)(NSError *))modSubsResBlk)(err);
        }
        if (fetchSubsBlk != nil) {
            ((void (^)(id, NSError *))fetchSubsBlk)(nil, err);
        } else if (fetchSubsResBlk != nil) {
            ((void (^)(NSError *))fetchSubsResBlk)(err);
        }
        if (dbChangesBlk != nil) {
            ((void (^)(id, BOOL, NSError *))dbChangesBlk)(nil, NO, err);
        } else if (dbChangesResBlk != nil) {
            ((void (^)(id, NSError *))dbChangesResBlk)(nil, err);
        }
        if (zoneChangesBlk != nil) {
            ((void (^)(NSError *))zoneChangesBlk)(err);
        } else if (zoneChangesResBlk != nil) {
            ((void (^)(NSError *))zoneChangesResBlk)(err);
        }
        if (acceptSharesBlk != nil) {
            ((void (^)(NSError *))acceptSharesBlk)(err);
        } else if (acceptSharesResBlk != nil) {
            ((void (^)(NSError *))acceptSharesResBlk)(err);
        }
        if (fetchShareMetaBlk != nil) {
            ((void (^)(NSError *))fetchShareMetaBlk)(err);
        } else if (fetchShareMetaResBlk != nil) {
            ((void (^)(NSError *))fetchShareMetaResBlk)(err);
        }
        if (fetchSharePartBlk != nil) {
            ((void (^)(NSError *))fetchSharePartBlk)(err);
        } else if (fetchSharePartResBlk != nil) {
            ((void (^)(NSError *))fetchSharePartResBlk)(err);
        }
        if (discoverUsersBlk != nil) {
            ((void (^)(NSError *))discoverUsersBlk)(err);
        } else if (discoverUsersResBlk != nil) {
            ((void (^)(NSError *))discoverUsersResBlk)(err);
        }
        if (discoverAllBlk != nil) {
            ((void (^)(NSError *))discoverAllBlk)(err);
        } else if (discoverAllResBlk != nil) {
            ((void (^)(NSError *))discoverAllResBlk)(err);
        }
        if (fetchTokenBlk != nil) {
            ((void (^)(NSString *, NSError *))fetchTokenBlk)(nil, err);
        } else if (fetchTokenResBlk != nil) {
            ((void (^)(NSString *, NSError *))fetchTokenResBlk)(nil, err);
        }
        if (fetchRecChangesBlk != nil) {
            ((void (^)(id, NSData *, NSError *))fetchRecChangesBlk)(nil, nil, err);
        } else if (fetchRecChangesResBlk != nil) {
            ((void (^)(id, NSError *))fetchRecChangesResBlk)(nil, err);
        }
        if (shareAccessBlk != nil) {
            ((void (^)(NSError *))shareAccessBlk)(err);
        } else if (shareAccessResBlk != nil) {
            ((void (^)(NSError *))shareAccessResBlk)(err);
        }
        if (leaveSharesBlk != nil) {
            ((void (^)(NSError *))leaveSharesBlk)(err);
        } else if (leaveSharesResBlk != nil) {
            ((void (^)(NSError *))leaveSharesResBlk)(err);
        }
        if (baseCompletion != nil) {
            baseCompletion();
        }
    });
}

__attribute__((visibility("hidden")))
@interface PTCompatCKDatabase : NSObject
@property (nonatomic, assign) NSInteger databaseScope;
@end

@implementation PTCompatCKDatabase

- (instancetype)initWithScope:(NSInteger)scope {
    self = [super init];
    if (self != nil) {
        _databaseScope = scope;
    }
    return self;
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    Class ckDbCls = objc_getClass("CKDatabase");
    return [super isKindOfClass:aClass] || (ckDbCls != Nil && [ckDbCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    Class ckDbCls = objc_getClass("CKDatabase");
    return [super isMemberOfClass:aClass] || (ckDbCls != Nil && aClass == ckDbCls);
}

- (void)addOperation:(id)operation {
    pt_compat_complete_ck_operation(operation);
}

- (void)fetchRecordWithID:(id)recordID completionHandler:(void (^)(id record, NSError *error))completionHandler {
    (void)recordID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)saveRecord:(id)record completionHandler:(void (^)(id record, NSError *error))completionHandler {
    (void)record;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)deleteRecordWithID:(id)recordID completionHandler:(void (^)(id recordID, NSError *error))completionHandler {
    (void)recordID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)performQuery:(id)query inZoneWithID:(id)zoneID completionHandler:(void (^)(NSArray *results, NSError *error))completionHandler {
    (void)query;
    (void)zoneID;
    if (completionHandler != nil) {
        void (^blk)(NSArray *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchAllRecordZonesWithCompletionHandler:(void (^)(NSArray *zones, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchRecordZoneWithID:(id)zoneID completionHandler:(void (^)(id zone, NSError *error))completionHandler {
    (void)zoneID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)saveRecordZone:(id)zone completionHandler:(void (^)(id zone, NSError *error))completionHandler {
    (void)zone;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)deleteRecordZoneWithID:(id)zoneID completionHandler:(void (^)(id zoneID, NSError *error))completionHandler {
    (void)zoneID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchSubscriptionWithID:(NSString *)subscriptionID completionHandler:(void (^)(id sub, NSError *error))completionHandler {
    (void)subscriptionID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchAllSubscriptionsWithCompletionHandler:(void (^)(NSArray *subs, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)saveSubscription:(id)subscription completionHandler:(void (^)(id sub, NSError *error))completionHandler {
    (void)subscription;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)deleteSubscriptionWithID:(NSString *)subscriptionID completionHandler:(void (^)(NSString *subID, NSError *error))completionHandler {
    (void)subscriptionID;
    if (completionHandler != nil) {
        void (^blk)(NSString *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    Class ckDbCls = objc_getClass("CKDatabase");
    return (ckDbCls != Nil) ? [ckDbCls instanceMethodSignatureForSelector:aSelector] : nil;
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
    NSMethodSignature *sig = anInvocation.methodSignature;
    NSUInteger retLen = sig.methodReturnLength;
    if (retLen > 0) {
        void *zeroBuf = calloc(1, retLen);
        if (zeroBuf != NULL) {
            [anInvocation setReturnValue:zeroBuf];
            free(zeroBuf);
        }
    }
}

@end

__attribute__((visibility("hidden")))
@interface PTCompatCKContainer : NSObject
@property (nonatomic, copy) NSString *containerIdentifier;
@property (nonatomic, strong) PTCompatCKDatabase *publicCloudDatabase;
@property (nonatomic, strong) PTCompatCKDatabase *privateCloudDatabase;
@property (nonatomic, strong) PTCompatCKDatabase *sharedCloudDatabase;
@end

@implementation PTCompatCKContainer

- (instancetype)initWithContainerIdentifier:(NSString *)identifier {
    self = [super init];
    if (self != nil) {
        _containerIdentifier = [identifier copy] ?: @"iCloud.app.default";
        _publicCloudDatabase = [[PTCompatCKDatabase alloc] initWithScope:1];
        _privateCloudDatabase = [[PTCompatCKDatabase alloc] initWithScope:2];
        _sharedCloudDatabase = [[PTCompatCKDatabase alloc] initWithScope:3];
    }
    return self;
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    Class ckContainerCls = objc_getClass("CKContainer");
    return [super isKindOfClass:aClass] || (ckContainerCls != Nil && [ckContainerCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    Class ckContainerCls = objc_getClass("CKContainer");
    return [super isMemberOfClass:aClass] || (ckContainerCls != Nil && aClass == ckContainerCls);
}

- (id)databaseWithDatabaseScope:(NSInteger)databaseScope {
    switch (databaseScope) {
        case 1:
            return self.publicCloudDatabase;
        case 3:
            return self.sharedCloudDatabase;
        default:
            return self.privateCloudDatabase;
    }
}

- (void)accountStatusWithCompletionHandler:(void (^)(NSInteger accountStatus, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSInteger, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(3 /* CKAccountStatusNoAccount */, nil);
        });
    }
}

- (void)accountInfoWithCompletionHandler:(void (^)(id accountInfo, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchUserRecordIDWithCompletionHandler:(void (^)(id recordID, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)statusForApplicationPermission:(NSUInteger)applicationPermission
                     completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    if (completionHandler != nil) {
        void (^blk)(NSInteger, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(2 /* CKApplicationPermissionStatusDenied */, nil);
        });
    }
}

- (void)requestApplicationPermission:(NSUInteger)applicationPermission
                   completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    if (completionHandler != nil) {
        void (^blk)(NSInteger, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(2 /* CKApplicationPermissionStatusDenied */, nil);
        });
    }
}

- (void)discoverAllIdentitiesWithCompletionHandler:(void (^)(NSArray *identities, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)discoverUserIdentityWithEmailAddress:(NSString *)email
                          completionHandler:(void (^)(id userInfo, NSError *error))completionHandler {
    (void)email;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)discoverUserIdentityWithPhoneNumber:(NSString *)phoneNumber
                          completionHandler:(void (^)(id userInfo, NSError *error))completionHandler {
    (void)phoneNumber;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)discoverUserIdentityWithUserRecordID:(id)userRecordID
                           completionHandler:(void (^)(id userInfo, NSError *error))completionHandler {
    (void)userRecordID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchAllLongLivedOperationIDsWithCompletionHandler:(void (^)(NSArray *operationIDs, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchLongLivedOperationWithID:(NSString *)operationID
                    completionHandler:(void (^)(id outstandingOperation, NSError *error))completionHandler {
    (void)operationID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchShareMetadataWithURL:(NSURL *)url completionHandler:(void (^)(id metadata, NSError *error))completionHandler {
    (void)url;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)acceptShareMetadata:(id)metadata completionHandler:(void (^)(id acceptedShare, NSError *error))completionHandler {
    (void)metadata;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchShareParticipantWithEmailAddress:(NSString *)emailAddress
                            completionHandler:(void (^)(id participant, NSError *error))completionHandler {
    (void)emailAddress;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchShareParticipantWithPhoneNumber:(NSString *)phoneNumber
                           completionHandler:(void (^)(id participant, NSError *error))completionHandler {
    (void)phoneNumber;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)fetchShareParticipantWithUserRecordID:(id)userRecordID
                            completionHandler:(void (^)(id participant, NSError *error))completionHandler {
    (void)userRecordID;
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, pt_compat_ck_not_authenticated_error());
        });
    }
}

- (void)addOperation:(id)operation {
    pt_compat_complete_ck_operation(operation);
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    Class ckContainerCls = objc_getClass("CKContainer");
    return (ckContainerCls != Nil) ? [ckContainerCls instanceMethodSignatureForSelector:aSelector] : nil;
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
    NSMethodSignature *sig = anInvocation.methodSignature;
    NSUInteger retLen = sig.methodReturnLength;
    if (retLen > 0) {
        void *zeroBuf = calloc(1, retLen);
        if (zeroBuf != NULL) {
            [anInvocation setReturnValue:zeroBuf];
            free(zeroBuf);
        }
    }
}

@end

static PTCompatCKContainer *pt_compat_cached_ck_container(NSString *identifier) {
    static os_unfair_lock s_ck_lock = OS_UNFAIR_LOCK_INIT;
    static NSMutableDictionary<NSString *, PTCompatCKContainer *> *s_ck_cache = nil;
    NSString *key = (identifier.length > 0) ? identifier : @"iCloud.app.default";
    os_unfair_lock_lock(&s_ck_lock);
    if (s_ck_cache == nil) {
        s_ck_cache = [NSMutableDictionary dictionary];
    }
    PTCompatCKContainer *container = s_ck_cache[key];
    if (container == nil) {
        container = [[PTCompatCKContainer alloc] initWithContainerIdentifier:key];
        s_ck_cache[key] = container;
    }
    os_unfair_lock_unlock(&s_ck_lock);
    return container;
}

#pragma mark - iCloud Key-Value Store Fallback Stub

__attribute__((visibility("hidden")))
@interface PTCompatUbiquitousKVS : NSObject
@end

@implementation PTCompatUbiquitousKVS {
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, id> *_storage;
    NSMutableDictionary<NSString *, id> *_defaults;
    NSString *_plistPath;
}

+ (instancetype)sharedInstance {
    static PTCompatUbiquitousKVS *s_shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared = [[PTCompatUbiquitousKVS alloc] init];
    });
    return s_shared;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _storage = [NSMutableDictionary dictionary];
        _defaults = [NSMutableDictionary dictionary];
        pt_enter_internal_scope();
        NSString *libDir = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
        if (libDir.length > 0) {
            NSString *prefsDir = [libDir stringByAppendingPathComponent:@"Preferences"];
            [[NSFileManager defaultManager] createDirectoryAtPath:prefsDir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            _plistPath = [[prefsDir stringByAppendingPathComponent:@".com.apple.ubiquity.kvs.plist"] copy];
            NSData *data = [NSData dataWithContentsOfFile:_plistPath];
            if (data.length == 0) {
                NSString *legacyPath = [prefsDir stringByAppendingPathComponent:@"PTCompatUbiquitousKVS.plist"];
                data = [NSData dataWithContentsOfFile:legacyPath];
            }
            if (data.length > 0) {
                id obj = [NSPropertyListSerialization propertyListWithData:data
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:nil];
                if ([obj isKindOfClass:[NSDictionary class]]) {
                    [_storage addEntriesFromDictionary:(NSDictionary *)obj];
                }
            }
        }
        pt_leave_internal_scope();
    }
    return self;
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    Class kvsCls = objc_getClass("NSUbiquitousKeyValueStore");
    return [super isKindOfClass:aClass] || (kvsCls != Nil && [kvsCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    Class kvsCls = objc_getClass("NSUbiquitousKeyValueStore");
    return [super isMemberOfClass:aClass] || (kvsCls != Nil && aClass == kvsCls);
}

- (id)objectForKey:(NSString *)aKey {
    if (![aKey isKindOfClass:[NSString class]]) {
        return nil;
    }
    os_unfair_lock_lock(&_lock);
    id val = _storage[aKey] ?: _defaults[aKey];
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setObject:(id)anObject forKey:(NSString *)aKey {
    if (![aKey isKindOfClass:[NSString class]]) {
        return;
    }
    os_unfair_lock_lock(&_lock);
    if (anObject == nil) {
        [_storage removeObjectForKey:aKey];
    } else {
        _storage[aKey] = ([anObject conformsToProtocol:@protocol(NSCopying)]) ? [anObject copy] : anObject;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)removeObjectForKey:(NSString *)aKey {
    [self setObject:nil forKey:aKey];
}

- (NSString *)stringForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    if ([obj isKindOfClass:[NSString class]]) {
        return (NSString *)obj;
    }
    if ([obj isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)obj stringValue];
    }
    return nil;
}

- (NSArray *)arrayForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return [obj isKindOfClass:[NSArray class]] ? (NSArray *)obj : nil;
}

- (NSDictionary<NSString *, id> *)dictionaryForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary<NSString *, id> *)obj : nil;
}

- (NSData *)dataForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return [obj isKindOfClass:[NSData class]] ? (NSData *)obj : nil;
}

- (long long)longLongForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return ([obj isKindOfClass:[NSNumber class]] || [obj isKindOfClass:[NSString class]]) ? [obj longLongValue] : 0LL;
}

- (double)doubleForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return ([obj isKindOfClass:[NSNumber class]] || [obj isKindOfClass:[NSString class]]) ? [obj doubleValue] : 0.0;
}

- (BOOL)boolForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    return ([obj isKindOfClass:[NSNumber class]] || [obj isKindOfClass:[NSString class]]) ? [obj boolValue] : NO;
}

- (void)setString:(NSString *)value forKey:(NSString *)aKey {
    [self setObject:value forKey:aKey];
}

- (void)setArray:(NSArray *)value forKey:(NSString *)aKey {
    [self setObject:value forKey:aKey];
}

- (void)setDictionary:(NSDictionary<NSString *, id> *)value forKey:(NSString *)aKey {
    [self setObject:value forKey:aKey];
}

- (void)setData:(NSData *)value forKey:(NSString *)aKey {
    [self setObject:value forKey:aKey];
}

- (void)setLongLong:(long long)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (void)setDouble:(double)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (void)setBool:(BOOL)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    os_unfair_lock_lock(&_lock);
    NSDictionary<NSString *, id> *copy = [_storage copy];
    os_unfair_lock_unlock(&_lock);
    return copy ?: @{};
}

- (BOOL)synchronize {
    NSDictionary<NSString *, id> *snapshot = [self dictionaryRepresentation];
    if (_plistPath.length == 0) {
        return YES;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (data == nil) {
        return NO;
    }
    pt_enter_internal_scope();
    BOOL ok = [data writeToFile:_plistPath atomically:YES];
    pt_leave_internal_scope();
    return ok;
}

- (void)synchronizeWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    BOOL ok = [self synchronize];
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        NSError *err = ok ? nil : [NSError errorWithDomain:NSCocoaErrorDomain code:512 userInfo:nil];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(err);
        });
    }
}

- (void)registerDefaultValues:(NSDictionary<NSString *, id> *)defaultValues {
    if (![defaultValues isKindOfClass:[NSDictionary class]]) {
        return;
    }
    os_unfair_lock_lock(&_lock);
    [defaultValues enumerateKeysAndObjectsUsingBlock:^(NSString *key, id obj, BOOL *stop) {
        (void)stop;
        if ([key isKindOfClass:[NSString class]] && obj != nil) {
            self->_defaults[key] = ([obj conformsToProtocol:@protocol(NSCopying)]) ? [obj copy] : obj;
        }
    }];
    os_unfair_lock_unlock(&_lock);
}

- (NSUInteger)maximumKeyCount {
    return 1024U;
}

- (NSUInteger)maximumKeyLength {
    return 64U;
}

- (NSUInteger)maximumDataLengthPerKey {
    return 1024U * 1024U;
}

- (NSUInteger)maximumTotalDataLength {
    return 1024U * 1024U;
}

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier {
    (void)bundleIdentifier;
    return [self init];
}

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier storeIdentifier:(NSString *)storeIdentifier {
    (void)bundleIdentifier;
    (void)storeIdentifier;
    return [self init];
}

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier
                         storeIdentifier:(NSString *)storeIdentifier
                         additionalStore:(BOOL)additionalStore {
    (void)bundleIdentifier;
    (void)storeIdentifier;
    (void)additionalStore;
    return [self init];
}

- (instancetype)initWithStoreIdentifier:(NSString *)storeIdentifier type:(NSInteger)type {
    (void)storeIdentifier;
    (void)type;
    return [self init];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    Class kvsCls = objc_getClass("NSUbiquitousKeyValueStore");
    if (kvsCls != Nil) {
        sig = [kvsCls instanceMethodSignatureForSelector:aSelector];
        if (sig != nil) {
            return sig;
        }
    }
    return [NSMethodSignature signatureWithObjCTypes:"v@:"];
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
    NSUInteger retLen = anInvocation.methodSignature.methodReturnLength;
    if (retLen > 0) {
        void *zeroBuf = calloc(1, retLen);
        if (zeroBuf != NULL) {
            [anInvocation setReturnValue:zeroBuf];
            free(zeroBuf);
        }
    }
}

@end

#pragma mark - Swizzle Hook Implementations (CloudKit, CoreData, KVS/Ubiquity, HealthKit, PushKit, BGTask)

@interface PSSwizzleHooks (PTFrameworkCompatCloud)
@end

@implementation PSSwizzleHooks (PTFrameworkCompatCloud)

+ (id)pm_ptc_ck_defaultContainer {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.icloud-container-identifiers"))) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        NSString *ident = (bid.length > 0) ? [NSString stringWithFormat:@"iCloud.%@", bid] : @"iCloud.app.default";
        return pt_compat_cached_ck_container(ident);
    }
    return [self pm_ptc_ck_defaultContainer];
}

+ (id)pm_ptc_ck_containerWithIdentifier:(NSString *)containerIdentifier {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.icloud-container-identifiers"))) {
        return pt_compat_cached_ck_container(containerIdentifier);
    }
    return [self pm_ptc_ck_containerWithIdentifier:containerIdentifier];
}

- (void)pm_ptc_nspcc_loadPersistentStoresWithCompletionHandler:(void (^)(id storeDescription, NSError *error))block {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.icloud-container-identifiers"))) {
        NSArray *descs = [self respondsToSelector:@selector(persistentStoreDescriptions)]
            ? [(id)self persistentStoreDescriptions]
            : nil;
        for (id desc in descs) {
            if ([desc respondsToSelector:@selector(setCloudKitContainerOptions:)]) {
                [(id)desc setCloudKitContainerOptions:nil];
            }
        }
    }
    [self pm_ptc_nspcc_loadPersistentStoresWithCompletionHandler:block];
}

- (BOOL)pm_ptc_nspcc_initializeCloudKitSchemaWithOptions:(NSUInteger)options error:(NSError **)error {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.icloud-container-identifiers"))) {
        if (error != NULL) {
            *error = pt_compat_ck_not_authenticated_error();
        }
        return NO;
    }
    return [self pm_ptc_nspcc_initializeCloudKitSchemaWithOptions:options error:error];
}

+ (id)pm_ptc_kvs_defaultStore {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.ubiquity-kvstore-identifier"))) {
        return [PTCompatUbiquitousKVS sharedInstance];
    }
    return [self pm_ptc_kvs_defaultStore];
}

- (NSURL *)pm_ptc_fm_URLForUbiquityContainerIdentifier:(NSString *)containerIdentifier {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.ubiquity-container-identifiers"))) {
        return nil;
    }
    return [self pm_ptc_fm_URLForUbiquityContainerIdentifier:containerIdentifier];
}

- (id)pm_ptc_fm_ubiquityIdentityToken {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.ubiquity-container-identifiers"))) {
        return nil;
    }
    return [self pm_ptc_fm_ubiquityIdentityToken];
}

- (BOOL)pm_ptc_fm_isUbiquitousItemAtURL:(NSURL *)url {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.ubiquity-container-identifiers"))) {
        return NO;
    }
    return [self pm_ptc_fm_isUbiquitousItemAtURL:url];
}

- (BOOL)pm_ptc_fm_setUbiquitous:(BOOL)flag
                      itemAtURL:(NSURL *)url
                 destinationURL:(NSURL *)destinationURL
                          error:(NSError **)errorOut {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.ubiquity-container-identifiers"))) {
        if (errorOut != NULL) {
            *errorOut = [NSError errorWithDomain:NSCocoaErrorDomain
                                            code:3328 // NSFeatureUnsupportedError
                                        userInfo:nil];
        }
        return NO;
    }
    return [self pm_ptc_fm_setUbiquitous:flag itemAtURL:url destinationURL:destinationURL error:errorOut];
}

- (BOOL)pm_ptc_fm_startDownloadingUbiquitousItemAtURL:(NSURL *)url error:(NSError **)errorOut {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.ubiquity-container-identifiers"))) {
        if (errorOut != NULL) {
            *errorOut = [NSError errorWithDomain:NSCocoaErrorDomain
                                            code:3328 // NSFeatureUnsupportedError
                                        userInfo:nil];
        }
        return NO;
    }
    return [self pm_ptc_fm_startDownloadingUbiquitousItemAtURL:url error:errorOut];
}

+ (BOOL)pm_ptc_hk_isHealthDataAvailable {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        return NO;
    }
    return [self pm_ptc_hk_isHealthDataAvailable];
}

- (NSInteger)pm_ptc_hk_authorizationStatusForType:(id)type {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        return 0; // HKAuthorizationStatusNotDetermined
    }
    return [self pm_ptc_hk_authorizationStatusForType:type];
}

- (void)pm_ptc_hk_requestAuthorizationToShareTypes:(NSSet *)typesToShare
                                          readTypes:(NSSet *)typesToRead
                                         completion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        if (completion != nil) {
            void (^blk)(BOOL, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(NO, pt_compat_make_error("HKErrorDomain",
                                             @"com.apple.healthkit",
                                             1 /* HKErrorHealthDataUnavailable */,
                                             @"Health data is unavailable on this device."));
            });
        }
        return;
    }
    [self pm_ptc_hk_requestAuthorizationToShareTypes:typesToShare readTypes:typesToRead completion:completion];
}

- (void)pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:(NSSet *)typesToShare
                                                     readTypes:(NSSet *)typesToRead
                                                    completion:(void (^)(NSInteger requestStatus, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        if (completion != nil) {
            void (^blk)(NSInteger, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(0 /* HKAuthorizationRequestStatusUnknown */,
                    pt_compat_make_error("HKErrorDomain",
                                         @"com.apple.healthkit",
                                         1 /* HKErrorHealthDataUnavailable */,
                                         @"Health data is unavailable on this device."));
            });
        }
        return;
    }
    [self pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:typesToShare readTypes:typesToRead completion:completion];
}

static void pt_compat_deliver_hk_query_unavailable_error(id query) {
    if (query == nil) {
        return;
    }
    Class sampleCls = objc_getClass("HKSampleQuery");
    Class statsCls = objc_getClass("HKStatisticsQuery");
    Class statsCollCls = objc_getClass("HKStatisticsCollectionQuery");
    Class anchoredCls = objc_getClass("HKAnchoredObjectQuery");
    Class observerCls = objc_getClass("HKObserverQuery");
    Class sourceCls = objc_getClass("HKSourceQuery");
    Class corrCls = objc_getClass("HKCorrelationQuery");
    Class actCls = objc_getClass("HKActivitySummaryQuery");
    Class docCls = objc_getClass("HKDocumentQuery");

    id copiedBlk = nil;
    int kind = 0;
    if (sampleCls != Nil && [query isKindOfClass:sampleCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(resultHandler));
        kind = 1;
    } else if (statsCls != Nil && [query isKindOfClass:statsCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(completionHandler));
        kind = 1;
    } else if (statsCollCls != Nil && [query isKindOfClass:statsCollCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(initialResultsHandler));
        kind = 1;
    } else if (anchoredCls != Nil && [query isKindOfClass:anchoredCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(completionHandler));
        kind = 2;
    } else if (observerCls != Nil && [query isKindOfClass:observerCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(updateHandler));
        kind = 3;
    } else if ((sourceCls != Nil && [query isKindOfClass:sourceCls]) ||
               (corrCls != Nil && [query isKindOfClass:corrCls]) ||
               (actCls != Nil && [query isKindOfClass:actCls])) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(completionHandler));
        kind = 1;
    } else if (docCls != Nil && [query isKindOfClass:docCls]) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(resultsHandler));
        kind = 4;
    } else {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(completionHandler));
        if (copiedBlk != nil) {
            kind = 1;
        }
    }
    if (copiedBlk == nil || kind == 0) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *err = pt_compat_make_error("HKErrorDomain",
                                            @"com.apple.healthkit",
                                            1 /* HKErrorHealthDataUnavailable */,
                                            @"Health data is unavailable on this device.");
        if (kind == 1) {
            ((void (^)(id, id, NSError *))copiedBlk)(query, nil, err);
        } else if (kind == 2) {
            ((void (^)(id, id, id, id, NSError *))copiedBlk)(query, nil, nil, nil, err);
        } else if (kind == 3) {
            ((void (^)(id, void (^)(void), NSError *))copiedBlk)(query, ^{}, err);
        } else if (kind == 4) {
            ((void (^)(id, id, BOOL, NSError *))copiedBlk)(query, nil, YES, err);
        }
    });
}

- (void)pm_ptc_hk_executeQuery:(id)query {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        pt_compat_deliver_hk_query_unavailable_error(query);
        return;
    }
    [self pm_ptc_hk_executeQuery:query];
}

- (void)pm_ptc_hk_stopQuery:(id)query {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        return;
    }
    [self pm_ptc_hk_stopQuery:query];
}

- (void)pm_ptc_hk_saveObject:(id)object withCompletion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        if (completion != nil) {
            void (^blk)(BOOL, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(NO, pt_compat_make_error("HKErrorDomain",
                                             @"com.apple.healthkit",
                                             1 /* HKErrorHealthDataUnavailable */,
                                             @"Health data is unavailable on this device."));
            });
        }
        return;
    }
    [self pm_ptc_hk_saveObject:object withCompletion:completion];
}

- (void)pm_ptc_hk_saveObjects:(NSArray *)objects withCompletion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        if (completion != nil) {
            void (^blk)(BOOL, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(NO, pt_compat_make_error("HKErrorDomain",
                                             @"com.apple.healthkit",
                                             1 /* HKErrorHealthDataUnavailable */,
                                             @"Health data is unavailable on this device."));
            });
        }
        return;
    }
    [self pm_ptc_hk_saveObjects:objects withCompletion:completion];
}

- (void)pm_ptc_hk_deleteObject:(id)object withCompletion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        if (completion != nil) {
            void (^blk)(BOOL, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(NO, pt_compat_make_error("HKErrorDomain",
                                             @"com.apple.healthkit",
                                             1 /* HKErrorHealthDataUnavailable */,
                                             @"Health data is unavailable on this device."));
            });
        }
        return;
    }
    [self pm_ptc_hk_deleteObject:object withCompletion:completion];
}

- (void)pm_ptc_pk_setDesiredPushTypes:(NSSet *)desiredPushTypes {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("aps-environment"))) {
        objc_setAssociatedObject(self,
                                 s_compat_pushkit_desired_types_key,
                                 [desiredPushTypes copy],
                                 OBJC_ASSOCIATION_COPY);
        return;
    }
    [self pm_ptc_pk_setDesiredPushTypes:desiredPushTypes];
}

- (NSSet *)pm_ptc_pk_desiredPushTypes {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("aps-environment"))) {
        return objc_getAssociatedObject(self, s_compat_pushkit_desired_types_key);
    }
    return [self pm_ptc_pk_desiredPushTypes];
}

- (NSData *)pm_ptc_pk_pushTokenForType:(NSString *)type {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("aps-environment"))) {
        return nil;
    }
    return [self pm_ptc_pk_pushTokenForType:type];
}

- (BOOL)pm_ptc_bgt_registerForTaskWithIdentifier:(NSString *)identifier
                                      usingQueue:(dispatch_queue_t)queue
                                   launchHandler:(void (^)(id task))launchHandler {
    if (pt_compat_is_enabled()) {
        if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
            return NO;
        }
        NSArray *permitted = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"BGTaskSchedulerPermittedIdentifiers"];
        if (![permitted isKindOfClass:[NSArray class]] || ![permitted containsObject:identifier]) {
            return NO;
        }
        @try {
            return [self pm_ptc_bgt_registerForTaskWithIdentifier:identifier usingQueue:queue launchHandler:launchHandler];
        } @catch (NSException *exception) {
            (void)exception;
            return NO;
        }
    }
    return [self pm_ptc_bgt_registerForTaskWithIdentifier:identifier usingQueue:queue launchHandler:launchHandler];
}

- (BOOL)pm_ptc_bgt_submitTaskRequest:(id)taskRequest error:(NSError **)error {
    if (pt_compat_is_enabled()) {
        @try {
            return [self pm_ptc_bgt_submitTaskRequest:taskRequest error:error];
        } @catch (NSException *exception) {
            (void)exception;
            if (error != NULL) {
                *error = pt_compat_make_error("BGTaskSchedulerErrorDomain",
                                              @"BGTaskSchedulerErrorDomain",
                                              1 /* BGTaskSchedulerErrorCodeUnavailable */,
                                              @"Background task scheduling unavailable.");
            }
            return NO;
        }
    }
    return [self pm_ptc_bgt_submitTaskRequest:taskRequest error:error];
}

@end

#pragma mark - Installers

__attribute__((visibility("hidden"))) void ps_install_cloudkit_coredata_compat_if_loaded(void) {
    static _Atomic bool s_ck_done = false;
    static _Atomic bool s_cd_done = false;
    static _Atomic bool s_kvs_done = false;
    static _Atomic bool s_fm_ubiq_done = false;
    static _Atomic bool s_hk_done = false;
    static _Atomic bool s_pk_done = false;
    static _Atomic bool s_bgt_done = false;

    if (!atomic_load_explicit(&s_ck_done, memory_order_acquire)) {
        Class ckCls = objc_getClass("CKContainer");
        if (ckCls != Nil) {
            static dispatch_once_t ckOnce;
            dispatch_once(&ckOnce, ^{
                pt_register_hidden_class("PTCompatCKContainer");
                pt_register_hidden_class("PTCompatCKDatabase");
                pt_compat_swizzle_class_if_defined(ckCls,
                                                   sel_registerName("defaultContainer"),
                                                   @selector(pm_ptc_ck_defaultContainer));
                pt_compat_swizzle_class_if_defined(ckCls,
                                                   sel_registerName("containerWithIdentifier:"),
                                                   @selector(pm_ptc_ck_containerWithIdentifier:));
                atomic_store_explicit(&s_ck_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_cd_done, memory_order_acquire)) {
        Class cdCls = objc_getClass("NSPersistentCloudKitContainer");
        if (cdCls != Nil) {
            static dispatch_once_t cdOnce;
            dispatch_once(&cdOnce, ^{
                pt_compat_swizzle_instance_if_defined(cdCls,
                                                      sel_registerName("loadPersistentStoresWithCompletionHandler:"),
                                                      @selector(pm_ptc_nspcc_loadPersistentStoresWithCompletionHandler:));
                pt_compat_swizzle_instance_if_defined(cdCls,
                                                      sel_registerName("initializeCloudKitSchemaWithOptions:error:"),
                                                      @selector(pm_ptc_nspcc_initializeCloudKitSchemaWithOptions:error:));
                atomic_store_explicit(&s_cd_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_kvs_done, memory_order_acquire)) {
        Class kvsCls = objc_getClass("NSUbiquitousKeyValueStore");
        if (kvsCls != Nil) {
            static dispatch_once_t kvsOnce;
            dispatch_once(&kvsOnce, ^{
                pt_register_hidden_class("PTCompatUbiquitousKVS");
                pt_compat_swizzle_class_if_defined(kvsCls,
                                                   sel_registerName("defaultStore"),
                                                   @selector(pm_ptc_kvs_defaultStore));
                atomic_store_explicit(&s_kvs_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_fm_ubiq_done, memory_order_acquire)) {
        Class fmCls = objc_getClass("NSFileManager");
        if (fmCls != Nil) {
            static dispatch_once_t fmOnce;
            dispatch_once(&fmOnce, ^{
                pt_compat_swizzle_instance_if_defined(fmCls,
                                                      sel_registerName("URLForUbiquityContainerIdentifier:"),
                                                      @selector(pm_ptc_fm_URLForUbiquityContainerIdentifier:));
                pt_compat_swizzle_instance_if_defined(fmCls,
                                                      sel_registerName("ubiquityIdentityToken"),
                                                      @selector(pm_ptc_fm_ubiquityIdentityToken));
                pt_compat_swizzle_instance_if_defined(fmCls,
                                                      sel_registerName("isUbiquitousItemAtURL:"),
                                                      @selector(pm_ptc_fm_isUbiquitousItemAtURL:));
                pt_compat_swizzle_instance_if_defined(fmCls,
                                                      sel_registerName("setUbiquitous:itemAtURL:destinationURL:error:"),
                                                      @selector(pm_ptc_fm_setUbiquitous:itemAtURL:destinationURL:error:));
                pt_compat_swizzle_instance_if_defined(fmCls,
                                                      sel_registerName("startDownloadingUbiquitousItemAtURL:error:"),
                                                      @selector(pm_ptc_fm_startDownloadingUbiquitousItemAtURL:error:));
                atomic_store_explicit(&s_fm_ubiq_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_hk_done, memory_order_acquire)) {
        Class hkCls = objc_getClass("HKHealthStore");
        if (hkCls != Nil) {
            static dispatch_once_t hkOnce;
            dispatch_once(&hkOnce, ^{
                pt_compat_swizzle_class_if_defined(hkCls,
                                                   sel_registerName("isHealthDataAvailable"),
                                                   @selector(pm_ptc_hk_isHealthDataAvailable));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("authorizationStatusForType:"),
                                                      @selector(pm_ptc_hk_authorizationStatusForType:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("requestAuthorizationToShareTypes:readTypes:completion:"),
                                                      @selector(pm_ptc_hk_requestAuthorizationToShareTypes:readTypes:completion:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("getRequestStatusForAuthorizationToShareTypes:readTypes:completion:"),
                                                      @selector(pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:readTypes:completion:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("executeQuery:"),
                                                      @selector(pm_ptc_hk_executeQuery:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("stopQuery:"),
                                                      @selector(pm_ptc_hk_stopQuery:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("saveObject:withCompletion:"),
                                                      @selector(pm_ptc_hk_saveObject:withCompletion:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("saveObjects:withCompletion:"),
                                                      @selector(pm_ptc_hk_saveObjects:withCompletion:));
                pt_compat_swizzle_instance_if_defined(hkCls,
                                                      sel_registerName("deleteObject:withCompletion:"),
                                                      @selector(pm_ptc_hk_deleteObject:withCompletion:));
                atomic_store_explicit(&s_hk_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_pk_done, memory_order_acquire)) {
        Class pkCls = objc_getClass("PKPushRegistry");
        if (pkCls != Nil) {
            static dispatch_once_t pkOnce;
            dispatch_once(&pkOnce, ^{
                pt_compat_swizzle_instance_if_defined(pkCls,
                                                      sel_registerName("setDesiredPushTypes:"),
                                                      @selector(pm_ptc_pk_setDesiredPushTypes:));
                pt_compat_swizzle_instance_if_defined(pkCls,
                                                      sel_registerName("desiredPushTypes"),
                                                      @selector(pm_ptc_pk_desiredPushTypes));
                pt_compat_swizzle_instance_if_defined(pkCls,
                                                      sel_registerName("pushTokenForType:"),
                                                      @selector(pm_ptc_pk_pushTokenForType:));
                atomic_store_explicit(&s_pk_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_bgt_done, memory_order_acquire)) {
        Class bgtCls = objc_getClass("BGTaskScheduler");
        if (bgtCls != Nil) {
            static dispatch_once_t bgtOnce;
            dispatch_once(&bgtOnce, ^{
                pt_compat_swizzle_instance_if_defined(bgtCls,
                                                      sel_registerName("registerForTaskWithIdentifier:usingQueue:launchHandler:"),
                                                      @selector(pm_ptc_bgt_registerForTaskWithIdentifier:usingQueue:launchHandler:));
                pt_compat_swizzle_instance_if_defined(bgtCls,
                                                      sel_registerName("submitTaskRequest:error:"),
                                                      @selector(pm_ptc_bgt_submitTaskRequest:error:));
                atomic_store_explicit(&s_bgt_done, true, memory_order_release);
            });
        }
    }
}

__attribute__((visibility("hidden"))) void ps_install_framework_compat_hooks_if_loaded(void) {
    if ([PTSafeMode isActive]) {
        return;
    }
    ps_install_cloudkit_coredata_compat_if_loaded();
    ps_install_services_compat_if_loaded();
}

__attribute__((visibility("hidden"))) void ps_notify_compat_image_loaded(void) {
    if (pt_compat_hooks_are_ready()) {
        ps_install_framework_compat_hooks_if_loaded();
    }
}
