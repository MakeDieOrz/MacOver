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
@end

static void *s_compat_gk_auth_handler_key = &s_compat_gk_auth_handler_key;

static BOOL pt_compat_has_apple_team_signing(void) {
    return pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.team-identifier"));
}

static BOOL pt_compat_is_apple_id_or_passkey_request(id req) {
    if (req == nil) {
        return NO;
    }
    Class appleIdReqCls = objc_getClass("ASAuthorizationAppleIDRequest");
    if (appleIdReqCls != Nil && [req isKindOfClass:appleIdReqCls]) {
        return YES;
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
        if (!hasAssocDomains && pt_compat_is_apple_id_or_passkey_request(req)) {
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
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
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
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performRequests];
}

- (void)pm_ptc_as_performAutoFillAssistedRequests {
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performAutoFillAssistedRequests];
}

- (void)pm_ptc_as_performRequestsWithOptions:(NSUInteger)options {
    if (pt_compat_should_degrade_auth_controller(self)) {
        pt_compat_dispatch_auth_not_handled(self);
        return;
    }
    [self pm_ptc_as_performRequestsWithOptions:options];
}

#pragma mark - StoreKit

+ (BOOL)pm_ptc_sk_canMakePayments {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        return NO;
    }
    return [self pm_ptc_sk_canMakePayments];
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
        @try {
            return [self pm_ptc_un_currentNotificationCenter];
        } @catch (NSException *exception) {
            (void)exception;
            return nil;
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
        [options[@"UIApplicationOpenExternalURLOptionsUniversalLinksOnly"] boolValue] &&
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
    [self pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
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
    [self pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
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
    [self pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:completionHandler];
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
        if (del != nil && [del respondsToSelector:@selector(readerSession:didInvalidateWithError:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *err = pt_compat_make_error("NFCErrorDomain",
                                                    @"NFCErrorDomain",
                                                    1 /* NFCReaderErrorUnsupportedFeature */,
                                                    @"NFC is not supported on this device.");
                [(id<PTCompatServicesSelectors>)del readerSession:self didInvalidateWithError:err];
            });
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

- (void)pm_ptc_chs_reloadAllTimelines {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            [self pm_ptc_chs_reloadAllTimelines];
        } @catch (NSException *exception) {
            (void)exception;
        }
        return;
    }
    [self pm_ptc_chs_reloadAllTimelines];
}

- (void)pm_ptc_chs_reloadTimelinesOfKind:(NSString *)kind {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        @try {
            [self pm_ptc_chs_reloadTimelinesOfKind:kind];
        } @catch (NSException *exception) {
            (void)exception;
        }
        return;
    }
    [self pm_ptc_chs_reloadTimelinesOfKind:kind];
}

- (void)pm_ptc_chs_getCurrentConfigurationsWithCompletion:(void (^)(NSArray *configs, NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (completion != nil) {
            void (^blk)(NSArray *, NSError *) = [completion copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk(@[], nil);
            });
        }
        return;
    }
    [self pm_ptc_chs_getCurrentConfigurationsWithCompletion:completion];
}

- (NSInteger)pm_ptc_fo_authorizationStatus {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        return 0; // notDetermined
    }
    return [self pm_ptc_fo_authorizationStatus];
}

- (void)pm_ptc_fo_requestAuthorizationFor:(NSInteger)member completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        if (completionHandler != nil) {
            void (^blk)(NSError *) = [completionHandler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                blk([NSError errorWithDomain:NSCocoaErrorDomain
                                        code:3328
                                    userInfo:@{ NSLocalizedDescriptionKey : @"Family Controls unavailable without entitlement." }]);
            });
        }
        return;
    }
    [self pm_ptc_fo_requestAuthorizationFor:member completionHandler:completionHandler];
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
                atomic_store_explicit(&s_sk_queue_done, true, memory_order_release);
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
        Class chsCls = objc_getClass("CHSWidgetCenter");
        if (chsCls != Nil) {
            static dispatch_once_t chsOnce;
            dispatch_once(&chsOnce, ^{
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadAllTimelines"),
                                                      @selector(pm_ptc_chs_reloadAllTimelines));
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("reloadTimelinesOfKind:"),
                                                      @selector(pm_ptc_chs_reloadTimelinesOfKind:));
                pt_compat_swizzle_instance_if_defined(chsCls,
                                                      sel_registerName("getCurrentConfigurationsWithCompletion:"),
                                                      @selector(pm_ptc_chs_getCurrentConfigurationsWithCompletion:));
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
                                                      sel_registerName("authorizationStatus"),
                                                      @selector(pm_ptc_fo_authorizationStatus));
                pt_compat_swizzle_instance_if_defined(foCls,
                                                      sel_registerName("requestAuthorizationFor:completionHandler:"),
                                                      @selector(pm_ptc_fo_requestAuthorizationFor:completionHandler:));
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
