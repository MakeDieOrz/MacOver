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
@interface PTCompatUNNotificationSettings : NSObject <NSCopying>
@end

@implementation PTCompatUNNotificationSettings

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    Class settingsCls = objc_getClass("UNNotificationSettings");
    return [super isKindOfClass:aClass] || (settingsCls != Nil && [settingsCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    Class settingsCls = objc_getClass("UNNotificationSettings");
    return [super isMemberOfClass:aClass] || (settingsCls != Nil && aClass == settingsCls);
}

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    return self;
}

- (NSInteger)authorizationStatus {
    return 1; // UNAuthorizationStatusDenied
}

- (NSInteger)soundSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)badgeSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)alertSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)notificationCenterSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)lockScreenSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)carPlaySetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)alertStyle {
    return 0; // UNAlertStyleNone
}

- (NSInteger)showPreviewsSetting {
    return 2; // UNShowPreviewsSettingNever
}

- (NSInteger)criticalAlertSetting {
    return 1; // UNNotificationSettingDisabled
}

- (BOOL)providesAppNotificationSettings {
    return NO;
}

- (NSInteger)announcementSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)timeSensitiveSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)scheduledDeliverySetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSInteger)directMessagesSetting {
    return 1; // UNNotificationSettingDisabled
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    Class settingsCls = objc_getClass("UNNotificationSettings");
    if (settingsCls != Nil) {
        sig = [settingsCls instanceMethodSignatureForSelector:aSelector];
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

__attribute__((visibility("hidden")))
@interface PTCompatUNUserNotificationCenter : NSObject
@property (nonatomic, weak) id delegate;
@property (nonatomic, assign) BOOL supportsContentExtensions;
@end

@implementation PTCompatUNUserNotificationCenter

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

- (BOOL)isKindOfClass:(Class)aClass {
    if (aClass == Nil) {
        return NO;
    }
    Class unCls = objc_getClass("UNUserNotificationCenter");
    return [super isKindOfClass:aClass] || (unCls != Nil && [unCls isSubclassOfClass:aClass]);
}

- (BOOL)isMemberOfClass:(Class)aClass {
    Class unCls = objc_getClass("UNUserNotificationCenter");
    return [super isMemberOfClass:aClass] || (unCls != Nil && aClass == unCls);
}

+ (NSError *)pt_un_unavailableError {
    return [NSError errorWithDomain:@"UNErrorDomain"
                               code:1 /* UNErrorCodeNotificationsNotAllowed */
                           userInfo:@{ NSLocalizedDescriptionKey : @"Notifications are not allowed." }];
}

- (void)requestAuthorizationWithOptions:(NSUInteger)options completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    (void)options;
    if (completionHandler != nil) {
        void (^blk)(BOOL, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(NO, [[self class] pt_un_unavailableError]);
        });
    }
}

- (void)getNotificationSettingsWithCompletionHandler:(void (^)(id settings))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(id) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[PTCompatUNNotificationSettings alloc] init]);
        });
    }
}

- (void)addNotificationRequest:(id)request withCompletionHandler:(void (^)(NSError *error))completionHandler {
    (void)request;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)setBadgeCount:(NSInteger)newBadgeCount withCompletionHandler:(void (^)(NSError *error))completionHandler {
    (void)newBadgeCount;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)getBadgeNumberWithCompletionHandler:(void (^)(id badgeNumber, NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(id, NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(nil, [[self class] pt_un_unavailableError]);
        });
    }
}

- (void)setBadgeNumber:(id)badgeNumber withCompletionHandler:(void (^)(NSError *error))completionHandler {
    (void)badgeNumber;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)setBadgeString:(id)badgeString withCompletionHandler:(void (^)(NSError *error))completionHandler {
    (void)badgeString;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)getNotificationTopicsWithCompletionHandler:(void (^)(NSSet *topics))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSSet *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([NSSet set]);
        });
    }
}

- (void)getNotificationSettingsForTopicsWithCompletionHandler:(void (^)(NSDictionary *settingsByTopic))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSDictionary *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(@{});
        });
    }
}

- (void)requestRemoveAuthorizationWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)replaceContentForRequestWithIdentifier:(NSString *)requestIdentifier
                            replacementContent:(id)replacementContent
                             completionHandler:(void (^)(NSError *error))completionHandler {
    (void)requestIdentifier;
    (void)replacementContent;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)setNotificationRequests:(NSArray *)requests completionHandler:(void (^)(NSError *error))completionHandler {
    (void)requests;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)setNotificationTopics:(NSSet *)topics completionHandler:(void (^)(NSError *error))completionHandler {
    (void)topics;
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([[self class] pt_un_unavailableError]);
        });
    }
}

- (void)getPendingNotificationRequestsWithCompletionHandler:(void (^)(NSArray *requests))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(@[]);
        });
    }
}

- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray *notifications))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSArray *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk(@[]);
        });
    }
}

- (void)getNotificationCategoriesWithCompletionHandler:(void (^)(NSSet *categories))completionHandler {
    if (completionHandler != nil) {
        void (^blk)(NSSet *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([NSSet set]);
        });
    }
}

- (void)setNotificationCategories:(NSSet *)categories {
    (void)categories;
}

- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    (void)identifiers;
}

- (void)removeAllPendingNotificationRequests {
}

- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    (void)identifiers;
}

- (void)removeAllDeliveredNotifications {
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig != nil) {
        return sig;
    }
    Class unCls = objc_getClass("UNUserNotificationCenter");
    if (unCls != Nil) {
        sig = [unCls instanceMethodSignatureForSelector:aSelector];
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
        objc_setAssociatedObject(self,
                                 s_compat_gk_auth_handler_key,
                                 copied,
                                 OBJC_ASSOCIATION_COPY);
        if (copied != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *err = pt_compat_make_error("GKErrorDomain",
                                                    @"GKErrorDomain",
                                                    6 /* GKErrorNotAuthenticated */,
                                                    @"Game Center is unavailable without entitlement.");
                copied(nil, err);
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
        if (completionHandler != nil) {
            void (^blk)(NSURL *, NSData *, NSData *, uint64_t, NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(nil, nil, nil, 0, pt_compat_make_error("GKErrorDomain",
                                                           @"GKErrorDomain",
                                                           6 /* GKErrorNotAuthenticated */,
                                                           @"Game Center is unavailable without entitlement."));
            });
        }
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
        if (completionHandler != nil) {
            void (^blk)(NSURL *, NSData *, NSData *, uint64_t, NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(nil, nil, nil, 0, pt_compat_make_error("GKErrorDomain",
                                                           @"GKErrorDomain",
                                                           6 /* GKErrorNotAuthenticated */,
                                                           @"Game Center is unavailable without entitlement."));
            });
        }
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
        if (completion != nil) {
            void (^blk)(NSInteger, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(2 /* ASAuthorizationAppleIDProviderCredentialNotFound */, nil);
            });
        }
        return;
    }
    [self pm_ptc_as_getCredentialStateForUserID:userID completion:completion];
}

- (void)pm_ptc_as_performRequests {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_APPLE_AUTH, "ASAuthorizationController.performRequests");
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performRequests];
}

- (void)pm_ptc_as_performAutoFillAssistedRequests {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_APPLE_AUTH,
                                              "ASAuthorizationController.performAutoFillAssistedRequests");
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performAutoFillAssistedRequests];
}

- (void)pm_ptc_as_performRequestsWithOptions:(NSUInteger)options {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_APPLE_AUTH,
                                              "ASAuthorizationController.performRequestsWithOptions:");
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performRequestsWithOptions:options];
}

#pragma mark - StoreKit

+ (BOOL)pm_ptc_sk_canMakePayments {
    if (pt_synthetic_input_is_agent_active()) {
        return NO;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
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
        if (completion != nil) {
            void (^blk)(BOOL) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                blk(NO);
            });
        }
        return;
    }
    @try {
        [self pm_ptc_app_openURL:url options:options completionHandler:completion];
    } @catch (NSException *exception) {
        (void)exception;
        if (completion != nil) {
            void (^blk)(BOOL) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                blk(NO);
            });
        }
    }
}

#pragma mark - PassKit (Apple Pay / Wallet)

+ (BOOL)pm_ptc_pkpay_canMakePayments {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkpay_canMakePayments];
}

+ (BOOL)pm_ptc_pkpay_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkpay_canMakePaymentsUsingNetworks:supportedNetworks];
}

+ (BOOL)pm_ptc_pkpay_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks
                                     capabilities:(NSUInteger)capabilties {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkpay_canMakePaymentsUsingNetworks:supportedNetworks capabilities:capabilties];
}

+ (BOOL)pm_ptc_pkvc_canMakePayments {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkvc_canMakePayments];
}

+ (BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks];
}

+ (BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks
                                    capabilities:(NSUInteger)capabilties {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return NO;
    }
    return [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks capabilities:capabilties];
}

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
        if (completion != nil) {
            void (^blk)(BOOL) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                blk(NO);
            });
        }
        return;
    }
    [self pm_ptc_pkpay_presentWithCompletion:completion];
}

#pragma mark - NetworkExtension

- (void)pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_has_vpn_entitlement()) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("NEVPNErrorDomain",
                                         @"NEVPNErrorDomain",
                                         2 /* NEVPNErrorConfigurationDisabled */,
                                         @"NetworkExtension unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_has_vpn_entitlement()) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("NEVPNErrorDomain",
                                         @"NEVPNErrorDomain",
                                         2 /* NEVPNErrorConfigurationDisabled */,
                                         @"NetworkExtension unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_has_vpn_entitlement()) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("NEVPNErrorDomain",
                                         @"NEVPNErrorDomain",
                                         2 /* NEVPNErrorConfigurationDisabled */,
                                         @"NetworkExtension unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_netun_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("NEVPNErrorDomain",
                                         @"NEVPNErrorDomain",
                                         2 /* NEVPNErrorConfigurationDisabled */,
                                         @"NetworkExtension unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_netun_loadFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        if (completionHandler != nil) {
            void (^blk)(NSArray *, NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(nil, pt_compat_make_error("NEVPNErrorDomain",
                                              @"NEVPNErrorDomain",
                                              2 /* NEVPNErrorConfigurationDisabled */,
                                              @"NetworkExtension unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nehc_applyConfiguration:(id)configuration completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("NEHotspotConfigurationErrorDomain",
                                         @"NEHotspotConfigurationErrorDomain",
                                         17 /* NEHotspotConfigurationErrorSystemDenied */,
                                         @"Hotspot configuration unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_nehc_applyConfiguration:configuration completionHandler:completionHandler];
}

- (void)pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:(void (^)(NSArray *ssids))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        if (completionHandler != nil) {
            void (^blk)(NSArray *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(@[]);
            });
        }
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
        if (completion != nil) {
            void (^blk)(id, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(nil, pt_compat_make_error("HMErrorDomain",
                                              @"HMErrorDomain",
                                              17 /* HMErrorCodeInsufficientPrivileges */,
                                              @"HomeKit unavailable without entitlement."));
            });
        }
        return;
    }
    [self pm_ptc_hm_addHomeWithName:homeName completionHandler:completion];
}

+ (BOOL)pm_ptc_nfc_ndefReadingAvailable {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.nfc.readersession.formats"))) {
        return NO;
    }
    return [self pm_ptc_nfc_ndefReadingAvailable];
}

+ (BOOL)pm_ptc_nfc_tagReadingAvailable {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.nfc.readersession.formats"))) {
        return NO;
    }
    return [self pm_ptc_nfc_tagReadingAvailable];
}

+ (BOOL)pm_ptc_nfc_readerReadingAvailable {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.nfc.readersession.formats"))) {
        return NO;
    }
    return [self pm_ptc_nfc_readerReadingAvailable];
}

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
        if (completion != nil) {
            void (^blk)(NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("CXErrorDomainIncomingCall",
                                         @"com.apple.CallKit.error.incomingcall",
                                         1 /* CXErrorCodeIncomingCallErrorUnentitled */,
                                         @"CallKit unavailable without valid signing."));
            });
        }
        return;
    }
    [self pm_ptc_cx_reportNewIncomingCallWithUUID:UUID update:update completion:completion];
}

- (void)pm_ptc_cx_requestTransaction:(id)transaction completion:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (completion != nil) {
            void (^blk)(NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("CXErrorDomainRequestTransaction",
                                         @"com.apple.CallKit.error.requesttransaction",
                                         1 /* CXErrorCodeRequestTransactionErrorUnentitled */,
                                         @"CallKit unavailable without valid signing."));
            });
        }
        return;
    }
    [self pm_ptc_cx_requestTransaction:transaction completion:completion];
}

- (void)pm_ptc_cx_requestTransactionWithActions:(NSArray *)actions completion:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (completion != nil) {
            void (^blk)(NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("CXErrorDomainRequestTransaction",
                                         @"com.apple.CallKit.error.requesttransaction",
                                         1 /* CXErrorCodeRequestTransactionErrorUnentitled */,
                                         @"CallKit unavailable without valid signing."));
            });
        }
        return;
    }
    [self pm_ptc_cx_requestTransactionWithActions:actions completion:completion];
}

- (void)pm_ptc_cx_requestTransactionWithAction:(id)action completion:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (completion != nil) {
            void (^blk)(NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(pt_compat_make_error("CXErrorDomainRequestTransaction",
                                         @"com.apple.CallKit.error.requesttransaction",
                                         1 /* CXErrorCodeRequestTransactionErrorUnentitled */,
                                         @"CallKit unavailable without valid signing."));
            });
        }
        return;
    }
    [self pm_ptc_cx_requestTransactionWithAction:action completion:completion];
}

#pragma mark - WidgetKit (ChronoServices) & FamilyControls

- (NSError *)pm_ptc_chs_reloadTimeline {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            return [self pm_ptc_chs_reloadTimeline];
        } @catch (NSException *exception) {
            (void)exception;
            return nil;
        }
    }
    return [self pm_ptc_chs_reloadTimeline];
}

- (NSError *)pm_ptc_chs_reloadTimelineWithReason:(NSString *)reason {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            return [self pm_ptc_chs_reloadTimelineWithReason:reason];
        } @catch (NSException *exception) {
            (void)exception;
            return nil;
        }
    }
    return [self pm_ptc_chs_reloadTimelineWithReason:reason];
}

- (NSError *)pm_ptc_chs_reloadTimelineBudgeted {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            return [self pm_ptc_chs_reloadTimelineBudgeted];
        } @catch (NSException *exception) {
            (void)exception;
            return nil;
        }
    }
    return [self pm_ptc_chs_reloadTimelineBudgeted];
}

- (NSError *)pm_ptc_chs_reloadTimelineBudgetedWithReason:(NSString *)reason {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            return [self pm_ptc_chs_reloadTimelineBudgetedWithReason:reason];
        } @catch (NSException *exception) {
            (void)exception;
            return nil;
        }
    }
    return [self pm_ptc_chs_reloadTimelineBudgetedWithReason:reason];
}

static void pt_compat_dispatch_fo_unavailable(void (^completionHandler)(NSError *)) {
    if (completionHandler != nil) {
        void (^blk)(NSError *) = [completionHandler copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            blk([NSError errorWithDomain:NSCocoaErrorDomain
                                    code:3328
                                userInfo:@{ NSLocalizedDescriptionKey : @"Family Controls unavailable without entitlement." }]);
        });
    }
}

- (void)pm_ptc_fo_requestAuthorizationForRecordIdentifier:(id)recordIdentifier completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_requestAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler];
}

- (void)pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:(id)recordIdentifier completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler];
}

- (void)pm_ptc_fo_requestInternalAuthorizationForMember:(NSInteger)member completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_requestInternalAuthorizationForMember:member completionHandler:completionHandler];
}

- (void)pm_ptc_fo_resetAuthorizationForRecordIdentifier:(id)recordIdentifier completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_resetAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler];
}

- (void)pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_fo_revokeAuthorizationForRecordIdentifier:(id)recordIdentifier completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_revokeAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler];
}

- (void)pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:completionHandler];
}

#pragma mark - AdSupport & AppTrackingTransparency

- (BOOL)pm_ptc_as_isAdvertisingTrackingEnabled {
    if (pt_compat_is_enabled()) {
        return NO;
    }
    return [self pm_ptc_as_isAdvertisingTrackingEnabled];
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
    if (pt_compat_is_enabled()) {
        return 2; // ATTrackingManagerAuthorizationStatusDenied
    }
    return [self pm_ptc_att_trackingAuthorizationStatus];
}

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

- (void)invalidate {
}

- (NSInteger)state {
    return 0;
}

@end

typedef const char *(*PTCompatBlockSignatureFn)(const void *);

static const char *pt_compat_get_block_signature(id blockObj) {
    if (blockObj == nil) {
        return NULL;
    }
    static PTCompatBlockSignatureFn s_blockSigFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_blockSigFn = (PTCompatBlockSignatureFn)dlsym(RTLD_DEFAULT, "_Block_signature");
    });
    if (s_blockSigFn == NULL) {
        return NULL;
    }
    return s_blockSigFn((__bridge const void *)blockObj);
}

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
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(NSError *))blkCopy)(err);
            });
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
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(id, NSError *))blkCopy)(nil, err);
            });
        } else if (pt_compat_is_bool_arg_type(arg1) && pt_compat_is_obj_arg_type(arg2)) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(BOOL, NSError *))blkCopy)(NO, err);
            });
        } else if (pt_compat_is_int_arg_type(arg1) && pt_compat_is_obj_arg_type(arg2)) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(NSInteger, NSError *))blkCopy)(0, err);
            });
        } else if (pt_compat_is_obj_arg_type(arg1) && pt_compat_is_bool_arg_type(arg2)) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                ((void (^)(id, BOOL))blkCopy)(err, NO);
            });
        }
    }
}

@protocol PTCompatModernServicesSelectors <NSObject>
@optional
- (void)request:(id)request didFailWithError:(NSError *)error;
- (void)storeOverlay:(id)overlay didFailToLoadWithError:(NSError *)error;
@end

@interface PSSwizzleHooks (PlayToolsModernServicesCompat)
- (void)pm_ptc_sk2_delegateHandlePaymentSheetRequest:(id)request replyBlock:(id)replyBlock;
- (void)pm_ptc_sk2_delegateHandleEngagementRequest:(id)request replyBlock:(id)replyBlock;
- (void)pm_ptc_sk2_sheetControllerHandleRequest:(id)request reply:(id)reply;
+ (void)pm_ptc_sk2_macHelperConnectInWindow:(id)window completionHandler:(id)completionHandler;
- (void)pm_ptc_sk_productsRequestStart;
- (void)pm_ptc_sk_productsRequestPrivateStart;
+ (void)pm_ptc_sk_requestReview;
+ (void)pm_ptc_sk_requestReviewInScene:(id)scene;
- (void)pm_ptc_sk_overlayPresentInScene:(id)scene;
- (BOOL)pm_ptc_ac_authAreActivitiesEnabledForBundleId:(NSString *)bundleId;
- (BOOL)pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:(NSString *)bundleId;
- (void)pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled forBundleId:(NSString *)bundleId;
- (void)pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled
                               forBundleId:(NSString *)bundleId
                                    source:(NSInteger)source;
- (BOOL)pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:(NSString *)bundleId;
- (BOOL)pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:(NSString *)bundleId;
- (BOOL)pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled
                                        forBundleId:(NSString *)bundleId
                                              error:(NSError **)error;
- (BOOL)pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled
                                                for:(NSString *)bundleId
                                             source:(NSInteger)source
                                              error:(NSError **)error;
- (BOOL)pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:(BOOL)enabled
                                                    for:(NSString *)bundleId
                                                  error:(NSError **)error;
- (BOOL)pm_ptc_ac_centerAreActivitiesEnabled;
- (BOOL)pm_ptc_ac_centerIsActivityActive:(NSString *)identifier;
- (void)pm_ptc_ac_centerEndActivity:(NSString *)identifier;
- (void)pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:(NSString *)bundleId;
- (id)pm_ptc_ac_centerObserveDescriptorsWithHandler:(id)handler;
- (id)pm_ptc_ac_centerObserveContentUpdatesWithHandler:(id)handler;
- (id)pm_ptc_ac_centerObserveBudgetWithHandler:(id)handler;
- (BOOL)pm_ptc_ac_swiftCenterAreActivitiesEnabled;
- (BOOL)pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:(NSString *)identifier;
- (void)pm_ptc_ac_swiftCenterEndActivity:(NSString *)identifier;
- (void)pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:(NSString *)bundleId;
- (id)pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler:(id)handler;
- (id)pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler:(id)handler;
- (id)pm_ptc_ac_swiftCenterObserveBudgetWithHandler:(id)handler;
@end

@implementation PSSwizzleHooks (PlayToolsModernServicesCompat)

- (void)pm_ptc_sk2_delegateHandlePaymentSheetRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT,
                                              "StoreKitPaymentDelegate.handlePaymentSheetRequest");
        pt_compat_invoke_reply_block_with_error(
            replyBlock,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 2, @"Payment blocked during Lumine session."));
        return;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_invoke_reply_block_with_error(
            replyBlock,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, @"StoreKit payment is unavailable without Apple team signing."));
        return;
    }
    [self pm_ptc_sk2_delegateHandlePaymentSheetRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_delegateHandleEngagementRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT,
                                              "StoreKitPaymentDelegate.handleEngagementRequest");
        pt_compat_invoke_reply_block_with_error(
            replyBlock,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 2, @"Engagement blocked during Lumine session."));
        return;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_invoke_reply_block_with_error(
            replyBlock,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, @"StoreKit engagement is unavailable without Apple team signing."));
        return;
    }
    [self pm_ptc_sk2_delegateHandleEngagementRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_sheetControllerHandleRequest:(id)request reply:(id)reply {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT,
                                              "SKUIPaymentSheetController.handlePaymentSheetRequest");
        pt_compat_invoke_reply_block_with_error(
            reply,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 2, @"Payment blocked during Lumine session."));
        return;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_invoke_reply_block_with_error(
            reply,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, @"StoreKit payment sheet is unavailable without Apple team signing."));
        return;
    }
    [self pm_ptc_sk2_sheetControllerHandleRequest:request reply:reply];
}

+ (void)pm_ptc_sk2_macHelperConnectInWindow:(id)window completionHandler:(id)completionHandler {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT,
                                              "StorePaymentSheetMacHelper.connectInWindow");
        pt_compat_invoke_reply_block_with_error(
            completionHandler,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 2, @"Payment blocked during Lumine session."));
        return;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_invoke_reply_block_with_error(
            completionHandler,
            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 3, @"StoreKit payment helper is unavailable without Apple team signing."));
        return;
    }
    [self pm_ptc_sk2_macHelperConnectInWindow:window completionHandler:completionHandler];
}

- (void)pm_ptc_sk_productsRequestStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        SEL delegateSel = sel_registerName("delegate");
        if ([self respondsToSelector:delegateSel]) {
            id del = ((id (*)(id, SEL))objc_msgSend)(self, delegateSel);
            if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
                NSError *err = pt_compat_make_error("SKErrorDomain",
                                                    @"SKErrorDomain",
                                                    5,
                                                    @"StoreKit product info is unavailable without Apple team signing.");
                dispatch_async(dispatch_get_main_queue(), ^{
                    [(id<PTCompatModernServicesSelectors>)del request:self didFailWithError:err];
                });
            }
        }
        return;
    }
    [self pm_ptc_sk_productsRequestStart];
}

- (void)pm_ptc_sk_productsRequestPrivateStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        SEL delegateSel = sel_registerName("delegate");
        if ([self respondsToSelector:delegateSel]) {
            id del = ((id (*)(id, SEL))objc_msgSend)(self, delegateSel);
            if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
                NSError *err = pt_compat_make_error("SKErrorDomain",
                                                    @"SKErrorDomain",
                                                    5,
                                                    @"StoreKit product info is unavailable without Apple team signing.");
                dispatch_async(dispatch_get_main_queue(), ^{
                    [(id<PTCompatModernServicesSelectors>)del request:self didFailWithError:err];
                });
            }
        }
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
                    [(id<PTCompatModernServicesSelectors>)del storeOverlay:self didFailToLoadWithError:err];
                });
            }
        }
        return;
    }
    [self pm_ptc_sk_overlayPresentInScene:scene];
}

- (BOOL)pm_ptc_ac_authAreActivitiesEnabledForBundleId:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_authAreActivitiesEnabledForBundleId:bundleId];
}

- (BOOL)pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:bundleId];
}

- (void)pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled forBundleId:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_authSetActivitiesEnabled:enabled forBundleId:bundleId];
}

- (void)pm_ptc_ac_authSetActivitiesEnabled:(BOOL)enabled
                               forBundleId:(NSString *)bundleId
                                    source:(NSInteger)source {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_authSetActivitiesEnabled:enabled forBundleId:bundleId source:source];
}

- (BOOL)pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:bundleId];
}

- (BOOL)pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:bundleId];
}

- (BOOL)pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled
                                        forBundleId:(NSString *)bundleId
                                              error:(NSError **)error {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (error != NULL) {
            *error = pt_compat_make_error(NULL,
                                          @"com.apple.ActivityKit",
                                          1,
                                          @"Live Activities are unavailable without Apple team signing.");
        }
        return NO;
    }
    return [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled forBundleId:bundleId error:error];
}

- (BOOL)pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled
                                                for:(NSString *)bundleId
                                             source:(NSInteger)source
                                              error:(NSError **)error {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (error != NULL) {
            *error = pt_compat_make_error(NULL,
                                          @"com.apple.ActivityKit",
                                          1,
                                          @"Live Activities are unavailable without Apple team signing.");
        }
        return NO;
    }
    return [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled for:bundleId source:source error:error];
}

- (BOOL)pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:(BOOL)enabled
                                                    for:(NSString *)bundleId
                                                  error:(NSError **)error {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (error != NULL) {
            *error = pt_compat_make_error(NULL,
                                          @"com.apple.ActivityKit",
                                          1,
                                          @"Live Activity frequent pushes are unavailable without Apple team signing.");
        }
        return NO;
    }
    return [self pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:enabled for:bundleId error:error];
}

- (BOOL)pm_ptc_ac_centerAreActivitiesEnabled {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_centerAreActivitiesEnabled];
}

- (BOOL)pm_ptc_ac_centerIsActivityActive:(NSString *)identifier {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_centerIsActivityActive:identifier];
}

- (void)pm_ptc_ac_centerEndActivity:(NSString *)identifier {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_centerEndActivity:identifier];
}

- (void)pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:bundleId];
}

- (id)pm_ptc_ac_centerObserveDescriptorsWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_centerObserveDescriptorsWithHandler:handler];
}

- (id)pm_ptc_ac_centerObserveContentUpdatesWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_centerObserveContentUpdatesWithHandler:handler];
}

- (id)pm_ptc_ac_centerObserveBudgetWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_centerObserveBudgetWithHandler:handler];
}

- (BOOL)pm_ptc_ac_swiftCenterAreActivitiesEnabled {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_swiftCenterAreActivitiesEnabled];
}

- (BOOL)pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:(NSString *)identifier {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:identifier];
}

- (void)pm_ptc_ac_swiftCenterEndActivity:(NSString *)identifier {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_swiftCenterEndActivity:identifier];
}

- (void)pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:(NSString *)bundleId {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return;
    }
    [self pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:bundleId];
}

- (id)pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler:handler];
}

- (id)pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler:handler];
}

- (id)pm_ptc_ac_swiftCenterObserveBudgetWithHandler:(id)handler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return [PTCompatActivityAssertion sharedInstance];
    }
    return [self pm_ptc_ac_swiftCenterObserveBudgetWithHandler:handler];
}

@end

#pragma mark - Dynamic Installer

__attribute__((visibility("hidden"))) void ps_install_services_compat_if_loaded(void) {
    static dispatch_once_t s_hiddenAssertOnce;
    dispatch_once(&s_hiddenAssertOnce, ^{
        pt_register_hidden_class("PTCompatActivityAssertion");
    });

    static _Atomic bool s_gk_done = false;
    static _Atomic bool s_as_provider_done = false;
    static _Atomic bool s_as_ctrl_done = false;
    static _Atomic bool s_sk_queue_done = false;
    static _Atomic bool s_uivc_done = false;
    static _Atomic bool s_sk_receipt_done = false;
    static _Atomic bool s_un_done = false;
    static _Atomic bool s_uiapp_done = false;
    static _Atomic bool s_pk_ctrl_done = false;
    static _Atomic bool s_pk_vc_done = false;
    static _Atomic bool s_pk_lib_done = false;
    static _Atomic bool s_ne_vpn_done = false;
    static _Atomic bool s_ne_tun_done = false;
    static _Atomic bool s_ne_hot_done = false;
    static _Atomic bool s_hm_done = false;
    static _Atomic bool s_nfc_done = false;
    static _Atomic bool s_cx_prov_done = false;
    static _Atomic bool s_cx_ctrl_done = false;
    static _Atomic bool s_chs_done = false;
    static _Atomic bool s_fo_done = false;
    static _Atomic bool s_idfa_done = false;
    static _Atomic bool s_att_done = false;

    if (!atomic_load_explicit(&s_gk_done, memory_order_acquire)) {
        Class gkCls = objc_getClass("GKLocalPlayer");
        if (gkCls != Nil) {
            static dispatch_once_t gkOnce;
            dispatch_once(&gkOnce, ^{
                pt_compat_swizzle_instance_if_defined(gkCls,
                                                      sel_registerName("isAuthenticated"),
                                                      @selector(pm_ptc_gk_isAuthenticated));
                pt_compat_swizzle_instance_if_defined(gkCls,
                                                      sel_registerName("setAuthenticateHandler:"),
                                                      @selector(pm_ptc_gk_setAuthenticateHandler:));
                pt_compat_swizzle_instance_if_defined(gkCls,
                                                      sel_registerName("authenticateHandler"),
                                                      @selector(pm_ptc_gk_authenticateHandler));
                pt_compat_swizzle_instance_if_defined(gkCls,
                                                      sel_registerName("fetchItemsForIdentityVerificationSignature:"),
                                                      @selector(pm_ptc_gk_fetchItemsForIdentityVerificationSignature:));
                pt_compat_swizzle_instance_if_defined(gkCls,
                                                      sel_registerName("generateIdentityVerificationSignatureWithCompletionHandler:"),
                                                      @selector(pm_ptc_gk_generateIdentityVerificationSignatureWithCompletionHandler:));
                atomic_store_explicit(&s_gk_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_as_provider_done, memory_order_acquire)) {
        Class provCls = objc_getClass("ASAuthorizationAppleIDProvider");
        if (provCls != Nil) {
            static dispatch_once_t provOnce;
            dispatch_once(&provOnce, ^{
                pt_compat_swizzle_instance_if_defined(provCls,
                                                      sel_registerName("getCredentialStateForUserID:completion:"),
                                                      @selector(pm_ptc_as_getCredentialStateForUserID:completion:));
                atomic_store_explicit(&s_as_provider_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_as_ctrl_done, memory_order_acquire)) {
        Class ctrlCls = objc_getClass("ASAuthorizationController");
        if (ctrlCls != Nil) {
            static dispatch_once_t ctrlOnce;
            dispatch_once(&ctrlOnce, ^{
                pt_compat_swizzle_instance_if_defined(ctrlCls,
                                                      sel_registerName("performRequests"),
                                                      @selector(pm_ptc_as_performRequests));
                pt_compat_swizzle_instance_if_defined(ctrlCls,
                                                      sel_registerName("performAutoFillAssistedRequests"),
                                                      @selector(pm_ptc_as_performAutoFillAssistedRequests));
                pt_compat_swizzle_instance_if_defined(ctrlCls,
                                                      sel_registerName("performRequestsWithOptions:"),
                                                      @selector(pm_ptc_as_performRequestsWithOptions:));
                atomic_store_explicit(&s_as_ctrl_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_sk_queue_done, memory_order_acquire)) {
        Class skCls = objc_getClass("SKPaymentQueue");
        if (skCls != Nil) {
            static dispatch_once_t skOnce;
            dispatch_once(&skOnce, ^{
                pt_compat_swizzle_class_if_defined(skCls,
                                                   sel_registerName("canMakePayments"),
                                                   @selector(pm_ptc_sk_canMakePayments));
                pt_compat_swizzle_instance_if_defined(skCls,
                                                      sel_registerName("addPayment:"),
                                                      @selector(pm_ptc_sk_addPayment:));
                atomic_store_explicit(&s_sk_queue_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_uivc_done, memory_order_acquire)) {
        Class uivcCls = objc_getClass("UIViewController");
        if (uivcCls != Nil) {
            static dispatch_once_t uivcOnce;
            dispatch_once(&uivcOnce, ^{
                pt_compat_swizzle_instance_if_defined(uivcCls,
                                                      sel_registerName("presentViewController:animated:completion:"),
                                                      @selector(pm_ptc_uivc_presentViewController:animated:completion:));
                atomic_store_explicit(&s_uivc_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_sk_receipt_done, memory_order_acquire)) {
        Class recCls = objc_getClass("SKReceiptRefreshRequest");
        if (recCls != Nil) {
            static dispatch_once_t recOnce;
            dispatch_once(&recOnce, ^{
                pt_compat_swizzle_instance_if_defined(recCls,
                                                      sel_registerName("start"),
                                                      @selector(pm_ptc_sk_receiptRefreshStart));
                atomic_store_explicit(&s_sk_receipt_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_un_done, memory_order_acquire)) {
        Class unCls = objc_getClass("UNUserNotificationCenter");
        if (unCls != Nil) {
            static dispatch_once_t unOnce;
            dispatch_once(&unOnce, ^{
                pt_register_hidden_class("PTCompatUNUserNotificationCenter");
                pt_register_hidden_class("PTCompatUNNotificationSettings");
                pt_compat_swizzle_class_if_defined(unCls,
                                                   sel_registerName("currentNotificationCenter"),
                                                   @selector(pm_ptc_un_currentNotificationCenter));
                atomic_store_explicit(&s_un_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_uiapp_done, memory_order_acquire)) {
        Class appCls = objc_getClass("UIApplication");
        if (appCls != Nil) {
            static dispatch_once_t appOnce;
            dispatch_once(&appOnce, ^{
                pt_compat_swizzle_instance_if_defined(appCls,
                                                      sel_registerName("registerForRemoteNotifications"),
                                                      @selector(pm_ptc_app_registerForRemoteNotifications));
                pt_compat_swizzle_instance_if_defined(appCls,
                                                      sel_registerName("openURL:options:completionHandler:"),
                                                      @selector(pm_ptc_app_openURL:options:completionHandler:));
                atomic_store_explicit(&s_uiapp_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_pk_ctrl_done, memory_order_acquire)) {
        Class pkPayCls = objc_getClass("PKPaymentAuthorizationController");
        if (pkPayCls != Nil) {
            static dispatch_once_t pkPayOnce;
            dispatch_once(&pkPayOnce, ^{
                pt_compat_swizzle_class_if_defined(pkPayCls,
                                                   sel_registerName("canMakePayments"),
                                                   @selector(pm_ptc_pkpay_canMakePayments));
                pt_compat_swizzle_class_if_defined(pkPayCls,
                                                   sel_registerName("canMakePaymentsUsingNetworks:"),
                                                   @selector(pm_ptc_pkpay_canMakePaymentsUsingNetworks:));
                pt_compat_swizzle_class_if_defined(pkPayCls,
                                                   sel_registerName("canMakePaymentsUsingNetworks:capabilities:"),
                                                   @selector(pm_ptc_pkpay_canMakePaymentsUsingNetworks:capabilities:));
                pt_compat_swizzle_instance_if_defined(pkPayCls,
                                                      sel_registerName("presentWithCompletion:"),
                                                      @selector(pm_ptc_pkpay_presentWithCompletion:));
                atomic_store_explicit(&s_pk_ctrl_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_pk_vc_done, memory_order_acquire)) {
        Class pkVCCls = objc_getClass("PKPaymentAuthorizationViewController");
        if (pkVCCls != Nil) {
            static dispatch_once_t pkVCOnce;
            dispatch_once(&pkVCOnce, ^{
                pt_compat_swizzle_class_if_defined(pkVCCls,
                                                   sel_registerName("canMakePayments"),
                                                   @selector(pm_ptc_pkvc_canMakePayments));
                pt_compat_swizzle_class_if_defined(pkVCCls,
                                                   sel_registerName("canMakePaymentsUsingNetworks:"),
                                                   @selector(pm_ptc_pkvc_canMakePaymentsUsingNetworks:));
                pt_compat_swizzle_class_if_defined(pkVCCls,
                                                   sel_registerName("canMakePaymentsUsingNetworks:capabilities:"),
                                                   @selector(pm_ptc_pkvc_canMakePaymentsUsingNetworks:capabilities:));
                atomic_store_explicit(&s_pk_vc_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_pk_lib_done, memory_order_acquire)) {
        Class pkLibCls = objc_getClass("PKPassLibrary");
        if (pkLibCls != Nil) {
            static dispatch_once_t pkLibOnce;
            dispatch_once(&pkLibOnce, ^{
                pt_compat_swizzle_class_if_defined(pkLibCls,
                                                   sel_registerName("isPassLibraryAvailable"),
                                                   @selector(pm_ptc_pklib_isPassLibraryAvailable));
                atomic_store_explicit(&s_pk_lib_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_ne_vpn_done, memory_order_acquire)) {
        Class neCls = objc_getClass("NEVPNManager");
        if (neCls != Nil) {
            static dispatch_once_t neOnce;
            dispatch_once(&neOnce, ^{
                pt_compat_swizzle_instance_if_defined(neCls,
                                                      sel_registerName("loadFromPreferencesWithCompletionHandler:"),
                                                      @selector(pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:));
                pt_compat_swizzle_instance_if_defined(neCls,
                                                      sel_registerName("saveToPreferencesWithCompletionHandler:"),
                                                      @selector(pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:));
                pt_compat_swizzle_instance_if_defined(neCls,
                                                      sel_registerName("removeFromPreferencesWithCompletionHandler:"),
                                                      @selector(pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:));
                atomic_store_explicit(&s_ne_vpn_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_ne_tun_done, memory_order_acquire)) {
        Class tunCls = objc_getClass("NETunnelProviderManager");
        if (tunCls != Nil) {
            static dispatch_once_t tunOnce;
            dispatch_once(&tunOnce, ^{
                pt_compat_swizzle_class_if_defined(tunCls,
                                                   sel_registerName("loadAllFromPreferencesWithCompletionHandler:"),
                                                   @selector(pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:));
                SEL loadSel = sel_registerName("loadFromPreferencesWithCompletionHandler:");
                if (ps_class_defines_instance_method(tunCls, loadSel)) {
                    pt_compat_swizzle_instance_if_defined(tunCls,
                                                          loadSel,
                                                          @selector(pm_ptc_netun_loadFromPreferencesWithCompletionHandler:));
                }
                atomic_store_explicit(&s_ne_tun_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_ne_hot_done, memory_order_acquire)) {
        Class hotCls = objc_getClass("NEHotspotConfigurationManager");
        if (hotCls != Nil) {
            static dispatch_once_t hotOnce;
            dispatch_once(&hotOnce, ^{
                pt_compat_swizzle_instance_if_defined(hotCls,
                                                      sel_registerName("applyConfiguration:completionHandler:"),
                                                      @selector(pm_ptc_nehc_applyConfiguration:completionHandler:));
                pt_compat_swizzle_instance_if_defined(hotCls,
                                                      sel_registerName("getConfiguredSSIDsWithCompletionHandler:"),
                                                      @selector(pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:));
                atomic_store_explicit(&s_ne_hot_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_hm_done, memory_order_acquire)) {
        Class hmCls = objc_getClass("HMHomeManager");
        if (hmCls != Nil) {
            static dispatch_once_t hmOnce;
            dispatch_once(&hmOnce, ^{
                pt_compat_swizzle_instance_if_defined(hmCls,
                                                      sel_registerName("homes"),
                                                      @selector(pm_ptc_hm_homes));
                pt_compat_swizzle_instance_if_defined(hmCls,
                                                      sel_registerName("primaryHome"),
                                                      @selector(pm_ptc_hm_primaryHome));
                pt_compat_swizzle_instance_if_defined(hmCls,
                                                      sel_registerName("addHomeWithName:completionHandler:"),
                                                      @selector(pm_ptc_hm_addHomeWithName:completionHandler:));
                atomic_store_explicit(&s_hm_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_nfc_done, memory_order_acquire)) {
        Class nfcNdef = objc_getClass("NFCNDEFReaderSession");
        Class nfcTag = objc_getClass("NFCTagReaderSession");
        Class nfcBase = objc_getClass("NFCReaderSession");
        if (nfcNdef != Nil || nfcTag != Nil || nfcBase != Nil) {
            static dispatch_once_t nfcOnce;
            dispatch_once(&nfcOnce, ^{
                SEL availSel = sel_registerName("readingAvailable");
                if (nfcNdef != Nil) {
                    pt_compat_swizzle_class_if_defined(nfcNdef, availSel, @selector(pm_ptc_nfc_ndefReadingAvailable));
                }
                if (nfcTag != Nil) {
                    pt_compat_swizzle_class_if_defined(nfcTag, availSel, @selector(pm_ptc_nfc_tagReadingAvailable));
                }
                if (nfcBase != Nil) {
                    pt_compat_swizzle_class_if_defined(nfcBase, availSel, @selector(pm_ptc_nfc_readerReadingAvailable));
                    pt_compat_swizzle_instance_if_defined(nfcBase,
                                                          sel_registerName("beginSession"),
                                                          @selector(pm_ptc_nfc_beginSession));
                }
                atomic_store_explicit(&s_nfc_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_cx_prov_done, memory_order_acquire)) {
        Class cxProv = objc_getClass("CXProvider");
        if (cxProv != Nil) {
            static dispatch_once_t cxProvOnce;
            dispatch_once(&cxProvOnce, ^{
                pt_compat_swizzle_instance_if_defined(cxProv,
                                                      sel_registerName("reportNewIncomingCallWithUUID:update:completion:"),
                                                      @selector(pm_ptc_cx_reportNewIncomingCallWithUUID:update:completion:));
                atomic_store_explicit(&s_cx_prov_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_cx_ctrl_done, memory_order_acquire)) {
        Class cxCtrl = objc_getClass("CXCallController");
        if (cxCtrl != Nil) {
            static dispatch_once_t cxCtrlOnce;
            dispatch_once(&cxCtrlOnce, ^{
                pt_compat_swizzle_instance_if_defined(cxCtrl,
                                                      sel_registerName("requestTransaction:completion:"),
                                                      @selector(pm_ptc_cx_requestTransaction:completion:));
                pt_compat_swizzle_instance_if_defined(cxCtrl,
                                                      sel_registerName("requestTransactionWithActions:completion:"),
                                                      @selector(pm_ptc_cx_requestTransactionWithActions:completion:));
                pt_compat_swizzle_instance_if_defined(cxCtrl,
                                                      sel_registerName("requestTransactionWithAction:completion:"),
                                                      @selector(pm_ptc_cx_requestTransactionWithAction:completion:));
                atomic_store_explicit(&s_cx_ctrl_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_chs_done, memory_order_acquire)) {
        Class chsCls = objc_getClass("CHSTimelineController");
        if (chsCls != Nil) {
            static dispatch_once_t chsOnce;
            dispatch_once(&chsOnce, ^{
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadTimeline"),
                                                      @selector(pm_ptc_chs_reloadTimeline));
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadTimelineWithReason:"),
                                                      @selector(pm_ptc_chs_reloadTimelineWithReason:));
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadTimelineBudgeted"),
                                                      @selector(pm_ptc_chs_reloadTimelineBudgeted));
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadTimelineBudgetedWithReason:"),
                                                      @selector(pm_ptc_chs_reloadTimelineBudgetedWithReason:));
                atomic_store_explicit(&s_chs_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_fo_done, memory_order_acquire)) {
        Class foCls = objc_getClass("FOAuthorizationCenter");
        if (foCls != Nil) {
            static dispatch_once_t foOnce;
            dispatch_once(&foOnce, ^{
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("requestAuthorizationForRecordIdentifier:completionHandler:"),
                                                      @selector(pm_ptc_fo_requestAuthorizationForRecordIdentifier:completionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("requestDataAccessAuthorizationForRecordIdentifier:completionHandler:"),
                                                      @selector(pm_ptc_fo_requestDataAccessAuthorizationForRecordIdentifier:completionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("requestInternalAuthorizationForMember:completionHandler:"),
                                                      @selector(pm_ptc_fo_requestInternalAuthorizationForMember:completionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("resetAuthorizationForRecordIdentifier:completionHandler:"),
                                                      @selector(pm_ptc_fo_resetAuthorizationForRecordIdentifier:completionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("resetDataAccessAuthorizationsWithCompletionHandler:"),
                                                      @selector(pm_ptc_fo_resetDataAccessAuthorizationsWithCompletionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("revokeAuthorizationForRecordIdentifier:completionHandler:"),
                                                      @selector(pm_ptc_fo_revokeAuthorizationForRecordIdentifier:completionHandler:));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("revokeInternalAuthorizationWithCompletionHandler:"),
                                                      @selector(pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:));
                atomic_store_explicit(&s_fo_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_idfa_done, memory_order_acquire)) {
        Class idfaCls = objc_getClass("ASIdentifierManager");
        if (idfaCls != Nil) {
            static dispatch_once_t idfaOnce;
            dispatch_once(&idfaOnce, ^{
                pt_compat_swizzle_instance_if_defined(idfaCls,
                                                      sel_registerName("isAdvertisingTrackingEnabled"),
                                                      @selector(pm_ptc_as_isAdvertisingTrackingEnabled));
                pt_compat_swizzle_instance_if_defined(idfaCls,
                                                      sel_registerName("advertisingIdentifier"),
                                                      @selector(pm_ptc_as_advertisingIdentifier));
                atomic_store_explicit(&s_idfa_done, true, memory_order_release);
            });
        }
    }

    if (!atomic_load_explicit(&s_att_done, memory_order_acquire)) {
        Class attCls = objc_getClass("ATTrackingManager");
        if (attCls != Nil) {
            static dispatch_once_t attOnce;
            dispatch_once(&attOnce, ^{
                pt_compat_swizzle_class_if_defined(attCls,
                                                   sel_registerName("requestTrackingAuthorizationWithCompletionHandler:"),
                                                   @selector(pm_ptc_att_requestTrackingAuthorizationWithCompletionHandler:));
                pt_compat_swizzle_class_if_defined(attCls,
                                                   sel_registerName("trackingAuthorizationStatus"),
                                                   @selector(pm_ptc_att_trackingAuthorizationStatus));
                atomic_store_explicit(&s_att_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk2_del_done = false;
    if (!atomic_load_explicit(&s_sk2_del_done, memory_order_acquire)) {
        Class sk2DelCls = objc_getClass("StoreKit.StoreKitPaymentDelegate");
        if (sk2DelCls != Nil) {
            static dispatch_once_t sk2DelOnce;
            dispatch_once(&sk2DelOnce, ^{
                pt_compat_swizzle_instance_if_defined(sk2DelCls,
                                                      sel_registerName("handlePaymentSheetRequest:replyBlock:"),
                                                      @selector(pm_ptc_sk2_delegateHandlePaymentSheetRequest:replyBlock:));
                pt_compat_swizzle_instance_if_defined(sk2DelCls,
                                                      sel_registerName("handleEngagementRequest:replyBlock:"),
                                                      @selector(pm_ptc_sk2_delegateHandleEngagementRequest:replyBlock:));
                atomic_store_explicit(&s_sk2_del_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk2_sheet_done = false;
    if (!atomic_load_explicit(&s_sk2_sheet_done, memory_order_acquire)) {
        Class sk2SheetCls = objc_getClass("SKUIPaymentSheetController");
        if (sk2SheetCls != Nil) {
            static dispatch_once_t sk2SheetOnce;
            dispatch_once(&sk2SheetOnce, ^{
                pt_compat_swizzle_instance_if_defined(sk2SheetCls,
                                                      sel_registerName("handlePaymentSheetRequest:reply:"),
                                                      @selector(pm_ptc_sk2_sheetControllerHandleRequest:reply:));
                atomic_store_explicit(&s_sk2_sheet_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk2_helper_done = false;
    if (!atomic_load_explicit(&s_sk2_helper_done, memory_order_acquire)) {
        Class sk2HelperCls = objc_getClass("StorePaymentSheetMacHelper");
        if (sk2HelperCls != Nil) {
            static dispatch_once_t sk2HelperOnce;
            dispatch_once(&sk2HelperOnce, ^{
                pt_compat_swizzle_class_if_defined(sk2HelperCls,
                                                   sel_registerName("connectInWindow:completionHandler:"),
                                                   @selector(pm_ptc_sk2_macHelperConnectInWindow:completionHandler:));
                atomic_store_explicit(&s_sk2_helper_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk_prod_done = false;
    if (!atomic_load_explicit(&s_sk_prod_done, memory_order_acquire)) {
        Class skProdCls = objc_getClass("SKProductsRequest");
        if (skProdCls != Nil) {
            static dispatch_once_t skProdOnce;
            dispatch_once(&skProdOnce, ^{
                pt_compat_swizzle_instance_if_defined(skProdCls,
                                                      sel_registerName("start"),
                                                      @selector(pm_ptc_sk_productsRequestStart));
                pt_compat_swizzle_instance_if_defined(skProdCls,
                                                      sel_registerName("_start"),
                                                      @selector(pm_ptc_sk_productsRequestPrivateStart));
                atomic_store_explicit(&s_sk_prod_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk_review_done = false;
    if (!atomic_load_explicit(&s_sk_review_done, memory_order_acquire)) {
        Class skReviewCls = objc_getClass("SKStoreReviewController");
        if (skReviewCls != Nil) {
            static dispatch_once_t skReviewOnce;
            dispatch_once(&skReviewOnce, ^{
                pt_compat_swizzle_class_if_defined(skReviewCls,
                                                   sel_registerName("requestReview"),
                                                   @selector(pm_ptc_sk_requestReview));
                pt_compat_swizzle_class_if_defined(skReviewCls,
                                                   sel_registerName("requestReviewInScene:"),
                                                   @selector(pm_ptc_sk_requestReviewInScene:));
                atomic_store_explicit(&s_sk_review_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_sk_overlay_done = false;
    if (!atomic_load_explicit(&s_sk_overlay_done, memory_order_acquire)) {
        Class skOverlayCls = objc_getClass("SKOverlay");
        if (skOverlayCls != Nil) {
            static dispatch_once_t skOverlayOnce;
            dispatch_once(&skOverlayOnce, ^{
                pt_compat_swizzle_instance_if_defined(skOverlayCls,
                                                      sel_registerName("presentInScene:"),
                                                      @selector(pm_ptc_sk_overlayPresentInScene:));
                atomic_store_explicit(&s_sk_overlay_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_ac_auth_done = false;
    if (!atomic_load_explicit(&s_ac_auth_done, memory_order_acquire)) {
        Class acAuthCls = objc_getClass("ACActivityAuthorization");
        if (acAuthCls != Nil) {
            static dispatch_once_t acAuthOnce;
            dispatch_once(&acAuthOnce, ^{
                pt_compat_swizzle_instance_if_defined(acAuthCls,
                                                      sel_registerName("areActivitiesEnabledForBundleId:"),
                                                      @selector(pm_ptc_ac_authAreActivitiesEnabledForBundleId:));
                pt_compat_swizzle_instance_if_defined(acAuthCls,
                                                      sel_registerName("areFrequentPushesEnabledForBundleId:"),
                                                      @selector(pm_ptc_ac_authAreFrequentPushesEnabledForBundleId:));
                pt_compat_swizzle_instance_if_defined(acAuthCls,
                                                      sel_registerName("setActivitiesEnabled:forBundleId:"),
                                                      @selector(pm_ptc_ac_authSetActivitiesEnabled:forBundleId:));
                pt_compat_swizzle_instance_if_defined(acAuthCls,
                                                      sel_registerName("setActivitiesEnabled:forBundleId:source:"),
                                                      @selector(pm_ptc_ac_authSetActivitiesEnabled:forBundleId:source:));
                atomic_store_explicit(&s_ac_auth_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_ac_swift_auth_done = false;
    if (!atomic_load_explicit(&s_ac_swift_auth_done, memory_order_acquire)) {
        Class acSwiftAuthCls = objc_getClass("_TtC11ActivityKit21ActivityAuthorization");
        if (acSwiftAuthCls != Nil) {
            static dispatch_once_t acSwiftAuthOnce;
            dispatch_once(&acSwiftAuthOnce, ^{
                pt_compat_swizzle_instance_if_defined(acSwiftAuthCls,
                                                      sel_registerName("areActivitiesEnabledForBundleId:"),
                                                      @selector(pm_ptc_ac_swiftAuthAreActivitiesEnabledForBundleId:));
                pt_compat_swizzle_instance_if_defined(acSwiftAuthCls,
                                                      sel_registerName("areFrequentPushesEnabledFor:"),
                                                      @selector(pm_ptc_ac_swiftAuthAreFrequentPushesEnabledFor:));
                pt_compat_swizzle_instance_if_defined(acSwiftAuthCls,
                                                      sel_registerName("setActivitiesWithEnabled:forBundleId:error:"),
                                                      @selector(pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:forBundleId:error:));
                pt_compat_swizzle_instance_if_defined(acSwiftAuthCls,
                                                      sel_registerName("setActivitiesWithEnabled:for:source:error:"),
                                                      @selector(pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:for:source:error:));
                pt_compat_swizzle_instance_if_defined(acSwiftAuthCls,
                                                      sel_registerName("setFrequentPushesWithEnabled:for:error:"),
                                                      @selector(pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:for:error:));
                atomic_store_explicit(&s_ac_swift_auth_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_ac_center_done = false;
    if (!atomic_load_explicit(&s_ac_center_done, memory_order_acquire)) {
        Class acCenterCls = objc_getClass("ACActivityCenter");
        if (acCenterCls != Nil) {
            static dispatch_once_t acCenterOnce;
            dispatch_once(&acCenterOnce, ^{
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("areActivitiesEnabled"),
                                                      @selector(pm_ptc_ac_centerAreActivitiesEnabled));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("isActivityActive:"),
                                                      @selector(pm_ptc_ac_centerIsActivityActive:));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("endActivity:"),
                                                      @selector(pm_ptc_ac_centerEndActivity:));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("disableActivitiesWithBundleIdentifier:"),
                                                      @selector(pm_ptc_ac_centerDisableActivitiesWithBundleIdentifier:));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("observeDescriptorsWithHandler:"),
                                                      @selector(pm_ptc_ac_centerObserveDescriptorsWithHandler:));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("observeContentUpdatesWithHandler:"),
                                                      @selector(pm_ptc_ac_centerObserveContentUpdatesWithHandler:));
                pt_compat_swizzle_instance_if_defined(acCenterCls,
                                                      sel_registerName("observeActivitiesExceedingReducedPushBudgetWithHandler:"),
                                                      @selector(pm_ptc_ac_centerObserveBudgetWithHandler:));
                atomic_store_explicit(&s_ac_center_done, true, memory_order_release);
            });
        }
    }

    static _Atomic bool s_ac_swift_center_done = false;
    if (!atomic_load_explicit(&s_ac_swift_center_done, memory_order_acquire)) {
        Class acSwiftCenterCls = objc_getClass("_TtC11ActivityKit24ActivityCenterObjcBridge");
        if (acSwiftCenterCls != Nil) {
            static dispatch_once_t acSwiftCenterOnce;
            dispatch_once(&acSwiftCenterOnce, ^{
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("areActivitiesEnabled"),
                                                      @selector(pm_ptc_ac_swiftCenterAreActivitiesEnabled));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("isActivityActiveWithIdentifier:"),
                                                      @selector(pm_ptc_ac_swiftCenterIsActivityActiveWithIdentifier:));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("endActivity:"),
                                                      @selector(pm_ptc_ac_swiftCenterEndActivity:));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("disableActivitiesWithBundleIdentifier:"),
                                                      @selector(pm_ptc_ac_swiftCenterDisableActivitiesWithBundleIdentifier:));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("observeDescriptorsWithHandler:"),
                                                      @selector(pm_ptc_ac_swiftCenterObserveDescriptorsWithHandler:));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("observeActivityContentUpdatesWithHandler:"),
                                                      @selector(pm_ptc_ac_swiftCenterObserveContentUpdatesWithHandler:));
                pt_compat_swizzle_instance_if_defined(acSwiftCenterCls,
                                                      sel_registerName("observeActivitiesExceedingReducedPushBudgetWithHandler:"),
                                                      @selector(pm_ptc_ac_swiftCenterObserveBudgetWithHandler:));
                atomic_store_explicit(&s_ac_swift_center_done, true, memory_order_release);
            });
        }
    }
}
