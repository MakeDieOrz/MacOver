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

#pragma mark - Dynamic Installer

__attribute__((visibility("hidden"))) void ps_install_services_compat_if_loaded(void) {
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
}
