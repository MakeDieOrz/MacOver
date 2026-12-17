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
- (NSArray *)persistentStoreDescriptions;
- (void)setCloudKitContainerOptions:(id)options;
- (id)completionBlock;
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

typedef const char *(*PTCompatBlockSignatureFn)(const void *);

__attribute__((visibility("hidden")))
const char *pt_compat_get_block_signature(id blockObj) {
    if (blockObj == nil) {
        return NULL;
    }
    static PTCompatBlockSignatureFn s_blockSigFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_blockSigFn = (PTCompatBlockSignatureFn)dlsym(RTLD_DEFAULT, "_Block_signature");
    });
    return (s_blockSigFn != NULL) ? s_blockSigFn((__bridge const void *)blockObj) : NULL;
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

@implementation PTCompatProxyBase

+ (const char *)pt_compatTargetClassName {
    return NULL;
}

+ (BOOL)pt_compatReturnsFallbackVoidSignature {
    return YES;
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    const char *clsName = [[self class] pt_compatTargetClassName];
    Class targetCls = (clsName != NULL) ? objc_getClass(clsName) : Nil;
    return [super isKindOfClass:aClass] || (targetCls != Nil && [targetCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    const char *clsName = [[self class] pt_compatTargetClassName];
    Class targetCls = (clsName != NULL) ? objc_getClass(clsName) : Nil;
    return [super isMemberOfClass:aClass] || (targetCls != Nil && aClass == targetCls);
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    const char *clsName = [[self class] pt_compatTargetClassName];
    Class targetCls = (clsName != NULL) ? objc_getClass(clsName) : Nil;
    if (targetCls != Nil) {
        sig = [targetCls instanceMethodSignatureForSelector:aSelector];
        if (sig != nil) {
            return sig;
        }
    }
    return [[self class] pt_compatReturnsFallbackVoidSignature]
        ? [NSMethodSignature signatureWithObjCTypes:"v@:"]
        : nil;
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

__attribute__((visibility("hidden"))) void pt_compat_async_err(void (^completion)(NSError *error), NSError *error) {
    if (completion == nil) {
        return;
    }
    void (^blk)(NSError *) = [completion copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        blk(error);
    });
}

__attribute__((visibility("hidden"))) void pt_compat_async_obj(id completion, id value) {
    if (completion == nil) {
        return;
    }
    id blk = [completion copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        ((void (^)(id))blk)(value);
    });
}

__attribute__((visibility("hidden"))) void pt_compat_async_obj_err(id completion, id value, NSError *error) {
    if (completion == nil) {
        return;
    }
    id blk = [completion copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        ((void (^)(id, NSError *))blk)(value, error);
    });
}

__attribute__((visibility("hidden"))) void pt_compat_async_bool_err(void (^completion)(BOOL ok, NSError *error),
                                                                    BOOL ok,
                                                                    NSError *error) {
    if (completion == nil) {
        return;
    }
    void (^blk)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        blk(ok, error);
    });
}

__attribute__((visibility("hidden"))) void pt_compat_async_int_err(void (^completion)(NSInteger value, NSError *error),
                                                                   NSInteger value,
                                                                   NSError *error) {
    if (completion == nil) {
        return;
    }
    void (^blk)(NSInteger, NSError *) = [completion copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        blk(value, error);
    });
}

__attribute__((visibility("hidden"))) void pt_compat_async_main_bool(void (^completion)(BOOL ok), BOOL ok) {
    if (completion == nil) {
        return;
    }
    void (^blk)(BOOL) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        blk(ok);
    });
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

static id pt_compat_copy_first_block(id target, const char *primarySel, const char *altSel) {
    id blk = (primarySel != NULL) ? pt_compat_copy_block_for_selector(target, sel_registerName(primarySel)) : nil;
    if (blk == nil && altSel != NULL) {
        blk = pt_compat_copy_block_for_selector(target, sel_registerName(altSel));
    }
    return blk;
}

static void pt_compat_complete_ck_operation(id operation) {
    if (operation == nil) {
        return;
    }
    enum { PT_CK_SIG_ERR = 0, PT_CK_SIG_OBJ_ERR = 1, PT_CK_SIG_OBJ_OBJ_ERR = 2, PT_CK_SIG_OBJ_BOOL_ERR = 3 };
    static const struct {
        const char *compSel;
        const char *compAltSel;
        const char *resSel;
        const char *resAltSel;
        uint8_t compSig;
        uint8_t resSig;
    } kCKOpCallbacks[] = {
        { "modifyRecordsCompletionBlock", NULL, "modifyRecordsResultBlock", NULL, PT_CK_SIG_OBJ_OBJ_ERR, PT_CK_SIG_ERR },
        { "fetchRecordsCompletionBlock", NULL, "fetchRecordsResultBlock", NULL, PT_CK_SIG_OBJ_ERR, PT_CK_SIG_ERR },
        { "queryCompletionBlock", NULL, "queryResultBlock", NULL, PT_CK_SIG_OBJ_ERR, PT_CK_SIG_OBJ_ERR },
        { "fetchRecordZonesCompletionBlock", NULL, "fetchRecordZonesResultBlock", NULL, PT_CK_SIG_OBJ_ERR, PT_CK_SIG_ERR },
        { "modifyRecordZonesCompletionBlock", NULL, "modifyRecordZonesResultBlock", NULL, PT_CK_SIG_OBJ_OBJ_ERR, PT_CK_SIG_ERR },
        { "modifySubscriptionsCompletionBlock", NULL, "modifySubscriptionsResultBlock", NULL, PT_CK_SIG_OBJ_OBJ_ERR, PT_CK_SIG_ERR },
        { "fetchSubscriptionCompletionBlock", "fetchSubscriptionsCompletionBlock",
          "fetchSubscriptionsResultBlock", "fetchSubscriptionResultBlock", PT_CK_SIG_OBJ_ERR, PT_CK_SIG_ERR },
        { "fetchDatabaseChangesCompletionBlock", NULL, "fetchDatabaseChangesResultBlock", NULL, PT_CK_SIG_OBJ_BOOL_ERR, PT_CK_SIG_OBJ_ERR },
        { "fetchRecordZoneChangesCompletionBlock", NULL, "fetchRecordZoneChangesResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "acceptSharesCompletionBlock", NULL, "acceptSharesResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "fetchShareMetadataCompletionBlock", NULL, "fetchShareMetadataResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "fetchShareParticipantsCompletionBlock", NULL, "fetchShareParticipantsResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "discoverUserIdentitiesCompletionBlock", NULL, "discoverUserIdentitiesResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "discoverAllUserIdentitiesCompletionBlock", NULL, "discoverAllUserIdentitiesResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "fetchWebAuthTokenCompletionBlock", NULL, "fetchWebAuthTokenResultBlock", NULL, PT_CK_SIG_OBJ_ERR, PT_CK_SIG_OBJ_ERR },
        { "fetchRecordChangesCompletionBlock", NULL, "fetchRecordChangesResultBlock", NULL, PT_CK_SIG_OBJ_OBJ_ERR, PT_CK_SIG_OBJ_ERR },
        { "shareRequestAccessCompletionBlock", NULL, "shareRequestAccessResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
        { "leaveSharesCompletionBlock", NULL, "leaveSharesResultBlock", NULL, PT_CK_SIG_ERR, PT_CK_SIG_ERR },
    };

    NSMutableArray *blocks = [NSMutableArray array];
    NSMutableArray<NSNumber *> *sigs = [NSMutableArray array];
    for (size_t i = 0; i < PS_ARRAY_COUNT(kCKOpCallbacks); i++) {
        id blk = pt_compat_copy_first_block(operation, kCKOpCallbacks[i].compSel, kCKOpCallbacks[i].compAltSel);
        uint8_t sig = kCKOpCallbacks[i].compSig;
        if (blk == nil) {
            blk = pt_compat_copy_first_block(operation, kCKOpCallbacks[i].resSel, kCKOpCallbacks[i].resAltSel);
            sig = kCKOpCallbacks[i].resSig;
        }
        if (blk != nil) {
            [blocks addObject:blk];
            [sigs addObject:@(sig)];
        }
    }
    void (^baseCompletion)(void) = [operation respondsToSelector:@selector(completionBlock)]
        ? [[operation completionBlock] copy]
        : nil;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *err = pt_compat_ck_not_authenticated_error();
        NSUInteger count = blocks.count;
        for (NSUInteger i = 0; i < count; i++) {
            id blk = blocks[i];
            switch (sigs[i].intValue) {
                case PT_CK_SIG_OBJ_ERR:
                    ((void (^)(id, NSError *))blk)(nil, err);
                    break;
                case PT_CK_SIG_OBJ_OBJ_ERR:
                    ((void (^)(id, id, NSError *))blk)(nil, nil, err);
                    break;
                case PT_CK_SIG_OBJ_BOOL_ERR:
                    ((void (^)(id, BOOL, NSError *))blk)(nil, NO, err);
                    break;
                default:
                    ((void (^)(NSError *))blk)(err);
                    break;
            }
        }
        if (baseCompletion != nil) {
            baseCompletion();
        }
    });
}

__attribute__((visibility("hidden")))
@interface PTCompatCKDatabase : PTCompatProxyBase
@property (nonatomic, assign) NSInteger databaseScope;
@end

@implementation PTCompatCKDatabase

+ (const char *)pt_compatTargetClassName {
    return "CKDatabase";
}

+ (BOOL)pt_compatReturnsFallbackVoidSignature {
    return NO;
}

- (instancetype)initWithScope:(NSInteger)scope {
    self = [super init];
    if (self != nil) {
        _databaseScope = scope;
    }
    return self;
}

- (void)addOperation:(id)operation {
    pt_compat_complete_ck_operation(operation);
}

#define PT_CK_DB_FAIL_1(sigDecl, argName) \
    - sigDecl completionHandler:(id)completionHandler { \
        (void)argName; \
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_ck_not_authenticated_error()); \
    }

#define PT_CK_DB_FAIL_0(name) \
    - (void)name:(id)completionHandler { \
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_ck_not_authenticated_error()); \
    }

PT_CK_DB_FAIL_1((void)fetchRecordWithID:(id)recordID, recordID)
PT_CK_DB_FAIL_1((void)saveRecord:(id)record, record)
PT_CK_DB_FAIL_1((void)deleteRecordWithID:(id)recordID, recordID)
PT_CK_DB_FAIL_0(fetchAllRecordZonesWithCompletionHandler)
PT_CK_DB_FAIL_1((void)fetchRecordZoneWithID:(id)zoneID, zoneID)
PT_CK_DB_FAIL_1((void)saveRecordZone:(id)zone, zone)
PT_CK_DB_FAIL_1((void)deleteRecordZoneWithID:(id)zoneID, zoneID)
PT_CK_DB_FAIL_1((void)fetchSubscriptionWithID:(NSString *)subscriptionID, subscriptionID)
PT_CK_DB_FAIL_0(fetchAllSubscriptionsWithCompletionHandler)
PT_CK_DB_FAIL_1((void)saveSubscription:(id)subscription, subscription)
PT_CK_DB_FAIL_1((void)deleteSubscriptionWithID:(NSString *)subscriptionID, subscriptionID)

- (void)performQuery:(id)query inZoneWithID:(id)zoneID completionHandler:(void (^)(NSArray *results, NSError *error))completionHandler {
    (void)query;
    (void)zoneID;
    pt_compat_async_obj_err(completionHandler, nil, pt_compat_ck_not_authenticated_error());
}

#undef PT_CK_DB_FAIL_1
#undef PT_CK_DB_FAIL_0

@end

__attribute__((visibility("hidden")))
@interface PTCompatCKContainer : PTCompatProxyBase
@property (nonatomic, copy) NSString *containerIdentifier;
@property (nonatomic, strong) PTCompatCKDatabase *publicCloudDatabase;
@property (nonatomic, strong) PTCompatCKDatabase *privateCloudDatabase;
@property (nonatomic, strong) PTCompatCKDatabase *sharedCloudDatabase;
@end

@implementation PTCompatCKContainer

+ (const char *)pt_compatTargetClassName {
    return "CKContainer";
}

+ (BOOL)pt_compatReturnsFallbackVoidSignature {
    return NO;
}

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
    pt_compat_async_int_err(completionHandler, 3 /* CKAccountStatusNoAccount */, nil);
}

#define PT_CK_CONT_FAIL_1(sigDecl, argName) \
    - sigDecl completionHandler:(id)completionHandler { \
        (void)argName; \
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_ck_not_authenticated_error()); \
    }

#define PT_CK_CONT_FAIL_0(name) \
    - (void)name:(id)completionHandler { \
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_ck_not_authenticated_error()); \
    }

PT_CK_CONT_FAIL_0(accountInfoWithCompletionHandler)
PT_CK_CONT_FAIL_0(fetchUserRecordIDWithCompletionHandler)
PT_CK_CONT_FAIL_0(discoverAllIdentitiesWithCompletionHandler)
PT_CK_CONT_FAIL_0(fetchAllLongLivedOperationIDsWithCompletionHandler)
PT_CK_CONT_FAIL_1((void)discoverUserIdentityWithEmailAddress:(NSString *)email, email)
PT_CK_CONT_FAIL_1((void)discoverUserIdentityWithPhoneNumber:(NSString *)phoneNumber, phoneNumber)
PT_CK_CONT_FAIL_1((void)discoverUserIdentityWithUserRecordID:(id)userRecordID, userRecordID)
PT_CK_CONT_FAIL_1((void)fetchLongLivedOperationWithID:(NSString *)operationID, operationID)
PT_CK_CONT_FAIL_1((void)fetchShareMetadataWithURL:(NSURL *)url, url)
PT_CK_CONT_FAIL_1((void)acceptShareMetadata:(id)metadata, metadata)
PT_CK_CONT_FAIL_1((void)fetchShareParticipantWithEmailAddress:(NSString *)emailAddress, emailAddress)
PT_CK_CONT_FAIL_1((void)fetchShareParticipantWithPhoneNumber:(NSString *)phoneNumber, phoneNumber)
PT_CK_CONT_FAIL_1((void)fetchShareParticipantWithUserRecordID:(id)userRecordID, userRecordID)

- (void)statusForApplicationPermission:(NSUInteger)applicationPermission
                     completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    pt_compat_async_int_err(completionHandler, 2 /* CKApplicationPermissionStatusDenied */, nil);
}

- (void)requestApplicationPermission:(NSUInteger)applicationPermission
                   completionHandler:(void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    pt_compat_async_int_err(completionHandler, 2 /* CKApplicationPermissionStatusDenied */, nil);
}

#undef PT_CK_CONT_FAIL_1
#undef PT_CK_CONT_FAIL_0

- (void)addOperation:(id)operation {
    pt_compat_complete_ck_operation(operation);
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
@interface PTCompatUbiquitousKVS : PTCompatProxyBase
@end

@implementation PTCompatUbiquitousKVS {
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, id> *_storage;
    NSMutableDictionary<NSString *, id> *_defaults;
    NSString *_plistPath;
}

+ (const char *)pt_compatTargetClassName {
    return "NSUbiquitousKeyValueStore";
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

- (void)removeObjectForKey:(NSString *)aKey { [self setObject:nil forKey:aKey]; }

- (NSString *)stringForKey:(NSString *)aKey {
    id obj = [self objectForKey:aKey];
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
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

- (void)setString:(NSString *)value forKey:(NSString *)aKey { [self setObject:value forKey:aKey]; }
- (void)setArray:(NSArray *)value forKey:(NSString *)aKey { [self setObject:value forKey:aKey]; }
- (void)setDictionary:(NSDictionary<NSString *, id> *)value forKey:(NSString *)aKey { [self setObject:value forKey:aKey]; }
- (void)setData:(NSData *)value forKey:(NSString *)aKey { [self setObject:value forKey:aKey]; }
- (void)setLongLong:(long long)value forKey:(NSString *)aKey { [self setObject:@(value) forKey:aKey]; }
- (void)setDouble:(double)value forKey:(NSString *)aKey { [self setObject:@(value) forKey:aKey]; }
- (void)setBool:(BOOL)value forKey:(NSString *)aKey { [self setObject:@(value) forKey:aKey]; }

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
    pt_compat_async_err(completionHandler, ok ? nil : [NSError errorWithDomain:NSCocoaErrorDomain code:512 userInfo:nil]);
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

- (NSUInteger)maximumKeyCount { return 1024U; }
- (NSUInteger)maximumKeyLength { return 64U; }
- (NSUInteger)maximumDataLengthPerKey { return 1024U * 1024U; }
- (NSUInteger)maximumTotalDataLength { return 1024U * 1024U; }

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier { (void)bundleIdentifier; return [self init]; }
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier storeIdentifier:(NSString *)storeIdentifier {
    (void)bundleIdentifier; (void)storeIdentifier; return [self init];
}
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier
                         storeIdentifier:(NSString *)storeIdentifier
                         additionalStore:(BOOL)additionalStore {
    (void)bundleIdentifier; (void)storeIdentifier; (void)additionalStore; return [self init];
}
- (instancetype)initWithStoreIdentifier:(NSString *)storeIdentifier type:(NSInteger)type {
    (void)storeIdentifier; (void)type; return [self init];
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

static NSError *pt_compat_hk_unavailable_error(void) {
    return pt_compat_make_error("HKErrorDomain",
                                @"com.apple.healthkit",
                                1 /* HKErrorHealthDataUnavailable */,
                                @"Health data is unavailable on this device.");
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
        pt_compat_async_bool_err(completion, NO, pt_compat_hk_unavailable_error());
        return;
    }
    [self pm_ptc_hk_requestAuthorizationToShareTypes:typesToShare readTypes:typesToRead completion:completion];
}

- (void)pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:(NSSet *)typesToShare
                                                     readTypes:(NSSet *)typesToRead
                                                    completion:(void (^)(NSInteger requestStatus, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        pt_compat_async_int_err(completion, 0 /* HKAuthorizationRequestStatusUnknown */, pt_compat_hk_unavailable_error());
        return;
    }
    [self pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:typesToShare readTypes:typesToRead completion:completion];
}

static void pt_compat_deliver_hk_query_unavailable_error(id query) {
    if (query == nil) {
        return;
    }
    static const struct {
        const char *clsName;
        const char *selName;
        int kind;
    } kHKQuerySpecs[] = {
        { "HKSampleQuery", "resultHandler", 1 },
        { "HKStatisticsQuery", "completionHandler", 1 },
        { "HKStatisticsCollectionQuery", "initialResultsHandler", 1 },
        { "HKAnchoredObjectQuery", "completionHandler", 2 },
        { "HKObserverQuery", "updateHandler", 3 },
        { "HKSourceQuery", "completionHandler", 1 },
        { "HKCorrelationQuery", "completionHandler", 1 },
        { "HKActivitySummaryQuery", "completionHandler", 1 },
        { "HKDocumentQuery", "resultsHandler", 4 },
    };

    id copiedBlk = nil;
    int kind = 0;
    for (size_t i = 0; i < PS_ARRAY_COUNT(kHKQuerySpecs); i++) {
        Class cls = objc_getClass(kHKQuerySpecs[i].clsName);
        if (cls != Nil && [query isKindOfClass:cls]) {
            copiedBlk = pt_compat_copy_block_for_selector(query, sel_registerName(kHKQuerySpecs[i].selName));
            kind = kHKQuerySpecs[i].kind;
            break;
        }
    }
    if (copiedBlk == nil && kind == 0) {
        copiedBlk = pt_compat_copy_block_for_selector(query, @selector(completionHandler));
        if (copiedBlk != nil) {
            kind = 1;
        }
    }
    if (copiedBlk == nil || kind == 0) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSError *err = pt_compat_hk_unavailable_error();
        if (kind == 1) {
            ((void (^)(id, id, NSError *))copiedBlk)(query, nil, err);
        } else if (kind == 2) {
            ((void (^)(id, id, id, id, NSError *))copiedBlk)(query, nil, nil, nil, err);
        } else if (kind == 3) {
            NSUInteger argc = 0;
            const char *sig = pt_compat_get_block_signature(copiedBlk);
            if (sig != NULL) {
                @try {
                    NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sig];
                    argc = ms != nil ? ms.numberOfArguments : 0;
                } @catch (NSException *exception) {
                    (void)exception;
                    argc = 0;
                }
            }
            if (argc == 4) {
                ((void (^)(id, void (^)(void), NSError *))copiedBlk)(query, ^{}, err);
            } else {
                ((void (^)(id, NSSet *, void (^)(void), NSError *))copiedBlk)(query, nil, ^{}, err);
            }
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
        pt_compat_async_bool_err(completion, NO, pt_compat_hk_unavailable_error());
        return;
    }
    [self pm_ptc_hk_saveObject:object withCompletion:completion];
}

- (void)pm_ptc_hk_saveObjects:(NSArray *)objects withCompletion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        pt_compat_async_bool_err(completion, NO, pt_compat_hk_unavailable_error());
        return;
    }
    [self pm_ptc_hk_saveObjects:objects withCompletion:completion];
}

- (void)pm_ptc_hk_deleteObject:(id)object withCompletion:(void (^)(BOOL success, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.healthkit"))) {
        pt_compat_async_bool_err(completion, NO, pt_compat_hk_unavailable_error());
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
    static const ps_dynamic_hook_spec_t kCKSpecs[] = {
        PS_HOOK_SPEC_CLS("defaultContainer", "pm_ptc_ck_defaultContainer"),
        PS_HOOK_SPEC_CLS("containerWithIdentifier:", "pm_ptc_ck_containerWithIdentifier:"),
    };
    static const char *const kCKHidden[] = { "PTCompatCKContainer", "PTCompatCKDatabase" };
    static const ps_dynamic_hook_spec_t kCDSpecs[] = {
        PS_HOOK_SPEC_INST("loadPersistentStoresWithCompletionHandler:", "pm_ptc_nspcc_loadPersistentStoresWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("initializeCloudKitSchemaWithOptions:error:", "pm_ptc_nspcc_initializeCloudKitSchemaWithOptions:error:"),
    };
    static const ps_dynamic_hook_spec_t kKVSSpecs[] = {
        PS_HOOK_SPEC_CLS("defaultStore", "pm_ptc_kvs_defaultStore"),
    };
    static const char *const kKVSHidden[] = { "PTCompatUbiquitousKVS" };
    static const ps_dynamic_hook_spec_t kFMSpecs[] = {
        PS_HOOK_SPEC_INST("URLForUbiquityContainerIdentifier:", "pm_ptc_fm_URLForUbiquityContainerIdentifier:"),
        PS_HOOK_SPEC_INST("ubiquityIdentityToken", "pm_ptc_fm_ubiquityIdentityToken"),
        PS_HOOK_SPEC_INST("isUbiquitousItemAtURL:", "pm_ptc_fm_isUbiquitousItemAtURL:"),
        PS_HOOK_SPEC_INST("setUbiquitous:itemAtURL:destinationURL:error:", "pm_ptc_fm_setUbiquitous:itemAtURL:destinationURL:error:"),
        PS_HOOK_SPEC_INST("startDownloadingUbiquitousItemAtURL:error:", "pm_ptc_fm_startDownloadingUbiquitousItemAtURL:error:"),
    };
    static const ps_dynamic_hook_spec_t kHKSpecs[] = {
        PS_HOOK_SPEC_CLS("isHealthDataAvailable", "pm_ptc_hk_isHealthDataAvailable"),
        PS_HOOK_SPEC_INST("authorizationStatusForType:", "pm_ptc_hk_authorizationStatusForType:"),
        PS_HOOK_SPEC_INST("requestAuthorizationToShareTypes:readTypes:completion:", "pm_ptc_hk_requestAuthorizationToShareTypes:readTypes:completion:"),
        PS_HOOK_SPEC_INST("getRequestStatusForAuthorizationToShareTypes:readTypes:completion:", "pm_ptc_hk_getRequestStatusForAuthorizationToShareTypes:readTypes:completion:"),
        PS_HOOK_SPEC_INST("executeQuery:", "pm_ptc_hk_executeQuery:"),
        PS_HOOK_SPEC_INST("stopQuery:", "pm_ptc_hk_stopQuery:"),
        PS_HOOK_SPEC_INST("saveObject:withCompletion:", "pm_ptc_hk_saveObject:withCompletion:"),
        PS_HOOK_SPEC_INST("saveObjects:withCompletion:", "pm_ptc_hk_saveObjects:withCompletion:"),
        PS_HOOK_SPEC_INST("deleteObject:withCompletion:", "pm_ptc_hk_deleteObject:withCompletion:"),
    };
    static const ps_dynamic_hook_spec_t kPKSpecs[] = {
        PS_HOOK_SPEC_INST("setDesiredPushTypes:", "pm_ptc_pk_setDesiredPushTypes:"),
        PS_HOOK_SPEC_INST("desiredPushTypes", "pm_ptc_pk_desiredPushTypes"),
        PS_HOOK_SPEC_INST("pushTokenForType:", "pm_ptc_pk_pushTokenForType:"),
    };
    static const ps_dynamic_hook_spec_t kBGTSpecs[] = {
        PS_HOOK_SPEC_INST("registerForTaskWithIdentifier:usingQueue:launchHandler:", "pm_ptc_bgt_registerForTaskWithIdentifier:usingQueue:launchHandler:"),
        PS_HOOK_SPEC_INST("submitTaskRequest:error:", "pm_ptc_bgt_submitTaskRequest:error:"),
    };
    static ps_dynamic_hook_group_t s_groups[] = {
        PS_HOOK_GROUP_HIDDEN("CKContainer", kCKSpecs, kCKHidden),
        PS_HOOK_GROUP("NSPersistentCloudKitContainer", kCDSpecs),
        PS_HOOK_GROUP_HIDDEN("NSUbiquitousKeyValueStore", kKVSSpecs, kKVSHidden),
        PS_HOOK_GROUP("NSFileManager", kFMSpecs),
        PS_HOOK_GROUP("HKHealthStore", kHKSpecs),
        PS_HOOK_GROUP("PKPushRegistry", kPKSpecs),
        PS_HOOK_GROUP("BGTaskScheduler", kBGTSpecs),
    };
    ps_install_dynamic_hook_groups(s_groups, PS_ARRAY_COUNT(s_groups));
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
