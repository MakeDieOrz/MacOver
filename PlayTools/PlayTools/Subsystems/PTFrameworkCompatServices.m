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
#import "PTNetworkInternal.h"

@protocol PTCompatServicesSelectors <NSObject>
@optional
- (NSArray *)authorizationRequests;
- (id)delegate;
- (NSArray *)transactionObservers;
- (BOOL)universalLinksOnly;
- (void)_setTransactionState:(NSInteger)state;
- (void)_setError:(NSError *)error;
- (void)_setTransactionDate:(NSDate *)date;
- (void)paymentQueue:(id)queue updatedTransactions:(NSArray *)transactions;
- (void)paymentQueue:(id)queue removedTransactions:(NSArray *)transactions;
- (void)paymentQueue:(id)queue restoreCompletedTransactionsFailedWithError:(NSError *)error;
- (void)authorizationController:(id)controller didCompleteWithError:(NSError *)error;
- (void)request:(id)request didFailWithError:(NSError *)error;
- (void)application:(UIApplication *)application didFailToRegisterForRemoteNotificationsWithError:(NSError *)error;
- (void)readerSession:(id)session didInvalidateWithError:(NSError *)error;
- (void)tagReaderSession:(id)session didInvalidateWithError:(NSError *)error;
- (void)storeOverlay:(id)overlay didFailToLoadWithError:(NSError *)error;
- (dispatch_queue_t)delegateQueue;
@end

@protocol PTCompatAllocInitSelectors <NSObject>
@optional
- (instancetype)initWithFrame:(CGRect)frame configuration:(id)configuration;
- (instancetype)initWithPayment:(id)payment;
@end

static void *s_compat_gk_auth_handler_key = &s_compat_gk_auth_handler_key;
static void *s_compat_sk_synthetic_tx_key = &s_compat_sk_synthetic_tx_key;
static const char kPSSFSafariURLKey = 0;
static const char kPSASWebAuthURLKey = 0;
static const char kPSASWebAuthCompletionKey = 0;
static const char kPSASWebAuthExplicitEphemeralKey = 0;
static const char kPSASWebAuthFallbackProviderKey = 0;

static BOOL ps_is_oauth_system_browser_host(NSString *host) {
    if (![host isKindOfClass:[NSString class]] || host.length == 0) {
        return NO;
    }
    NSString *lh = host.lowercaseString;
    return ([lh isEqualToString:@"accounts.google.com"] ||
            [lh isEqualToString:@"appleid.apple.com"] ||
            [lh isEqualToString:@"idmsa.apple.com"] ||
            [lh isEqualToString:@"login.microsoftonline.com"]);
}

__attribute__((visibility("hidden")))
@interface PTCompatSafariViewController : UIViewController
@property (nonatomic, strong) NSURL *initialURL;
@property (nonatomic, strong) id originalSafariVC;
@property (nonatomic, weak) id safariDelegate;
@property (nonatomic, strong) id webView;
@property (nonatomic, assign) BOOL finishedInitialLoad;
@property (nonatomic, assign) BOOL didNotifyFinish;
@end

@implementation PTCompatSafariViewController

- (void)dealloc {
    if (_webView != nil && [_webView respondsToSelector:@selector(setNavigationDelegate:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(_webView, sel_registerName("setNavigationDelegate:"), nil);
    }
}

- (void)loadView {
    [super loadView];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self
                             action:@selector(pt_doneTapped:)];
    Class wkCls = objc_getClass("WKWebView");
    Class cfgCls = objc_getClass("WKWebViewConfiguration");
    if (wkCls != Nil && cfgCls != Nil) {
        id cfg = [[cfgCls alloc] init];
        id wk = [(id<PTCompatAllocInitSelectors>)[wkCls alloc] initWithFrame:self.view.bounds configuration:cfg];
        if (wk != nil) {
            UIView *wkView = (UIView *)wk;
            wkView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self.view addSubview:wkView];
            Protocol *navProto = objc_getProtocol("WKNavigationDelegate");
            if (navProto != NULL) {
                class_addProtocol([self class], navProto);
            }
            if ([wk respondsToSelector:@selector(setNavigationDelegate:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(wk, sel_registerName("setNavigationDelegate:"), self);
            }
            self.webView = wk;
            if (self.initialURL != nil && [wk respondsToSelector:@selector(loadRequest:)]) {
                NSURLRequest *req = [NSURLRequest requestWithURL:self.initialURL];
                ((id (*)(id, SEL, id))objc_msgSend)(wk, sel_registerName("loadRequest:"), req);
            }
        }
    }
}

- (void)pt_notifyDidFinish {
    if (self.didNotifyFinish) {
        return;
    }
    self.didNotifyFinish = YES;
    id del = self.safariDelegate;
    id origVC = self.originalSafariVC;
    SEL finSel = sel_registerName("safariViewControllerDidFinish:");
    if (del != nil && origVC != nil && [del respondsToSelector:finSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(del, finSel, origVC);
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.didNotifyFinish &&
        (self.isBeingDismissed || self.navigationController.isBeingDismissed)) {
        [self pt_notifyDidFinish];
    }
}

- (void)pt_doneTapped:(id)sender {
    (void)sender;
    [self dismissViewControllerAnimated:YES completion:^{
        [self pt_notifyDidFinish];
    }];
}

- (void) webView:(id)webView didFinishNavigation:(id)navigation {
    (void)webView;
    (void)navigation;
    if (!self.finishedInitialLoad) {
        self.finishedInitialLoad = YES;
        id del = self.safariDelegate;
        id origVC = self.originalSafariVC;
        SEL sel = sel_registerName("safariViewController:didCompleteInitialLoad:");
        if (del != nil && origVC != nil && [del respondsToSelector:sel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(del, sel, origVC, YES);
        }
    }
    if ([webView respondsToSelector:@selector(title)]) {
        NSString *t = ((NSString * (*)(id, SEL))objc_msgSend)(webView, sel_registerName("title"));
        if (t.length > 0) {
            self.title = t;
        }
    }
}

- (void) webView:(id)webView didFailNavigation:(id)navigation withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    (void)error;
    if (!self.finishedInitialLoad) {
        self.finishedInitialLoad = YES;
        id del = self.safariDelegate;
        id origVC = self.originalSafariVC;
        SEL sel = sel_registerName("safariViewController:didCompleteInitialLoad:");
        if (del != nil && origVC != nil && [del respondsToSelector:sel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(del, sel, origVC, NO);
        }
    }
}

- (void) webView:(id)webView didFailProvisionalNavigation:(id)navigation withError:(NSError *)error {
    [self webView:webView didFailNavigation:navigation withError:error];
}

- (void) webView:(id)webView didReceiveServerRedirectForProvisionalNavigation:(id)navigation {
    (void)navigation;
    if (!self.finishedInitialLoad && [webView respondsToSelector:@selector(URL)]) {
        NSURL *u = ((NSURL * (*)(id, SEL))objc_msgSend)(webView, sel_registerName("URL"));
        id del = self.safariDelegate;
        id origVC = self.originalSafariVC;
        SEL sel = sel_registerName("safariViewController:initialLoadDidRedirectToURL:");
        if (u != nil && del != nil && origVC != nil && [del respondsToSelector:sel]) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(del, sel, origVC, u);
        }
    }
}

- (void) webView:(id)webView
decidePolicyForNavigationAction:(id)navigationAction
                 decisionHandler:(void (^)(NSInteger))decisionHandler {
    (void)webView;
    NSURLRequest *req = [navigationAction respondsToSelector:@selector(request)]
        ? ((NSURLRequest * (*)(id, SEL))objc_msgSend)(navigationAction, sel_registerName("request"))
        : nil;
    NSURL *u = req.URL;
    NSString *scheme = u.scheme.lowercaseString;
    if (u != nil && scheme.length > 0 &&
        ![scheme isEqualToString:@"http"] &&
        ![scheme isEqualToString:@"https"] &&
        ![scheme isEqualToString:@"about"] &&
        ![scheme isEqualToString:@"data"] &&
        ![scheme isEqualToString:@"blob"]) {
        if (decisionHandler != nil) {
            decisionHandler(0); // WKNavigationActionPolicyCancel
        }
        [self dismissViewControllerAnimated:YES completion:^{
            [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
            [self pt_notifyDidFinish];
        }];
        return;
    }
    if (decisionHandler != nil) {
        decisionHandler(1); // WKNavigationActionPolicyAllow
    }
}

@end

__attribute__((visibility("hidden")))
@interface PTCompatASWebAuthPresentationProvider : NSObject
@end

@implementation PTCompatASWebAuthPresentationProvider
- (UIWindow *)presentationAnchorForWebAuthenticationSession:(id)session {
    (void)session;
    __block UIWindow *anchor = nil;
    void (^lookup)(void) = ^{
        UIApplication *app = [UIApplication sharedApplication];
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) {
                        anchor = w;
                        return;
                    }
                }
                UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
                if (first != nil) {
                    anchor = first;
                    return;
                }
            }
        }
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
                if (first != nil) {
                    anchor = first;
                    return;
                }
            }
        }
    };
    if ([NSThread isMainThread]) {
        lookup();
    } else {
        dispatch_sync(dispatch_get_main_queue(), lookup);
    }
    return anchor;
}
@end

static BOOL pt_compat_has_apple_team_signing(void) {
    return pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.team-identifier"));
}

static BOOL pt_compat_is_passkey_request(id req) {
    if (req == nil) {
        return NO;
    }
    static const char *const kReqClasses[] = {
        "ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest",
        "ASAuthorizationPlatformPublicKeyCredentialAssertionRequest",
        "ASAuthorizationSecurityKeyPublicKeyCredentialRegistrationRequest",
        "ASAuthorizationSecurityKeyPublicKeyCredentialAssertionRequest",
        "ASAuthorizationPasswordRequest",
    };
    for (size_t i = 0; i < PS_ARRAY_COUNT(kReqClasses); i++) {
        Class cls = objc_getClass(kReqClasses[i]);
        if (cls != Nil && [req isKindOfClass:cls]) {
            return YES;
        }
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

@implementation PTCompatUNUserNotificationCenter {
    os_unfair_lock _lock;
    NSSet *_categories;
}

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

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _categories = [NSSet set];
    }
    return self;
}

+ (NSError *)pt_un_unavailableError {
    return [NSError errorWithDomain:@"UNErrorDomain"
                               code:1 /* UNErrorCodeNotificationsNotAllowed */
                           userInfo:@{ NSLocalizedDescriptionKey : @"Notifications are not allowed." }];
}

- (void)requestAuthorizationWithOptions:(NSUInteger)options completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    (void)options;
    pt_compat_async_bool_err(completionHandler, NO, nil);
}

- (id)notificationSettings {
    return [[PTCompatUNNotificationSettings alloc] init];
}

- (NSArray *)pendingNotificationRequests {
    return @[];
}

- (NSArray *)deliveredNotifications {
    return @[];
}

- (NSSet *)notificationCategories {
    os_unfair_lock_lock(&_lock);
    NSSet *copy = _categories ?: [NSSet set];
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (NSNumber *)badgeNumber {
    return @(0);
}

- (NSString *)bundleIdentifier {
    return [NSBundle mainBundle].bundleIdentifier;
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

- (void)addNotificationRequest:(id)request {
    (void)request;
}

- (void)setNotificationRequests:(NSArray *)requests {
    (void)requests;
}

- (void)requestRemoveAuthorizationWithCompletionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    pt_compat_async_bool_err(completionHandler, NO, nil);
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
    pt_compat_async_obj(completionHandler, [self notificationCategories]);
}

- (void)getPendingNotificationRequestsWithCompletionHandler:(void (^)(NSArray *requests))completionHandler {
    pt_compat_async_obj(completionHandler, @[]);
}

- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray *notifications))completionHandler {
    pt_compat_async_obj(completionHandler, @[]);
}

- (void)setNotificationCategories:(NSSet *)categories {
    os_unfair_lock_lock(&_lock);
    _categories = ([categories isKindOfClass:[NSSet class]]) ? [categories copy] : [NSSet set];
    os_unfair_lock_unlock(&_lock);
}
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
- (void)cancel {}
- (NSInteger)state { return 0; }

@end

static void pt_compat_invoke_reply_block_with_error(id replyBlock, NSError *error) {
    NSError *err = error ?: pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 4 /* SKErrorPaymentNotAllowed */, @"Payments are not allowed.");
    pt_compat_invoke_block_with_error(replyBlock, err);
}

static NSError *pt_compat_gk_error(void) {
    return pt_compat_make_error("GKErrorDomain",
                                @"GKErrorDomain",
                                6 /* GKErrorNotAuthenticated */,
                                @"The requested operation could not be completed because local player has not been authenticated.");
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
                                @"The VPN configuration is disabled.");
}

static void pt_compat_dispatch_fo_unavailable(void (^completionHandler)(NSError *)) {
    pt_compat_async_err(completionHandler,
                        [NSError errorWithDomain:@"FamilyControls.FamilyControlsError"
                                            code:1
                                        userInfo:@{ NSLocalizedDescriptionKey : @"The operation couldn’t be completed." }]);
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
            replyBlock, pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 4 /* SKErrorPaymentNotAllowed */, unsignedMsg));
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
                                                5 /* SKErrorStoreProductNotAvailable */,
                                                @"Cannot connect to iTunes Store.");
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

- (void)pm_ptc_gk_loadFriends:(void (^)(NSArray *friends, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_gk_error());
        return;
    }
    [self pm_ptc_gk_loadFriends:completionHandler];
}

- (void)pm_ptc_gk_loadFriendsWithIdentifiers:(NSArray *)identifiers
                           completionHandler:(void (^)(NSArray *friends, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_gk_error());
        return;
    }
    [self pm_ptc_gk_loadFriendsWithIdentifiers:identifiers completionHandler:completionHandler];
}

- (void)pm_ptc_gk_loadRecentPlayersWithCompletionHandler:(void (^)(NSArray *players, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_gk_error());
        return;
    }
    [self pm_ptc_gk_loadRecentPlayersWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_gk_loadChallengableFriendsWithCompletionHandler:(void (^)(NSArray *friends, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_gk_error());
        return;
    }
    [self pm_ptc_gk_loadChallengableFriendsWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_gk_authenticateWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.game-center"))) {
        pt_compat_async_err(completionHandler, pt_compat_gk_error());
        return;
    }
    [self pm_ptc_gk_authenticateWithCompletionHandler:completionHandler];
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

static BOOL pt_compat_should_fail_payment_queue(NSInteger *outErrCode, NSString **outErrDesc, const char *detail) {
    if (pt_synthetic_input_is_agent_active()) {
        pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT, detail);
        if (outErrCode != NULL) {
            *outErrCode = 2; // SKErrorPaymentCancelled
        }
        if (outErrDesc != NULL) {
            *outErrDesc = @"Payment cancelled.";
        }
        return YES;
    }
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        if (outErrCode != NULL) {
            *outErrCode = 4; // SKErrorPaymentNotAllowed
        }
        if (outErrDesc != NULL) {
            *outErrDesc = @"Payments are not allowed.";
        }
        return YES;
    }
    return NO;
}

- (void)pm_ptc_sk_addPayment:(id)payment {
    NSInteger errCode = 4;
    NSString *errDesc = @"Payments are not allowed.";
    if (pt_compat_should_fail_payment_queue(&errCode, &errDesc, "SKPaymentQueue.addPayment:")) {
        Class txCls = objc_getClass("SKPaymentTransaction");
        id tx = (txCls != Nil && payment != nil)
            ? [(id<PTCompatAllocInitSelectors>)[txCls alloc] initWithPayment:payment]
            : nil;
        if (tx != nil) {
            NSError *err = pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", errCode, errDesc);
            if ([tx respondsToSelector:@selector(_setTransactionState:)]) {
                [(id<PTCompatServicesSelectors>)tx _setTransactionState:2 /* SKPaymentTransactionStateFailed */];
            }
            if ([tx respondsToSelector:@selector(_setError:)]) {
                [(id<PTCompatServicesSelectors>)tx _setError:err];
            }
            if ([tx respondsToSelector:@selector(_setTransactionDate:)]) {
                [(id<PTCompatServicesSelectors>)tx _setTransactionDate:[NSDate date]];
            }
            objc_setAssociatedObject(tx, s_compat_sk_synthetic_tx_key, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSArray *observers = [self respondsToSelector:@selector(transactionObservers)]
                ? [[(id<PTCompatServicesSelectors>)self transactionObservers] copy]
                : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                for (id obs in observers) {
                    if ([obs respondsToSelector:@selector(paymentQueue:updatedTransactions:)]) {
                        [(id<PTCompatServicesSelectors>)obs paymentQueue:self updatedTransactions:@[ tx ]];
                    }
                }
            });
        }
        return;
    }
    [self pm_ptc_sk_addPayment:payment];
}

static void pt_compat_finish_synthetic_transaction(id queue, id transaction, void (^completionHandler)(void)) {
    NSArray *observers = [queue respondsToSelector:@selector(transactionObservers)]
        ? [[(id<PTCompatServicesSelectors>)queue transactionObservers] copy]
        : nil;
    void (^completionCopy)(void) = (completionHandler != nil) ? [completionHandler copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (id obs in observers) {
            if ([obs respondsToSelector:@selector(paymentQueue:removedTransactions:)]) {
                [(id<PTCompatServicesSelectors>)obs paymentQueue:queue removedTransactions:@[ transaction ]];
            }
        }
        if (completionCopy != nil) {
            completionCopy();
        }
    });
}

- (void)pm_ptc_sk_finishTransaction:(id)transaction {
    if (transaction != nil && objc_getAssociatedObject(transaction, s_compat_sk_synthetic_tx_key) != nil) {
        pt_compat_finish_synthetic_transaction(self, transaction, nil);
        return;
    }
    [self pm_ptc_sk_finishTransaction:transaction];
}

- (void)pm_ptc_sk_finishTransaction:(id)transaction completionHandler:(void (^)(void))completionHandler {
    if (transaction != nil && objc_getAssociatedObject(transaction, s_compat_sk_synthetic_tx_key) != nil) {
        pt_compat_finish_synthetic_transaction(self, transaction, completionHandler);
        return;
    }
    [self pm_ptc_sk_finishTransaction:transaction completionHandler:completionHandler];
}

- (void)pm_ptc_sk_restoreCompletedTransactions {
    NSInteger errCode = 4;
    NSString *errDesc = @"Payments are not allowed.";
    if (pt_compat_should_fail_payment_queue(&errCode, &errDesc, "SKPaymentQueue.restoreCompletedTransactions")) {
        NSError *err = pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", errCode, errDesc);
        NSArray *observers = [self respondsToSelector:@selector(transactionObservers)]
            ? [[(id<PTCompatServicesSelectors>)self transactionObservers] copy]
            : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            for (id obs in observers) {
                if ([obs respondsToSelector:@selector(paymentQueue:restoreCompletedTransactionsFailedWithError:)]) {
                    [(id<PTCompatServicesSelectors>)obs paymentQueue:self restoreCompletedTransactionsFailedWithError:err];
                }
            }
        });
        return;
    }
    [self pm_ptc_sk_restoreCompletedTransactions];
}

- (void)pm_ptc_sk_restoreCompletedTransactionsWithApplicationUsername:(NSString *)username {
    NSInteger errCode = 4;
    NSString *errDesc = @"Payments are not allowed.";
    if (pt_compat_should_fail_payment_queue(&errCode, &errDesc, "SKPaymentQueue.restoreCompletedTransactionsWithApplicationUsername:")) {
        NSError *err = pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", errCode, errDesc);
        NSArray *observers = [self respondsToSelector:@selector(transactionObservers)]
            ? [[(id<PTCompatServicesSelectors>)self transactionObservers] copy]
            : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            for (id obs in observers) {
                if ([obs respondsToSelector:@selector(paymentQueue:restoreCompletedTransactionsFailedWithError:)]) {
                    [(id<PTCompatServicesSelectors>)obs paymentQueue:self restoreCompletedTransactionsFailedWithError:err];
                }
            }
        });
        return;
    }
    [self pm_ptc_sk_restoreCompletedTransactionsWithApplicationUsername:username];
}

- (void)pm_ptc_sk_presentCodeRedemptionSheet {
    if (pt_compat_should_fail_payment_queue(NULL, NULL, "SKPaymentQueue.presentCodeRedemptionSheet")) {
        return;
    }
    [self pm_ptc_sk_presentCodeRedemptionSheet];
}

- (instancetype)pm_ptc_sfvc_initWithURL:(NSURL *)url
                          configuration:(id)configuration __attribute__((objc_method_family(init))) {
    self = [self pm_ptc_sfvc_initWithURL:url configuration:configuration];
    if (self != nil && url != nil) {
        objc_setAssociatedObject(self, &kPSSFSafariURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return self;
}

- (instancetype)pm_ptc_sfvc_initWithURL:(NSURL *)url
                entersReaderIfAvailable:(BOOL)entersReaderIfAvailable __attribute__((objc_method_family(init))) {
    self = [self pm_ptc_sfvc_initWithURL:url entersReaderIfAvailable:entersReaderIfAvailable];
    if (self != nil && url != nil) {
        objc_setAssociatedObject(self, &kPSSFSafariURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return self;
}

- (instancetype)pm_ptc_sfvc_initWithURL:(NSURL *)url __attribute__((objc_method_family(init))) {
    self = [self pm_ptc_sfvc_initWithURL:url];
    if (self != nil && url != nil) {
        objc_setAssociatedObject(self, &kPSSFSafariURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return self;
}

+ (id) pm_ptc_sfvc_prewarmConnectionsToURLs:(NSArray<NSURL *> *)URLs {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ptc_sfvc_prewarmConnectionsToURLs:URLs];
}

- (instancetype)pm_ptc_aswa_initWithURL:(NSURL *)url
                      callbackURLScheme:(NSString *)scheme
                      completionHandler:(void (^)(NSURL *, NSError *))completionHandler
    __attribute__((objc_method_family(init))) {
    self = [self pm_ptc_aswa_initWithURL:url callbackURLScheme:scheme completionHandler:completionHandler];
    if (self != nil) {
        if (url != nil) {
            objc_setAssociatedObject(self, &kPSASWebAuthURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        if (completionHandler != nil) {
            objc_setAssociatedObject(self, &kPSASWebAuthCompletionKey, [completionHandler copy],
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
    return self;
}

- (instancetype)pm_ptc_aswa_initWithURL:(NSURL *)url
                               callback:(id)callback
                      completionHandler:(void (^)(NSURL *, NSError *))completionHandler
    __attribute__((objc_method_family(init))) {
    self = [self pm_ptc_aswa_initWithURL:url callback:callback completionHandler:completionHandler];
    if (self != nil) {
        if (url != nil) {
            objc_setAssociatedObject(self, &kPSASWebAuthURLKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        if (completionHandler != nil) {
            objc_setAssociatedObject(self, &kPSASWebAuthCompletionKey, [completionHandler copy],
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
    return self;
}

- (void) pm_ptc_aswa_setPrefersEphemeralWebBrowserSession:(BOOL)prefers {
    objc_setAssociatedObject(self, &kPSASWebAuthExplicitEphemeralKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_ptc_aswa_setPrefersEphemeralWebBrowserSession:prefers];
}

- (BOOL) pm_ptc_aswa_canStart {
    if (pt_is_bypass_enabled() && ![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSURL *u = objc_getAssociatedObject(self, &kPSASWebAuthURLKey);
        if (u != nil && ps_should_block_url(u, NULL)) {
            return NO;
        }
    }
    return [self pm_ptc_aswa_canStart];
}

- (BOOL) pm_ptc_aswa_start {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && ![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        NSURL *u = objc_getAssociatedObject(self, &kPSASWebAuthURLKey);
        if (u != nil && ps_should_block_url(u, NULL)) {
            pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
            void (^cb)(NSURL *, NSError *) = objc_getAssociatedObject(self, &kPSASWebAuthCompletionKey);
            objc_setAssociatedObject(self, &kPSASWebAuthCompletionKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
            if (cb != nil) {
                NSError *err = [NSError errorWithDomain:@"com.apple.AuthenticationServices.WebAuthenticationSession"
                                                   code:1
                                               userInfo:@{ NSLocalizedDescriptionKey : @"The operation couldn’t be completed." }];
                dispatch_async(dispatch_get_main_queue(), ^{
                    cb(nil, err);
                });
            }
            return NO;
        }
        objc_setAssociatedObject(self, &kPSASWebAuthCompletionKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        if ([[PlaySettings shared] strictEmulationMode] &&
            objc_getAssociatedObject(self, &kPSASWebAuthExplicitEphemeralKey) == nil &&
            [self respondsToSelector:@selector(setPrefersEphemeralWebBrowserSession:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(self, sel_registerName("setPrefersEphemeralWebBrowserSession:"), YES);
        }
        if ([self respondsToSelector:@selector(presentationContextProvider)] &&
            [self respondsToSelector:@selector(setPresentationContextProvider:)]) {
            id prov = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("presentationContextProvider"));
            id anchor = (prov != nil && [prov respondsToSelector:@selector(presentationAnchorForWebAuthenticationSession:)])
                ? ((id (*)(id, SEL, id))objc_msgSend)(prov, sel_registerName("presentationAnchorForWebAuthenticationSession:"), self)
                : nil;
            if (prov == nil || anchor == nil) {
                PTCompatASWebAuthPresentationProvider *fb = [[PTCompatASWebAuthPresentationProvider alloc] init];
                objc_setAssociatedObject(self, &kPSASWebAuthFallbackProviderKey, fb,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setPresentationContextProvider:"), fb);
            }
        }
    }
    return [self pm_ptc_aswa_start];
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
    if (pt_is_bypass_enabled() &&
        ![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        Class sfCls = objc_getClass("SFSafariViewController");
        if (sfCls != Nil && [viewControllerToPresent isKindOfClass:sfCls]) {
            NSURL *targetURL = objc_getAssociatedObject(viewControllerToPresent, &kPSSFSafariURLKey);
            if (!ps_is_oauth_system_browser_host(targetURL.host)) {
                PTCompatSafariViewController *compatVC = [[PTCompatSafariViewController alloc] init];
                compatVC.initialURL = targetURL;
                compatVC.originalSafariVC = viewControllerToPresent;
                if ([viewControllerToPresent respondsToSelector:@selector(delegate)]) {
                    compatVC.safariDelegate = ((id (*)(id, SEL))objc_msgSend)(viewControllerToPresent,
                                                                               sel_registerName("delegate"));
                }
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:compatVC];
                nav.modalPresentationStyle = [(UIViewController *)viewControllerToPresent modalPresentationStyle];
                [self pm_ptc_uivc_presentViewController:nav animated:flag completion:completion];
                return;
            }
        }
    }
    [self pm_ptc_uivc_presentViewController:viewControllerToPresent animated:flag completion:completion];
}

- (void)pm_ptc_sk_receiptRefreshStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        id del = [self respondsToSelector:@selector(delegate)] ? [(id)self delegate] : nil;
        if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *err = pt_compat_make_error("SKErrorDomain",
                                                    @"SKErrorDomain",
                                                    0 /* SKErrorUnknown */,
                                                    @"Cannot connect to iTunes Store.");
                [(id<PTCompatServicesSelectors>)del request:self didFailWithError:err];
            });
        }
        return;
    }
    [self pm_ptc_sk_receiptRefreshStart];
}

- (void)pm_ptc_sk_receiptRefreshPrivateStart {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        id del = [self respondsToSelector:@selector(delegate)] ? [(id)self delegate] : nil;
        if (del != nil && [del respondsToSelector:@selector(request:didFailWithError:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *err = pt_compat_make_error("SKErrorDomain",
                                                    @"SKErrorDomain",
                                                    0 /* SKErrorUnknown */,
                                                    @"Cannot connect to iTunes Store.");
                [(id<PTCompatServicesSelectors>)del request:self didFailWithError:err];
            });
        }
        return;
    }
    [self pm_ptc_sk_receiptRefreshPrivateStart];
}

- (void)pm_ptc_sk_receiptRefreshStartWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_err(completionHandler,
                            pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 0, @"Cannot connect to iTunes Store."));
        return;
    }
    [self pm_ptc_sk_receiptRefreshStartWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_sk2_delegateHandlePaymentSheetRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_compat_guard_sk2_request(replyBlock,
                                    "StoreKitPaymentDelegate.handlePaymentSheetRequest",
                                    @"Payment cancelled.",
                                    @"Payments are not allowed.")) {
        return;
    }
    [self pm_ptc_sk2_delegateHandlePaymentSheetRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_delegateHandleEngagementRequest:(id)request replyBlock:(id)replyBlock {
    if (pt_compat_guard_sk2_request(replyBlock,
                                    "StoreKitPaymentDelegate.handleEngagementRequest",
                                    @"Operation cancelled.",
                                    @"The operation couldn’t be completed.")) {
        return;
    }
    [self pm_ptc_sk2_delegateHandleEngagementRequest:request replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_delegateShouldContinueTransactionWithNewStorefront:(id)storefront replyBlock:(id)replyBlock {
    if (pt_compat_guard_sk2_request(replyBlock,
                                    "StoreKitPaymentDelegate.shouldContinueTransactionWithNewStorefront",
                                    @"Payment cancelled.",
                                    @"Payments are not allowed.")) {
        return;
    }
    [self pm_ptc_sk2_delegateShouldContinueTransactionWithNewStorefront:storefront replyBlock:replyBlock];
}

- (void)pm_ptc_sk2_sheetControllerHandleRequest:(id)request reply:(id)reply {
    if (pt_compat_guard_sk2_request(reply,
                                    "SKUIPaymentSheetController.handlePaymentSheetRequest",
                                    @"Payment cancelled.",
                                    @"Payments are not allowed.")) {
        return;
    }
    [self pm_ptc_sk2_sheetControllerHandleRequest:request reply:reply];
}

+ (void)pm_ptc_sk2_macHelperConnectInWindow:(id)window completionHandler:(id)completionHandler {
    if (pt_compat_guard_sk2_request(completionHandler,
                                    "StorePaymentSheetMacHelper.connectInWindow",
                                    @"Payment cancelled.",
                                    @"Payments are not allowed.")) {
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

- (void)pm_ptc_sk_productsRequestStartWithCompletionHandler:(void (^)(id response, NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_obj_err(completionHandler,
                                nil,
                                pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 5, @"Cannot connect to iTunes Store."));
        return;
    }
    [self pm_ptc_sk_productsRequestStartWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_sk_storeProductLoadWithParameters:(NSDictionary *)parameters
                                 completionBlock:(void (^)(BOOL result, NSError *error))block {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_bool_err(block,
                                 NO,
                                 pt_compat_make_error("SKErrorDomain", @"SKErrorDomain", 5, @"Cannot connect to iTunes Store."));
        return;
    }
    [self pm_ptc_sk_storeProductLoadWithParameters:parameters completionBlock:block];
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
                                                    @"The operation couldn’t be completed.");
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

- (id)pm_ptc_un_initWithBundleIdentifier:(NSString *)bundleIdentifier __attribute__((objc_method_family(init))) {
    if (pt_compat_is_enabled()) {
        if ([NSBundle mainBundle].bundleIdentifier.length == 0) {
            return (id)[PTCompatUNUserNotificationCenter sharedInstance];
        }
        @try {
            id res = [self pm_ptc_un_initWithBundleIdentifier:bundleIdentifier];
            return res ?: (id)[PTCompatUNUserNotificationCenter sharedInstance];
        } @catch (NSException *exception) {
            (void)exception;
            return (id)[PTCompatUNUserNotificationCenter sharedInstance];
        }
    }
    return [self pm_ptc_un_initWithBundleIdentifier:bundleIdentifier];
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
                                               userInfo:@{ NSLocalizedDescriptionKey : @"Remote notifications are not supported." }];
                [(id<PTCompatServicesSelectors>)del application:app didFailToRegisterForRemoteNotificationsWithError:err];
            });
        }
        return;
    }
    [self pm_ptc_app_registerForRemoteNotifications];
}

- (BOOL)pm_ptc_app_isRegisteredForRemoteNotifications {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("aps-environment"))) {
        return NO;
    }
    return [self pm_ptc_app_isRegisteredForRemoteNotifications];
}

- (void)pm_ptc_app_openURL:(NSURL *)url
                   options:(NSDictionary *)options
         completionHandler:(void (^)(BOOL success))completion {
    @try {
        [self pm_ptc_app_openURL:url options:options completionHandler:completion];
    } @catch (NSException *exception) {
        (void)exception;
        pt_compat_async_main_bool(completion, NO);
    }
}

- (void)pm_ptc_scene_openURL:(NSURL *)url
                     options:(id)options
           completionHandler:(void (^)(BOOL success))completion {
    @try {
        [self pm_ptc_scene_openURL:url options:options completionHandler:completion];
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
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_supportsDisbursements, [self pm_ptc_pkpay_supportsDisbursements])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_supportsDisbursementsUsingNetworks:(NSArray *)supportedNetworks,
                   [self pm_ptc_pkpay_supportsDisbursementsUsingNetworks:supportedNetworks])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkpay_supportsDisbursementsUsingNetworks:(NSArray *)supportedNetworks capabilities:(NSUInteger)capabilties,
                   [self pm_ptc_pkpay_supportsDisbursementsUsingNetworks:supportedNetworks capabilities:capabilties])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePayments, [self pm_ptc_pkvc_canMakePayments])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks,
                   [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_canMakePaymentsUsingNetworks:(NSArray *)supportedNetworks capabilities:(NSUInteger)capabilties,
                   [self pm_ptc_pkvc_canMakePaymentsUsingNetworks:supportedNetworks capabilities:capabilties])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_supportsDisbursements, [self pm_ptc_pkvc_supportsDisbursements])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_supportsDisbursementsUsingNetworks:(NSArray *)supportedNetworks,
                   [self pm_ptc_pkvc_supportsDisbursementsUsingNetworks:supportedNetworks])
PT_PTC_PK_CAN_MAKE((BOOL)pm_ptc_pkvc_supportsDisbursementsUsingNetworks:(NSArray *)supportedNetworks capabilities:(NSUInteger)capabilties,
                   [self pm_ptc_pkvc_supportsDisbursementsUsingNetworks:supportedNetworks capabilities:capabilties])
#undef PT_PTC_PK_CAN_MAKE

- (id)pm_ptc_pkvc_initWithPaymentRequest:(id)request __attribute__((objc_method_family(init))) {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments"))) {
        return nil;
    }
    return [self pm_ptc_pkvc_initWithPaymentRequest:request];
}

static BOOL pt_compat_has_passkit_library_access(void) {
    return pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.in-app-payments")) ||
           pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.pass-type-identifiers")) ||
           pt_compat_has_apple_team_signing();
}

+ (BOOL)pm_ptc_pklib_isPassLibraryAvailable {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_isPassLibraryAvailable];
}

+ (BOOL)pm_ptc_pklib_isPaymentPassActivationAvailable {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_isPaymentPassActivationAvailable];
}

+ (BOOL)pm_ptc_pklib_isSecureElementPassActivationAvailable {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_isSecureElementPassActivationAvailable];
}

- (NSArray *)pm_ptc_pklib_passes {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return @[];
    }
    return [self pm_ptc_pklib_passes];
}

- (NSArray *)pm_ptc_pklib_passesOfType:(NSUInteger)passType {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return @[];
    }
    return [self pm_ptc_pklib_passesOfType:passType];
}

- (BOOL)pm_ptc_pklib_containsPass:(id)pass {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_containsPass:pass];
}

- (BOOL)pm_ptc_pklib_canAddPassOfType:(NSUInteger)passType {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_canAddPassOfType:passType];
}

- (BOOL)pm_ptc_pklib_canAddPaymentPassWithPrimaryAccountIdentifier:(NSString *)primaryAccountIdentifier {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_canAddPaymentPassWithPrimaryAccountIdentifier:primaryAccountIdentifier];
}

- (BOOL)pm_ptc_pklib_canAddSecureElementPassWithPrimaryAccountIdentifier:(NSString *)primaryAccountIdentifier {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pklib_canAddSecureElementPassWithPrimaryAccountIdentifier:primaryAccountIdentifier];
}

+ (BOOL)pm_ptc_pkaddpay_canAddPaymentPass {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pkaddpay_canAddPaymentPass];
}

+ (BOOL)pm_ptc_pkaddpasses_canAddPasses {
    if (pt_compat_is_enabled() && !pt_compat_has_passkit_library_access()) {
        return NO;
    }
    return [self pm_ptc_pkaddpasses_canAddPasses];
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

- (void)pm_ptc_neappproxy_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_neappproxy_loadFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_neappproxy_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_neappproxy_loadAllFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_netransproxy_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_err(completionHandler, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_netransproxy_loadFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_netransproxy_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_netransproxy_loadAllFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_nevpn_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        pt_compat_async_obj_err(completionHandler, nil, pt_compat_nevpn_error());
        return;
    }
    [self pm_ptc_nevpn_loadAllFromPreferencesWithCompletionHandler:completionHandler];
}

- (BOOL)pm_ptc_nevpn_conn_startVPNTunnelAndReturnError:(NSError **)error {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        if (error != NULL) {
            *error = pt_compat_nevpn_error();
        }
        return NO;
    }
    return [self pm_ptc_nevpn_conn_startVPNTunnelAndReturnError:error];
}

- (BOOL)pm_ptc_nevpn_conn_startVPNTunnelWithOptions:(NSDictionary *)options andReturnError:(NSError **)error {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        if (error != NULL) {
            *error = pt_compat_nevpn_error();
        }
        return NO;
    }
    return [self pm_ptc_nevpn_conn_startVPNTunnelWithOptions:options andReturnError:error];
}

- (void)pm_ptc_nevpn_conn_stopVPNTunnel {
    if (pt_compat_is_enabled() && !pt_compat_has_vpn_entitlement()) {
        return;
    }
    [self pm_ptc_nevpn_conn_stopVPNTunnel];
}

#define PT_NE_EXT_MGR(prefix, domainSym, fallbackDomain, errCode) \
    - (void)prefix##_loadFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) { \
            pt_compat_async_err(completionHandler, \
                                pt_compat_make_error(domainSym, fallbackDomain, errCode, @"The configuration is disabled.")); \
            return; \
        } \
        [self prefix##_loadFromPreferencesWithCompletionHandler:completionHandler]; \
    } \
    - (void)prefix##_saveToPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) { \
            pt_compat_async_err(completionHandler, \
                                pt_compat_make_error(domainSym, fallbackDomain, errCode, @"The configuration is disabled.")); \
            return; \
        } \
        [self prefix##_saveToPreferencesWithCompletionHandler:completionHandler]; \
    } \
    - (void)prefix##_removeFromPreferencesWithCompletionHandler:(void (^)(NSError *error))completionHandler { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) { \
            pt_compat_async_err(completionHandler, \
                                pt_compat_make_error(domainSym, fallbackDomain, errCode, @"The configuration is disabled.")); \
            return; \
        } \
        [self prefix##_removeFromPreferencesWithCompletionHandler:completionHandler]; \
    } \
    + (void)prefix##_loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler { \
        if (pt_compat_is_enabled() && \
            !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) { \
            pt_compat_async_obj_err(completionHandler, \
                                    nil, \
                                    pt_compat_make_error(domainSym, fallbackDomain, errCode, @"The configuration is disabled.")); \
            return; \
        } \
        [self prefix##_loadAllFromPreferencesWithCompletionHandler:completionHandler]; \
    }

PT_NE_EXT_MGR(pm_ptc_nefilter, "NEFilterErrorDomain", @"NEFilterErrorDomain", 2)
PT_NE_EXT_MGR(pm_ptc_nednsproxy, "NEDNSProxyErrorDomain", @"NEDNSProxyErrorDomain", 2)
PT_NE_EXT_MGR(pm_ptc_nednsset, "NEDNSSettingsErrorDomain", @"NEDNSSettingsErrorDomain", 2)
PT_NE_EXT_MGR(pm_ptc_neapppush, "NEAppPushErrorDomain", @"NEAppPushErrorDomain", 2)
PT_NE_EXT_MGR(pm_ptc_nerelay, "NERelayErrorDomain", @"NERelayErrorDomain", 2)
#undef PT_NE_EXT_MGR

+ (void)pm_ptc_nerelay_loadAllManagersFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_obj_err(completionHandler,
                                nil,
                                pt_compat_make_error("NERelayErrorDomain", @"NERelayErrorDomain", 2, @"The configuration is disabled."));
        return;
    }
    [self pm_ptc_nerelay_loadAllManagersFromPreferencesWithCompletionHandler:completionHandler];
}

+ (void)pm_ptc_nefilter_loadMyFiltersFromPreferencesWithCompletionHandler:(void (^)(NSArray *managers, NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_array_entitlement(CFSTR("com.apple.developer.networking.networkextension"))) {
        pt_compat_async_obj_err(completionHandler,
                                nil,
                                pt_compat_make_error("NEFilterErrorDomain", @"NEFilterErrorDomain", 2, @"The configuration is disabled."));
        return;
    }
    [self pm_ptc_nefilter_loadMyFiltersFromPreferencesWithCompletionHandler:completionHandler];
}

- (void)pm_ptc_nehc_applyConfiguration:(id)configuration completionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        pt_compat_async_err(completionHandler,
                            pt_compat_make_error("NEHotspotConfigurationErrorDomain",
                                                 @"NEHotspotConfigurationErrorDomain",
                                                 17 /* NEHotspotConfigurationErrorSystemDenied */,
                                                 @"Unable to configure hotspot."));
        return;
    }
    [self pm_ptc_nehc_applyConfiguration:configuration completionHandler:completionHandler];
}

- (void)pm_ptc_nehc_removeConfigurationForSSID:(NSString *)ssid {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        return;
    }
    [self pm_ptc_nehc_removeConfigurationForSSID:ssid];
}

- (void)pm_ptc_nehc_removeConfigurationForHS20DomainName:(NSString *)domainName {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        return;
    }
    [self pm_ptc_nehc_removeConfigurationForHS20DomainName:domainName];
}

- (void)pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:(void (^)(NSArray *ssids))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotConfiguration"))) {
        pt_compat_async_obj(completionHandler, @[]);
        return;
    }
    [self pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:completionHandler];
}

+ (BOOL)pm_ptc_neh_registerWithOptions:(NSDictionary *)options
                                 queue:(dispatch_queue_t)queue
                               handler:(id)handler {
    (void)options;
    (void)queue;
    (void)handler;
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotHelper"))) {
        return NO;
    }
    return [self pm_ptc_neh_registerWithOptions:options queue:queue handler:handler];
}

+ (NSArray *)pm_ptc_neh_supportedNetworkInterfaces {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.networking.HotspotHelper"))) {
        return @[];
    }
    return [self pm_ptc_neh_supportedNetworkInterfaces];
}

#pragma mark - HomeKit, CoreNFC & CallKit

- (NSInteger)pm_ptc_hm_authorizationStatus {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        return 0; // HMHomeManagerAuthorizationStatusDetermined? 0=NotDetermined
    }
    return [self pm_ptc_hm_authorizationStatus];
}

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
                                                     @"Insufficient privileges."));
        return;
    }
    [self pm_ptc_hm_addHomeWithName:homeName completionHandler:completion];
}

- (void)pm_ptc_hm_removeHome:(id)home completionHandler:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        pt_compat_async_err(completion,
                            pt_compat_make_error("HMErrorDomain",
                                                 @"HMErrorDomain",
                                                 17 /* HMErrorCodeInsufficientPrivileges */,
                                                 @"Insufficient privileges."));
        return;
    }
    [self pm_ptc_hm_removeHome:home completionHandler:completion];
}

- (void)pm_ptc_hm_updatePrimaryHome:(id)home completionHandler:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.homekit"))) {
        pt_compat_async_err(completion,
                            pt_compat_make_error("HMErrorDomain",
                                                 @"HMErrorDomain",
                                                 17 /* HMErrorCodeInsufficientPrivileges */,
                                                 @"Insufficient privileges."));
        return;
    }
    [self pm_ptc_hm_updatePrimaryHome:home completionHandler:completion];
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
PT_PTC_NFC_AVAIL(pm_ptc_nfc_vasReadingAvailable)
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
            Class tagCls = objc_getClass("NFCTagReaderSession");
            BOOL isTagSession = (tagCls != Nil && [self isKindOfClass:tagCls]);
            SEL cbSel = isTagSession
                ? @selector(tagReaderSession:didInvalidateWithError:)
                : @selector(readerSession:didInvalidateWithError:);
            if ([del respondsToSelector:cbSel]) {
                dispatch_async(targetQ, ^{
                    NSError *err = pt_compat_make_error("NFCErrorDomain",
                                                        @"NFCErrorDomain",
                                                        1 /* NFCReaderErrorUnsupportedFeature */,
                                                        @"NFC is not supported on this device.");
                    if (isTagSession) {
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
                                                 @"The operation couldn’t be completed."));
        return;
    }
    [self pm_ptc_cx_reportNewIncomingCallWithUUID:UUID update:update completion:completion];
}

+ (void)pm_ptc_cx_reportNewIncomingVoIPPushPayload:(NSDictionary *)dictionaryPayload
                                        completion:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_err(completion,
                            pt_compat_make_error("CXErrorDomainIncomingCall",
                                                 @"com.apple.CallKit.error.incomingcall",
                                                 1 /* CXErrorCodeIncomingCallErrorUnentitled */,
                                                 @"The operation couldn’t be completed."));
        return;
    }
    [self pm_ptc_cx_reportNewIncomingVoIPPushPayload:dictionaryPayload completion:completion];
}

#define PT_PTC_CX_TX(sigDecl, callExpr) \
    - sigDecl completion:(void (^)(NSError *error))completion { \
        if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) { \
            pt_compat_async_err(completion, \
                                pt_compat_make_error("CXErrorDomainRequestTransaction", \
                                                     @"com.apple.CallKit.error.requesttransaction", \
                                                     1, \
                                                     @"The operation couldn’t be completed.")); \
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

- (void)pm_ptc_cx_reloadExtensionWithIdentifier:(NSString *)identifier
                              completionHandler:(void (^)(NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_err(completion,
                            pt_compat_make_error("CXErrorDomainCallDirectoryManager",
                                                 @"com.apple.CallKit.error.calldirectorymanager",
                                                 1,
                                                 @"The operation couldn’t be completed."));
        return;
    }
    [self pm_ptc_cx_reloadExtensionWithIdentifier:identifier completionHandler:completion];
}

- (void)pm_ptc_cx_getEnabledStatusForExtensionWithIdentifier:(NSString *)identifier
                                           completionHandler:(void (^)(NSInteger enabledStatus, NSError *error))completion {
    if (pt_compat_is_enabled() && !pt_compat_has_apple_team_signing()) {
        pt_compat_async_int_err(completion,
                                0 /* CXCallDirectoryEnabledStatusUnknown */,
                                pt_compat_make_error("CXErrorDomainCallDirectoryManager",
                                                     @"com.apple.CallKit.error.calldirectorymanager",
                                                     1,
                                                     @"The operation couldn’t be completed."));
        return;
    }
    [self pm_ptc_cx_getEnabledStatusForExtensionWithIdentifier:identifier completionHandler:completion];
}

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
PT_PTC_FO_METHOD((void)pm_ptc_fo_revokeAuthorizationForDeletionForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_revokeAuthorizationForDeletionForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
PT_PTC_FO_METHOD((void)pm_ptc_fo_silentlyResetAuthorizationForRecordIdentifier:(id)recordIdentifier,
                 [self pm_ptc_fo_silentlyResetAuthorizationForRecordIdentifier:recordIdentifier completionHandler:completionHandler])
- (void)pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        pt_compat_dispatch_fo_unavailable(completionHandler);
        return;
    }
    [self pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:completionHandler];
}
#undef PT_PTC_FO_METHOD

- (NSArray *)pm_ptc_fo_authorizationRecords {
    if (pt_compat_is_enabled() &&
        !pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.family-controls"))) {
        return @[];
    }
    return [self pm_ptc_fo_authorizationRecords];
}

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
                  @"Live Activities are not enabled.",
                  [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled forBundleId:bundleId error:error])
PT_PTC_AC_SET_ERR(pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:(BOOL)enabled for:(NSString *)bundleId source:(NSInteger)source,
                  @"Live Activities are not enabled.",
                  [self pm_ptc_ac_swiftAuthSetActivitiesWithEnabled:enabled for:bundleId source:source error:error])
PT_PTC_AC_SET_ERR(pm_ptc_ac_swiftAuthSetFrequentPushesWithEnabled:(BOOL)enabled for:(NSString *)bundleId,
                  @"Live Activities are not enabled.",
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

+ (void)pm_ptc_att_requestTrackingAuthorizationPreferringExpandedInterface:(BOOL)expanded
                                             additionalInformationAction:(id)action
                                                       completionHandler:(void (^)(NSUInteger status))completion {
    (void)expanded;
    (void)action;
    if (pt_compat_is_enabled()) {
        if (completion != nil) {
            void (^blk)(NSUInteger) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                blk(2 /* ATTrackingManagerAuthorizationStatusDenied */);
            });
        }
        return;
    }
    [self pm_ptc_att_requestTrackingAuthorizationPreferringExpandedInterface:expanded
                                                 additionalInformationAction:action
                                                           completionHandler:completion];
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
        PS_HOOK_SPEC_INST("loadFriends:", "pm_ptc_gk_loadFriends:"),
        PS_HOOK_SPEC_INST("loadFriendsWithIdentifiers:completionHandler:", "pm_ptc_gk_loadFriendsWithIdentifiers:completionHandler:"),
        PS_HOOK_SPEC_INST("loadRecentPlayersWithCompletionHandler:", "pm_ptc_gk_loadRecentPlayersWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("loadChallengableFriendsWithCompletionHandler:", "pm_ptc_gk_loadChallengableFriendsWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("authenticateWithCompletionHandler:", "pm_ptc_gk_authenticateWithCompletionHandler:"),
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
        PS_HOOK_SPEC_INST("finishTransaction:", "pm_ptc_sk_finishTransaction:"),
        PS_HOOK_SPEC_INST("finishTransaction:completionHandler:", "pm_ptc_sk_finishTransaction:completionHandler:"),
        PS_HOOK_SPEC_INST("restoreCompletedTransactions", "pm_ptc_sk_restoreCompletedTransactions"),
        PS_HOOK_SPEC_INST("restoreCompletedTransactionsWithApplicationUsername:", "pm_ptc_sk_restoreCompletedTransactionsWithApplicationUsername:"),
        PS_HOOK_SPEC_INST("presentCodeRedemptionSheet", "pm_ptc_sk_presentCodeRedemptionSheet"),
    };
    static const ps_dynamic_hook_spec_t kUIVCSpecs[] = {
        PS_HOOK_SPEC_INST("presentViewController:animated:completion:", "pm_ptc_uivc_presentViewController:animated:completion:"),
    };
    static const ps_dynamic_hook_spec_t kSFSafariSpecs[] = {
        PS_HOOK_SPEC_INST("initWithURL:configuration:", "pm_ptc_sfvc_initWithURL:configuration:"),
        PS_HOOK_SPEC_INST("initWithURL:entersReaderIfAvailable:", "pm_ptc_sfvc_initWithURL:entersReaderIfAvailable:"),
        PS_HOOK_SPEC_INST("initWithURL:", "pm_ptc_sfvc_initWithURL:"),
        PS_HOOK_SPEC_CLS("prewarmConnectionsToURLs:", "pm_ptc_sfvc_prewarmConnectionsToURLs:"),
    };
    static const char *const kSFSafariHidden[] = { "PTCompatSafariViewController" };
    static const ps_dynamic_hook_spec_t kASWebAuthSpecs[] = {
        PS_HOOK_SPEC_INST("initWithURL:callbackURLScheme:completionHandler:", "pm_ptc_aswa_initWithURL:callbackURLScheme:completionHandler:"),
        PS_HOOK_SPEC_INST("initWithURL:callback:completionHandler:", "pm_ptc_aswa_initWithURL:callback:completionHandler:"),
        PS_HOOK_SPEC_INST("setPrefersEphemeralWebBrowserSession:", "pm_ptc_aswa_setPrefersEphemeralWebBrowserSession:"),
        PS_HOOK_SPEC_INST("canStart", "pm_ptc_aswa_canStart"),
        PS_HOOK_SPEC_INST("start", "pm_ptc_aswa_start"),
    };
    static const char *const kASWebAuthHidden[] = { "PTCompatASWebAuthPresentationProvider" };
    static const ps_dynamic_hook_spec_t kSKReceiptSpecs[] = {
        PS_HOOK_SPEC_INST("start", "pm_ptc_sk_receiptRefreshStart"),
        PS_HOOK_SPEC_INST("_start", "pm_ptc_sk_receiptRefreshPrivateStart"),
        PS_HOOK_SPEC_INST("_startWithCompletionHandler:", "pm_ptc_sk_receiptRefreshStartWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kUNSpecs[] = {
        PS_HOOK_SPEC_CLS("currentNotificationCenter", "pm_ptc_un_currentNotificationCenter"),
        PS_HOOK_SPEC_INST("initWithBundleIdentifier:", "pm_ptc_un_initWithBundleIdentifier:"),
    };
    static const char *const kUNHidden[] = { "PTCompatUNUserNotificationCenter", "PTCompatUNNotificationSettings" };
    static const ps_dynamic_hook_spec_t kUIAppSpecs[] = {
        PS_HOOK_SPEC_INST("registerForRemoteNotifications", "pm_ptc_app_registerForRemoteNotifications"),
        PS_HOOK_SPEC_INST("isRegisteredForRemoteNotifications", "pm_ptc_app_isRegisteredForRemoteNotifications"),
        PS_HOOK_SPEC_INST("openURL:options:completionHandler:", "pm_ptc_app_openURL:options:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kUISceneSpecs[] = {
        PS_HOOK_SPEC_INST("openURL:options:completionHandler:", "pm_ptc_scene_openURL:options:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kPKPaySpecs[] = {
        PS_HOOK_SPEC_CLS("canMakePayments", "pm_ptc_pkpay_canMakePayments"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:", "pm_ptc_pkpay_canMakePaymentsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:capabilities:", "pm_ptc_pkpay_canMakePaymentsUsingNetworks:capabilities:"),
        PS_HOOK_SPEC_CLS("supportsDisbursements", "pm_ptc_pkpay_supportsDisbursements"),
        PS_HOOK_SPEC_CLS("supportsDisbursementsUsingNetworks:", "pm_ptc_pkpay_supportsDisbursementsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("supportsDisbursementsUsingNetworks:capabilities:", "pm_ptc_pkpay_supportsDisbursementsUsingNetworks:capabilities:"),
        PS_HOOK_SPEC_INST("presentWithCompletion:", "pm_ptc_pkpay_presentWithCompletion:"),
    };
    static const ps_dynamic_hook_spec_t kPKVCSpecs[] = {
        PS_HOOK_SPEC_CLS("canMakePayments", "pm_ptc_pkvc_canMakePayments"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:", "pm_ptc_pkvc_canMakePaymentsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("canMakePaymentsUsingNetworks:capabilities:", "pm_ptc_pkvc_canMakePaymentsUsingNetworks:capabilities:"),
        PS_HOOK_SPEC_CLS("supportsDisbursements", "pm_ptc_pkvc_supportsDisbursements"),
        PS_HOOK_SPEC_CLS("supportsDisbursementsUsingNetworks:", "pm_ptc_pkvc_supportsDisbursementsUsingNetworks:"),
        PS_HOOK_SPEC_CLS("supportsDisbursementsUsingNetworks:capabilities:", "pm_ptc_pkvc_supportsDisbursementsUsingNetworks:capabilities:"),
        PS_HOOK_SPEC_INST("initWithPaymentRequest:", "pm_ptc_pkvc_initWithPaymentRequest:"),
    };
    static const ps_dynamic_hook_spec_t kPKLibSpecs[] = {
        PS_HOOK_SPEC_CLS("isPassLibraryAvailable", "pm_ptc_pklib_isPassLibraryAvailable"),
        PS_HOOK_SPEC_CLS("isPaymentPassActivationAvailable", "pm_ptc_pklib_isPaymentPassActivationAvailable"),
        PS_HOOK_SPEC_CLS("isSecureElementPassActivationAvailable", "pm_ptc_pklib_isSecureElementPassActivationAvailable"),
        PS_HOOK_SPEC_INST("passes", "pm_ptc_pklib_passes"),
        PS_HOOK_SPEC_INST("passesOfType:", "pm_ptc_pklib_passesOfType:"),
        PS_HOOK_SPEC_INST("containsPass:", "pm_ptc_pklib_containsPass:"),
        PS_HOOK_SPEC_INST("canAddPassOfType:", "pm_ptc_pklib_canAddPassOfType:"),
        PS_HOOK_SPEC_INST("canAddPaymentPassWithPrimaryAccountIdentifier:", "pm_ptc_pklib_canAddPaymentPassWithPrimaryAccountIdentifier:"),
        PS_HOOK_SPEC_INST("canAddSecureElementPassWithPrimaryAccountIdentifier:", "pm_ptc_pklib_canAddSecureElementPassWithPrimaryAccountIdentifier:"),
    };
    static const ps_dynamic_hook_spec_t kPKAddPaySpecs[] = {
        PS_HOOK_SPEC_CLS("canAddPaymentPass", "pm_ptc_pkaddpay_canAddPaymentPass"),
    };
    static const ps_dynamic_hook_spec_t kPKAddPassesSpecs[] = {
        PS_HOOK_SPEC_CLS("canAddPasses", "pm_ptc_pkaddpasses_canAddPasses"),
    };
    static const ps_dynamic_hook_spec_t kNEVPNSpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_nevpn_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nevpn_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nevpn_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nevpn_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEVPNConnSpecs[] = {
        PS_HOOK_SPEC_INST("startVPNTunnelAndReturnError:", "pm_ptc_nevpn_conn_startVPNTunnelAndReturnError:"),
        PS_HOOK_SPEC_INST("startVPNTunnelWithOptions:andReturnError:", "pm_ptc_nevpn_conn_startVPNTunnelWithOptions:andReturnError:"),
        PS_HOOK_SPEC_INST("stopVPNTunnel", "pm_ptc_nevpn_conn_stopVPNTunnel"),
    };
    static const ps_dynamic_hook_spec_t kNETunSpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_netun_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_OWN_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_netun_loadFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEAppProxySpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_neappproxy_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_OWN_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_neappproxy_loadFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNETransProxySpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_netransproxy_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_OWN_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_netransproxy_loadFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEFilterSpecs[] = {
        PS_HOOK_SPEC_CLS("loadMyFiltersFromPreferencesWithCompletionHandler:", "pm_ptc_nefilter_loadMyFiltersFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nefilter_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nefilter_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nefilter_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEDNSProxySpecs[] = {
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nednsproxy_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nednsproxy_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nednsproxy_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEDNSSetSpecs[] = {
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nednsset_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nednsset_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nednsset_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEAppPushSpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllFromPreferencesWithCompletionHandler:", "pm_ptc_neapppush_loadAllFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_neapppush_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_neapppush_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_neapppush_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNERelaySpecs[] = {
        PS_HOOK_SPEC_CLS("loadAllManagersFromPreferencesWithCompletionHandler:", "pm_ptc_nerelay_loadAllManagersFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("loadFromPreferencesWithCompletionHandler:", "pm_ptc_nerelay_loadFromPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("saveToPreferencesWithCompletionHandler:", "pm_ptc_nerelay_saveToPreferencesWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("removeFromPreferencesWithCompletionHandler:", "pm_ptc_nerelay_removeFromPreferencesWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEHotSpecs[] = {
        PS_HOOK_SPEC_INST("applyConfiguration:completionHandler:", "pm_ptc_nehc_applyConfiguration:completionHandler:"),
        PS_HOOK_SPEC_INST("removeConfigurationForSSID:", "pm_ptc_nehc_removeConfigurationForSSID:"),
        PS_HOOK_SPEC_INST("removeConfigurationForHS20DomainName:", "pm_ptc_nehc_removeConfigurationForHS20DomainName:"),
        PS_HOOK_SPEC_INST("getConfiguredSSIDsWithCompletionHandler:", "pm_ptc_nehc_getConfiguredSSIDsWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNEHotHelperSpecs[] = {
        PS_HOOK_SPEC_CLS("registerWithOptions:queue:handler:", "pm_ptc_neh_registerWithOptions:queue:handler:"),
        PS_HOOK_SPEC_CLS("supportedNetworkInterfaces", "pm_ptc_neh_supportedNetworkInterfaces"),
    };
    static const ps_dynamic_hook_spec_t kHMSpecs[] = {
        PS_HOOK_SPEC_INST("authorizationStatus", "pm_ptc_hm_authorizationStatus"),
        PS_HOOK_SPEC_INST("homes", "pm_ptc_hm_homes"),
        PS_HOOK_SPEC_INST("primaryHome", "pm_ptc_hm_primaryHome"),
        PS_HOOK_SPEC_INST("addHomeWithName:completionHandler:", "pm_ptc_hm_addHomeWithName:completionHandler:"),
        PS_HOOK_SPEC_INST("removeHome:completionHandler:", "pm_ptc_hm_removeHome:completionHandler:"),
        PS_HOOK_SPEC_INST("updatePrimaryHome:completionHandler:", "pm_ptc_hm_updatePrimaryHome:completionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kNFCNdefSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_ndefReadingAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNFCTagSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_tagReadingAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNFCVasSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_vasReadingAvailable"),
    };
    static const ps_dynamic_hook_spec_t kNFCBaseSpecs[] = {
        PS_HOOK_SPEC_CLS("readingAvailable", "pm_ptc_nfc_readerReadingAvailable"),
        PS_HOOK_SPEC_INST("beginSession", "pm_ptc_nfc_beginSession"),
    };
    static const ps_dynamic_hook_spec_t kCXProvSpecs[] = {
        PS_HOOK_SPEC_CLS("reportNewIncomingVoIPPushPayload:completion:", "pm_ptc_cx_reportNewIncomingVoIPPushPayload:completion:"),
        PS_HOOK_SPEC_INST("reportNewIncomingCallWithUUID:update:completion:", "pm_ptc_cx_reportNewIncomingCallWithUUID:update:completion:"),
    };
    static const ps_dynamic_hook_spec_t kCXCtrlSpecs[] = {
        PS_HOOK_SPEC_INST("requestTransaction:completion:", "pm_ptc_cx_requestTransaction:completion:"),
        PS_HOOK_SPEC_INST("requestTransactionWithActions:completion:", "pm_ptc_cx_requestTransactionWithActions:completion:"),
        PS_HOOK_SPEC_INST("requestTransactionWithAction:completion:", "pm_ptc_cx_requestTransactionWithAction:completion:"),
    };
    static const ps_dynamic_hook_spec_t kCXDirSpecs[] = {
        PS_HOOK_SPEC_INST("reloadExtensionWithIdentifier:completionHandler:", "pm_ptc_cx_reloadExtensionWithIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("getEnabledStatusForExtensionWithIdentifier:completionHandler:", "pm_ptc_cx_getEnabledStatusForExtensionWithIdentifier:completionHandler:"),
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
        PS_HOOK_SPEC_INST("revokeAuthorizationForDeletionForRecordIdentifier:completionHandler:", "pm_ptc_fo_revokeAuthorizationForDeletionForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("silentlyResetAuthorizationForRecordIdentifier:completionHandler:", "pm_ptc_fo_silentlyResetAuthorizationForRecordIdentifier:completionHandler:"),
        PS_HOOK_SPEC_INST("revokeInternalAuthorizationWithCompletionHandler:", "pm_ptc_fo_revokeInternalAuthorizationWithCompletionHandler:"),
        PS_HOOK_SPEC_INST("authorizationRecords", "pm_ptc_fo_authorizationRecords"),
    };
    static const ps_dynamic_hook_spec_t kIDFASpecs[] = {
        PS_HOOK_SPEC_INST("isAdvertisingTrackingEnabled", "pm_ptc_as_isAdvertisingTrackingEnabled"),
        PS_HOOK_SPEC_INST("advertisingIdentifier", "pm_ptc_as_advertisingIdentifier"),
    };
    static const ps_dynamic_hook_spec_t kATTSpecs[] = {
        PS_HOOK_SPEC_CLS("requestTrackingAuthorizationWithCompletionHandler:", "pm_ptc_att_requestTrackingAuthorizationWithCompletionHandler:"),
        PS_HOOK_SPEC_CLS("requestTrackingAuthorizationPreferringExpandedInterface:additionalInformationAction:completionHandler:", "pm_ptc_att_requestTrackingAuthorizationPreferringExpandedInterface:additionalInformationAction:completionHandler:"),
        PS_HOOK_SPEC_CLS("trackingAuthorizationStatus", "pm_ptc_att_trackingAuthorizationStatus"),
    };
    static const ps_dynamic_hook_spec_t kSK2DelSpecs[] = {
        PS_HOOK_SPEC_INST("handlePaymentSheetRequest:replyBlock:", "pm_ptc_sk2_delegateHandlePaymentSheetRequest:replyBlock:"),
        PS_HOOK_SPEC_INST("handleEngagementRequest:replyBlock:", "pm_ptc_sk2_delegateHandleEngagementRequest:replyBlock:"),
        PS_HOOK_SPEC_INST("shouldContinueTransactionWithNewStorefront:replyBlock:", "pm_ptc_sk2_delegateShouldContinueTransactionWithNewStorefront:replyBlock:"),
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
        PS_HOOK_SPEC_INST("_startWithCompletionHandler:", "pm_ptc_sk_productsRequestStartWithCompletionHandler:"),
    };
    static const ps_dynamic_hook_spec_t kSKProdVCSpecs[] = {
        PS_HOOK_SPEC_INST("loadProductWithParameters:completionBlock:", "pm_ptc_sk_storeProductLoadWithParameters:completionBlock:"),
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
        PS_HOOK_GROUP_HIDDEN("SFSafariViewController", kSFSafariSpecs, kSFSafariHidden),
        PS_HOOK_GROUP_HIDDEN("ASWebAuthenticationSession", kASWebAuthSpecs, kASWebAuthHidden),
        PS_HOOK_GROUP("SKReceiptRefreshRequest", kSKReceiptSpecs),
        PS_HOOK_GROUP_HIDDEN("UNUserNotificationCenter", kUNSpecs, kUNHidden),
        PS_HOOK_GROUP("UIApplication", kUIAppSpecs),
        PS_HOOK_GROUP("UIScene", kUISceneSpecs),
        PS_HOOK_GROUP("PKPaymentAuthorizationController", kPKPaySpecs),
        PS_HOOK_GROUP("PKPaymentAuthorizationViewController", kPKVCSpecs),
        PS_HOOK_GROUP("PKPassLibrary", kPKLibSpecs),
        PS_HOOK_GROUP("PKAddPaymentPassViewController", kPKAddPaySpecs),
        PS_HOOK_GROUP("PKAddPassesViewController", kPKAddPassesSpecs),
        PS_HOOK_GROUP("NEVPNManager", kNEVPNSpecs),
        PS_HOOK_GROUP("NEVPNConnection", kNEVPNConnSpecs),
        PS_HOOK_GROUP("NETunnelProviderManager", kNETunSpecs),
        PS_HOOK_GROUP("NEAppProxyProviderManager", kNEAppProxySpecs),
        PS_HOOK_GROUP("NETransparentProxyManager", kNETransProxySpecs),
        PS_HOOK_GROUP("NEFilterManager", kNEFilterSpecs),
        PS_HOOK_GROUP("NEDNSProxyManager", kNEDNSProxySpecs),
        PS_HOOK_GROUP("NEDNSSettingsManager", kNEDNSSetSpecs),
        PS_HOOK_GROUP("NEAppPushManager", kNEAppPushSpecs),
        PS_HOOK_GROUP("NERelayManager", kNERelaySpecs),
        PS_HOOK_GROUP("NEHotspotConfigurationManager", kNEHotSpecs),
        PS_HOOK_GROUP("NEHotspotHelper", kNEHotHelperSpecs),
        PS_HOOK_GROUP("HMHomeManager", kHMSpecs),
        PS_HOOK_GROUP("NFCNDEFReaderSession", kNFCNdefSpecs),
        PS_HOOK_GROUP("NFCTagReaderSession", kNFCTagSpecs),
        PS_HOOK_GROUP("NFCVASReaderSession", kNFCVasSpecs),
        PS_HOOK_GROUP("NFCReaderSession", kNFCBaseSpecs),
        PS_HOOK_GROUP("CXProvider", kCXProvSpecs),
        PS_HOOK_GROUP("CXCallController", kCXCtrlSpecs),
        PS_HOOK_GROUP("CXCallDirectoryManager", kCXDirSpecs),
        PS_HOOK_GROUP("CHSTimelineController", kCHSSpecs),
        PS_HOOK_GROUP("FOAuthorizationCenter", kFOSpecs),
        PS_HOOK_GROUP("ASIdentifierManager", kIDFASpecs),
        PS_HOOK_GROUP("ATTrackingManager", kATTSpecs),
        PS_HOOK_GROUP("StoreKit.StoreKitPaymentDelegate", kSK2DelSpecs),
        PS_HOOK_GROUP("SKUIPaymentSheetController", kSK2SheetSpecs),
        PS_HOOK_GROUP("StorePaymentSheetMacHelper", kSK2HelperSpecs),
        PS_HOOK_GROUP("SKProductsRequest", kSKProdSpecs),
        PS_HOOK_GROUP("SKStoreProductViewController", kSKProdVCSpecs),
        PS_HOOK_GROUP("SKStoreReviewController", kSKReviewSpecs),
        PS_HOOK_GROUP("SKOverlay", kSKOverlaySpecs),
        PS_HOOK_GROUP("ACActivityAuthorization", kACAuthSpecs),
        PS_HOOK_GROUP("_TtC11ActivityKit21ActivityAuthorization", kACSwiftAuthSpecs),
        PS_HOOK_GROUP("ACActivityCenter", kACCenterSpecs),
        PS_HOOK_GROUP("_TtC11ActivityKit24ActivityCenterObjcBridge", kACSwiftCenterSpecs),
    };
    ps_install_dynamic_hook_groups(s_groups, PS_ARRAY_COUNT(s_groups));
}
