//
//  PTFrameworkCompatServices.m
//  PlayTools
//
//  Tier 2 & Tier 3 entitlement-gated / Mac-Catalyst compatibility shims:
//  GameKit, AuthenticationServices, StoreKit, UserNotifications/APNs, PassKit,
//  Associated Domains / Universal Links, NetworkExtension, HomeKit, CoreNFC,
//  CallKit, WidgetKit, FamilyControls, AdSupport, and AppTrackingTransparency.
//

#import "PTFrameworkCompatInternal.h"

@protocol PTCompatServicesSelectors <NSObject>
@optional
- (NSArray *)authorizationRequests;
- (id)delegate;
- (void)authorizationController:(id)controller didCompleteWithError:(NSError *)error;
- (void)request:(id)request didFailWithError:(NSError *)error;
- (void)application:(UIApplication *)application didFailToRegisterForRemoteNotificationsWithError:(NSError *)error;
- (void)readerSession:(id)session didInvalidateWithError:(NSError *)error;
- (void)tagReaderSession:(id)session didInvalidateWithError:(NSError *)error;
- (void)storeOverlay:(id)overlay didFailToLoadWithError:(NSError *)error;
- (dispatch_queue_t)delegateQueue;
@end

static void *s_compat_gk_auth_handler_key = &s_compat_gk_auth_handler_key;

static BOOL pt_compat_has_apple_team_signing(void) {
    return pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.team-identifier"));
}

static BOOL pt_compat_is_passkey_request(id req) {
    if (req == nil) {
        return NO;
    }
    Class passkeyRegCls = objc_getClass("ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest");
    if (passkeyRegCls != Nil && [req isKindOfClass:passkeyRegCls]) {
        return YES;
    }
    Class passkeyAssertCls = objc_getClass("ASAuthorizationPlatformPublicKeyCredentialAssertionRequest");
    if (passkeyAssertCls != Nil && [req isKindOfClass:passkeyAssertCls]) {
        return YES;
    }
    return NO;
}

static BOOL pt_compat_is_high_risk_alert(id alertController) {
    if (alertController == nil) {
        return NO;
    }
    NSString *title = [alertController respondsToSelector:@selector(title)]
        ? [(id)alertController title]
        : nil;
    NSString *message = [alertController respondsToSelector:@selector(message)]
        ? [(id)alertController message]
        : nil;
    NSString *combined = [[NSString stringWithFormat:@"%@ %@",
                           title != nil ? title : @"",
                           message != nil ? message : @""] lowercaseString];
    NSArray<NSString *> *keywords = @[
        @"delete account", @"confirm purchase", @"in-app purchase", @"subscription",
        @"apple pay", @"注销账号", @"删除账号", @"确认支付", @"确认购买", @"立即购买"
    ];
    for (NSString *kw in keywords) {
        if ([combined containsString:kw]) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_compat_should_degrade_auth_controller(id controller) {
    if (!pt_compat_is_enabled()) {
        return NO;
    }
    BOOL hasAppleSignIn = pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.applesignin"));
    BOOL hasAssocDomains = pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.associated-domains"));
    if (hasAppleSignIn && hasAssocDomains) {
        return NO;
    }
    NSArray *reqs = [controller respondsToSelector:@selector(authorizationRequests)]
        ? [(id)controller authorizationRequests]
        : nil;
    if (reqs.count == 0) {
        return !hasAppleSignIn;
    }
    for (id req in reqs) {
        Class appleIdReqCls = objc_getClass("ASAuthorizationAppleIDRequest");
        if (!hasAppleSignIn && appleIdReqCls != Nil && [req isKindOfClass:appleIdReqCls]) {
            return YES;
        }
        if (!hasAssocDomains && pt_compat_is_passkey_request(req)) {
            return YES;
        }
    }
    return NO;
}

static void pt_compat_dispatch_auth_not_handled(id controller) {
    id del = [controller respondsToSelector:@selector(delegate)] ? [(id)controller delegate] : nil;
    if (del != nil && [del respondsToSelector:@selector(authorizationController:didCompleteWithError:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *err = pt_compat_make_error("ASAuthorizationErrorDomain",
                                                @"com.apple.AuthenticationServices.AuthorizationError",
                                                1003 /* ASAuthorizationErrorNotHandled */,
                                                @"Sign in with Apple / Passkey authorization is unavailable.");
            [(id<PTCompatServicesSelectors>)del authorizationController:controller didCompleteWithError:err];
        });
    }
}

static BOOL pt_compat_has_vpn_entitlement(void) {
    return pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension")) ||
           pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.vpn.api"));
}

__attribute__((visibility("hidden")))
@interface PTCompatUNNotificationSettings : PTCompatProxyBase <NSCopying>
@end

@implementation PTCompatUNNotificationSettings

+ (const char *)pt_compatTargetClassName {
    return "UNNotificationSettings";
}

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    return self;
}

#define PT_UN_SETTING(name, val) - (NSInteger)name { return (val); }
PT_UN_SETTING(authorizationStatus, 1)      // UNAuthorizationStatusDenied
PT_UN_SETTING(soundSetting, 1)             // UNNotificationSettingDisabled
PT_UN_SETTING(badgeSetting, 1)
PT_UN_SETTING(alertSetting, 1)
PT_UN_SETTING(notificationCenterSetting, 1)
PT_UN_SETTING(lockScreenSetting, 1)
PT_UN_SETTING(carPlaySetting, 1)
PT_UN_SETTING(alertStyle, 0)               // UNAlertStyleNone
PT_UN_SETTING(showPreviewsSetting, 2)      // UNShowPreviewsSettingNever
PT_UN_SETTING(criticalAlertSetting, 1)
PT_UN_SETTING(announcementSetting, 1)
PT_UN_SETTING(timeSensitiveSetting, 1)
PT_UN_SETTING(scheduledDeliverySetting, 1)
PT_UN_SETTING(directMessagesSetting, 1)
#undef PT_UN_SETTING

- (BOOL)providesAppNotificationSettings {
    return NO;
}

@end

__attribute__((visibility("hidden")))
@interface PTCompatUNUserNotificationCenter : PTCompatProxyBase
@property (nonatomic, weak) id delegate;
@property (nonatomic, assign) BOOL supportsContentExtensions;
@end

@implementation PTCompatUNUserNotificationCenter

+ (const char *)pt_compatTargetClassName {
    return "UNUserNotificationCenter";
}

+ (instancetype)sharedInstance {
    static PTCompatUNUserNotificationCenter *s_shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pt_register_hidden_class("PTCompatUNUserNotificationCenter");
        pt_register_hidden_class("PTCompatUNNotificationSettings");
        s_shared = [[PTCompatUNUserNotificationCenter alloc] init];
    });
    return s_shared;
}

+ (NSError *)pt_un_unavailableError {
    return [NSError errorWithDomain:@"UNErrorDomain"
                               code:1 /* UNErrorCodeNotificationsNotAllowed */
                           userInfo:@{ NSLocalizedDescriptionKey : @"Notifications are not allowed." }];
}

- (void)requestAuthorizationWithOptions:(NSUInteger)options completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    (void)options;
    pt_compat_async_bool_err(completionHandler, NO, [[self class] pt_un_unavailableError]);
}

- (void)getNotificationSettingsWithCompletionHandler:(void (^)(id settings))completionHandler {
    pt_compat_async_obj(completionHandler, [[PTCompatUNNotificationSettings alloc] init]);
}

- (void)getBadgeNumberWithCompletionHandler:(void (^)(NSNumber *badgeNumber))completionHandler {
    pt_compat_async_obj(completionHandler, @(0));
}

#define PT_UN_FAIL_1(sigDecl, argName) \
    - sigDecl withCompletionHandler:(void (^)(NSError *error))completionHandler { \
        (void)argName; \
        pt_compat_async_err(completionHandler, [[self class] pt_un_unavailableError]); \
    }

#define PT_UN_FAIL_COMP(sigDecl, argName) \
    - sigDecl completionHandler:(void (^)(NSError *error))completionHandler { \
        (void)argName; \
        pt_compat_async_err(completionHandler, [[self class] pt_un_unavailableError]); \
    }

PT_UN_FAIL_1((void)addNotificationRequest:(id)request, request)
PT_UN_FAIL_1((void)setBadgeCount:(NSInteger)newBadgeCount, newBadgeCount)
PT_UN_FAIL_1((void)setBadgeNumber:(id)badgeNumber, badgeNumber)
PT_UN_FAIL_1((void)setBadgeString:(id)badgeString, badgeString)
PT_UN_FAIL_COMP((void)setNotificationRequests:(NSArray *)requests, requests)
PT_UN_FAIL_1((void)setNotificationTopics:(NSSet *)topics, topics)

#undef PT_UN_FAIL_1
#undef PT_UN_FAIL_COMP

- (void)requestRemoveAuthorizationWithCompletionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    pt_compat_async_bool_err(completionHandler, NO, [[self class] pt_un_unavailableError]);
}

- (void)replaceContentForRequestWithIdentifier:(NSString *)requestIdentifier
                            replacementContent:(id)replacementContent
                             completionHandler:(void (^)(NSError *error))completionHandler {
    (void)requestIdentifier;
    (void)replacementContent;
    pt_compat_async_err(completionHandler, [[self class] pt_un_unavailableError]);
}

- (void)getNotificationTopicsWithCompletionHandler:(void (^)(NSSet *topics))completionHandler {
    pt_compat_async_obj(completionHandler, [NSSet set]);
}

- (void)getNotificationSettingsForTopicsWithCompletionHandler:(void (^)(NSDictionary *settingsByTopic))completionHandler {
    pt_compat_async_obj(completionHandler, @{});
}

- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet *categories))completionHandler {
    pt_compat_async_obj(completionHandler, [NSSet set]);
}

- (void)getPendingNotificationRequestsWithCompletionHandler:(void (^)(NSArray *requests))completionHandler {
    pt_compat_async_obj(completionHandler, @[]);
}

- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray *notifications))completionHandler {
    pt_compat_async_obj(completionHandler, @[]);
}

- (void)setNotificationCategories:(NSSet *)categories { (void)categories; }
- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString *> *)identifiers { (void)identifiers; }
- (void)removeAllPendingNotificationRequests {}
- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray<NSString *> *)identifiers { (void)identifiers; }
- (void)removeAllDeliveredNotifications {}

@end

@interface PTCompatActivityAssertion : NSObject
+ (instancetype)sharedInstance;
- (void)invalidate;
- (NSInteger)state;
@end

@implementation PTCompatActivityAssertion

+ (void)initialize {
    if (self == [PTCompatActivityAssertion class]) {
        pt_register_hidden_class("PTCompatActivityAssertion");
    }
}

+ (instancetype)sharedInstance {
    static PTCompatActivityAssertion *s_instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_instance = [[PTCompatActivityAssertion alloc] init];
    });
    return s_instance;
}

- (void)invalidate {}
- (NSInteger)state { return 0; }

@end

static BOOL pt_compat_is_obj_arg_type(const char *typeStr) {
    return typeStr != NULL && typeStr[0] == '@';
}

static BOOL pt_compat_is_bool_arg_type(const char *typeStr) {
    return typeStr != NULL && (typeStr[0] == 'B' || typeStr[0] == 'c');
}

static BOOL pt_compat_is_int_arg_type(const char *typeStr) {
    if (typeStr == NULL) {
        return NO;
    }
    char c = typeStr[0];
    return c == 'q' || c == 'Q' || c == 'i' || c == 'I' || c == 'l' || c == 'L';
}

static void pt_compat_invoke_reply_block_with_error(id replyBlock, NSError *error) {
    if (replyBlock == nil) {
        return;
    }
    const char *sig = pt_compat_get_block_signature(replyBlock);
    if (sig == NULL) {
        return;
    }
    NSMethodSignature *ms = nil;
    @try {
        ms = [NSMethodSignature signatureWithObjCTypes:sig];
    } @catch (NSException *exception) {
        (void)exception;
        return;
    }
    if (ms == nil) {
        return;
    }
    id blkCopy = [replyBlock copy];
    NSUInteger argc = ms.numberOfArguments;
    NSError *err = error ?: pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, @"Payment is not allowed.");
    if (argc == 1) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            ((void (^)(void))blkCopy)();
        });
        return;
    }
    if (argc == 2) {
        const char *arg1 = [ms getArgumentTypeAtIndex:1];
        if (pt_compat_is_obj_arg_type(arg1)) {
            pt_compat_async_err(blkCopy, err);
        } else if (pt_compat_is_bool_arg_type(arg1)) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(BOOL))blkCopy)(NO);
            });
        }
        return;
    }
    if (argc == 3) {
        const char *arg1 = [ms getArgumentTypeAtIndex:1];
        const char *arg2 = [ms getArgumentTypeAtIndex:2];
        if (pt_compat_is_obj_arg_type(arg1) && pt_compat_is_obj_arg_type(arg2)) {
            pt_compat_async_obj_err(blkCopy, nil, err);
        } else if (pt_compat_is_bool_arg_type(arg1) && pt_compat_is_obj_arg_type(arg2)) {
            pt_compat_async_bool_err(blkCopy, NO, err);
        } else if (pt_compat_is_int_arg_type(arg1) && pt_compat_is_obj_arg_type(arg2)) {
            pt_compat_async_int_err(blkCopy, 0, err);
        } else if (pt_compat_is_obj_arg_type(arg1) && pt_compat_is_bool_arg_type(arg2)) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(id, BOOL))blkCopy)(err, NO);
            });
        }
    }
}

static NSError *pt_compat_gk_error(void) {
    return pt_compat_make_error("GKErrorDomain",
                                @"GKErrorDomain",
                                6 /* GKErrorNotAuthenticated */,
                                @"Game Center is unavailable without entitlement.");
}

static void pt_compat_gk_fail_identity(void (^completionHandler)(NSURL *, NSData *, NSData *, uint64_t, NSError *)) {
    if (completionHandler != nil) {
        void (^blk)(NSURL *, NSData *, NSData *, uint64_t, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, nil, nil, 0, pt_compat_gk_error());
        });
    }
}

static BOOL pt_compat_guard_auth_perform(id controller, const char *guardDetail) {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_APPLE_AUTH, guardDetail);
        pt_compat_dispatch_auth_not_handled(controller);
        return YES;
    }
    if (pt_compat_should_degrade_auth_controller(controller)) {
        pt_compat_dispatch_auth_not_handled(controller);
        return YES;
    }
    return NO;
}

static NSError *pt_compat_nevpn_error(void) {
    return pt_compat_make_error("NEVPNErrorDomain",
                                @"NEVPNErrorDomain",
                                2 /* NEVPNErrorConfigurationDisabled */,
                                @"NetworkExtension unavailable without entitlement.");
}

static void pt_compat_dispatch_fo_unavailable(void (^completionHandler)(NSError *)) {
    pt_compat_async_err(completionHandler,
                        [NSError errorWithDomain:NSCocoaErrorDomain
                                            code:3328
                                        userInfo:@{ NSLocalizedDescriptionKey : @"Family Controls unavailable without entitlement." }]);
}

static BOOL pt_compat_guard_sk2_request(id replyBlock,
                                        const char *guardDetail,
                                        NSString *blockedMsg,
                                        NSString *unsignedMsg) {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT, guardDetail);
        pt_compat_invoke_reply_block_with_error(
            replyBlock, pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 2, blockedMsg));
        return YES;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_invoke_reply_block_with_error(
            replyBlock, pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, unsignedMsg));
        return YES;
    }
    return NO;
}

static void pt_compat_dispatch_sk_products_fail(id self) {
    SEL delegateSel = sel_registerName("delegate");
    if ([self respondsToSelector:delegateSel]) {
        id del = ((id (*)(id, SEL))objc_msgSend)(self, delegateSel);
        if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
            NSError *err = pt_compat_make_error("SKErrorDomain",
                                                @"SKErrorDomain",
                                                5,
                                                @"StoreKit product info is unavailable without Apple team signing.");
            dispatch_async(dispatch_get_main_queue(), ^{
                [(id<PTCompatServicesSelectors>)del request:self didFailWithError:err];
            });
        }
    }
}

@interface PSSwizzleHooks (PTFrameworkCompatServices)
@end

@implementation PSSwizzleHooks (PTFrameworkCompatServices)

#pragma mark - GameKit (GKLocalPlayer)

- (BOOL)pm_ptc_gk_isAuthenticated {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        return NO;
    }
    return [self pm_ptc_gk_isAuthenticated];
}

- (void)pm_ptc_gk_setAuthenticateHandler:(void (^)(UIViewController *viewController, NSError *error))authenticateHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        void (^copied)(UIViewController *, NSError *) = [authenticateHandler copy];
        objc_setAssociatedObject(self, s_compat_gk_auth_handler_key, copied, OBJC_ASSOCIATION_COPY);
        if (copied != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                copied(nil, pt_compat_gk_error());
            });
        }
        return;
    }
    [self pm_ptc_gk_setAuthenticateHandler:authenticateHandler];
}

- (void (^)(UIViewController *viewController, NSError *error))pm_ptc_gk_authenticateHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        return objc_getAssociatedObject(self, s_compat_gk_auth_handler_key);
    }
    return [self pm_ptc_gk_authenticateHandler];
}

- (void)pm_ptc_gk_fetchItemsForIdentityVerificationSignature:(void (^)(NSURL *publicKeyURL,
                                                                       NSData *signature,
                                                                       NSData *salt,
                                                                       uint64_t timestamp,
                                                                       NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_gk_fail_identity(completionHandler);
        return;
    }
    [self pm_ptc_gk_fetchItemsForIdentityVerificationSignature:completionHandler];
}

- (void)pm_ptc_gk_generateIdentityVerificationSignatureWithCompletionHandler:(void (^)(NSURL *publicKeyURL,
                                                                                        NSData *signature,
                                                                                        NSData *salt,
                                                                                        uint64_t timestamp,
                                                                                        NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_gk_fail_identity(completionHandler);
        return;
    }
    [self pm_ptc_gk_generateIdentityVerificationSignatureWithCompletionHandler:completionHandler];
}

#pragma mark - AuthenticationServices (Sign in with Apple / Passkeys)

- (void)pm_ptc_as_getCredentialStateForUserID:(NSString *)userID
                                   completion:(void (^)(NSInteger credentialState, NSError *error))completion {
    (void)userID;
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.applesignin"))) {
        pt_compat_async_int_err(completion, 2 /* ASAuthorizationAppleIDProviderCredentialNotFound */, nil);
        return;
    }
    [self pm_ptc_as_getCredentialStateForUserID:userID completion:completion];
}

- (void)pm_ptc_as_performRequests {
    if (pt_compat_guard_auth_perform(self, "ASAuthorizationController.performRequests")) {
        return;
    }
    [self pm_ptc_as_performRequests];
}

- (void)pm_ptc_as_performAutoFillAssistedRequests {
    if (pt_compat_guard_auth_perform(self, "ASAuthorizationController.performAutoFillAssistedRequests")) {
        return;
    }
    [self pm_ptc_as_performAutoFillAssistedRequests];
}

- (void)pm_ptc_as_performRequestsWithOptions:(NSUInteger)options {
    if (pt_compat_guard_auth_perform(self, "ASAuthorizationController.performRequestsWithOptions:")) {
        return;
    }
    [self pm_ptc_as_performRequestsWithOptions:options];
}

#pragma mark - StoreKit & UIAlertController

+ (BOOL)pm_ptc_sk_canMakePayments {
    if (pt_synthetic_input_is_agent_active() ||
        (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing())) {
        return NO;
    }
    return [self pm_ptc_sk_canMakePayments];
}

- (void)pm_ptc_sk_addPayment:(id)payment {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT, "SKPaymentQueue.addPayment:");
        return;
    }
    [self pm_ptc_sk_addPayment:payment];
}

- (void)pm_ptc_uivc_presentViewController:(id)viewControllerToPresent
                                 animated:(BOOL)flag
                               completion:(void (^)(void))completion {
    if (pt_synthetic_input_is_agent_active()) {
        Class alertCls = objc_getClass("UIAlertController");
        if (alertCls != Nil && [viewControllerToPresent isKindOfClass:alertCls] &&
            pt_compat_is_high_risk_alert(viewControllerToPresent)) {
            NSString *title = [viewControllerToPresent respondsToSelector:@selector(title)]
                ? [(id)viewControllerToPresent title]
                : nil;
            const char *detail = (title != nil) ? [title UTF8String] : "UIAlertController";
            pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_HIGH_RISK_ALERT, detail);
        }
    }
    [self pm_ptc_uivc_presentViewController:viewControllerToPresent animated:flag completion:completion];
}

- (void)pm_ptc_sk_receiptRefreshStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            [self pm_ptc_sk_receiptRefreshStart];
        } @catch (NSException *exception) {
            (void)exception;
            id del = [self respondsToSelector:@selector(delegate)] ? [(id)self delegate] : nil;
            if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSError *err = pt_compat_make_error("SKErrorDomain",
                                                        @"SKErrorDomain",
                                                        0 /* SKErrorUnknown */,
                                                        @"App Store receipt unavailable without valid signing.");
                    [(id<PTCompatServicesSelectors>)del request:self didFailWithError:err];
                });
            }
        }
        return;
    }
    [self pm_ptc_sk_receiptRefreshStart];
}

- (void)pm_ptc_sk2_delegateHandlePaymentSheetRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_compat_guard_sk2_request(replyBlock,
                                    "StoreKitPaymentDelegate.handlePaymentSheetRequest",
                                    @"Payment blocked during Lumine session.",
                                    @"StoreKit payment is unavailable without Apple team signing.")) {
        return;
    }
    [self pm_ptc_sk2_delegateHandlePaymentSheetRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_delegateHandleEngagementRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_compat_guard_sk2_request(replyBlock,
                                    "StoreKitPaymentDelegate.handleEngagementRequest",
                                    @"Engagement blocked during Lumine session.",
                                    @"StoreKit engagement is unavailable without Apple team signing.")) {
        return;
    }
    [self pm_ptc_sk2_delegateHandleEngagementRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_sheetControllerHandleRequest:(id)request reply:(id)reply {
    if (pt_compat_guard_sk2_request(reply,
                                    "SKUIPaymentSheetController.handlePaymentSheetRequest",
                                    @"Payment blocked during Lumine session.",
                                    @"StoreKit payment sheet is unavailable without Apple team signing.")) {
        return;
    }
    [self pm_ptc_sk2_sheetControllerHandleRequest:request reply:reply];
}

+ (void)pm_ptc_sk2_macHelperConnectInWindow:(id)window completionHandler:(id)completionHandler {
    if (pt_compat_guard_sk2_request(completionHandler,
                                    "StorePaymentSheetMacHelper.connectInWindow",
                                    @"Payment blocked during Lumine session.",
                                    @"StoreKit payment helper is unavailable without Apple team signing.")) {
        return;
    }
    [self pm_ptc_sk2_macHelperConnectInWindow:window completionHandler:completionHandler];
}

- (void)pm_ptc_sk_productsRequestStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_dispatch_sk_products_fail(self);
        return;
    }
    [self pm_ptc_sk_productsRequestStart];
}

- (void)pm_ptc_sk_productsRequestPrivateStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_dispatch_sk_products_fail(self);
        return;
    }
    [self pm_ptc_sk_productsRequestPrivateStart];
}

+ (void)pm_ptc_sk_requestReview {
    if (pt_synthetic_input_is_agent_active() ||
        (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing())) {
        return;
    }
    [self pm_ptc_sk_requestReview];
}

+ (void)pm_ptc_sk_requestReviewInScene:(id)scene {
    if (pt_synthetic_input_is_agent_active() ||
        (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing())) {
        return;
    }
    [self pm_ptc_sk_requestReviewInScene:scene];
}

- (void)pm_ptc_sk_overlayPresentInScene:(id)scene {
    if (pt_synthetic_input_is_agent_active() ||
        (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing())) {
        SEL delegateSel = sel_registerName("delegate");
        if ([self respondsToSelector:delegateSel]) {
            id del = ((id (*)(id, SEL))objc_msgSend)(self, delegateSel);
            if (del != nil && [del respondsToSelector:@selector(storeOverlay:didFailToLoadWithError:)]) {
                NSError *err = pt_compat_make_error("SKErrorDomain",
                                                    @"SKErrorDomain",
                                                    0,
                                                    @"App Store overlay is unavailable in this environment.");
                dispatch_async(dispatch_get_main_queue(), ^{
                    [(id<PTCompatServicesSelectors>)del storeOverlay:self didFailToLoadWithError:err];
                });
            }
        }
        return;
    }
    [self pm_ptc_sk_overlayPresentInScene:scene];
}

#pragma mark - UserNotifications, APNs & Universal Links

+ (id)pm_ptc_un_currentNotificationCenter {
    if (pt_compat_is_enabled()) {
        if ([NSBundle mainBundle].bundleIdentifier.length == 0) {
            return [PTCompatUNUserNotificationCenter sharedInstance];
        }
        Class proxyCls = objc_getClass("LSBundleProxy");
        SEL curProxySel = sel_registerName("bundleProxyForCurrentProcess");
        if (proxyCls != Nil && [proxyCls respondsToSelector:curProxySel]) {
            id proxy = ((id (*)(id, SEL))objc_msgSend)(proxyCls, curProxySel);
            if (proxy == nil) {
                return [PTCompatUNUserNotificationCenter sharedInstance];
            }
        }
        @try {
            id center = [self pm_ptc_un_currentNotificationCenter];
            return center ?: [PTCompatUNUserNotificationCenter sharedInstance];
        } @catch (NSException *exception) {
            (void)exception;
            return [PTCompatUNUserNotificationCenter sharedInstance];
        }
    }
    return [self pm_ptc_un_currentNotificationCenter];
}

- (void)pm_ptc_app_registerForRemoteNotifications {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("aps-environment"))) {
        UIApplication *app = (UIApplication *)self;
        id del = app.delegate;
        SEL failSel = @selector(application:didFailToRegisterForRemoteNotificationsWithError:);
        if (del != nil && [del respondsToSelector:failSel]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *err = [NSError errorWithDomain:NSCocoaErrorDomain
                                                   code:3000
                                               userInfo:@{ NSLocalizedDescriptionKey : @"No valid 'aps-environment' entitlement string found for application." }];
                [(id<PTCompatServicesSelectors>)del application:app didFailToRegisterForRemoteNotificationsWithError:err];
            });
        }
        return;
    }
    [self pm_ptc_app_registerForRemoteNotifications];
}

- (void)pm_ptc_app_openURL:(NSURL *)url
                   options:(NSDictionary *)options
         completionHandler:(void (^)(BOOL success))completion {
    if (pt_compat_is_enabled() &&
        [options isKindOfClass:[NSDictionary class]] &&
        [options[@"UIApplicationOpenURLOptionUniversalLinksOnly"] boolValue] &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.associated-domains"))) {
        pt_compat_async_main_bool(completion, NO);
        return;
    }
    @try {
        [self pm_ptc_app_openURL:url options:options completionHandler:completion];
    } @catch (NSException *exception) {
        (void)exception;
        pt_compat_async_main_bool(completion, NO);
    }
}

#pragma mark - PassKit (Apple Pay / Wallet)

#define PT_PTC_PK_CAN_MAKE(sigDecl, callExpr) \
    + sigDecl { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) { \
            return NO; \
        } \
        return callExpr; \
    }

PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_canMakePayments, [self pm_ptc_pkpay_canMakePayments])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks,
                   [self pm_ptc_pkpay_canMakePaymentsUsingNetworks:supportedNetworks])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks capabilities:(NSUInteger)capabilties,
                   [self pm_ptc_pkpay_canMakePaymentsUsingNetworks:supportedNetworks capabilities:capabilties])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePayments, [self pm_ptc_pkvc_canMakePayments])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks,
                   [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks capabilities:(NSUInteger)capabilties,
                   [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks capabilities:capabilties])
#undef PT_PTC_PK_CAN_MAKE

+ (BOOL)pm_ptc_pklib_isPassLibraryAvailable {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments")) &&
        !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_pklib_isPassLibraryAvailable];
}

- (void)pm_ptc_pkpay_presentWithCompletion:(void (^)(BOOL presented))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        pt_compat_async_main_bool(completion, NO);
        return;
    }
    [self pm_ptc_pkpay_presentWithCompletion:completion];
}

#pragma mark - NetworkExtension

- (void)pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_netun_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_netun_loadFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nehc_applyConfiguration:(id)configuration completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        pt_compat_async_err(completionHandler,
                            pt_compat_make_error("NEHotspotConfigurationErrorDomain",
                                                 @"NEHotspotConfigurationErrorDomain",
                                                 17 /* NEHotspotConfigurationErrorSystemDenied */,
                                                 @"Hotspot configuration unavailable without entitlement."));
        return;
    }
    [self pm_ptc_nehc_applyConfiguration:configuration completionHandler:completionHandler];
}

- (void)pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:(void (^)(NSArray *ssids))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        pt_compat_async_obj(completionHandler, @[]);
        return;
    }
    [self pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:completionHandler];
}

#pragma mark - HomeKit, CoreNFC & CallKit

- (NSArray *)pm_ptc_hm_homes {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        return @[];
    }
    return [self pm_ptc_hm_homes];
}

- (id)pm_ptc_hm_primaryHome {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        return nil;
    }
    return [self pm_ptc_hm_primaryHome];
}

- (void)pm_ptc_hm_addHomeWithName:(NSString *)homeName completionHandler:(void (^)(id home, NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        pt_compat_async_obj_err(completion, nil,
                                pt_compat_make_error("HMErrorDomain",
                                                     @"HMErrorDomain",
                                                     17 /* HMErrorCodeInsufficientPrivileges */,
                                                     @"HomeKit unavailable without entitlement."));
        return;
    }
    [self pm_ptc_hm_addHomeWithName:homeName completionHandler:completion];
}

#define PT_PTC_NFC_AVAIL(selName) \
    + (BOOL)selName { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.nfc.readersession.formats"))) { \
            return NO; \
        } \
        return [self selName]; \
    }

PT_PTC_NFC_AVAIL(pm_ptc_nfc_ndefReadingAvailable)
PT_PTC_NFC_AVAIL(pm_ptc_nfc_tagReadingAvailable)
PT_PTC_NFC_AVAIL(pm_ptc_nfc_readerReadingAvailable)
#undef PT_PTC_NFC_AVAIL

- (void)pm_ptc_nfc_beginSession {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.nfc.readersession.formats"))) {
        id del = [self respondsToSelector:@selector(delegate)] ? [(id)self delegate] : nil;
        dispatch_queue_t q = [self respondsToSelector:@selector(delegateQueue)]
            ? [(id<PTCompatServicesSelectors>)self delegateQueue]
            : nil;
        dispatch_queue_t targetQ = (q != nil) ? q : dispatch_get_main_queue();
        if (del != nil) {
            BOOL handlesTag = [del respondsToSelector:@selector(tagReaderSession:didInvalidateWithError:)];
            BOOL handlesReader = [del respondsToSelector:@selector(readerSession:didInvalidateWithError:)];
            if (handlesTag || handlesReader) {
                dispatch_async(targetQ, ^{
                    NSError *err = pt_compat_make_error("NFCErrorDomain",
                                                        @"NFCErrorDomain",
                                                        1 /* NFCReaderErrorUnsupportedFeature */,
                                                        @"NFC is not supported on this device.");
                    if (handlesTag) {
                        [(id<PTCompatServicesSelectors>)del tagReaderSession:self didInvalidateWithError:err];
                    } else {
                        [(id<PTCompatServicesSelectors>)del readerSession:self didInvalidateWithError:err];
                    }
                });
            }
        }
        return;
    }
    [self pm_ptc_nfc_beginSession];
}

- (void)pm_ptc_cx_reportNewIncomingCallWithUUID:(NSUUID *)UUID
                                         update:(id)update
                                     completion:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_err(completion,
                            pt_compat_make_error("CXErrorDomainIncomingCall",
                                                 @"com.apple.CallKit.error.incomingcall",
                                                 1 /* CXErrorCodeIncomingCallErrorUnentitled */,
                                                 @"CallKit unavailable without valid signing."));
        return;
    }
    [self pm_ptc_cx_reportNewIncomingCallWithUUID:UUID update:update completion:completion];
}

#define PT_PTC_CX_TX(sigDecl, callExpr) \
    - sigDecl completion:(void (^)(NSError *error))completion { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) { \
            pt_compat_async_err(completion, \
                                pt_compat_make_error("CXErrorDomainRequestTransaction", \
                                                     @"com.apple.CallKit.error.requesttransaction", \
                                                     1, \
                                                     @"CallKit unavailable without valid signing.")); \
            return; \
        } \
        callExpr; \
    }

PT_PTC_CX_TX((void)pm_ptc_cx_requestTransaction:(id)transaction,
             [self pm_ptc_cx_requestTransaction:transaction completion:completion])
PT_PTC_CX_TX((void)pm_ptc_cx_requestTransactionWithActions:(NSArray *)actions,
             [self pm_ptc_cx_requestTransactionWithActions:actions completion:completion])
PT_PTC_CX_TX((void)pm_ptc_cx_requestTransactionWithAction:(id)action,
             [self pm_ptc_cx_requestTransactionWithAction:action completion:completion])
#undef PT_PTC_CX_TX

#pragma mark - WidgetKit (ChronoServices), FamilyControls & ActivityKit

#define PT_PTC_CHS_RELOAD(sigDecl, callExpr) \
    - sigDecl { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) { \
            @try { \
                return callExpr; \
            } @catch (NSException *exception) { \
                (void)exception; \
                return nil; \
            } \
        } \
        return callExpr; \
    }

PT_PTC_CHS_RELOAD((NSError *)pm_ptc_chs_reloadTimeline, [self pm_ptc_chs_reloadTimeline])
PT_PTC_CHS_RELOAD((NSError *)pm_ptc_chs_reloadTimelineWithReason:(NSString *)reason, [self pm_ptc_chs_reloadTimelineWithReason:reason])
PT_PTC_CHS_RELOAD((NSError *)pm_ptc_chs_reloadTimelineBudgeted, [self pm_ptc_chs_reloadTimelineBudgeted])
PT_PTC_CHS_RELOAD((NSError *)pm_ptc_chs_reloadTimelineBudgetedWithReason:(NSString *)reason, [self pm_ptc_chs_reloadTimelineBudgetedWithReason:reason])
#undef PT_PTC_CHS_RELOAD

#define PT_PTC_FO_METHOD(sigDecl, callExpr) \
    - sigDecl completionHandler:(void (^)(NSError *error))completionHandler { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) { \
            pt_compat_dispatch_fo_unavailable(completionHandler); \
            return; \
        } \
        callExpr; \
    }

PT_PTC_FO_METHOD((void)pm_ptc_fo_requestAuthorizationForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_requestAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
PT_PTC_FO_METHOD((void)pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
PT_PTC_FO_METHOD((void)pm_ptc_fo_requestInternalAuthorizationForMember:(NSInteger)member,
                 [self pm_ptc_fo_requestInternalAuthorizationForMember:member completionHandler:completionHandler])
PT_PTC_FO_METHOD((void)pm_ptc_fo_resetAuthorizationForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_resetAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
- (void)pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:completionHandler];
}
PT_PTC_FO_METHOD((void)pm_ptc_fo_revokeAuthorizationForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_revokeAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
- (void)pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:completionHandler];
}
#undef PT_PTC_FO_METHOD

#define PT_PTC_AC_BOOL(sigDecl, callExpr) \
    - (BOOL)sigDecl { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) return NO; \
        return callExpr; \
    }

#define PT_PTC_AC_VOID(sigDecl, callExpr) \
    - (void)sigDecl { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) return; \
        callExpr; \
    }

#define PT_PTC_AC_ASSERT(selName) \
    - (id)selName:(id)handler { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) return [PTCompatActivityAssertion sharedInstance]; \
        return [self selName:handler]; \
    }

#define PT_PTC_AC_SET_ERR(sigDecl, errMsg, callExpr) \
    - (BOOL)sigDecl error:(NSError **)error { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) { \
            if (error != NULL) { \
                *error = pt_compat_make_error(NULL, @"com.apple.ActivityKit", 1, errMsg); \
            } \
            return NO; \
        } \
        return callExpr; \
    }

PT_PTC_AC_BOOL(pm_ptc_ac_authAreActivitiesEnabledForBundleId:(NSString *)bundleId,
               [self pm_ptc_ac_authAreActivitiesEnabledForBundleId:bundleId])
PT_PTC_AC_BOOL(pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:(NSString *)bundleId,
               [self pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:bundleId])
PT_PTC_AC_VOID(pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled forBundleId:(NSString *)bundleId,
               [self pm_ptc_ac_authSetActivitiesEnabled:enabled forBundleId:bundleId])
PT_PTC_AC_VOID(pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled forBundleId:(NSString *)bundleId source:(NSInteger)source,
               [self pm_ptc_ac_authSetActivitiesEnabled:enabled forBundleId:bundleId source:source])
PT_PTC_AC_BOOL(pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:(NSString *)bundleId,
               [self pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:bundleId])
PT_PTC_AC_BOOL(pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:(NSString *)bundleId,
               [self pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:bundleId])
PT_PTC_AC_SET_ERR(pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled forBundleId:(NSString *)bundleId,
                  @"Live Activities are unavailable without Apple team signing.",
                  [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled forBundleId:bundleId error:error])
PT_PTC_AC_SET_ERR(pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled for:(NSString *)bundleId source:(NSInteger)source,
                  @"Live Activities are unavailable without Apple team signing.",
                  [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled for:bundleId source:source error:error])
PT_PTC_AC_SET_ERR(pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:(BOOL)enabled for:(NSString *)bundleId,
                  @"Live Activity frequent pushes are unavailable without Apple team signing.",
                  [self pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:enabled for:bundleId error:error])
PT_PTC_AC_BOOL(pm_ptc_ac_centerAreActivitiesEnabled, [self pm_ptc_ac_centerAreActivitiesEnabled])
PT_PTC_AC_BOOL(pm_ptc_ac_centerIsActivityActive:(NSString *)identifier, [self pm_ptc_ac_centerIsActivityActive:identifier])
PT_PTC_AC_VOID(pm_ptc_ac_centerEndActivity:(NSString *)identifier, [self pm_ptc_ac_centerEndActivity:identifier])
PT_PTC_AC_VOID(pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:(NSString *)bundleId,
               [self pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:bundleId])
PT_PTC_AC_ASSERT(pm_ptc_ac_centerObserveDescriptorsWithHandler)
PT_PTC_AC_ASSERT(pm_ptc_ac_centerObserveContentUpdatesWithHandler)
PT_PTC_AC_ASSERT(pm_ptc_ac_centerObserveBudgetWithHandler)
PT_PTC_AC_BOOL(pm_ptc_ac_swiftCenterAreActivitiesEnabled, [self pm_ptc_ac_swiftCenterAreActivitiesEnabled])
PT_PTC_AC_BOOL(pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:(NSString *)identifier,
               [self pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:identifier])
PT_PTC_AC_VOID(pm_ptc_ac_swiftCenterEndActivity:(NSString *)identifier, [self pm_ptc_ac_swiftCenterEndActivity:identifier])
PT_PTC_AC_VOID(pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:(NSString *)bundleId,
               [self pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:bundleId])
PT_PTC_AC_ASSERT(pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler)
PT_PTC_AC_ASSERT(pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler)
PT_PTC_AC_ASSERT(pm_ptc_ac_swiftCenterObserveBudgetWithHandler)

#undef PT_PTC_AC_BOOL
#undef PT_PTC_AC_VOID
#undef PT_PTC_AC_ASSERT
#undef PT_PTC_AC_SET_ERR

#pragma mark - AdSupport & AppTrackingTransparency

- (BOOL)pm_ptc_as_isAdvertisingTrackingEnabled {
    return pt_compat_is_enabled() ? NO : [self pm_ptc_as_isAdvertisingTrackingEnabled];
}

- (NSUUID *)pm_ptc_as_advertisingIdentifier {
    if (pt_compat_is_enabled()) {
        static NSUUID *s_zeroUUID = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            uint8_t zeros[16] = {0};
            s_zeroUUID = [[NSUUID alloc] initWithUUIDBytes:zeros];
        });
        return s_zeroUUID;
    }
    return [self pm_ptc_as_advertisingIdentifier];
}

+ (void)pm_ptc_att_requestTrackingAuthorizationWithCompletionHandler:(void (^)(NSUInteger status))completion {
    if (pt_compat_is_enabled()) {
        if (completion != nil) {
            void (^blk)(NSUInteger) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                blk(2 /* ATTrackingManagerAuthorizationStatusDenied */);
            });
        }
        return;
    }
    [self pm_ptc_att_requestTrackingAuthorizationWithCompletionHandler:completion];
}

+ (NSUInteger)pm_ptc_att_trackingAuthorizationStatus {
    return pt_compat_is_enabled() ? 2 : [self pm_ptc_att_trackingAuthorizationStatus];
}

@end

#pragma mark - Dynamic Installer

__attribute__((visibility("hidden"))) void ps_install_services_compat_if_loaded(void) {
    static dispatch_once_t s_hiddenAssertOnce;
    dispatch_once(&s_hiddenAssertOnce, ^{
        pt_register_hidden_class("PTCompatActivityAssertion");
    });

    static const ps_dynamic_hook_spec_t kGKSpecs[] = {
        PS_HOOK_SPEC_INST("isAuthenticated", "pm_ptc_gk_isAuthenticated"),
        PS_HOOK_SPEC_INST("setAuthenticateHandler:", "pm_ptc_gk_setAuthenticateHandler:"),
        PS_HOOK_SPEC_INST("authenticateHandler", "pm_ptc_gk_authenticateHandler"),
        PS_HOOK_SPEC_INST("fetchItemsForIdentityVerificationSignature:", "pm_ptc_gk_fetchItemsForIdentityVerificationSignature:"),
        PS_HOOK_SPEC_INST("generateIdentityVerificationSignatureWithCompletionHandler:", "pm_ptc_gk_generateIdentityVerificationSignatureWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kASProvSpecs[] = {
        PS_HOOK_SPEC_INST("getCredentialStateForUserID:completion:", "pm_ptc_as_getCredentialStateForUserID:completion:"),
    };
    static const ps_dynamic_hook_spec_t kASCtrlSpecs[] = {
        PS_HOOK_SPEC_INST("performRequests", "pm_ptc_as_performRequests"),
        PS_HOOK_SPEC_INST("performAutoFillAssistedRequests", "pm_ptc_as_performAutoFillAssistedRequests"),
        PS_HOOK_SPEC_INST("performRequestsWithOptions:", "pm_ptc_as_performRequestsWithOptions:"),
    };
    static const ps_dynamic_hook_spec_t kSKQueueSpecs[] = {
        PS_HOOK_SPEC_CLS("canMakePayments", "pm_ptc_sk_canMakePayments"),
        PS_HOOK_SPEC_INST("addPayment:", "pm_ptc_sk_addPayment:"),
    };
    static const ps_dynamic_hook_spec_t kUIVCSpecs[] = {
        PS_HOOK_SPEC_INST("presentViewController:animated:completion:", "pm_ptc_uivc_presentViewController:animated:completion:"),
    };
    static const ps_dynamic_hook_spec_t kSKReceiptSpecs[] = {
        PS_HOOK_SPEC_INST("start", "pm_ptc_sk_receiptRefreshStart"),
    };
    static const ps_dynamic_hook_spec_t kUNSpecs[] = {
        PS_HOOK_SPEC_CLS("currentNotificationCenter", "pm_ptc_un_currentNotificationCenter"),
    };
    static const char *const kUNHidden[] = { "PTCompatUNUserNotificationCenter", "PTCompatUNNotificationSettings" };
    static const ps_dynamic_hook_spec_t kUIAppSpecs[] = {
        PS_HOOK_SPEC_INST("registerForRemoteNotifications", "pm_ptc_app_registerForRemoteNotifications"),
        PS_HOOK_SPEC_INST("openURL:options:completionHandler:", "pm_ptc_app_openURL:options:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kPKPaySpecs[] = {
        PS_HOOK_SPEC_CLS("canMakePayments", "pm_ptc_pkpay_canMakePayments"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:", "pm_ptc_pkpay_canMakePaymentsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:capabilities:", "pm_ptc_pkpay_canMakePaymentsUsingNetworks:capabilities:"),
        PS_HOOK_SPEC_INST("presentWithCompletion:", "pm_ptc_pkpay_presentWithCompletion:"),
    };
    static const ps_dynamic_hook_spec_t kPKVCSpecs[] = {
        PS_HOOK_SPEC_CLS("canMakePayments", "pm_ptc_pkvc_canMakePayments"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:", "pm_ptc_pkvc_canMakePaymentsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:capabilities:", "pm_ptc_pkvc_canMakePaymentsUsingNetworks:capabilities:"),
    };
    static const ps_dynamic_hook_spec_t kPKLibSpecs[] = {
        PS_HOOK_SPEC_CLS("isPassLibraryAvailable", "pm_ptc_pklib_isPassLibraryAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNEVPNSpecs[] = {
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNETunSpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_OWN_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_netun_loadFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEHotSpecs[] = {
        PS_HOOK_SPEC_INST("applyConfiguration:completionHandler:", "pm_ptc_nehc_applyConfiguration:completionHandler:"),
        PS_HOOK_SPEC_INST("getConfiguredSSIDsWithCompletionHandler:", "pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kHMSpecs[] = {
        PS_HOOK_SPEC_INST("homes", "pm_ptc_hm_homes"),
        PS_HOOK_SPEC_INST("primaryHome", "pm_ptc_hm_primaryHome"),
        PS_HOOK_SPEC_INST("addHomeWithName:completionHandler:", "pm_ptc_hm_addHomeWithName:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNFCNdefSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_ndefReadingAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNFCTagSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_tagReadingAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNFCBaseSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_readerReadingAvailable"),
        PS_HOOK_SPEC_INST("beginSession", "pm_ptc_nfc_beginSession"),
    };
    static const ps_dynamic_hook_spec_t kCXProvSpecs[] = {
        PS_HOOK_SPEC_INST("reportNewIncomingCallWithUUID:update:completion:", "pm_ptc_cx_reportNewIncomingCallWithUUID:update:completion:"),
    };
    static const ps_dynamic_hook_spec_t kCXCtrlSpecs[] = {
        PS_HOOK_SPEC_INST("requestTransaction:completion:", "pm_ptc_cx_requestTransaction:completion:"),
        PS_HOOK_SPEC_INST("requestTransactionWithActions:completion:", "pm_ptc_cx_requestTransactionWithActions:completion:"),
        PS_HOOK_SPEC_INST("requestTransactionWithAction:completion:", "pm_ptc_cx_requestTransactionWithAction:completion:"),
    };
    static const ps_dynamic_hook_spec_t kCHSSpecs[] = {
        PS_HOOK_SPEC_INST("reloadTimeline", "pm_ptc_chs_reloadTimeline"),
        PS_HOOK_SPEC_INST("reloadTimelineWithReason:", "pm_ptc_chs_reloadTimelineWithReason:"),
        PS_HOOK_SPEC_INST("reloadTimelineBudgeted", "pm_ptc_chs_reloadTimelineBudgeted"),
        PS_HOOK_SPEC_INST("reloadTimelineBudgetedWithReason:", "pm_ptc_chs_reloadTimelineBudgetedWithReason:"),
    };
    static const ps_dynamic_hook_spec_t kFOSpecs[] = {
        PS_HOOK_SPEC_INST("requestAuthorizationForRecordIdentifier:completionHandler:", "pm_ptc_fo_requestAuthorizationForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("requestDataAccessAuthorizationForRecordIdentifier:completionHandler:", "pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("requestInternalAuthorizationForMember:completionHandler:", "pm_ptc_fo_requestInternalAuthorizationForMember:completionHandler:"),
        PS_HOOK_SPEC_INST("resetAuthorizationForRecordIdentifier:completionHandler:", "pm_ptc_fo_resetAuthorizationForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("resetDataAccessAuthorizationsWithCompletionHandler:", "pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("revokeAuthorizationForRecordIdentifier:completionHandler:", "pm_ptc_fo_revokeAuthorizationForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("revokeInternalAuthorizationWithCompletionHandler:", "pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kIDFASpecs[] = {
        PS_HOOK_SPEC_INST("isAdvertisingTrackingEnabled", "pm_ptc_as_isAdvertisingTrackingEnabled"),
        PS_HOOK_SPEC_INST("advertisingIdentifier", "pm_ptc_as_advertisingIdentifier"),
    };
    static const ps_dynamic_hook_spec_t kATTSpecs[] = {
        PS_HOOK_SPEC_CLS("requestTrackingAuthorizationWithCompletionHandler:", "pm_ptc_att_requestTrackingAuthorizationWithCompletionHandler:"),
        PS_HOOK_SPEC_CLS("trackingAuthorizationStatus", "pm_ptc_att_trackingAuthorizationStatus"),
    };
    static const ps_dynamic_hook_spec_t kSK2DelSpecs[] = {
        PS_HOOK_SPEC_INST("handlePaymentSheetRequest:replyBlock:", "pm_ptc_sk2_delegateHandlePaymentSheetRequest:replyBlock:"),
        PS_HOOK_SPEC_INST("handleEngagementRequest:replyBlock:", "pm_ptc_sk2_delegateHandleEngagementRequest:replyBlock:"),
    };
    static const ps_dynamic_hook_spec_t kSK2SheetSpecs[] = {
        PS_HOOK_SPEC_INST("handlePaymentSheetRequest:reply:", "pm_ptc_sk2_sheetControllerHandleRequest:reply:"),
    };
    static const ps_dynamic_hook_spec_t kSK2HelperSpecs[] = {
        PS_HOOK_SPEC_CLS("connectInWindow:completionHandler:", "pm_ptc_sk2_macHelperConnectInWindow:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kSKProdSpecs[] = {
        PS_HOOK_SPEC_INST("start", "pm_ptc_sk_productsRequestStart"),
        PS_HOOK_SPEC_INST("_start", "pm_ptc_sk_productsRequestPrivateStart"),
    };
    static const ps_dynamic_hook_spec_t kSKReviewSpecs[] = {
        PS_HOOK_SPEC_CLS("requestReview", "pm_ptc_sk_requestReview"),
        PS_HOOK_SPEC_CLS("requestReviewInScene:", "pm_ptc_sk_requestReviewInScene:"),
    };
    static const ps_dynamic_hook_spec_t kSKOverlaySpecs[] = {
        PS_HOOK_SPEC_INST("presentInScene:", "pm_ptc_sk_overlayPresentInScene:"),
    };
    static const ps_dynamic_hook_spec_t kACAuthSpecs[] = {
        PS_HOOK_SPEC_INST("areActivitiesEnabledForBundleId:", "pm_ptc_ac_authAreActivitiesEnabledForBundleId:"),
        PS_HOOK_SPEC_INST("areFrequentPushesEnabledForBundleId:", "pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:"),
        PS_HOOK_SPEC_INST("setActivitiesEnabled:forBundleId:", "pm_ptc_ac_authSetActivitiesEnabled:forBundleId:"),
        PS_HOOK_SPEC_INST("setActivitiesEnabled:forBundleId:source:", "pm_ptc_ac_authSetActivitiesEnabled:forBundleId:source:"),
    };
    static const ps_dynamic_hook_spec_t kACSwiftAuthSpecs[] = {
        PS_HOOK_SPEC_INST("areActivitiesEnabledForBundleId:", "pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:"),
        PS_HOOK_SPEC_INST("areFrequentPushesEnabledFor:", "pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:"),
        PS_HOOK_SPEC_INST("setActivitiesWithEnabled:forBundleId:error:", "pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:forBundleId:error:"),
        PS_HOOK_SPEC_INST("setActivitiesWithEnabled:for:source:error:", "pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:for:source:error:"),
        PS_HOOK_SPEC_INST("setFrequentPushesWithEnabled:for:error:", "pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:for:error:"),
    };
    static const ps_dynamic_hook_spec_t kACCenterSpecs[] = {
        PS_HOOK_SPEC_INST("areActivitiesEnabled", "pm_ptc_ac_centerAreActivitiesEnabled"),
        PS_HOOK_SPEC_INST("isActivityActive:", "pm_ptc_ac_centerIsActivityActive:"),
        PS_HOOK_SPEC_INST("endActivity:", "pm_ptc_ac_centerEndActivity:"),
        PS_HOOK_SPEC_INST("disableActivitiesWithBundleIdentifier:", "pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:"),
        PS_HOOK_SPEC_INST("observeDescriptorsWithHandler:", "pm_ptc_ac_centerObserveDescriptorsWithHandler:"),
        PS_HOOK_SPEC_INST("observeContentUpdatesWithHandler:", "pm_ptc_ac_centerObserveContentUpdatesWithHandler:"),
        PS_HOOK_SPEC_INST("observeActivitiesExceedingReducedPushBudgetWithHandler:", "pm_ptc_ac_centerObserveBudgetWithHandler:"),
    };
    static const ps_dynamic_hook_spec_t kACSwiftCenterSpecs[] = {
        PS_HOOK_SPEC_INST("areActivitiesEnabled", "pm_ptc_ac_swiftCenterAreActivitiesEnabled"),
        PS_HOOK_SPEC_INST("isActivityActiveWithIdentifier:", "pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:"),
        PS_HOOK_SPEC_INST("endActivity:", "pm_ptc_ac_swiftCenterEndActivity:"),
        PS_HOOK_SPEC_INST("disableActivitiesWithBundleIdentifier:", "pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:"),
        PS_HOOK_SPEC_INST("observeDescriptorsWithHandler:", "pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler:"),
        PS_HOOK_SPEC_INST("observeActivityContentUpdatesWithHandler:", "pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler:"),
        PS_HOOK_SPEC_INST("observeActivitiesExceedingReducedPushBudgetWithHandler:", "pm_ptc_ac_swiftCenterObserveBudgetWithHandler:"),
    };
    static ps_dynamic_hook_group_t s_groups[] = {
        PS_HOOK_GROUP("GKLocalPlayer", kGKSpecs),
        PS_HOOK_GROUP("ASAuthorizationAppleIDProvider", kASProvSpecs),
        PS_HOOK_GROUP("ASAuthorizationController", kASCtrlSpecs),
        PS_HOOK_GROUP("SKPaymentQueue", kSKQueueSpecs),
        PS_HOOK_GROUP("UIViewController", kUIVCSpecs),
        PS_HOOK_GROUP("SKReceiptRefreshRequest", kSKReceiptSpecs),
        PS_HOOK_GROUP_HIDDEN("UNUserNotificationCenter", kUNSpecs, kUNHidden),
        PS_HOOK_GROUP("UIApplication", kUIAppSpecs),
        PS_HOOK_GROUP("PKPaymentAuthorizationController", kPKPaySpecs),
        PS_HOOK_GROUP("PKPaymentAuthorizationViewController", kPKVCSpecs),
        PS_HOOK_GROUP("PKPassLibrary", kPKLibSpecs),
        PS_HOOK_GROUP("NEVPNManager", kNEVPNSpecs),
        PS_HOOK_GROUP("NETunnelProviderManager", kNETunSpecs),
        PS_HOOK_GROUP("NEHotspotConfigurationManager", kNEHotSpecs),
        PS_HOOK_GROUP("HMHomeManager", kHMSpecs),
        PS_HOOK_GROUP("NFCNDEFReaderSession", kNFCNdefSpecs),
        PS_HOOK_GROUP("NFCTagReaderSession", kNFCTagSpecs),
        PS_HOOK_GROUP("NFCReaderSession", kNFCBaseSpecs),
        PS_HOOK_GROUP("CXProvider", kCXProvSpecs),
        PS_HOOK_GROUP("CXCallController", kCXCtrlSpecs),
        PS_HOOK_GROUP("CHSTimelineController", kCHSSpecs),
        PS_HOOK_GROUP("FOAuthorizationCenter", kFOSpecs),
        PS_HOOK_GROUP("ASIdentifierManager", kIDFASpecs),
        PS_HOOK_GROUP("ATTrackingManager", kATTSpecs),
        PS_HOOK_GROUP("StoreKit.StoreKitPaymentDelegate", kSK2DelSpecs),
        PS_HOOK_GROUP("SKUIPaymentSheetController", kSK2SheetSpecs),
        PS_HOOK_GROUP("StorePaymentSheetMacHelper", kSK2HelperSpecs),
        PS_HOOK_GROUP("SKProductsRequest", kSKProdSpecs),
        PS_HOOK_GROUP("SKStoreReviewController", kSKReviewSpecs),
        PS_HOOK_GROUP("SKOverlay", kSKOverlaySpecs),
        PS_HOOK_GROUP("ACActivityAuthorization", kACAuthSpecs),
        PS_HOOK_GROUP("_TtC11ActivityKit21ActivityAuthorization", kACSwiftAuthSpecs),
        PS_HOOK_GROUP("ACActivityCenter", kACCenterSpecs),
        PS_HOOK_GROUP("_TtC11ActivityKit24ActivityCenterObjcBridge", kACSwiftCenterSpecs),
    };
    ps_install_dynamic_hook_groups(s_groups, PS_ARRAY_COUNT(s_groups));
}
