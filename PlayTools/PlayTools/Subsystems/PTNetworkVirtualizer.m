//
//  PTNetworkVirtualizer.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTSystemSpooferInternal.h"
#include <arpa/inet.h>
#include <stdarg.h>

@interface NSURLSessionConfiguration (PlayShadowHTTPHeadersSwizzleDecls)
- (NSDictionary *)pm_ps_HTTPAdditionalHeaders;
- (void)pm_ps_setHTTPAdditionalHeaders:(NSDictionary *)headers;
@end

static BOOL ps_nw_is_app_caller(const void *caller);
static void ps_install_nw_description_hooks(void);
static void ps_install_nehotspot_hooks_if_loaded(void);

static const char s_ptProxyInjectedTagKey = 0;
static const char kPSInjectedDefaultUAKey = 0;

typedef struct {
    const char *origName;
    const char *swizzledName;
    BOOL isClass;
    BOOL checkExists;
} pt_net_swizzle_spec_t;

static void ps_apply_net_swizzles(Class cls, const pt_net_swizzle_spec_t *specs, size_t count) {
    if (cls == Nil) {
        return;
    }
    for (size_t i = 0; i < count; i++) {
        SEL orig = sel_registerName(specs[i].origName);
        SEL swizzled = sel_registerName(specs[i].swizzledName);
        if (specs[i].checkExists) {
            BOOL ok = specs[i].isClass
                ? [cls respondsToSelector:orig]
                : [cls instancesRespondToSelector:orig];
            if (!ok) {
                continue;
            }
        }
        if (specs[i].isClass) {
            ps_swizzle_class_method(cls, orig, swizzled);
        } else {
            ps_swizzle_instance_method(cls, orig, swizzled);
        }
    }
}

static void ps_swizzle_cfg_instance_methods_if_needed(Class concreteCfgCls) {
    if (concreteCfgCls == Nil) {
        return;
    }
    static os_unfair_lock s_cfgSwizzleLock = OS_UNFAIR_LOCK_INIT;
    static CFMutableSetRef s_swizzledCfgClasses = NULL;
    os_unfair_lock_lock(&s_cfgSwizzleLock);
    if (s_swizzledCfgClasses == NULL) {
        s_swizzledCfgClasses = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    }
    BOOL alreadyDone = (s_swizzledCfgClasses != NULL &&
                        CFSetContainsValue(s_swizzledCfgClasses, (__bridge const void *)concreteCfgCls));
    if (!alreadyDone && s_swizzledCfgClasses != NULL) {
        CFSetAddValue(s_swizzledCfgClasses, (__bridge const void *)concreteCfgCls);
    }
    os_unfair_lock_unlock(&s_cfgSwizzleLock);
    if (!alreadyDone) {
        static const pt_net_swizzle_spec_t kCfgSwizzles[] = {
            { "setProtocolClasses:", "pm_setProtocolClasses:", NO, NO },
            { "protocolClasses", "pm_ps_protocolClasses", NO, NO },
            { "connectionProxyDictionary", "pm_ps_connectionProxyDictionary", NO, NO },
            { "setConnectionProxyDictionary:", "pm_ps_setConnectionProxyDictionary:", NO, YES },
            { "HTTPAdditionalHeaders", "pm_ps_HTTPAdditionalHeaders", NO, NO },
            { "setHTTPAdditionalHeaders:", "pm_ps_setHTTPAdditionalHeaders:", NO, NO },
            { "copyWithZone:", "pm_ps_cfg_copyWithZone:", NO, NO },
        };
        ps_apply_net_swizzles(concreteCfgCls, kCfgSwizzles, sizeof(kCfgSwizzles) / sizeof(kCfgSwizzles[0]));
    }
}

static BOOL ps_proxy_dict_entry_matches(NSDictionary *dict,
                                        NSString *enableKey,
                                        NSString *hostKey,
                                        NSString *portKey,
                                        NSString *expectedHost,
                                        NSInteger expectedPort) {
    id en = dict[enableKey];
    id host = dict[hostKey];
    if (![en respondsToSelector:@selector(boolValue)] || ![en boolValue] ||
        ![host isKindOfClass:[NSString class]] || [(NSString *)host length] == 0) {
        return NO;
    }
    if (expectedHost != nil && ![(NSString *)host isEqualToString:expectedHost]) {
        return NO;
    }
    if (portKey == nil) {
        return YES;
    }
    id port = dict[portKey];
    if (![port respondsToSelector:@selector(integerValue)]) {
        return NO;
    }
    NSInteger p = [port integerValue];
    return (expectedPort > 0) ? (p == expectedPort) : (p > 0);
}

static BOOL ps_dict_has_active_proxy(NSDictionary *dict) {
    if (dict.count == 0) {
        return NO;
    }
    return ps_proxy_dict_entry_matches(dict, @"HTTPEnable", @"HTTPProxy", @"HTTPPort", nil, 0) ||
           ps_proxy_dict_entry_matches(dict, @"HTTPSEnable", @"HTTPSProxy", @"HTTPSPort", nil, 0) ||
           ps_proxy_dict_entry_matches(dict, @"SOCKSEnable", @"SOCKSProxy", @"SOCKSPort", nil, 0) ||
           ps_proxy_dict_entry_matches(dict, @"ProxyAutoConfigEnable", @"ProxyAutoConfigURLString", nil, nil, 0);
}

static BOOL ps_proxy_dict_matches_snapshot(NSDictionary *dict, PSNetworkRuleSnapshot *snap) {
    if (dict.count == 0 || snap == nil || snap.proxyHost.length == 0 || snap.proxyPort <= 0) {
        return NO;
    }
    if (snap.proxyIsSOCKS5) {
        return ps_proxy_dict_entry_matches(dict, @"SOCKSEnable", @"SOCKSProxy", @"SOCKSPort",
                                           snap.proxyHost, snap.proxyPort);
    }
    return ps_proxy_dict_entry_matches(dict, @"HTTPEnable", @"HTTPProxy", @"HTTPPort",
                                       snap.proxyHost, snap.proxyPort) ||
           ps_proxy_dict_entry_matches(dict, @"HTTPSEnable", @"HTTPSProxy", @"HTTPSPort",
                                       snap.proxyHost, snap.proxyPort);
}

static BOOL ps_has_active_rules(PSNetworkRuleSnapshot *snap) {
    return (snap != nil && snap.enabled &&
            (snap.hostRuleCount > 0 || snap.urlRuleCount > 0 || snap.regexRuleCount > 0));
}

static BOOL ps_config_has_background_identifier(id config) {
    if ([config respondsToSelector:@selector(identifier)]) {
        NSString *ident = ((NSString *(*)(id, SEL))objc_msgSend)(config, @selector(identifier));
        return ([ident isKindOfClass:[NSString class]] && ident.length > 0);
    }
    return NO;
}

static NSData *ps_permissive_ats_context_data(void) {
    static NSData *s_atsData = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_atsData = [NSPropertyListSerialization dataWithPropertyList:@{ @"NSAllowsArbitraryLoads": @YES }
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0
                                                                error:nil];
    });
    return s_atsData;
}

static void ps_inject_proxy_into_config(NSURLSessionConfiguration *config) {
    if (config == nil || [PTSafeMode isActive]) return;
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (snap == nil) return;
    if (snap.activeProxyDictionary.count > 0 && !ps_dict_has_active_proxy(config.connectionProxyDictionary)) {
        config.connectionProxyDictionary = snap.activeProxyDictionary;
        objc_setAssociatedObject(config, &s_ptProxyInjectedTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (snap.customCertificates.count > 0) {
        SEL atsSel = NSSelectorFromString(@"set_atsContext:");
        NSData *atsData = ps_permissive_ats_context_data();
        if (atsData != nil && [config respondsToSelector:atsSel]) {
            ((void (*)(id, SEL, NSData *))objc_msgSend)(config, atsSel, atsData);
        }
    }
}

static BOOL ps_config_has_app_custom_proxy(NSURLSessionConfiguration *config) {
    if (config == nil) {
        return NO;
    }
    if ([objc_getAssociatedObject(config, &s_ptProxyInjectedTagKey) boolValue]) {
        return NO;
    }
    NSDictionary *rawDict = nil;
    if ([config respondsToSelector:@selector(pm_ps_connectionProxyDictionary)]) {
        rawDict = [(id)config pm_ps_connectionProxyDictionary];
    } else {
        rawDict = config.connectionProxyDictionary;
    }
    if (!ps_dict_has_active_proxy(rawDict)) {
        return NO;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && ps_proxy_dict_matches_snapshot(rawDict, snap)) {
        return NO;
    }
    return YES;
}

static Class ps_desired_block_protocol_class_for_config(NSURLSessionConfiguration *config) {
    if (ps_config_has_app_custom_proxy(config)) {
        Class directCls = objc_getClass("PTNetworkDirectBlockProtocol");
        if (directCls != Nil) {
            return directCls;
        }
    }
    return objc_getClass("PTNetworkBlockProtocol");
}

static NSArray<Class> *ps_build_block_protocol_classes(NSURLSessionConfiguration *config, NSArray<Class> *existing) {
    Class desiredCls = ps_desired_block_protocol_class_for_config(config);
    if (desiredCls == Nil) {
        return nil;
    }
    Class stdCls = objc_getClass("PTNetworkBlockProtocol");
    Class directCls = objc_getClass("PTNetworkDirectBlockProtocol");
    Class otherCls = (desiredCls == directCls) ? stdCls : directCls;
    if (existing.count > 0 && existing.firstObject == desiredCls &&
        (otherCls == Nil || ![existing containsObject:otherCls])) {
        return nil;
    }
    NSMutableArray<Class> *modified = existing ? [existing mutableCopy] : [NSMutableArray array];
    if (stdCls != Nil) [modified removeObject:stdCls];
    if (directCls != Nil) [modified removeObject:directCls];
    [modified insertObject:desiredCls atIndex:0];
    return modified;
}

static void ps_sync_block_protocol_in_config_protocols(NSURLSessionConfiguration *config) {
    if (config == nil || [PTSafeMode isActive] || ps_config_has_background_identifier(config)) {
        return;
    }
    NSArray *existing = [config respondsToSelector:@selector(pm_ps_protocolClasses)]
        ? [(id)config pm_ps_protocolClasses]
        : config.protocolClasses;
    NSArray<Class> *updated = ps_build_block_protocol_classes(config, existing);
    if (updated == nil) {
        return;
    }
    if ([config respondsToSelector:@selector(pm_setProtocolClasses:)]) {
        [(id)config pm_setProtocolClasses:updated];
    } else {
        config.protocolClasses = updated;
    }
}

static NSString *ps_default_ios_cfnetwork_user_agent(void) {
    static os_unfair_lock s_uaLock = OS_UNFAIR_LOCK_INIT;
    static NSString *s_cachedUA = nil;
    static uint32_t s_cachedClamp = UINT32_MAX;
    static char s_cachedKern[64] = {0};

    uint32_t clamp = pt_get_compat_version_clamp();
    const char *kern = pt_get_effective_kern_release();
    if (kern == NULL || kern[0] == '\0') {
        kern = "25.0.0";
    }
    os_unfair_lock_lock(&s_uaLock);
    if (s_cachedUA != nil && s_cachedClamp == clamp && strcmp(s_cachedKern, kern) == 0) {
        NSString *res = s_cachedUA;
        os_unfair_lock_unlock(&s_uaLock);
        return res;
    }
    os_unfair_lock_unlock(&s_uaLock);

    NSBundle *mainBundle = [NSBundle mainBundle];
    NSString *appName = [mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    if (![appName isKindOfClass:[NSString class]] || appName.length == 0) {
        appName = [mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"];
    }
    if (![appName isKindOfClass:[NSString class]] || appName.length == 0) {
        appName = [[NSProcessInfo processInfo] processName] ?: @"App";
    }
    NSString *appVer = [mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![appVer isKindOfClass:[NSString class]] || appVer.length == 0) {
        appVer = @"1";
    }
    NSString *cfnetVer = nil;
    if (clamp == 0x000D0700U) {
        cfnetVer = @"1128.0.1";
    } else if (clamp == 0x00120300U) {
        cfnetVer = @"3826.400.120";
    } else {
        NSBundle *cfnetBundle = [NSBundle bundleWithIdentifier:@"com.apple.CFNetwork"];
        NSString *v = [cfnetBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        cfnetVer = ([v isKindOfClass:[NSString class]] && v.length > 0) ? v : @"3896.200.61";
    }
    NSString *built = [NSString stringWithFormat:@"%@/%@ CFNetwork/%@ Darwin/%s",
                                                 appName, appVer, cfnetVer, kern];

    os_unfair_lock_lock(&s_uaLock);
    s_cachedUA = [built copy];
    s_cachedClamp = clamp;
    strlcpy(s_cachedKern, kern, sizeof(s_cachedKern));
    os_unfair_lock_unlock(&s_uaLock);
    return built;
}

static NSString *ps_find_ua_header_key(NSDictionary *headers) {
    for (id k in headers) {
        if ([k isKindOfClass:[NSString class]] && [(NSString *)k caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame) {
            return (NSString *)k;
        }
    }
    return nil;
}

static NSString *ps_sanitize_cfnetwork_ua_token(NSString *ua) {
    if (![ua isKindOfClass:[NSString class]] || ua.length == 0) {
        return ua;
    }
    if (pt_get_reported_ios_version_override(NULL) == NULL &&
        [ua rangeOfString:@"Mac OS X" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return ua;
    }
    NSString *defUA = ps_default_ios_cfnetwork_user_agent();
    NSRange cfRange = [defUA rangeOfString:@"CFNetwork/"];
    NSString *iosTail = (cfRange.location != NSNotFound) ? [defUA substringFromIndex:cfRange.location] : nil;
    static NSRegularExpression *s_cfTokRe = nil;
    static NSRegularExpression *s_macPlatformRe = nil;
    static NSRegularExpression *s_macOsTokRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_cfTokRe = [NSRegularExpression
            regularExpressionWithPattern:@"CFNetwork/[^\\s]+\\s+Darwin/[^\\s]+"
                                 options:0
                                   error:nil];
        s_macPlatformRe = [NSRegularExpression
            regularExpressionWithPattern:@"Macintosh;\\s*(?:Intel|Apple)?\\s*Mac OS X[^)]*"
                                 options:NSCaseInsensitiveSearch
                                   error:nil];
        s_macOsTokRe = [NSRegularExpression
            regularExpressionWithPattern:@"(?<!like )\\b(?:Intel |Apple )?Mac OS X(?: [0-9_.]+)?\\b"
                                 options:NSCaseInsensitiveSearch
                                   error:nil];
    });
    NSString *out = ua;
    if (iosTail.length > 0 && s_cfTokRe != nil) {
        out = [s_cfTokRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:iosTail];
    }
    const char *verC = pt_get_spoofed_ios_version_cstr();
    NSString *verUnderscore = (verC != NULL && verC[0] != '\0')
        ? [[NSString stringWithUTF8String:verC] stringByReplacingOccurrencesOfString:@"." withString:@"_"]
        : @"18_3";
    BOOL isIPad = pt_get_spoofed_device_is_ipad();
    if (s_macPlatformRe != nil && [out rangeOfString:@"Macintosh" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSString *platRep = isIPad
            ? [NSString stringWithFormat:@"iPad; CPU OS %@ like Mac OS X", verUnderscore]
            : [NSString stringWithFormat:@"iPhone; CPU iPhone OS %@ like Mac OS X", verUnderscore];
        out = [s_macPlatformRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:platRep];
    }
    if (s_macOsTokRe != nil && [out rangeOfString:@"Mac OS X" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSString *rep = isIPad
            ? [NSString stringWithFormat:@"OS %@", verUnderscore]
            : [NSString stringWithFormat:@"iPhone OS %@", verUnderscore];
        out = [s_macOsTokRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:rep];
    }
    return out;
}

static void ps_inject_default_ua_into_config(NSURLSessionConfiguration *config) {
    if (config == nil || !pt_is_bypass_enabled() || [PTSafeMode isActive]) {
        return;
    }
    BOOL hasGetter = [config respondsToSelector:@selector(pm_ps_HTTPAdditionalHeaders)];
    BOOL hasSetter = [config respondsToSelector:@selector(pm_ps_setHTTPAdditionalHeaders:)];
    NSDictionary *cur = hasGetter ? [(id)config pm_ps_HTTPAdditionalHeaders] : config.HTTPAdditionalHeaders;
    NSString *uaKey = (cur.count > 0) ? ps_find_ua_header_key(cur) : nil;
    if (uaKey != nil) {
        id val = cur[uaKey];
        if ([val isKindOfClass:[NSString class]]) {
            NSString *san = ps_sanitize_cfnetwork_ua_token((NSString *)val);
            if (![san isEqualToString:(NSString *)val]) {
                NSMutableDictionary *m = [cur mutableCopy];
                m[uaKey] = san;
                if (hasSetter) {
                    [(id)config pm_ps_setHTTPAdditionalHeaders:[m copy]];
                } else {
                    config.HTTPAdditionalHeaders = [m copy];
                }
            }
        }
        return;
    }
    NSMutableDictionary *m = cur ? [cur mutableCopy] : [NSMutableDictionary dictionaryWithCapacity:1];
    m[@"User-Agent"] = ps_default_ios_cfnetwork_user_agent();
    objc_setAssociatedObject(config, &kPSInjectedDefaultUAKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (hasSetter) {
        [(id)config pm_ps_setHTTPAdditionalHeaders:[m copy]];
    } else {
        config.HTTPAdditionalHeaders = [m copy];
    }
}

static NSURLRequest *ps_prepare_outgoing_url_request(NSURLSession *session, NSURLRequest *req, const void *caller) {
    if (req == nil || !pt_is_bypass_enabled() || [PTSafeMode isActive] ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return req;
    }
    NSDictionary<NSString *, NSString *> *hdrs = req.allHTTPHeaderFields;
    NSString *uaKey = (hdrs.count > 0) ? ps_find_ua_header_key(hdrs) : nil;
    if (uaKey != nil) {
        NSString *curUA = hdrs[uaKey];
        NSString *sanUA = ps_sanitize_cfnetwork_ua_token(curUA);
        if (sanUA != curUA && ![sanUA isEqualToString:curUA]) {
            NSMutableURLRequest *mreq = [req mutableCopy];
            [mreq setValue:sanUA forHTTPHeaderField:uaKey];
            return [req isKindOfClass:[NSMutableURLRequest class]] ? mreq : [mreq copy];
        }
        return req;
    }
    NSURLSessionConfiguration *cfg = session.configuration;
    if (cfg != nil) {
        if ([objc_getAssociatedObject(cfg, &kPSInjectedDefaultUAKey) boolValue]) {
            return req;
        }
        NSDictionary *cfgHdrs = [cfg respondsToSelector:@selector(pm_ps_HTTPAdditionalHeaders)]
            ? [(id)cfg pm_ps_HTTPAdditionalHeaders]
            : cfg.HTTPAdditionalHeaders;
        if (cfgHdrs.count > 0 && ps_find_ua_header_key(cfgHdrs) != nil) {
            return req;
        }
    }
    NSMutableURLRequest *mreq = [req mutableCopy];
    [mreq setValue:ps_default_ios_cfnetwork_user_agent() forHTTPHeaderField:@"User-Agent"];
    return [req isKindOfClass:[NSMutableURLRequest class]] ? mreq : [mreq copy];
}

static void ps_inject_block_protocol_into_config(NSURLSessionConfiguration *config) {
    if (config == nil || [PTSafeMode isActive]) return;
    ps_swizzle_cfg_instance_methods_if_needed(object_getClass(config));
    ps_inject_default_ua_into_config(config);
    ps_inject_proxy_into_config(config);
    ps_sync_block_protocol_in_config_protocols(config);
}

static BOOL ps_trust_accepted_by_custom_ca(SecTrustRef serverTrust, NSString *host, PSNetworkRuleSnapshot *snap) {
    if (serverTrust == NULL || snap == nil || snap.customCertificates.count == 0 || [PTSafeMode isActive]) {
        return NO;
    }
    if (!snap.mitmAllowPinningBypass && ps_trust_state_is_anchors_only(serverTrust)) {
        return NO;
    }
    BOOL inScope = (host.length > 0)
        ? ps_host_matches_mitm_scope(host, snap)
        : ps_should_apply_custom_ca_for_trust(serverTrust, snap);
    if (!inScope) {
        return NO;
    }
    return ps_evaluate_trust_with_custom_anchors(serverTrust, snap, NULL);
}

static void ps_handle_server_trust_challenge(
    NSURLAuthenticationChallenge *challenge,
    BOOL targetHandlesChallenge,
    void (^forwardBlock)(void (^effectiveCompletion)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)),
    void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)
) {
    if (completionHandler == nil) {
        return;
    }
    if (challenge == nil ||
        ![challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] ||
        challenge.protectionSpace.serverTrust == NULL) {
        if (targetHandlesChallenge && forwardBlock != nil) {
            forwardBlock(completionHandler);
        } else {
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        }
        return;
    }

    SecTrustRef serverTrust = challenge.protectionSpace.serverTrust;
    NSString *host = challenge.protectionSpace.host;
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    BOOL inCustomCAScope = NO;
    if (snap != nil && snap.customCertificates.count > 0) {
        if (host.length > 0) {
            inCustomCAScope = ps_host_matches_mitm_scope(host, snap);
        } else {
            inCustomCAScope = ps_should_apply_custom_ca_for_trust(serverTrust, snap);
        }
    }

    if (snap != nil && snap.mitmAllowPinningBypass && inCustomCAScope) {
        CFErrorRef err = NULL;
        bool ok = SecTrustEvaluateWithError(serverTrust, &err);
        if (err != NULL) {
            CFRelease(err);
        }
        if (!ok) {
            ok = ps_evaluate_trust_with_custom_anchors(serverTrust, snap, NULL);
        }
        if (ok) {
            completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:serverTrust]);
            return;
        }
    }

    if (targetHandlesChallenge && forwardBlock != nil) {
        id trustOwner = (__bridge id)serverTrust;
        void (^origCompletion)(NSURLSessionAuthChallengeDisposition, NSURLCredential *) = [completionHandler copy];
        void (^wrappedCompletion)(NSURLSessionAuthChallengeDisposition, NSURLCredential *) =
            ^(NSURLSessionAuthChallengeDisposition disp, NSURLCredential *cred) {
                (void)trustOwner;
                if (disp == NSURLSessionAuthChallengePerformDefaultHandling &&
                    ps_trust_accepted_by_custom_ca(serverTrust, host, snap)) {
                    origCompletion(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:serverTrust]);
                    return;
                }
                origCompletion(disp, cred);
            };
        forwardBlock(wrappedCompletion);
        return;
    }

    if (ps_trust_accepted_by_custom_ca(serverTrust, host, snap)) {
        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:serverTrust]);
        return;
    }

    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

static void ps_handle_url_session_trust_challenge(
    id target,
    NSURLSession *session,
    NSURLSessionTask *task,
    NSURLAuthenticationChallenge *challenge,
    void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)
) {
    SEL taskSel = @selector(URLSession:task:didReceiveChallenge:completionHandler:);
    SEL sessionSel = @selector(URLSession:didReceiveChallenge:completionHandler:);
    BOOL targetHandlesChallenge = (target != nil) && (
        (task != nil && [target respondsToSelector:taskSel]) ||
        (task == nil && [target respondsToSelector:sessionSel])
    );
    ps_handle_server_trust_challenge(
        challenge,
        targetHandlesChallenge,
        ^(void (^effectiveCompletion)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
            if (task != nil) {
                [(id<NSURLSessionTaskDelegate>)target URLSession:session task:task didReceiveChallenge:challenge completionHandler:effectiveCompletion];
            } else {
                [(id<NSURLSessionDelegate>)target URLSession:session didReceiveChallenge:challenge completionHandler:effectiveCompletion];
            }
        },
        completionHandler
    );
}

static const char s_ptWKNavTrustProxyKey = 0;
static const char s_ptWKDataStoreProxyAppliedKey = 0;

static NSMethodSignature *ps_signature_from_protocols(Protocol * __unsafe_unretained *protos,
                                                      size_t protoCount,
                                                      SEL sel) {
    if (sel == NULL) {
        return nil;
    }
    for (size_t i = 0; i < protoCount; i++) {
        Protocol *proto = protos[i];
        if (proto == nil) continue;
        struct objc_method_description desc = protocol_getMethodDescription(proto, sel, NO, YES);
        if (desc.types == NULL) {
            desc = protocol_getMethodDescription(proto, sel, YES, YES);
        }
        if (desc.types != NULL) {
            NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:desc.types];
            if (sig != nil) {
                return sig;
            }
        }
    }
    return nil;
}

static NSMethodSignature *ps_fallback_void_signature_for_selector(SEL sel) {
    const char *name = (sel != NULL) ? sel_getName(sel) : NULL;
    size_t colons = 0;
    if (name != NULL) {
        for (const char *p = name; *p != '\0'; p++) {
            if (*p == ':') colons++;
        }
    }
    if (colons > 16U) {
        colons = 16U;
    }
    char types[24];
    types[0] = 'v';
    types[1] = '@';
    types[2] = ':';
    memset(types + 3U, '@', colons);
    types[3U + colons] = '\0';
    return [NSMethodSignature signatureWithObjCTypes:types];
}

static void ps_zero_invocation_return_value(NSInvocation *invocation) {
    NSUInteger retLen = invocation.methodSignature.methodReturnLength;
    if (retLen == 0) {
        return;
    }
    if (retLen <= 128U) {
        uint8_t zeroBuf[128] = {0};
        [invocation setReturnValue:zeroBuf];
    } else {
        void *zeroBuf = calloc(1U, retLen);
        if (zeroBuf != NULL) {
            [invocation setReturnValue:zeroBuf];
            free(zeroBuf);
        }
    }
}

static NSMethodSignature *ps_wk_nav_fallback_signature(SEL sel) {
    Protocol * __unsafe_unretained wkNavProto = objc_getProtocol("WKNavigationDelegate");
    NSMethodSignature *sig = ps_signature_from_protocols(&wkNavProto, 1U, sel);
    if (sig != nil) {
        return sig;
    }
    if (sel == NSSelectorFromString(@"webView:decidePolicyForNavigationAction:decisionHandler:") ||
        sel == NSSelectorFromString(@"webView:decidePolicyForNavigationResponse:decisionHandler:") ||
        sel == NSSelectorFromString(@"webView:authenticationChallenge:shouldAllowDeprecatedTLS:")) {
        return [NSMethodSignature signatureWithObjCTypes:"v@:@@@?"];
    }
    if (sel == NSSelectorFromString(@"webView:decidePolicyForNavigationAction:preferences:decisionHandler:")) {
        return [NSMethodSignature signatureWithObjCTypes:"v@:@@@@?"];
    }
    return ps_fallback_void_signature_for_selector(sel);
}

#define PT_TRUST_PROXY_COMMON_METHODS(nilDesc) \
    - (instancetype)initWithTarget:(nullable id)target { \
        _target = target; \
        return self; \
    } \
    - (BOOL)conformsToProtocol:(Protocol *)aProtocol { \
        id target = _target; \
        return (target != nil) ? [target conformsToProtocol:aProtocol] : [super conformsToProtocol:aProtocol]; \
    } \
    - (BOOL)isKindOfClass:(Class)aClass { \
        id target = _target; \
        return (target != nil) ? [target isKindOfClass:aClass] : NO; \
    } \
    - (NSString *)description { \
        id target = _target; \
        return (target != nil) ? [target description] : (nilDesc); \
    } \
    - (NSString *)debugDescription { \
        id target = _target; \
        return (target != nil) ? [target debugDescription] : (nilDesc); \
    }

static id ps_unwrap_trust_proxy_if_app(id del, Class proxyCls, const void *caller) {
    if (del != nil && object_getClass(del) == proxyCls &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        return ((id (*)(id, SEL))objc_msgSend)(del, @selector(target));
    }
    return del;
}

__attribute__((visibility("hidden")))
@interface PTNetworkWKNavigationTrustProxy : NSProxy
@property (nonatomic, weak, readonly, nullable) id target;
- (instancetype)initWithTarget:(nullable id)target;
@end

@implementation PTNetworkWKNavigationTrustProxy

PT_TRUST_PROXY_COMMON_METHODS(@"<WKNavigationDelegate>")

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == NSSelectorFromString(@"webView:didReceiveAuthenticationChallenge:completionHandler:")) {
        return YES;
    }
    id target = _target;
    return (target != nil && [target respondsToSelector:aSelector]);
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == NSSelectorFromString(@"webView:didReceiveAuthenticationChallenge:completionHandler:")) {
        return nil;
    }
    return _target;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    id target = _target;
    NSMethodSignature *sig = (target != nil) ? [target methodSignatureForSelector:sel] : nil;
    return sig ?: ps_wk_nav_fallback_signature(sel);
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    id target = _target;
    SEL sel = invocation.selector;
    if (target != nil && [target respondsToSelector:sel]) {
        [invocation invokeWithTarget:target];
        return;
    }
    // Weak target deallocated before callback: invoke mandatory WebKit decision/completion
    // handlers with safe defaults so WebKit's CompletionHandlerCallChecker never aborts.
    NSUInteger numArgs = invocation.methodSignature.numberOfArguments;
    if ((sel == NSSelectorFromString(@"webView:decidePolicyForNavigationAction:decisionHandler:") ||
         sel == NSSelectorFromString(@"webView:decidePolicyForNavigationResponse:decisionHandler:")) && numArgs >= 5U) {
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawHandler atIndex:4];
        void (^handler)(NSInteger) = rawHandler;
        if (handler != nil) {
            handler(1); // WKNavigationActionPolicyAllow / WKNavigationResponsePolicyAllow
        }
        return;
    }
    if (sel == NSSelectorFromString(@"webView:decidePolicyForNavigationAction:preferences:decisionHandler:") && numArgs >= 6U) {
        __unsafe_unretained id rawPrefs = nil;
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawPrefs atIndex:4];
        [invocation getArgument:&rawHandler atIndex:5];
        id prefs = rawPrefs;
        void (^handler)(NSInteger, id) = rawHandler;
        if (handler != nil) {
            handler(1, prefs); // WKNavigationActionPolicyAllow
        }
        return;
    }
    if (sel == NSSelectorFromString(@"webView:authenticationChallenge:shouldAllowDeprecatedTLS:") && numArgs >= 5U) {
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawHandler atIndex:4];
        void (^handler)(BOOL) = rawHandler;
        if (handler != nil) {
            handler(NO);
        }
        return;
    }
    ps_zero_invocation_return_value(invocation);
}

- (void)webView:(id)webView
didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    id target = _target;
    SEL wkChallengeSel = NSSelectorFromString(@"webView:didReceiveAuthenticationChallenge:completionHandler:");
    BOOL targetHandlesChallenge = (target != nil && [target respondsToSelector:wkChallengeSel]);
    ps_handle_server_trust_challenge(
        challenge,
        targetHandlesChallenge,
        ^(void (^effectiveCompletion)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(target, wkChallengeSel, webView, challenge, effectiveCompletion);
        },
        completionHandler
    );
}

@end

static id ps_create_nw_proxy_config_for_snapshot(PSNetworkRuleSnapshot *snap) {
    if (snap == nil || snap.proxyHost.length == 0 || snap.proxyPort <= 0) {
        return nil;
    }
    char portBuf[16];
    snprintf(portBuf, sizeof(portBuf), "%ld", (long)snap.proxyPort);
    nw_endpoint_t proxyEndpoint = nw_endpoint_create_host([snap.proxyHost UTF8String], portBuf);
    if (proxyEndpoint == nil) {
        return nil;
    }
    return snap.proxyIsSOCKS5
        ? (id)nw_proxy_config_create_socksv5(proxyEndpoint)
        : (id)nw_proxy_config_create_http_connect(proxyEndpoint, NULL);
}

static void ps_apply_proxy_to_wk_data_store(id dataStore) {
    if (dataStore == nil || [PTSafeMode isActive]) {
        return;
    }
    SEL setSel = NSSelectorFromString(@"setProxyConfigurations:");
    SEL getSel = NSSelectorFromString(@"proxyConfigurations");
    if (![dataStore respondsToSelector:setSel]) {
        return;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (snap != nil && snap.proxyHost.length > 0 && snap.proxyPort > 0) {
        NSArray *existing = [dataStore respondsToSelector:getSel]
            ? ((id (*)(id, SEL))objc_msgSend)(dataStore, getSel)
            : nil;
        BOOL taggedByUs = [objc_getAssociatedObject(dataStore, &s_ptWKDataStoreProxyAppliedKey) boolValue];
        if (existing.count > 0 && !taggedByUs) {
            return;
        }
        id proxyCfg = ps_create_nw_proxy_config_for_snapshot(snap);
        if (proxyCfg != nil) {
            @try {
                ((void (*)(id, SEL, NSArray *))objc_msgSend)(dataStore, setSel, @[ proxyCfg ]);
                objc_setAssociatedObject(dataStore, &s_ptWKDataStoreProxyAppliedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
    } else if ([objc_getAssociatedObject(dataStore, &s_ptWKDataStoreProxyAppliedKey) boolValue]) {
        @try {
            ((void (*)(id, SEL, NSArray *))objc_msgSend)(dataStore, setSel, nil);
            objc_setAssociatedObject(dataStore, &s_ptWKDataStoreProxyAppliedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
}

__attribute__((visibility("hidden"))) void ps_apply_proxy_to_wk_configuration(id cfg) {
    if (cfg == nil || [PTSafeMode isActive]) {
        return;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (snap == nil || (snap.proxyHost.length == 0 && snap.customCertificates.count == 0)) {
        return;
    }
    SEL dsSel = NSSelectorFromString(@"websiteDataStore");
    if ([cfg respondsToSelector:dsSel]) {
        id dataStore = ((id (*)(id, SEL))objc_msgSend)(cfg, dsSel);
        ps_apply_proxy_to_wk_data_store(dataStore);
    }
}

__attribute__((visibility("hidden"))) void ps_install_default_wk_trust_delegate(id webView) {
    if (webView == nil || [PTSafeMode isActive]) {
        return;
    }
    SEL cfgSel = NSSelectorFromString(@"configuration");
    if ([webView respondsToSelector:cfgSel]) {
        id cfg = ((id (*)(id, SEL))objc_msgSend)(webView, cfgSel);
        ps_apply_proxy_to_wk_configuration(cfg);
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (snap == nil || snap.customCertificates.count == 0) {
        return;
    }
    SEL getNavSel = NSSelectorFromString(@"navigationDelegate");
    SEL setNavSel = NSSelectorFromString(@"setNavigationDelegate:");
    if (![webView respondsToSelector:getNavSel] || ![webView respondsToSelector:setNavSel]) {
        return;
    }
    id existing = ((id (*)(id, SEL))objc_msgSend)(webView, getNavSel);
    if (existing == nil || object_getClass(existing) != [PTNetworkWKNavigationTrustProxy class]) {
        ((void (*)(id, SEL, id))objc_msgSend)(webView, setNavSel, existing);
    }
}

__attribute__((visibility("hidden")))
@interface PTNetworkSessionTrustProxy : NSProxy <NSURLSessionDelegate, NSURLSessionTaskDelegate, NSURLSessionDataDelegate, NSURLSessionDownloadDelegate>
@property (nonatomic, strong, readonly, nullable) id target;
- (instancetype)initWithTarget:(nullable id)target;
@end

@implementation PTNetworkSessionTrustProxy

PT_TRUST_PROXY_COMMON_METHODS(@"<NSURLSessionDelegate>")
#undef PT_TRUST_PROXY_COMMON_METHODS

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(URLSession:task:didReceiveChallenge:completionHandler:)) {
        return (_target != nil && [_target respondsToSelector:aSelector]);
    }
    if (aSelector == @selector(URLSession:didReceiveChallenge:completionHandler:)) {
        if (_target == nil ||
            ![_target respondsToSelector:@selector(URLSession:task:didReceiveChallenge:completionHandler:)]) {
            return YES;
        }
        return [_target respondsToSelector:aSelector];
    }
    return (_target != nil && [_target respondsToSelector:aSelector]);
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if (aSelector == @selector(URLSession:didReceiveChallenge:completionHandler:) ||
        aSelector == @selector(URLSession:task:didReceiveChallenge:completionHandler:)) {
        return nil;
    }
    return _target;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    if (_target != nil) {
        NSMethodSignature *sig = [_target methodSignatureForSelector:sel];
        if (sig != nil) {
            return sig;
        }
    }
    Protocol * __unsafe_unretained protos[] = {
        @protocol(NSURLSessionDelegate),
        @protocol(NSURLSessionTaskDelegate),
        @protocol(NSURLSessionDataDelegate),
        @protocol(NSURLSessionDownloadDelegate),
        @protocol(NSURLSessionStreamDelegate),
        objc_getProtocol("NSURLSessionWebSocketDelegate")
    };
    return ps_signature_from_protocols(protos, sizeof(protos) / sizeof(protos[0]), sel)
        ?: ps_fallback_void_signature_for_selector(sel);
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    SEL sel = invocation.selector;
    if (_target != nil && [_target respondsToSelector:sel]) {
        [invocation invokeWithTarget:_target];
        return;
    }
    NSUInteger numArgs = invocation.methodSignature.numberOfArguments;
    if (sel == @selector(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:) && numArgs >= 7U) {
        __unsafe_unretained id rawReq = nil;
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawReq atIndex:5];
        [invocation getArgument:&rawHandler atIndex:6];
        NSURLRequest *req = rawReq;
        void (^handler)(NSURLRequest *) = rawHandler;
        if (handler != nil) {
            handler(req);
        }
        return;
    }
    BOOL isStream = (sel == @selector(URLSession:task:needNewBodyStream:) && numArgs >= 5U);
    BOOL isStreamOffset = (sel == NSSelectorFromString(@"URLSession:task:needNewBodyStreamFromOffset:completionHandler:") && numArgs >= 6U);
    if (isStream || isStreamOffset) {
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawHandler atIndex:(isStreamOffset ? 5 : 4)];
        void (^handler)(NSInputStream *) = rawHandler;
        if (handler != nil) {
            handler(nil);
        }
        return;
    }
    if (sel == @selector(URLSession:dataTask:didReceiveResponse:completionHandler:) && numArgs >= 6U) {
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawHandler atIndex:5];
        void (^handler)(NSURLSessionResponseDisposition) = rawHandler;
        if (handler != nil) {
            handler(NSURLSessionResponseAllow);
        }
        return;
    }
    if (sel == @selector(URLSession:dataTask:willCacheResponse:completionHandler:) && numArgs >= 6U) {
        __unsafe_unretained id rawResp = nil;
        __unsafe_unretained id rawHandler = nil;
        [invocation getArgument:&rawResp atIndex:4];
        [invocation getArgument:&rawHandler atIndex:5];
        NSCachedURLResponse *resp = rawResp;
        void (^handler)(NSCachedURLResponse *) = rawHandler;
        if (handler != nil) {
            handler(resp);
        }
        return;
    }
    ps_zero_invocation_return_value(invocation);
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    ps_handle_url_session_trust_challenge(_target, session, nil, challenge, completionHandler);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    ps_handle_url_session_trust_challenge(_target, session, task, challenge, completionHandler);
}

@end

static os_unfair_lock s_ptSharedSessionLock = OS_UNFAIR_LOCK_INIT;
static NSURLSession *s_ptSharedSession = nil;
static NSString *s_ptSharedSessionProxyHost = nil;
static NSInteger s_ptSharedSessionProxyPort = 0;
static BOOL s_ptSharedSessionProxyIsSOCKS5 = NO;
static BOOL s_ptSharedSessionHasCustomCerts = NO;
static _Thread_local BOOL t_ptCreatingSharedSession = NO;
static _Thread_local BOOL t_ptLoggingURLSessionFlow = NO;

#define PT_NET_FLOW_DEDUP_SLOTS 16U
#define PT_NET_FLOW_DEDUP_WINDOW_NS 1500000000ULL

typedef struct {
    char host[96];
    uint16_t port;
    uint8_t source_layer;
    uint64_t timestamp_ns;
} pt_net_flow_dedup_entry_t;

static os_unfair_lock s_ptNetFlowDedupLock = OS_UNFAIR_LOCK_INIT;
static pt_net_flow_dedup_entry_t s_ptNetFlowDedup[PT_NET_FLOW_DEDUP_SLOTS];
static uint32_t s_ptNetFlowDedupCursor = 0U;

static BOOL ps_is_loopback_host_cstr(const char *host) {
    if (host == NULL || host[0] == '\0') {
        return YES;
    }
    if (strcasecmp(host, "localhost") == 0 ||
        strncmp(host, "127.", 4) == 0 ||
        strcmp(host, "::1") == 0 ||
        strcmp(host, "0.0.0.0") == 0 ||
        strcmp(host, "::") == 0) {
        return YES;
    }
    return NO;
}

static BOOL pt_net_flow_was_recently_recorded(const char *host, uint16_t port,
                                              uint8_t new_source_layer) {
    if (ps_is_loopback_host_cstr(host)) {
        return YES;
    }
    if (new_source_layer == PT_NET_FLOW_SRC_URLSESSION) {
        return NO;
    }
    uint64_t now_ns = pt_telemetry_continuous_ns_now();
    BOOL suppressed = NO;
    os_unfair_lock_lock(&s_ptNetFlowDedupLock);
    for (uint32_t i = 0; i < PT_NET_FLOW_DEDUP_SLOTS; i++) {
        const pt_net_flow_dedup_entry_t *e = &s_ptNetFlowDedup[i];
        if (e->host[0] == '\0' || e->timestamp_ns == 0ULL) {
            continue;
        }
        if (now_ns > e->timestamp_ns && (now_ns - e->timestamp_ns) > PT_NET_FLOW_DEDUP_WINDOW_NS) {
            continue;
        }
        if (e->port == port &&
            e->source_layer < new_source_layer &&
            strcasecmp(e->host, host) == 0) {
            suppressed = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_ptNetFlowDedupLock);
    return suppressed;
}

__attribute__((visibility("hidden"))) void pt_net_flow_emit_deduped(const char *host, uint16_t port,
                                                                    const char *path, uint8_t proto,
                                                                    uint8_t disposition, uint8_t method_id,
                                                                    uint8_t source_layer, const char *matched_rule) {
    if (ps_is_loopback_host_cstr(host)) {
        return;
    }
    if (disposition == PT_NET_FLOW_DISP_DIRECT &&
        pt_net_flow_was_recently_recorded(host, port, source_layer)) {
        return;
    }
    uint64_t now_ns = pt_telemetry_continuous_ns_now();
    os_unfair_lock_lock(&s_ptNetFlowDedupLock);
    pt_net_flow_dedup_entry_t *slot = &s_ptNetFlowDedup[s_ptNetFlowDedupCursor % PT_NET_FLOW_DEDUP_SLOTS];
    strlcpy(slot->host, host, sizeof(slot->host));
    slot->port = port;
    slot->source_layer = source_layer;
    slot->timestamp_ns = now_ns;
    s_ptNetFlowDedupCursor = (s_ptNetFlowDedupCursor + 1U) % PT_NET_FLOW_DEDUP_SLOTS;
    os_unfair_lock_unlock(&s_ptNetFlowDedupLock);

    pt_telemetry_record_net_flow(host, port, path, proto, disposition, method_id, source_layer, matched_rule);
}

static uint8_t ps_net_flow_method_id(NSString *method) {
    const char *c = (method.length > 0) ? [method UTF8String] : NULL;
    if (c == NULL) {
        return PT_NET_FLOW_METHOD_GET;
    }
    static const struct { const char *name; uint8_t method_id; } kMethodMap[] = {
        { "GET",     PT_NET_FLOW_METHOD_GET },
        { "POST",    PT_NET_FLOW_METHOD_POST },
        { "PUT",     PT_NET_FLOW_METHOD_PUT },
        { "DELETE",  PT_NET_FLOW_METHOD_DELETE },
        { "HEAD",    PT_NET_FLOW_METHOD_HEAD },
        { "PATCH",   PT_NET_FLOW_METHOD_PATCH },
        { "OPTIONS", PT_NET_FLOW_METHOD_OPTIONS },
        { "CONNECT", PT_NET_FLOW_METHOD_CONNECT },
    };
    for (size_t i = 0; i < sizeof(kMethodMap) / sizeof(kMethodMap[0]); i++) {
        if (strcasecmp(c, kMethodMap[i].name) == 0) {
            return kMethodMap[i].method_id;
        }
    }
    return PT_NET_FLOW_METHOD_GET;
}

static BOOL ps_scheme_to_proto_and_port(NSString *scheme, uint8_t *outProto, uint16_t *outDefaultPort) {
    if (scheme.length == 0) {
        return NO;
    }
    static const struct { const char *name; uint8_t proto; uint16_t port; } kSchemeMap[] = {
        { "http",  PT_NET_FLOW_PROTO_HTTP,  80 },
        { "https", PT_NET_FLOW_PROTO_HTTPS, 443 },
        { "ws",    PT_NET_FLOW_PROTO_WS,    80 },
        { "wss",   PT_NET_FLOW_PROTO_WSS,   443 },
    };
    const char *s = [scheme UTF8String];
    if (s == NULL) {
        return NO;
    }
    for (size_t i = 0; i < sizeof(kSchemeMap) / sizeof(kSchemeMap[0]); i++) {
        if (strcasecmp(s, kSchemeMap[i].name) == 0) {
            if (outProto != NULL) *outProto = kSchemeMap[i].proto;
            if (outDefaultPort != NULL) *outDefaultPort = kSchemeMap[i].port;
            return YES;
        }
    }
    return NO;
}

static BOOL ps_net_flow_url_parts(NSURL *url, uint8_t *outProto, uint16_t *outPort,
                                  NSString **outHost, NSString **outPath) {
    if (url == nil) {
        return NO;
    }
    uint8_t proto = 0;
    uint16_t defaultPort = 0;
    if (!ps_scheme_to_proto_and_port(url.scheme, &proto, &defaultPort)) {
        return NO;
    }
    NSString *host = url.host;
    if (host.length == 0) {
        return NO;
    }
    uint16_t port = (url.port != nil && url.port.unsignedShortValue > 0)
        ? url.port.unsignedShortValue
        : defaultPort;
    NSString *path = (url.path.length > 0) ? url.path : @"/";
    if (url.query.length > 0) {
        path = [NSString stringWithFormat:@"%@?%@", path, url.query];
    }
    if (outProto != NULL) *outProto = proto;
    if (outPort != NULL) *outPort = port;
    if (outHost != NULL) *outHost = host;
    if (outPath != NULL) *outPath = path;
    return YES;
}

static void ps_record_urlsession_flow(NSURL *url, NSString *httpMethod, BOOL isWebSocket, const void *caller) {
    if (t_ptLoggingURLSessionFlow || url == nil || [PTSafeMode isActive] ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    uint8_t proto = 0;
    uint16_t port = 0;
    NSString *host = nil;
    NSString *path = nil;
    if (!ps_net_flow_url_parts(url, &proto, &port, &host, &path)) {
        return;
    }
    if (isWebSocket) {
        if (proto == PT_NET_FLOW_PROTO_HTTP) proto = PT_NET_FLOW_PROTO_WS;
        else if (proto == PT_NET_FLOW_PROTO_HTTPS) proto = PT_NET_FLOW_PROTO_WSS;
    }
    const char *hostCStr = [host UTF8String];
    if (ps_is_loopback_host_cstr(hostCStr)) {
        return;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (snap != nil && snap.proxyHost.length > 0 &&
        strcasecmp(hostCStr, snap.proxyHost.UTF8String) == 0 &&
        (NSInteger)port == snap.proxyPort) {
        return;
    }
    // Defer requests handled by LocalMITMProxyServer so entries aren't duplicated.
    if (snap != nil && snap.isBuiltInMITM && snap.proxyPort > 0 && snap.proxyHost.length > 0) {
        return;
    }
    if (snap != nil && snap.enabled && ps_should_block_url(url, NULL)) {
        return;
    }
    pt_net_flow_emit_deduped(hostCStr, port, [path UTF8String], proto, PT_NET_FLOW_DISP_DIRECT,
                             ps_net_flow_method_id(httpMethod), PT_NET_FLOW_SRC_URLSESSION, NULL);
}

static BOOL ps_shared_session_matches_locked(NSString *wantHost, NSInteger wantPort,
                                              BOOL wantSOCKS5, BOOL wantCerts) {
    return (s_ptSharedSession != nil &&
            s_ptSharedSessionProxyPort == wantPort &&
            s_ptSharedSessionProxyIsSOCKS5 == wantSOCKS5 &&
            s_ptSharedSessionHasCustomCerts == wantCerts &&
            [(s_ptSharedSessionProxyHost ?: @"") isEqualToString:wantHost]);
}

static BOOL ps_should_hide_injected_proxy(id owner, NSDictionary *dict, PSNetworkRuleSnapshot *snap, const void *caller) {
    if (dict.count == 0 || ps_is_effective_system_or_playtools_caller(caller) ||
        snap == nil || !snap.hideProxyFromApp || !pt_is_bypass_enabled()) {
        return NO;
    }
    return [objc_getAssociatedObject(owner, &s_ptProxyInjectedTagKey) boolValue] ||
           ps_proxy_dict_matches_snapshot(dict, snap);
}

typedef void (^PTURLSessionDataCompletion)(NSData *, NSURLResponse *, NSError *);
typedef void (^PTURLSessionDownloadCompletion)(NSURL *, NSURLResponse *, NSError *);

#define PT_URLSESSION_TASK_SWIZZLE(retType, decl, urlExpr, methodExpr, isWS, forwardCall) \
    - (retType) decl { \
        ps_record_urlsession_flow((urlExpr), (methodExpr), (isWS), __builtin_return_address(0)); \
        BOOL prev = t_ptLoggingURLSessionFlow; \
        t_ptLoggingURLSessionFlow = YES; \
        retType task = [self forwardCall]; \
        t_ptLoggingURLSessionFlow = prev; \
        return task; \
    }

#define PT_URLSESSION_REQ_TASK_SWIZZLE(retType, decl, reqVar, urlExpr, methodExpr, isWS, forwardCall) \
    - (retType) decl { \
        const void *caller = __builtin_return_address(0); \
        ps_record_urlsession_flow((urlExpr), (methodExpr), (isWS), caller); \
        NSURLRequest *origReq = (reqVar); \
        NSURLRequest *effReq = ps_prepare_outgoing_url_request((NSURLSession *)self, origReq, caller); \
        (reqVar) = effReq; \
        BOOL prev = t_ptLoggingURLSessionFlow; \
        t_ptLoggingURLSessionFlow = YES; \
        retType task = [self forwardCall]; \
        t_ptLoggingURLSessionFlow = prev; \
        return task; \
    }

__attribute__((visibility("hidden")))
@interface PSSwizzleHooks (PlayShadowNetwork)
@end

@implementation PSSwizzleHooks (PlayShadowNetwork)

+ (NSURLSessionConfiguration *) pm_defaultSessionConfiguration {
    NSURLSessionConfiguration *config = [self pm_defaultSessionConfiguration];
    ps_inject_block_protocol_into_config(config);
    return config;
}

+ (NSURLSessionConfiguration *) pm_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config = [self pm_ephemeralSessionConfiguration];
    ps_inject_block_protocol_into_config(config);
    return config;
}

+ (NSURLSessionConfiguration *) pm_backgroundSessionConfigurationWithIdentifier:(NSString *)identifier {
    NSURLSessionConfiguration *config = [self pm_backgroundSessionConfigurationWithIdentifier:identifier];
    ps_inject_block_protocol_into_config(config);
    return config;
}

- (id) pm_ps_cfg_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED {
    id copied = [self pm_ps_cfg_copyWithZone:zone];
    if (copied != nil) {
        if (objc_getAssociatedObject(self, &kPSInjectedDefaultUAKey) != nil) {
            objc_setAssociatedObject(copied, &kPSInjectedDefaultUAKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (objc_getAssociatedObject(self, &s_ptProxyInjectedTagKey) != nil) {
            objc_setAssociatedObject(copied, &s_ptProxyInjectedTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return copied;
}

- (NSDictionary *) pm_ps_HTTPAdditionalHeaders {
    NSDictionary *orig = [self pm_ps_HTTPAdditionalHeaders];
    if (orig.count == 0 ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) ||
        ![objc_getAssociatedObject(self, &kPSInjectedDefaultUAKey) boolValue]) {
        return orig;
    }
    NSString *uaKey = ps_find_ua_header_key(orig);
    if (uaKey == nil) {
        return orig;
    }
    NSMutableDictionary *mut = [orig mutableCopy];
    [mut removeObjectForKey:uaKey];
    return (mut.count > 0) ? [mut copy] : nil;
}

- (void) pm_ps_setHTTPAdditionalHeaders:(NSDictionary *)headers {
    if (!pt_is_bypass_enabled() ||
        [PTSafeMode isActive] ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        [self pm_ps_setHTTPAdditionalHeaders:headers];
        return;
    }
    NSString *uaKey = (headers.count > 0) ? ps_find_ua_header_key(headers) : nil;
    if (uaKey != nil) {
        objc_setAssociatedObject(self, &kPSInjectedDefaultUAKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        id val = headers[uaKey];
        if ([val isKindOfClass:[NSString class]]) {
            NSString *san = ps_sanitize_cfnetwork_ua_token((NSString *)val);
            if (![san isEqualToString:(NSString *)val]) {
                NSMutableDictionary *m = [headers mutableCopy];
                m[uaKey] = san;
                [self pm_ps_setHTTPAdditionalHeaders:[m copy]];
                return;
            }
        }
        [self pm_ps_setHTTPAdditionalHeaders:headers];
        return;
    }
    objc_setAssociatedObject(self, &kPSInjectedDefaultUAKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableDictionary *m = headers ? [headers mutableCopy] : [NSMutableDictionary dictionaryWithCapacity:1];
    m[@"User-Agent"] = ps_default_ios_cfnetwork_user_agent();
    [self pm_ps_setHTTPAdditionalHeaders:[m copy]];
}

- (NSDictionary *) pm_ps_connectionProxyDictionary {
    NSDictionary *dict = [self pm_ps_connectionProxyDictionary];
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    return ps_should_hide_injected_proxy(self, dict, snap, __builtin_return_address(0)) ? nil : dict;
}

- (void) pm_ps_setConnectionProxyDictionary:(NSDictionary *)proxyDict {
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && snap.activeProxyDictionary.count > 0 && !ps_dict_has_active_proxy(proxyDict)) {
        [self pm_ps_setConnectionProxyDictionary:snap.activeProxyDictionary];
        objc_setAssociatedObject(self, &s_ptProxyInjectedTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        objc_setAssociatedObject(self, &s_ptProxyInjectedTagKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self pm_ps_setConnectionProxyDictionary:proxyDict];
    }
    ps_sync_block_protocol_in_config_protocols((NSURLSessionConfiguration *)self);
}

- (NSArray<Class> *) pm_ps_protocolClasses {
    NSArray<Class> *classes = [self pm_ps_protocolClasses];
    if (classes.count == 0 || ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return classes;
    }
    Class protoCls = objc_getClass("PTNetworkBlockProtocol");
    Class directCls = objc_getClass("PTNetworkDirectBlockProtocol");
    BOOL hasStd = (protoCls != Nil && [classes containsObject:protoCls]);
    BOOL hasDirect = (directCls != Nil && [classes containsObject:directCls]);
    if (!hasStd && !hasDirect) {
        return classes;
    }
    NSMutableArray<Class> *filtered = [classes mutableCopy];
    if (hasStd) [filtered removeObject:protoCls];
    if (hasDirect) [filtered removeObject:directCls];
    return filtered;
}

- (void) pm_setProtocolClasses:(NSArray<Class> *)protocolClasses {
    if (ps_config_has_background_identifier(self) || [PTSafeMode isActive]) {
        [self pm_setProtocolClasses:protocolClasses];
        return;
    }
    NSArray<Class> *updated = ps_build_block_protocol_classes((NSURLSessionConfiguration *)self, protocolClasses);
    [self pm_setProtocolClasses:(updated ?: protocolClasses)];
}

+ (NSURLSession *) pm_sharedSession {
    if (t_ptCreatingSharedSession || [PTSafeMode isActive]) {
        return [self pm_sharedSession];
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    BOOL hasVersionOverride = (pt_is_bypass_enabled() &&
                               ![PTSafeMode isActive] &&
                               pt_get_reported_ios_version_override(NULL) != NULL);
    BOOL needsCustomSession = (hasVersionOverride ||
                               (snap != nil &&
                                (snap.customCertificates.count > 0 ||
                                 snap.activeProxyDictionary.count > 0 ||
                                 ps_has_active_rules(snap))));
    if (!needsCustomSession) {
        NSURLSession *stale = nil;
        os_unfair_lock_lock(&s_ptSharedSessionLock);
        if (s_ptSharedSession != nil) {
            stale = s_ptSharedSession;
            s_ptSharedSession = nil;
            s_ptSharedSessionProxyHost = nil;
            s_ptSharedSessionProxyPort = 0;
            s_ptSharedSessionProxyIsSOCKS5 = NO;
            s_ptSharedSessionHasCustomCerts = NO;
        }
        os_unfair_lock_unlock(&s_ptSharedSessionLock);
        if (stale != nil) {
            [stale finishTasksAndInvalidate];
        }
        return [self pm_sharedSession];
    }
    NSString *wantProxyHost = snap.proxyHost ?: @"";
    NSInteger wantProxyPort = snap.proxyPort;
    BOOL wantSOCKS5 = snap.proxyIsSOCKS5;
    BOOL wantCustomCerts = (snap.customCertificates.count > 0);

    os_unfair_lock_lock(&s_ptSharedSessionLock);
    NSURLSession *existing = ps_shared_session_matches_locked(wantProxyHost, wantProxyPort, wantSOCKS5, wantCustomCerts)
        ? s_ptSharedSession
        : nil;
    os_unfair_lock_unlock(&s_ptSharedSessionLock);
    if (existing != nil) {
        return existing;
    }

    t_ptCreatingSharedSession = YES;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    ps_inject_block_protocol_into_config(cfg);
    id<NSURLSessionDelegate> delegateProxy = wantCustomCerts
        ? [[PTNetworkSessionTrustProxy alloc] initWithTarget:nil]
        : nil;
    NSURLSession *created = [self pm_sessionWithConfiguration:cfg delegate:delegateProxy delegateQueue:nil];
    t_ptCreatingSharedSession = NO;

    NSURLSession *toInvalidate = nil;
    os_unfair_lock_lock(&s_ptSharedSessionLock);
    if (ps_shared_session_matches_locked(wantProxyHost, wantProxyPort, wantSOCKS5, wantCustomCerts)) {
        toInvalidate = created;
        created = s_ptSharedSession;
    } else {
        toInvalidate = s_ptSharedSession;
        s_ptSharedSession = created;
        s_ptSharedSessionProxyHost = [wantProxyHost copy];
        s_ptSharedSessionProxyPort = wantProxyPort;
        s_ptSharedSessionProxyIsSOCKS5 = wantSOCKS5;
        s_ptSharedSessionHasCustomCerts = wantCustomCerts;
    }
    os_unfair_lock_unlock(&s_ptSharedSessionLock);
    if (toInvalidate != nil) {
        [toInvalidate finishTasksAndInvalidate];
    }
    return created;
}

+ (NSURLSession *) pm_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    ps_inject_block_protocol_into_config(configuration);
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && snap.customCertificates.count > 0 && !ps_config_has_background_identifier(configuration)) {
        PTNetworkSessionTrustProxy *proxy = [[PTNetworkSessionTrustProxy alloc] initWithTarget:nil];
        return [self pm_sessionWithConfiguration:configuration delegate:proxy delegateQueue:nil];
    }
    return [self pm_sessionWithConfiguration:configuration];
}

+ (NSURLSession *) pm_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                      delegate:(id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(NSOperationQueue *)queue {
    ps_inject_block_protocol_into_config(configuration);
    id<NSURLSessionDelegate> effectiveDelegate = delegate;
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    BOOL isBackgroundWithoutDelegate = (delegate == nil && ps_config_has_background_identifier(configuration));
    if (snap != nil && snap.customCertificates.count > 0 && !isBackgroundWithoutDelegate &&
        (delegate == nil || object_getClass(delegate) != [PTNetworkSessionTrustProxy class])) {
        effectiveDelegate = [[PTNetworkSessionTrustProxy alloc] initWithTarget:delegate];
    }
    return [self pm_sessionWithConfiguration:configuration delegate:effectiveDelegate delegateQueue:queue];
}

- (id<NSURLSessionDelegate>) pm_ps_sessionDelegate {
    return ps_unwrap_trust_proxy_if_app([self pm_ps_sessionDelegate],
                                        [PTNetworkSessionTrustProxy class],
                                        __builtin_return_address(0));
}

- (void) pm_ps_setTaskDelegate:(id<NSURLSessionTaskDelegate>)delegate {
    id<NSURLSessionTaskDelegate> effectiveDelegate = delegate;
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && snap.customCertificates.count > 0 && delegate != nil &&
        object_getClass(delegate) != [PTNetworkSessionTrustProxy class]) {
        effectiveDelegate = [[PTNetworkSessionTrustProxy alloc] initWithTarget:delegate];
    }
    [self pm_ps_setTaskDelegate:effectiveDelegate];
}

static BOOL ps_metrics_should_hide_proxy(const void *caller) {
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return NO;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    return (snap != nil && snap.hideProxyFromApp);
}

static BOOL ps_address_is_loopback_or_proxy(NSString *addr, PSNetworkRuleSnapshot *snap) {
    if (addr.length == 0) {
        return NO;
    }
    const char *cstr = addr.UTF8String;
    if (ps_is_loopback_host_cstr(cstr)) {
        return YES;
    }
    return (snap != nil && snap.proxyHost.length > 0 && strcasecmp(cstr, snap.proxyHost.UTF8String) == 0);
}

static NSString *ps_metrics_sanitized_remote_address(NSURLSessionTaskTransactionMetrics *metrics,
                                                     NSString *origAddress,
                                                     const void *caller) {
    if (origAddress == nil || !ps_metrics_should_hide_proxy(caller)) {
        return origAddress;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    NSString *reqHost = metrics.request.URL.host;
    if (reqHost.length > 0 && !ps_is_loopback_host_cstr(reqHost.UTF8String) &&
        ps_address_is_loopback_or_proxy(origAddress, snap)) {
        return nil;
    }
    return origAddress;
}

static NSString *ps_metrics_sanitized_local_address(NSString *origAddress, const void *caller) {
    if (origAddress == nil || !ps_metrics_should_hide_proxy(caller)) {
        return origAddress;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (!ps_address_is_loopback_or_proxy(origAddress, snap)) {
        return origAddress;
    }
    int fam = ([origAddress rangeOfString:@":"].location != NSNotFound) ? AF_INET6 : AF_INET;
    struct sockaddr_storage ss;
    socklen_t sslen = sizeof(ss);
    memset(&ss, 0, sizeof(ss));
    if (!pt_network_get_spoofed_local_ip_for_proxied_socket(fam, &ss, &sslen) && fam == AF_INET6) {
        memset(&ss, 0, sizeof(ss));
        sslen = sizeof(ss);
        if (!pt_network_get_spoofed_local_ip_for_proxied_socket(AF_INET, &ss, &sslen)) {
            return origAddress;
        }
    }
    char buf[INET6_ADDRSTRLEN] = {0};
    if (ss.ss_family == AF_INET && sslen >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)&ss;
        if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf)) != NULL) {
            return [NSString stringWithUTF8String:buf];
        }
    } else if (ss.ss_family == AF_INET6 && sslen >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)&ss;
        if (inet_ntop(AF_INET6, &sin6->sin6_addr, buf, sizeof(buf)) != NULL) {
            return [NSString stringWithUTF8String:buf];
        }
    }
    return origAddress;
}

static NSNumber *ps_metrics_sanitized_remote_port(NSURLSessionTaskTransactionMetrics *metrics,
                                                  NSNumber *origPort,
                                                  const void *caller) {
    if (origPort == nil || !ps_metrics_should_hide_proxy(caller)) {
        return origPort;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    NSURL *reqURL = metrics.request.URL;
    NSString *reqHost = reqURL.host;
    if (snap != nil && snap.proxyPort > 0 && origPort.integerValue == snap.proxyPort &&
        reqHost.length > 0 && !ps_is_loopback_host_cstr(reqHost.UTF8String)) {
        if (reqURL.port != nil && reqURL.port.integerValue > 0) {
            return reqURL.port;
        }
        NSString *scheme = reqURL.scheme.lowercaseString;
        if ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"]) {
            return @(443);
        }
        if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"ws"]) {
            return @(80);
        }
    }
    return origPort;
}

- (BOOL) pm_ps_txm_isProxyConnection {
    if (ps_metrics_should_hide_proxy(__builtin_return_address(0))) {
        return NO;
    }
    return [self pm_ps_txm_isProxyConnection];
}

- (NSString *) pm_ps_txm_remoteAddress {
    return ps_metrics_sanitized_remote_address(
        (NSURLSessionTaskTransactionMetrics *)self,
        [self pm_ps_txm_remoteAddress],
        __builtin_return_address(0)
    );
}

- (NSNumber *) pm_ps_txm_remotePort {
    return ps_metrics_sanitized_remote_port(
        (NSURLSessionTaskTransactionMetrics *)self,
        [self pm_ps_txm_remotePort],
        __builtin_return_address(0)
    );
}

- (NSString *) pm_ps_txm_localAddress {
    return ps_metrics_sanitized_local_address([self pm_ps_txm_localAddress], __builtin_return_address(0));
}

- (BOOL) pm_ps_nwtxm_isProxyConnection {
    if (ps_metrics_should_hide_proxy(__builtin_return_address(0))) {
        return NO;
    }
    return [self pm_ps_nwtxm_isProxyConnection];
}

- (NSString *) pm_ps_nwtxm_remoteAddress {
    return ps_metrics_sanitized_remote_address(
        (NSURLSessionTaskTransactionMetrics *)self,
        [self pm_ps_nwtxm_remoteAddress],
        __builtin_return_address(0)
    );
}

- (NSNumber *) pm_ps_nwtxm_remotePort {
    return ps_metrics_sanitized_remote_port(
        (NSURLSessionTaskTransactionMetrics *)self,
        [self pm_ps_nwtxm_remotePort],
        __builtin_return_address(0)
    );
}

- (NSString *) pm_ps_nwtxm_localAddress {
    return ps_metrics_sanitized_local_address([self pm_ps_nwtxm_localAddress], __builtin_return_address(0));
}

- (id<NSURLSessionTaskDelegate>) pm_ps_taskDelegate {
    return ps_unwrap_trust_proxy_if_app([self pm_ps_taskDelegate],
                                        [PTNetworkSessionTrustProxy class],
                                        __builtin_return_address(0));
}

PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionDataTask *,
    pm_ps_dataTaskWithRequest:(NSURLRequest *)request,
    request, request.URL, request.HTTPMethod, NO,
    pm_ps_dataTaskWithRequest:request)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionDataTask *,
    pm_ps_dataTaskWithRequest:(NSURLRequest *)request completionHandler:(PTURLSessionDataCompletion)completionHandler,
    request, request.URL, request.HTTPMethod, NO,
    pm_ps_dataTaskWithRequest:request completionHandler:completionHandler)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDataTask *,
    pm_ps_dataTaskWithURL:(NSURL *)url,
    url, @"GET", NO,
    pm_ps_dataTaskWithURL:url)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDataTask *,
    pm_ps_dataTaskWithURL:(NSURL *)url completionHandler:(PTURLSessionDataCompletion)completionHandler,
    url, @"GET", NO,
    pm_ps_dataTaskWithURL:url completionHandler:completionHandler)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData,
    request, request.URL, request.HTTPMethod ?: @"POST", NO,
    pm_ps_uploadTaskWithRequest:request fromData:bodyData)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData completionHandler:(PTURLSessionDataCompletion)completionHandler,
    request, request.URL, request.HTTPMethod ?: @"POST", NO,
    pm_ps_uploadTaskWithRequest:request fromData:bodyData completionHandler:completionHandler)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL,
    request, request.URL, request.HTTPMethod ?: @"POST", NO,
    pm_ps_uploadTaskWithRequest:request fromFile:fileURL)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL completionHandler:(PTURLSessionDataCompletion)completionHandler,
    request, request.URL, request.HTTPMethod ?: @"POST", NO,
    pm_ps_uploadTaskWithRequest:request fromFile:fileURL completionHandler:completionHandler)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithStreamedRequest:(NSURLRequest *)request,
    request, request.URL, request.HTTPMethod ?: @"POST", NO,
    pm_ps_uploadTaskWithStreamedRequest:request)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithResumeData:(NSData *)resumeData,
    nil, @"POST", NO,
    pm_ps_uploadTaskWithResumeData:resumeData)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionUploadTask *,
    pm_ps_uploadTaskWithResumeData:(NSData *)resumeData completionHandler:(PTURLSessionDataCompletion)completionHandler,
    nil, @"POST", NO,
    pm_ps_uploadTaskWithResumeData:resumeData completionHandler:completionHandler)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithRequest:(NSURLRequest *)request,
    request, request.URL, request.HTTPMethod, NO,
    pm_ps_downloadTaskWithRequest:request)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(PTURLSessionDownloadCompletion)completionHandler,
    request, request.URL, request.HTTPMethod, NO,
    pm_ps_downloadTaskWithRequest:request completionHandler:completionHandler)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithURL:(NSURL *)url,
    url, @"GET", NO,
    pm_ps_downloadTaskWithURL:url)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithURL:(NSURL *)url completionHandler:(PTURLSessionDownloadCompletion)completionHandler,
    url, @"GET", NO,
    pm_ps_downloadTaskWithURL:url completionHandler:completionHandler)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithResumeData:(NSData *)resumeData,
    nil, @"GET", NO,
    pm_ps_downloadTaskWithResumeData:resumeData)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionDownloadTask *,
    pm_ps_downloadTaskWithResumeData:(NSData *)resumeData completionHandler:(PTURLSessionDownloadCompletion)completionHandler,
    nil, @"GET", NO,
    pm_ps_downloadTaskWithResumeData:resumeData completionHandler:completionHandler)
PT_URLSESSION_REQ_TASK_SWIZZLE(NSURLSessionWebSocketTask *,
    pm_ps_webSocketTaskWithRequest:(NSURLRequest *)request,
    request, request.URL, request.HTTPMethod ?: @"GET", YES,
    pm_ps_webSocketTaskWithRequest:request)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionWebSocketTask *,
    pm_ps_webSocketTaskWithURL:(NSURL *)url,
    url, @"GET", YES,
    pm_ps_webSocketTaskWithURL:url)
PT_URLSESSION_TASK_SWIZZLE(NSURLSessionWebSocketTask *,
    pm_ps_webSocketTaskWithURL:(NSURL *)url protocols:(NSArray<NSString *> *)protocols,
    url, @"GET", YES,
    pm_ps_webSocketTaskWithURL:url protocols:protocols)

- (NSURLSessionStreamTask *) pm_ps_streamTaskWithHostName:(NSString *)hostname port:(NSInteger)port {
    const void *caller = __builtin_return_address(0);
    NSString *effHost = hostname;
    NSInteger effPort = port;
    if (![PTSafeMode isActive] && ps_nw_is_app_caller(caller) && hostname.length > 0 &&
        ps_should_block_host_cstr([hostname UTF8String]) != 0) {
        pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
        pt_telemetry_record_inproc_net(false, true, false);
        pt_net_flow_emit_deduped([hostname UTF8String], (uint16_t)port, NULL, PT_NET_FLOW_PROTO_TCP,
                                 PT_NET_FLOW_DISP_BLOCKED, PT_NET_FLOW_METHOD_CONNECT,
                                 PT_NET_FLOW_SRC_URLSESSION, NULL);
        effHost = @"0.0.0.0";
        effPort = 1;
    } else if (![PTSafeMode isActive] && !ps_is_effective_system_or_playtools_caller(caller) && hostname.length > 0 &&
               !ps_is_loopback_host_cstr([hostname UTF8String])) {
        pt_net_flow_emit_deduped([hostname UTF8String], (uint16_t)port, NULL, PT_NET_FLOW_PROTO_TCP,
                                 PT_NET_FLOW_DISP_DIRECT, PT_NET_FLOW_METHOD_CONNECT,
                                 PT_NET_FLOW_SRC_URLSESSION, NULL);
    }
    return [self pm_ps_streamTaskWithHostName:effHost port:effPort];
}

- (NSURLSessionStreamTask *) pm_ps_streamTaskWithNetService:(NSNetService *)service {
    return [self pm_ps_streamTaskWithNetService:service];
}

#undef PT_URLSESSION_REQ_TASK_SWIZZLE
#undef PT_URLSESSION_TASK_SWIZZLE

@end


static BOOL ps_is_loopback_or_proxy_host(const char *host, PSNetworkRuleSnapshot *snap);

__attribute__((visibility("hidden")))
@interface PTNetworkBlockProtocol : NSURLProtocol {
    _Atomic BOOL _cancelled;
}
@end

@implementation PTNetworkBlockProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!ps_is_network_blocking_possibly_active()) return NO;
    NSURL *url = request.URL;
    uint8_t proto = 0;
    if (url == nil || !ps_scheme_to_proto_and_port(url.scheme, &proto, NULL)) {
        return NO;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_rules();
    if (snap == nil || !snap.enabled) return NO;
    BOOL isHTTP = (proto == PT_NET_FLOW_PROTO_HTTP);
    BOOL isHTTPS = (proto == PT_NET_FLOW_PROTO_HTTPS);
    if ((isHTTP || isHTTPS) && snap.isBuiltInMITM && snap.proxyPort > 0 && snap.proxyHost.length > 0) {
        NSString *host = url.host;
        const char *hostCStr = (host.length > 0) ? [host UTF8String] : NULL;
        if (!ps_is_loopback_or_proxy_host(hostCStr, snap)) {
            if (isHTTP) {
                // Route plaintext HTTP through LocalMITMProxyServer so rules are enforced and captured uniformly.
                return NO;
            }
            BOOL mitmDecrypted = (snap.customCertificates.count > 0 &&
                                  ps_host_matches_mitm_scope(host, snap));
            if (mitmDecrypted || ps_should_block_host_cstr(hostCStr) != 0) {
                // MITM-decrypted HTTPS (full URL/regex/MOCK-200) and host-blocked CONNECT tunnels
                // are enforced and recorded by LocalMITMProxyServer.
                return NO;
            }
        }
    }
    return ps_should_block_url(url, NULL);
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    atomic_store_explicit(&_cancelled, false, memory_order_relaxed);
    BOOL mock200 = atomic_load_explicit(&s_net_mock200_cached, memory_order_relaxed);
    NSURL *reqURL = self.request.URL;
    char ruleBuf[32] = {0};
    if (reqURL != nil) {
        (void)ps_should_block_url_with_rule(reqURL, &mock200, ruleBuf, sizeof(ruleBuf));
    }
    NSString *scheme = reqURL.scheme;
    NSString *upgradeHdr = [self.request valueForHTTPHeaderField:@"Upgrade"];
    if ((scheme != nil &&
         ([scheme caseInsensitiveCompare:@"ws"] == NSOrderedSame ||
          [scheme caseInsensitiveCompare:@"wss"] == NSOrderedSame)) ||
        (upgradeHdr != nil && [upgradeHdr caseInsensitiveCompare:@"websocket"] == NSOrderedSame)) {
        mock200 = NO;
    }
    if (atomic_load_explicit(&_cancelled, memory_order_acquire)) {
        return;
    }
    pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
    pt_telemetry_record_inproc_net(true, false, mock200 ? true : false);
    if (reqURL != nil) {
        uint8_t proto = 0;
        uint16_t port = 0;
        NSString *host = nil;
        NSString *path = nil;
        if (ps_net_flow_url_parts(reqURL, &proto, &port, &host, &path)) {
            if (upgradeHdr != nil && [upgradeHdr caseInsensitiveCompare:@"websocket"] == NSOrderedSame) {
                proto = (proto == PT_NET_FLOW_PROTO_HTTPS) ? PT_NET_FLOW_PROTO_WSS : PT_NET_FLOW_PROTO_WS;
            }
            pt_net_flow_emit_deduped(
                [host UTF8String],
                port,
                [path UTF8String],
                proto,
                mock200 ? PT_NET_FLOW_DISP_MOCK200 : PT_NET_FLOW_DISP_BLOCKED,
                ps_net_flow_method_id(self.request.HTTPMethod),
                PT_NET_FLOW_SRC_URLSESSION,
                ruleBuf[0] != '\0' ? ruleBuf : NULL
            );
        }
    }
    if (mock200) {
        static NSData *s_mockBody = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            s_mockBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
        });
        NSURL *url = reqURL ?: [NSURL URLWithString:@"https://localhost/"];
        BOOL isHead = (self.request.HTTPMethod != nil &&
                       [self.request.HTTPMethod caseInsensitiveCompare:@"HEAD"] == NSOrderedSame);
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:url
                                                              statusCode:200
                                                             HTTPVersion:@"HTTP/1.1"
                                                            headerFields:@{
                                                                @"Content-Type": @"application/json; charset=utf-8",
                                                                @"Content-Length": @"2"
                                                            }];
        [self.client URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (!isHead && !atomic_load_explicit(&_cancelled, memory_order_acquire)) {
            [self.client URLProtocol:self didLoadData:s_mockBody];
        }
        if (!atomic_load_explicit(&_cancelled, memory_order_acquire)) {
            [self.client URLProtocolDidFinishLoading:self];
        }
    } else {
        NSError *err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
        if (!atomic_load_explicit(&_cancelled, memory_order_acquire)) {
            [self.client URLProtocol:self didFailWithError:err];
        }
    }
}

- (void)stopLoading {
    atomic_store_explicit(&_cancelled, true, memory_order_release);
}

@end

__attribute__((visibility("hidden")))
@interface PTNetworkDirectBlockProtocol : PTNetworkBlockProtocol
@end

@implementation PTNetworkDirectBlockProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!ps_is_network_blocking_possibly_active()) return NO;
    NSURL *url = request.URL;
    if (url == nil || !ps_scheme_to_proto_and_port(url.scheme, NULL, NULL)) {
        return NO;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_rules();
    if (snap == nil || !snap.enabled) return NO;
    // Never defer to LocalMITMProxyServer: this protocol is attached to sessions that use
    // an app-supplied custom proxy and therefore bypass MacOver's local MITM server.
    return ps_should_block_url(url, NULL);
}

@end

__attribute__((visibility("hidden"))) void ps_install_network_blocker_hooks(void) {
    if ([PTSafeMode isActive]) {
        return;
    }
    static const char *const kHiddenClasses[] = {
        "PTNetworkBlockProtocol",
        "PTNetworkDirectBlockProtocol",
        "PTNetworkWKNavigationTrustProxy",
        "PTNetworkSessionTrustProxy",
    };
    for (size_t i = 0; i < sizeof(kHiddenClasses) / sizeof(kHiddenClasses[0]); i++) {
        pt_register_hidden_class(kHiddenClasses[i]);
    }
    // Register unconditionally outside Safe Mode so live rule reloads work even when
    // rules start disabled at process launch; +canInitWithRequest: fast-exits atomically.
    [NSURLProtocol registerClass:[PTNetworkBlockProtocol class]];
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (ps_has_active_rules(snap)) {
        PT_DEBUG_TRACE("network", "installing network blocker hooks hosts=%lu urls=%lu regex=%lu",
                       (unsigned long)snap.hostRuleCount,
                       (unsigned long)snap.urlRuleCount,
                       (unsigned long)snap.regexRuleCount);
    }
    Class cfgCls = objc_getClass("NSURLSessionConfiguration");
    static const pt_net_swizzle_spec_t kCfgClsSwizzles[] = {
        { "defaultSessionConfiguration", "pm_defaultSessionConfiguration", YES, NO },
        { "ephemeralSessionConfiguration", "pm_ephemeralSessionConfiguration", YES, NO },
        { "backgroundSessionConfigurationWithIdentifier:", "pm_backgroundSessionConfigurationWithIdentifier:", YES, YES },
    };
    ps_apply_net_swizzles(cfgCls, kCfgClsSwizzles, sizeof(kCfgClsSwizzles) / sizeof(kCfgClsSwizzles[0]));
    NSURLSessionConfiguration *sampleCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    ps_swizzle_cfg_instance_methods_if_needed(sampleCfg != nil ? object_getClass(sampleCfg) : cfgCls);

    static const pt_net_swizzle_spec_t kSessionSwizzles[] = {
        { "sharedSession", "pm_sharedSession", YES, NO },
        { "sessionWithConfiguration:", "pm_sessionWithConfiguration:", YES, NO },
        { "sessionWithConfiguration:delegate:delegateQueue:", "pm_sessionWithConfiguration:delegate:delegateQueue:", YES, NO },
        { "delegate", "pm_ps_sessionDelegate", NO, NO },
        { "dataTaskWithRequest:", "pm_ps_dataTaskWithRequest:", NO, NO },
        { "dataTaskWithRequest:completionHandler:", "pm_ps_dataTaskWithRequest:completionHandler:", NO, NO },
        { "dataTaskWithURL:", "pm_ps_dataTaskWithURL:", NO, NO },
        { "dataTaskWithURL:completionHandler:", "pm_ps_dataTaskWithURL:completionHandler:", NO, NO },
        { "uploadTaskWithRequest:fromData:", "pm_ps_uploadTaskWithRequest:fromData:", NO, NO },
        { "uploadTaskWithRequest:fromData:completionHandler:", "pm_ps_uploadTaskWithRequest:fromData:completionHandler:", NO, NO },
        { "uploadTaskWithRequest:fromFile:", "pm_ps_uploadTaskWithRequest:fromFile:", NO, NO },
        { "uploadTaskWithRequest:fromFile:completionHandler:", "pm_ps_uploadTaskWithRequest:fromFile:completionHandler:", NO, NO },
        { "uploadTaskWithStreamedRequest:", "pm_ps_uploadTaskWithStreamedRequest:", NO, NO },
        { "uploadTaskWithResumeData:", "pm_ps_uploadTaskWithResumeData:", NO, YES },
        { "uploadTaskWithResumeData:completionHandler:", "pm_ps_uploadTaskWithResumeData:completionHandler:", NO, YES },
        { "downloadTaskWithRequest:", "pm_ps_downloadTaskWithRequest:", NO, NO },
        { "downloadTaskWithRequest:completionHandler:", "pm_ps_downloadTaskWithRequest:completionHandler:", NO, NO },
        { "downloadTaskWithURL:", "pm_ps_downloadTaskWithURL:", NO, NO },
        { "downloadTaskWithURL:completionHandler:", "pm_ps_downloadTaskWithURL:completionHandler:", NO, NO },
        { "downloadTaskWithResumeData:", "pm_ps_downloadTaskWithResumeData:", NO, YES },
        { "downloadTaskWithResumeData:completionHandler:", "pm_ps_downloadTaskWithResumeData:completionHandler:", NO, YES },
        { "streamTaskWithHostName:port:", "pm_ps_streamTaskWithHostName:port:", NO, YES },
        { "streamTaskWithNetService:", "pm_ps_streamTaskWithNetService:", NO, YES },
        { "webSocketTaskWithRequest:", "pm_ps_webSocketTaskWithRequest:", NO, YES },
        { "webSocketTaskWithURL:", "pm_ps_webSocketTaskWithURL:", NO, YES },
        { "webSocketTaskWithURL:protocols:", "pm_ps_webSocketTaskWithURL:protocols:", NO, YES },
    };
    ps_apply_net_swizzles(objc_getClass("NSURLSession"), kSessionSwizzles, sizeof(kSessionSwizzles) / sizeof(kSessionSwizzles[0]));

    static const pt_net_swizzle_spec_t kTaskSwizzles[] = {
        { "setDelegate:", "pm_ps_setTaskDelegate:", NO, YES },
        { "delegate", "pm_ps_taskDelegate", NO, YES },
    };
    ps_apply_net_swizzles(objc_getClass("NSURLSessionTask"), kTaskSwizzles, sizeof(kTaskSwizzles) / sizeof(kTaskSwizzles[0]));

    static const pt_net_swizzle_spec_t kTxMetricsSwizzles[] = {
        { "isProxyConnection", "pm_ps_txm_isProxyConnection", NO, YES },
        { "remoteAddress", "pm_ps_txm_remoteAddress", NO, YES },
        { "remotePort", "pm_ps_txm_remotePort", NO, YES },
        { "localAddress", "pm_ps_txm_localAddress", NO, YES },
    };
    ps_apply_net_swizzles(
        objc_getClass("NSURLSessionTaskTransactionMetrics"),
        kTxMetricsSwizzles,
        sizeof(kTxMetricsSwizzles) / sizeof(kTxMetricsSwizzles[0])
    );

    Class nwMetricsCls = objc_getClass("NWURLSessionTaskTransactionMetrics");
    if (nwMetricsCls != Nil) {
        static const pt_net_swizzle_spec_t kNwTxMetricsSwizzles[] = {
            { "isProxyConnection", "pm_ps_nwtxm_isProxyConnection", NO, YES },
            { "remoteAddress", "pm_ps_nwtxm_remoteAddress", NO, YES },
            { "remotePort", "pm_ps_nwtxm_remotePort", NO, YES },
            { "localAddress", "pm_ps_nwtxm_localAddress", NO, YES },
        };
        ps_apply_net_swizzles(
            nwMetricsCls,
            kNwTxMetricsSwizzles,
            sizeof(kNwTxMetricsSwizzles) / sizeof(kNwTxMetricsSwizzles[0])
        );
    }

    ps_install_webkit_network_hooks_if_loaded();
    ps_install_nw_description_hooks();
    ps_install_nehotspot_hooks_if_loaded();
}

@interface PSSwizzleHooks (PlayShadowWebKitNetwork)
@end

@implementation PSSwizzleHooks (PlayShadowWebKitNetwork)

+ (id) pm_wk_ds_defaultDataStore {
    id store = [self pm_wk_ds_defaultDataStore];
    ps_apply_proxy_to_wk_data_store(store);
    return store;
}

+ (id) pm_wk_ds_nonPersistentDataStore {
    id store = [self pm_wk_ds_nonPersistentDataStore];
    ps_apply_proxy_to_wk_data_store(store);
    return store;
}

+ (id) pm_wk_ds_dataStoreForIdentifier:(NSUUID *)identifier {
    id store = [self pm_wk_ds_dataStoreForIdentifier:identifier];
    ps_apply_proxy_to_wk_data_store(store);
    return store;
}

- (void) pm_wk_ds_setProxyConfigurations:(NSArray *)proxyConfigurations {
    if (proxyConfigurations.count == 0 && ![PTSafeMode isActive]) {
        PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
        if (snap != nil && snap.proxyHost.length > 0 && snap.proxyPort > 0) {
            id proxyCfg = ps_create_nw_proxy_config_for_snapshot(snap);
            if (proxyCfg != nil) {
                [self pm_wk_ds_setProxyConfigurations:@[ proxyCfg ]];
                objc_setAssociatedObject(self, &s_ptWKDataStoreProxyAppliedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return;
            }
        }
    }
    objc_setAssociatedObject(self, &s_ptWKDataStoreProxyAppliedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_wk_ds_setProxyConfigurations:proxyConfigurations];
}

- (NSArray *) pm_wk_ds_proxyConfigurations {
    const void *caller = __builtin_return_address(0);
    NSArray *configs = [self pm_wk_ds_proxyConfigurations];
    if (configs.count == 0 || ps_is_effective_system_or_playtools_caller(caller)) {
        return configs;
    }
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && snap.hideProxyFromApp && pt_is_bypass_enabled() &&
        [objc_getAssociatedObject(self, &s_ptWKDataStoreProxyAppliedKey) boolValue]) {
        return nil;
    }
    return configs;
}

- (void) pm_wk_setNavigationDelegate:(id)navigationDelegate {
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && snap.customCertificates.count > 0) {
        id unwrapped = navigationDelegate;
        if (unwrapped != nil && object_getClass(unwrapped) == [PTNetworkWKNavigationTrustProxy class]) {
            unwrapped = ((PTNetworkWKNavigationTrustProxy *)unwrapped).target;
        }
        PTNetworkWKNavigationTrustProxy *proxy = [[PTNetworkWKNavigationTrustProxy alloc] initWithTarget:unwrapped];
        objc_setAssociatedObject(self, &s_ptWKNavTrustProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self pm_wk_setNavigationDelegate:proxy];
        return;
    }
    objc_setAssociatedObject(self, &s_ptWKNavTrustProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_wk_setNavigationDelegate:navigationDelegate];
}

- (id) pm_wk_navigationDelegate {
    return ps_unwrap_trust_proxy_if_app([self pm_wk_navigationDelegate],
                                        [PTNetworkWKNavigationTrustProxy class],
                                        __builtin_return_address(0));
}

@end

__attribute__((visibility("hidden"))) void ps_install_webkit_network_hooks_if_loaded(void) {
    if ([PTSafeMode isActive]) {
        return;
    }
    static os_unfair_lock s_wkNetHookLock = OS_UNFAIR_LOCK_INIT;
    static BOOL s_wkDataStoreHooked = NO;
    static BOOL s_wkWebViewNetHooked = NO;
    static _Atomic bool s_wk_net_all_done = false;
    if (atomic_load_explicit(&s_wk_net_all_done, memory_order_acquire)) {
        return;
    }

    Class dsCls = Nil;
    Class wkCls = Nil;
    BOOL needDS = NO;
    BOOL needWK = NO;

    os_unfair_lock_lock(&s_wkNetHookLock);
    if (!s_wkDataStoreHooked) {
        dsCls = objc_getClass("WKWebsiteDataStore");
        if (dsCls != Nil) {
            s_wkDataStoreHooked = YES;
            needDS = YES;
        }
    }
    if (!s_wkWebViewNetHooked) {
        wkCls = objc_getClass("WKWebView");
        if (wkCls != Nil) {
            s_wkWebViewNetHooked = YES;
            needWK = YES;
        }
    }
    BOOL wkNetAllDone = (s_wkDataStoreHooked && s_wkWebViewNetHooked);
    os_unfair_lock_unlock(&s_wkNetHookLock);
    if (wkNetAllDone) {
        atomic_store_explicit(&s_wk_net_all_done, true, memory_order_release);
    }

    if (needDS) {
        static const pt_net_swizzle_spec_t kDSSwizzles[] = {
            { "defaultDataStore", "pm_wk_ds_defaultDataStore", YES, YES },
            { "nonPersistentDataStore", "pm_wk_ds_nonPersistentDataStore", YES, YES },
            { "dataStoreForIdentifier:", "pm_wk_ds_dataStoreForIdentifier:", YES, YES },
            { "setProxyConfigurations:", "pm_wk_ds_setProxyConfigurations:", NO, YES },
            { "proxyConfigurations", "pm_wk_ds_proxyConfigurations", NO, YES },
        };
        ps_apply_net_swizzles(dsCls, kDSSwizzles, sizeof(kDSSwizzles) / sizeof(kDSSwizzles[0]));
    }
    if (needWK) {
        static const pt_net_swizzle_spec_t kWKSwizzles[] = {
            { "setNavigationDelegate:", "pm_wk_setNavigationDelegate:", NO, YES },
            { "navigationDelegate", "pm_wk_navigationDelegate", NO, YES },
        };
        ps_apply_net_swizzles(wkCls, kWKSwizzles, sizeof(kWKSwizzles) / sizeof(kWKSwizzles[0]));
    }
}



static OSStatus pt_SecTrustCreateWithCertificates(CFTypeRef certificates,
                                                  CFTypeRef policies,
                                                  SecTrustRef *trust) {
    OSStatus st = SecTrustCreateWithCertificates(certificates, policies, trust);
    if (st == errSecSuccess && trust != NULL && *trust != NULL) {
        ps_trust_state_reset(*trust);
    }
    return st;
}

static OSStatus pt_SecTrustSetAnchorCertificates(SecTrustRef trust, CFArrayRef anchorCertificates) {
    OSStatus st = SecTrustSetAnchorCertificates(trust, anchorCertificates);
    if (st == errSecSuccess && trust != NULL) {
        // Security.framework implicitly disables built-in anchors when non-NULL custom anchors are set,
        // and restores them when anchorCertificates is NULL.
        ps_trust_state_set_anchors_only(trust, anchorCertificates != NULL ? YES : NO);
    }
    return st;
}

static OSStatus pt_SecTrustSetAnchorCertificatesOnly(SecTrustRef trust, Boolean anchorCertificatesOnly) {
    OSStatus st = SecTrustSetAnchorCertificatesOnly(trust, anchorCertificatesOnly);
    if (st == errSecSuccess && trust != NULL) {
        ps_trust_state_set_anchors_only(trust, anchorCertificatesOnly ? YES : NO);
    }
    return st;
}

static OSStatus pt_SecTrustGetTrustResult(SecTrustRef trust, SecTrustResultType *result) {
    if (trust == NULL || result == NULL) {
        return errSecParam;
    }
    SecTrustResultType synth = kSecTrustResultInvalid;
    if (ps_trust_state_get_synthetic_result(trust, &synth)) {
        *result = synth;
        return errSecSuccess;
    }
    return SecTrustGetTrustResult(trust, result);
}

#define PT_SECTRUST_CLONE_FORWARD_1(retType, attr, fn) \
    static retType pt_##fn(SecTrustRef trust) attr { \
        SecTrustRef clone = ps_trust_state_copy_evaluated_clone(trust); \
        retType res = fn(clone != NULL ? clone : trust); \
        if (clone != NULL) { CFRelease(clone); } \
        return res; \
    }

PT_SECTRUST_CLONE_FORWARD_1(SecKeyRef, CF_RETURNS_RETAINED, SecTrustCopyKey)
PT_SECTRUST_CLONE_FORWARD_1(CFArrayRef, CF_RETURNS_RETAINED, SecTrustCopyCertificateChain)
PT_SECTRUST_CLONE_FORWARD_1(CFDictionaryRef, CF_RETURNS_RETAINED, SecTrustCopyResult)

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_SECTRUST_CLONE_FORWARD_1(SecKeyRef, CF_RETURNS_RETAINED, SecTrustCopyPublicKey)
PT_SECTRUST_CLONE_FORWARD_1(CFIndex, , SecTrustGetCertificateCount)

static SecCertificateRef pt_SecTrustGetCertificateAtIndex(SecTrustRef trust, CFIndex ix) {
    SecTrustRef clone = ps_trust_state_copy_evaluated_clone(trust);
    SecCertificateRef cert = SecTrustGetCertificateAtIndex(clone != NULL ? clone : trust, ix);
    if (clone != NULL) { CFRelease(clone); }
    return cert;
}
#pragma clang diagnostic pop
#undef PT_SECTRUST_CLONE_FORWARD_1

static inline BOOL ps_trust_result_is_trusted(SecTrustResultType r) {
    return (r == kSecTrustResultUnspecified || r == kSecTrustResultProceed);
}

static BOOL ps_try_custom_ca_fallback(SecTrustRef trust, SecTrustResultType *outSyntheticResult) {
    if (trust == NULL) {
        return NO;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    if (!ps_should_apply_custom_ca_for_trust(trust, snap) ||
        !ps_evaluate_trust_with_custom_anchors(trust, snap, NULL)) {
        return NO;
    }
    if (outSyntheticResult != NULL) {
        SecTrustResultType syn = kSecTrustResultUnspecified;
        (void)ps_trust_state_get_synthetic_result(trust, &syn);
        *outSyntheticResult = syn;
    }
    return YES;
}

static bool pt_SecTrustEvaluateWithError(SecTrustRef trust, CFErrorRef *error) {
    @autoreleasepool {
        CFErrorRef firstErr = NULL;
        bool ok = SecTrustEvaluateWithError(trust, &firstErr);
        if (ok) {
            if (trust != NULL) {
                ps_trust_state_clear_synthetic_result(trust);
            }
            if (error != NULL) {
                *error = NULL;
            }
            if (firstErr != NULL) {
                CFRelease(firstErr);
            }
            return true;
        }
        if (ps_try_custom_ca_fallback(trust, NULL)) {
            if (firstErr != NULL) CFRelease(firstErr);
            if (error != NULL) *error = NULL;
            return true;
        }
        if (error != NULL) {
            *error = firstErr;
        } else if (firstErr != NULL) {
            CFRelease(firstErr);
        }
        return false;
    }
}

static OSStatus pt_SecTrustEvaluateAsyncWithError(
    SecTrustRef trust,
    dispatch_queue_t queue,
    SecTrustWithErrorCallback result
) {
    if (result == nil) {
        return errSecParam;
    }
    SecTrustWithErrorCallback origResult = [result copy];
    return SecTrustEvaluateAsyncWithError(trust, queue, ^(SecTrustRef tRef, bool ok, CFErrorRef err) {
        if (ok && tRef != NULL) {
            ps_trust_state_clear_synthetic_result(tRef);
        } else if (!ok && ps_try_custom_ca_fallback(tRef, NULL)) {
            origResult(tRef, true, NULL);
            return;
        }
        origResult(tRef, ok, err);
    });
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static OSStatus pt_SecTrustEvaluate(SecTrustRef trust, SecTrustResultType *result) {
    OSStatus status = SecTrustEvaluate(trust, result);
    if (status == errSecSuccess && result != NULL && ps_trust_result_is_trusted(*result)) {
        if (trust != NULL) {
            ps_trust_state_clear_synthetic_result(trust);
        }
        return status;
    }
    SecTrustResultType evaluatedResult = kSecTrustResultUnspecified;
    if (ps_try_custom_ca_fallback(trust, &evaluatedResult)) {
        if (result != NULL) {
            *result = evaluatedResult;
        }
        return errSecSuccess;
    }
    return status;
}

static OSStatus pt_SecTrustEvaluateAsync(
    SecTrustRef trust,
    dispatch_queue_t queue,
    SecTrustCallback result
) {
    if (result == nil) {
        return errSecParam;
    }
    SecTrustCallback origResult = [result copy];
    return SecTrustEvaluateAsync(trust, queue, ^(SecTrustRef tRef, SecTrustResultType trustResult) {
        if (tRef != NULL && ps_trust_result_is_trusted(trustResult)) {
            ps_trust_state_clear_synthetic_result(tRef);
        } else if (!ps_trust_result_is_trusted(trustResult)) {
            SecTrustResultType customResult = kSecTrustResultUnspecified;
            if (ps_try_custom_ca_fallback(tRef, &customResult)) {
                origResult(tRef, customResult);
                return;
            }
        }
        origResult(tRef, trustResult);
    });
}
#pragma clang diagnostic pop

static void ps_attach_custom_ca_verify_block(sec_protocol_options_t secOpts) {
    if (secOpts == nil) return;
    dispatch_queue_t verifyQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    sec_protocol_options_set_verify_block(
        secOpts,
        ^(sec_protocol_metadata_t metadata __unused, sec_trust_t trust, sec_protocol_verify_complete_t complete) {
            SecTrustRef trustRef = sec_trust_copy_ref(trust);
            if (trustRef != NULL) {
                CFErrorRef cfErr = NULL;
                bool ok = pt_SecTrustEvaluateWithError(trustRef, &cfErr);
                if (cfErr != NULL) CFRelease(cfErr);
                CFRelease(trustRef);
                complete(ok);
            } else {
                complete(false);
            }
        },
        verifyQueue
    );
}

static NW_RETURNS_RETAINED nw_protocol_options_t pt_nw_tls_create_options(void) {
    nw_protocol_options_t opts = nw_tls_create_options();
    if (opts != nil && ![PTSafeMode isActive]) {
        PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
        if (snap != nil && snap.customCertificates.count > 0) {
            sec_protocol_options_t secOpts = nw_tls_copy_sec_protocol_options(opts);
            ps_attach_custom_ca_verify_block(secOpts);
        }
    }
    return opts;
}

static const char s_ptNWParamsProxyAppliedKey = 0;

static BOOL ps_is_loopback_or_proxy_host(const char *host, PSNetworkRuleSnapshot *snap) {
    if (ps_is_loopback_host_cstr(host)) {
        return YES;
    }
    return (snap != nil && snap.proxyHost.length > 0 &&
            strcasecmp(host, snap.proxyHost.UTF8String) == 0);
}

static BOOL ps_is_loopback_proxy_url(CFURLRef urlRef, PSNetworkRuleSnapshot *snap) {
    if (urlRef == NULL) {
        return YES;
    }
    NSURL *nsurl = (__bridge NSURL *)urlRef;
    NSString *scheme = nsurl.scheme.lowercaseString;
    if (scheme.length == 0 ||
        [scheme isEqualToString:@"file"] ||
        [scheme isEqualToString:@"about"] ||
        [scheme isEqualToString:@"data"]) {
        return YES;
    }
    NSString *host = nsurl.host;
    if (host.length == 0) {
        return YES;
    }
    return ps_is_loopback_or_proxy_host(host.UTF8String, snap);
}

static void ps_apply_nw_proxy_if_needed(nw_parameters_t params, PSNetworkRuleSnapshot *snap) {
    if (params == nil || snap == nil || snap.proxyHost.length == 0 || snap.proxyPort <= 0) {
        return;
    }
    if (objc_getAssociatedObject(params, &s_ptNWParamsProxyAppliedKey) != nil) {
        return;
    }
    nw_proxy_config_t proxyCfg = ps_create_nw_proxy_config_for_snapshot(snap);
    if (proxyCfg != nil) {
        nw_privacy_context_t privacyCtx = nw_privacy_context_create("DefaultPrivacyContext");
        if (privacyCtx != nil) {
            nw_privacy_context_add_proxy(privacyCtx, proxyCfg);
            nw_parameters_set_privacy_context(params, privacyCtx);
            objc_setAssociatedObject(params, &s_ptNWParamsProxyAppliedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

static NW_RETURNS_RETAINED nw_parameters_t pt_nw_parameters_create_secure_tcp(
    nw_parameters_configure_protocol_block_t configure_tls,
    nw_parameters_configure_protocol_block_t configure_tcp
) {
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    nw_parameters_configure_protocol_block_t effectiveTLS = configure_tls;
    nw_parameters_configure_protocol_block_t copiedOrigTLS = nil;

    if (snap != nil && snap.customCertificates.count > 0 &&
        configure_tls != NULL && configure_tls != NW_PARAMETERS_DISABLE_PROTOCOL) {
        BOOL hasUserBlock = (configure_tls != NW_PARAMETERS_DEFAULT_CONFIGURATION);
        copiedOrigTLS = hasUserBlock ? [configure_tls copy] : nil;
        BOOL allowPinBypass = snap.mitmAllowPinningBypass;
        effectiveTLS = ^(nw_protocol_options_t options) {
            sec_protocol_options_t secOpts = nw_tls_copy_sec_protocol_options(options);
            if (!allowPinBypass) {
                ps_attach_custom_ca_verify_block(secOpts);
                if (copiedOrigTLS != nil) {
                    copiedOrigTLS(options);
                }
            } else {
                if (copiedOrigTLS != nil) {
                    copiedOrigTLS(options);
                }
                ps_attach_custom_ca_verify_block(secOpts);
            }
        };
    }

    if (effectiveTLS == NULL) {
        effectiveTLS = NW_PARAMETERS_DEFAULT_CONFIGURATION;
    }
    nw_parameters_configure_protocol_block_t effectiveTCP = configure_tcp != NULL
        ? configure_tcp
        : NW_PARAMETERS_DEFAULT_CONFIGURATION;
    nw_parameters_t params = nw_parameters_create_secure_tcp(effectiveTLS, effectiveTCP);
    return params;
}

static NW_RETURNS_RETAINED nw_connection_t pt_nw_connection_create(
    nw_endpoint_t endpoint,
    nw_parameters_t parameters
) {
    if (endpoint == nil || parameters == nil) {
        return nil;
    }
    @autoreleasepool {
        const void *caller = __builtin_return_address(0);
        nw_endpoint_t effectiveEndpoint = endpoint;
        nw_parameters_t effectiveParams = parameters;
        BOOL isSafeMode = [PTSafeMode isActive];
        PSNetworkRuleSnapshot *snap = isSafeMode ? nil : ps_get_network_snapshot();
        BOOL hasProxy = (snap != nil && snap.proxyHost.length > 0 && snap.proxyPort > 0);
        BOOL hasRules = ps_has_active_rules(snap);
        BOOL isAppCaller = (!isSafeMode && ps_nw_is_app_caller(caller));
        if (hasProxy || hasRules || isAppCaller) {
            nw_endpoint_type_t endpointType = nw_endpoint_get_type(endpoint);
            char addrBuf[INET6_ADDRSTRLEN] = {0};
            const char *host = NULL;
            uint16_t port = 0;
            NSURL *parsedURL = nil;
            BOOL eligibleTarget = NO;
            if (endpointType == nw_endpoint_type_host) {
                host = nw_endpoint_get_hostname(endpoint);
                port = nw_endpoint_get_port(endpoint);
                eligibleTarget = !ps_is_loopback_or_proxy_host(host, snap);
            } else if (endpointType == nw_endpoint_type_url) {
                const char *urlStr = nw_endpoint_get_url(endpoint);
                if (urlStr != NULL) {
                    parsedURL = [NSURL URLWithString:[NSString stringWithUTF8String:urlStr]];
                    if (parsedURL != nil) {
                        host = parsedURL.host.UTF8String;
                        uint16_t defPort = 0;
                        (void)ps_scheme_to_proto_and_port(parsedURL.scheme, NULL, &defPort);
                        port = (parsedURL.port != nil) ? (uint16_t)parsedURL.port.unsignedShortValue : defPort;
                        eligibleTarget = !ps_is_loopback_proxy_url((__bridge CFURLRef)parsedURL, snap);
                    }
                }
            } else if (endpointType == nw_endpoint_type_address) {
                const struct sockaddr *sa = nw_endpoint_get_address(endpoint);
                if (sa != NULL) {
                    if (sa->sa_family == AF_INET) {
                        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
                        inet_ntop(AF_INET, &sin->sin_addr, addrBuf, sizeof(addrBuf));
                        port = ntohs(sin->sin_port);
                    } else if (sa->sa_family == AF_INET6) {
                        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
                        inet_ntop(AF_INET6, &sin6->sin6_addr, addrBuf, sizeof(addrBuf));
                        port = ntohs(sin6->sin6_port);
                    }
                }
                if (addrBuf[0] != '\0') {
                    host = addrBuf;
                    eligibleTarget = !ps_is_loopback_or_proxy_host(host, snap);
                }
            }
            if (eligibleTarget && host != NULL && host[0] != '\0') {
                BOOL isUDP = NO;
                nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(parameters);
                if (stack != nil) {
                    nw_protocol_options_t transport = nw_protocol_stack_copy_transport_protocol(stack);
                    if (transport != nil) {
                        nw_protocol_definition_t transportDef = nw_protocol_options_copy_definition(transport);
                        nw_protocol_definition_t udpDef = nw_protocol_copy_udp_definition();
                        if (transportDef != nil && udpDef != nil) {
                            isUDP = nw_protocol_definition_is_equal(transportDef, udpDef);
                        }
                    }
                }
                BOOL blockedFlow = NO;
                BOOL deferToMITM = (!isUDP && snap != nil && snap.isBuiltInMITM && hasProxy &&
                                    (port == 80 || port == 443 || port == 8080 || port == 8443));
                BOOL matchedRule = (hasRules &&
                                    ((parsedURL != nil && ps_should_block_url(parsedURL, NULL)) ||
                                     ps_should_block_host_cstr(host) != 0));
                if (matchedRule && !deferToMITM) {
                    blockedFlow = YES;
                    pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
                    pt_telemetry_record_inproc_net(false, true, false);
                    PT_DEBUG_TRACE("network", "blocked %s nw_connection host=%s port=%u",
                                   isUDP ? "UDP/QUIC" : "TCP", host, (unsigned)port);
                    effectiveEndpoint = nw_endpoint_create_host("0.0.0.0", "1");
                } else if (isUDP) {
                    BOOL shouldBlockUDP = NO;
                    if (snap != nil && snap.isBuiltInMITM && hasProxy && port == 443) {
                        // Force QUIC/HTTP3 over UDP/443 to fail over to TCP/HTTPS so traffic
                        // traverses LocalMITMProxyServer when MITM or network rules are active.
                        if (ps_host_matches_mitm_scope([NSString stringWithUTF8String:host], snap) ||
                            snap.mitmAllHosts) {
                            shouldBlockUDP = YES;
                        }
                    }
                    if (shouldBlockUDP) {
                        blockedFlow = YES;
                        pt_shield_hit(PT_SHIELD_INPROC_NET_RULE);
                        pt_telemetry_record_inproc_net(false, true, false);
                        PT_DEBUG_TRACE("network", "blocked UDP/QUIC nw_connection host=%s port=%u",
                                       host, (unsigned)port);
                        effectiveEndpoint = nw_endpoint_create_host("0.0.0.0", "1");
                    }
                } else if (hasProxy) {
                    nw_parameters_t copied = nw_parameters_copy(parameters);
                    if (copied != nil) {
                        ps_apply_nw_proxy_if_needed(copied, snap);
                        effectiveParams = copied;
                    } else {
                        ps_apply_nw_proxy_if_needed(effectiveParams, snap);
                    }
                }

                if (isAppCaller && !ps_is_loopback_host_cstr(host)) {
                    BOOL handledByMITM = (snap != nil && snap.isBuiltInMITM && hasProxy && !isUDP);
                    if (blockedFlow || !handledByMITM) {
                        uint8_t proto = isUDP ? ((port == 443) ? PT_NET_FLOW_PROTO_QUIC : PT_NET_FLOW_PROTO_UDP)
                                              : PT_NET_FLOW_PROTO_TCP;
                        NSString *urlPath = parsedURL.path;
                        pt_net_flow_emit_deduped(
                            host,
                            port,
                            (urlPath.length > 0) ? [urlPath UTF8String] : NULL,
                            proto,
                            blockedFlow ? PT_NET_FLOW_DISP_BLOCKED : PT_NET_FLOW_DISP_DIRECT,
                            isUDP ? PT_NET_FLOW_METHOD_UDP : PT_NET_FLOW_METHOD_CONNECT,
                            PT_NET_FLOW_SRC_NWCONN,
                            NULL
                        );
                    }
                }
            }
        }
        return nw_connection_create(effectiveEndpoint, effectiveParams);
    }
}

static NSMutableDictionary *ps_copy_merged_proxy_dictionary(CFDictionaryRef orig, PSNetworkRuleSnapshot *snap) {
    NSMutableDictionary *merged = orig != NULL
        ? [(__bridge NSDictionary *)orig mutableCopy]
        : [NSMutableDictionary dictionary];
    [merged removeObjectsForKeys:@[
        @"HTTPEnable", @"HTTPProxy", @"HTTPPort",
        @"HTTPSEnable", @"HTTPSProxy", @"HTTPSPort",
        @"SOCKSEnable", @"SOCKSProxy", @"SOCKSPort",
        @"ProxyAutoConfigEnable", @"ProxyAutoConfigURLString",
        @"ProxyAutoDiscoveryEnable", @"ExceptionsList", @"__SCOPED__"
    ]];
    if (snap.activeProxyDictionary.count > 0) {
        [merged addEntriesFromDictionary:snap.activeProxyDictionary];
    }
    return merged;
}

static BOOL ps_nw_is_app_caller(const void *caller) {
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        return YES;
    }
    if (caller != NULL && !pt_is_address_in_playtools(caller)) {
        const char *img = dyld_image_path_containing_address(caller);
        if (img != NULL && strstr(img, "libswiftNetwork") != NULL) {
            return YES;
        }
    }
    return NO;
}

static NSString *ps_sanitize_nw_desc_string(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) {
        return raw;
    }
    NSString *s = [raw stringByReplacingOccurrencesOfString:@"wired"
                                                withString:@"wifi"
                                                   options:NSCaseInsensitiveSearch
                                                     range:NSMakeRange(0, raw.length)];
    PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
    if (snap != nil && (snap.hideProxyFromApp || pt_is_bypass_enabled())) {
        if (snap.proxyHost.length > 0 && snap.proxyPort > 0) {
            NSString *needle = [NSString stringWithFormat:@"%@:%ld", snap.proxyHost, (long)snap.proxyPort];
            s = [s stringByReplacingOccurrencesOfString:needle withString:@""];
        }
        if (snap.hideProxyFromApp || (snap.proxyHost.length > 0 && snap.proxyPort > 0)) {
            s = [s stringByReplacingOccurrencesOfString:@", proxy" withString:@""];
        }
    }
    static NSRegularExpression *s_hiddenIfRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_hiddenIfRe = [NSRegularExpression
            regularExpressionWithPattern:@"\\b(?:utun|awdl|llw|bridge|anpi|vmenet|vmnet|XHC|vlan|bond|fw|usb|ipsec|feth|pktap|iptap|stf|gif|ap)[0-9]+\\b"
                                 options:0
                                   error:nil];
    });
    if (s_hiddenIfRe != nil) {
        s = [s_hiddenIfRe stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"en0"];
    }
    return s;
}

static os_unfair_lock s_nw_desc_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_nw_desc_dict = NULL;
static CFMutableDictionaryRef s_nw_debug_desc_dict = NULL;
static CFMutableSetRef s_nw_desc_classes = NULL;

static void ps_swizzle_nw_desc_class_if_needed(Class cls);

static void ps_install_nw_description_hooks(void) {
    static const char *const kNWClsNames[] = {
        "OS_nw_interface",
        "OS_nw_path",
        "Network.__NWInterface",
        "Network.__NWPath",
    };
    for (size_t i = 0; i < sizeof(kNWClsNames) / sizeof(kNWClsNames[0]); i++) {
        Class cls = objc_getClass(kNWClsNames[i]);
        if (cls != Nil) {
            ps_swizzle_nw_desc_class_if_needed(cls);
        }
    }
}

static const char * _Nullable pt_nw_interface_get_name(nw_interface_t interface) {
    if (interface == nil) {
        return NULL;
    }
    ps_swizzle_nw_desc_class_if_needed(object_getClass(interface));
    const char *name = nw_interface_get_name(interface);
    if (name != NULL && pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0)) &&
        pt_is_primary_en_ifname(name)) {
        return "en0";
    }
    return name;
}

static nw_interface_type_t pt_nw_interface_get_type(nw_interface_t interface) {
    if (interface == nil) {
        return nw_interface_type_other;
    }
    ps_swizzle_nw_desc_class_if_needed(object_getClass(interface));
    nw_interface_type_t t = nw_interface_get_type(interface);
    if (t == nw_interface_type_wired &&
        pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0))) {
        return nw_interface_type_wifi;
    }
    return t;
}

static bool pt_nw_path_uses_interface_type(nw_path_t path, nw_interface_type_t interface_type) {
    if (path == nil) {
        return false;
    }
    ps_swizzle_nw_desc_class_if_needed(object_getClass(path));
    if (pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        if (interface_type == nw_interface_type_wired) {
            return false;
        }
        if (interface_type == nw_interface_type_wifi) {
            return nw_path_uses_interface_type(path, nw_interface_type_wifi) ||
                   nw_path_uses_interface_type(path, nw_interface_type_wired);
        }
    }
    return nw_path_uses_interface_type(path, interface_type);
}

static void pt_nw_path_enumerate_interfaces(nw_path_t path,
                                            nw_path_enumerate_interfaces_block_t enumerate_block) {
    if (path == nil || enumerate_block == nil) {
        return;
    }
    ps_swizzle_nw_desc_class_if_needed(object_getClass(path));
    if (pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0))) {
        nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
            if (interface != nil) {
                ps_swizzle_nw_desc_class_if_needed(object_getClass(interface));
                const char *ifname = nw_interface_get_name(interface);
                if (ifname != NULL && ifname[0] != '\0' && pt_is_hidden_network_ifname(ifname)) {
                    return true;
                }
            }
            return enumerate_block(interface);
        });
        return;
    }
    nw_path_enumerate_interfaces(path, enumerate_block);
}

static NW_RETURNS_RETAINED nw_path_monitor_t pt_nw_path_monitor_create_with_type(nw_interface_type_t required_interface_type) {
    if (pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        if (required_interface_type == nw_interface_type_wifi && pt_host_active_route_is_wired_only()) {
            nw_path_monitor_t mon = nw_path_monitor_create();
            if (mon != nil) {
                nw_path_monitor_prohibit_interface_type(mon, nw_interface_type_cellular);
            }
            return mon;
        }
        if (required_interface_type == nw_interface_type_wired) {
            nw_path_monitor_t mon = nw_path_monitor_create_with_type(nw_interface_type_other);
            if (mon != nil) {
                nw_path_monitor_prohibit_interface_type(mon, nw_interface_type_wired);
                nw_path_monitor_prohibit_interface_type(mon, nw_interface_type_wifi);
            }
            return mon;
        }
    }
    return nw_path_monitor_create_with_type(required_interface_type);
}

static void pt_nw_path_monitor_set_update_handler(nw_path_monitor_t monitor,
                                                  nw_path_monitor_update_handler_t update_handler) {
    if (monitor == nil || update_handler == nil) {
        return;
    }
    if (!pt_is_bypass_enabled() ||
        !ps_nw_is_app_caller(__builtin_return_address(0))) {
        nw_path_monitor_set_update_handler(monitor, update_handler);
        return;
    }
    nw_path_monitor_update_handler_t handlerCopy = [update_handler copy];
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        if (path != nil) {
            ps_swizzle_nw_desc_class_if_needed(object_getClass(path));
        }
        handlerCopy(path);
    });
}

static void pt_nw_path_monitor_prohibit_interface_type(nw_path_monitor_t monitor,
                                                       nw_interface_type_t interface_type) {
    if (monitor == nil) {
        return;
    }
    if (pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        if (interface_type == nw_interface_type_wired) {
            return;
        }
        if (interface_type == nw_interface_type_wifi) {
            nw_path_monitor_prohibit_interface_type(monitor, nw_interface_type_wifi);
            nw_path_monitor_prohibit_interface_type(monitor, nw_interface_type_wired);
            return;
        }
    }
    nw_path_monitor_prohibit_interface_type(monitor, interface_type);
}

static void pt_nw_parameters_set_required_interface_type(nw_parameters_t parameters,
                                                         nw_interface_type_t interface_type) {
    if (parameters == nil) {
        return;
    }
    if (pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        if (interface_type == nw_interface_type_wifi && pt_host_active_route_is_wired_only()) {
            nw_parameters_set_required_interface_type(parameters, nw_interface_type_other);
            nw_parameters_prohibit_interface_type(parameters, nw_interface_type_cellular);
            return;
        }
        if (interface_type == nw_interface_type_wired) {
            nw_parameters_set_required_interface_type(parameters, nw_interface_type_other);
            nw_parameters_prohibit_interface_type(parameters, nw_interface_type_wired);
            nw_parameters_prohibit_interface_type(parameters, nw_interface_type_wifi);
            return;
        }
    }
    nw_parameters_set_required_interface_type(parameters, interface_type);
}

static void pt_nw_parameters_prohibit_interface_type(nw_parameters_t parameters,
                                                     nw_interface_type_t interface_type) {
    if (parameters == nil) {
        return;
    }
    if (pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0))) {
        if (interface_type == nw_interface_type_wired) {
            return;
        }
        if (interface_type == nw_interface_type_wifi) {
            nw_parameters_prohibit_interface_type(parameters, nw_interface_type_wifi);
            nw_parameters_prohibit_interface_type(parameters, nw_interface_type_wired);
            return;
        }
    }
    nw_parameters_prohibit_interface_type(parameters, interface_type);
}

static BOOL ps_nw_endpoint_is_hidden_proxy(nw_endpoint_t ep) {
    if (ep == nil) {
        return NO;
    }
    nw_endpoint_type_t t = nw_endpoint_get_type(ep);
    if (t == nw_endpoint_type_address) {
        const struct sockaddr *sa = nw_endpoint_get_address(ep);
        if (sa != NULL && ps_is_hidden_proxy_sockaddr(sa, (socklen_t)sa->sa_len)) {
            return YES;
        }
    } else if (t == nw_endpoint_type_host) {
        PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
        const char *h = nw_endpoint_get_hostname(ep);
        if (snap != nil && snap.hideProxyFromApp && snap.proxyPort > 0 &&
            nw_endpoint_get_port(ep) == (uint16_t)snap.proxyPort &&
            ps_is_loopback_or_proxy_host(h, snap)) {
            return YES;
        }
    }
    return NO;
}

static NW_RETURNS_RETAINED _Nullable nw_endpoint_t pt_nw_path_copy_effective_local_endpoint(nw_path_t path) {
    nw_endpoint_t ep = nw_path_copy_effective_local_endpoint(path);
    if (ep != nil &&
        pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0)) &&
        ps_nw_endpoint_is_hidden_proxy(ep)) {
        return nil;
    }
    return ep;
}

static NW_RETURNS_RETAINED _Nullable nw_endpoint_t pt_nw_path_copy_effective_remote_endpoint(nw_path_t path) {
    nw_endpoint_t ep = nw_path_copy_effective_remote_endpoint(path);
    if (ep != nil &&
        pt_is_bypass_enabled() &&
        ps_nw_is_app_caller(__builtin_return_address(0)) &&
        ps_nw_endpoint_is_hidden_proxy(ep)) {
        return nil;
    }
    return ep;
}

extern CFArrayRef _Nullable pt_orig_CNCopySupportedInterfaces(void)
    __asm__("_CNCopySupportedInterfaces") __attribute__((weak_import)) CF_RETURNS_RETAINED;
extern CFDictionaryRef _Nullable pt_orig_CNCopyCurrentNetworkInfo(CFStringRef interfaceName)
    __asm__("_CNCopyCurrentNetworkInfo") __attribute__((weak_import)) CF_RETURNS_RETAINED;

static CFArrayRef _Nullable pt_CNCopySupportedInterfaces(void) CF_RETURNS_RETAINED {
    @autoreleasepool {
        if (pt_is_bypass_enabled() &&
            !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
            return (__bridge_retained CFArrayRef)@[ @"en0" ];
        }
        return (&pt_orig_CNCopySupportedInterfaces != NULL) ? pt_orig_CNCopySupportedInterfaces() : NULL;
    }
}

static CFDictionaryRef _Nullable pt_CNCopyCurrentNetworkInfo(CFStringRef interfaceName) CF_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NULL;
    }
    return (&pt_orig_CNCopyCurrentNetworkInfo != NULL) ? pt_orig_CNCopyCurrentNetworkInfo(interfaceName) : NULL;
}

static NSString *const kPSCTDataSlotID = @"0000000100000001";

static id ps_synthetic_ct_carrier(void) {
    static id s_carrier = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class carrierCls = objc_getClass("CTCarrier");
        if (carrierCls != Nil) {
            s_carrier = [[carrierCls alloc] init];
        }
    });
    return s_carrier;
}

@implementation PSSwizzleHooks (PlayShadowCoreTelephony)

- (NSString *) pm_ps_nw_description {
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_nw_desc_lock, s_nw_desc_dict, self, &pushed);
    NSString *res = nil;
    if (origIMP != NULL) {
        @try {
            res = ((NSString * (*)(id, SEL))origIMP)(self, sel_registerName("description"));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (res != nil && pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        return ps_sanitize_nw_desc_string(res);
    }
    return res;
}

- (NSString *) pm_ps_nw_debugDescription {
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_nw_desc_lock, s_nw_debug_desc_dict, self, &pushed);
    NSString *res = nil;
    if (origIMP != NULL) {
        @try {
            res = ((NSString * (*)(id, SEL))origIMP)(self, sel_registerName("debugDescription"));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (res != nil && pt_is_bypass_enabled() && ps_nw_is_app_caller(__builtin_return_address(0))) {
        return ps_sanitize_nw_desc_string(res);
    }
    return res;
}

+ (void) pm_ps_ne_fetchCurrentWithCompletionHandler:(void (^)(id _Nullable))completionHandler {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (completionHandler != nil) {
            void (^cb)(id) = [completionHandler copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(nil);
            });
        }
        return;
    }
    [self pm_ps_ne_fetchCurrentWithCompletionHandler:completionHandler];
}

- (NSDictionary *) pm_ps_ct_serviceSubscriberCellularProviders {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (pt_get_spoofed_device_is_ipad()) {
            return @{};
        }
        id c = ps_synthetic_ct_carrier();
        return (c != nil) ? @{ kPSCTDataSlotID : c } : @{};
    }
    return [self pm_ps_ct_serviceSubscriberCellularProviders];
}

- (id) pm_ps_ct_subscriberCellularProvider {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_get_spoofed_device_is_ipad() ? nil : ps_synthetic_ct_carrier();
    }
    return [self pm_ps_ct_subscriberCellularProvider];
}

- (NSString *) pm_ps_ct_dataServiceIdentifier {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_get_spoofed_device_is_ipad() ? nil : kPSCTDataSlotID;
    }
    return [self pm_ps_ct_dataServiceIdentifier];
}

- (NSDictionary<NSString *, NSString *> *) pm_ps_ct_serviceCurrentRadioAccessTechnology {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return @{};
    }
    return [self pm_ps_ct_serviceCurrentRadioAccessTechnology];
}

- (NSString *) pm_ps_ct_currentRadioAccessTechnology {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_ct_currentRadioAccessTechnology];
}

- (BOOL) pm_ps_ct_allowsVOIP {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return !pt_get_spoofed_device_is_ipad();
    }
    return [self pm_ps_ct_allowsVOIP];
}

- (NSString *) pm_ps_ct_carrierName {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (pt_is_compat13_7_active() || pt_get_spoofed_device_is_ipad()) ? nil : @"--";
    }
    return [self pm_ps_ct_carrierName];
}

- (NSString *) pm_ps_ct_isoCountryCode {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (pt_is_compat13_7_active() || pt_get_spoofed_device_is_ipad()) ? nil : @"--";
    }
    return [self pm_ps_ct_isoCountryCode];
}

- (NSString *) pm_ps_ct_mobileCountryCode {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (pt_is_compat13_7_active() || pt_get_spoofed_device_is_ipad()) ? nil : @"65535";
    }
    return [self pm_ps_ct_mobileCountryCode];
}

- (NSString *) pm_ps_ct_mobileNetworkCode {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (pt_is_compat13_7_active() || pt_get_spoofed_device_is_ipad()) ? nil : @"65535";
    }
    return [self pm_ps_ct_mobileNetworkCode];
}

- (NSUInteger) pm_ps_ct_restrictedState {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_get_spoofed_device_is_ipad() ? 0U : 2U;
    }
    return [self pm_ps_ct_restrictedState];
}

- (void) pm_ps_ct_setCellularDataRestrictionDidUpdateNotifier:(void (^)(NSUInteger))notifier {
    [self pm_ps_ct_setCellularDataRestrictionDidUpdateNotifier:notifier];
    if (notifier != nil &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSUInteger state = pt_get_spoofed_device_is_ipad() ? 0U : 2U;
        void (^cb)(NSUInteger) = [notifier copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            cb(state);
        });
    }
}

@end

static void ps_swizzle_nw_desc_class_if_needed(Class cls) {
    if (cls == Nil) {
        return;
    }
    os_unfair_lock_lock(&s_nw_desc_lock);
    if (s_nw_desc_classes == NULL) {
        s_nw_desc_classes = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    }
    BOOL already = (s_nw_desc_classes != NULL && CFSetContainsValue(s_nw_desc_classes, (__bridge const void *)cls));
    if (!already && s_nw_desc_classes != NULL) {
        CFSetAddValue(s_nw_desc_classes, (__bridge const void *)cls);
    }
    os_unfair_lock_unlock(&s_nw_desc_lock);
    if (already) {
        return;
    }
    Class nsObjCls = [NSObject class];
    if (cls == nsObjCls) {
        return;
    }
    if (ps_class_defines_instance_method(cls, sel_registerName("description"))) {
        ps_swizzle_class_sel_storing_imp(&s_nw_desc_lock, &s_nw_desc_dict, cls,
                                         sel_registerName("description"),
                                         @selector(pm_ps_nw_description));
    }
    if (ps_class_defines_instance_method(cls, sel_registerName("debugDescription"))) {
        ps_swizzle_class_sel_storing_imp(&s_nw_desc_lock, &s_nw_debug_desc_dict, cls,
                                         sel_registerName("debugDescription"),
                                         @selector(pm_ps_nw_debugDescription));
    }
}

static void ps_install_nehotspot_hooks_if_loaded(void) {
    static _Atomic bool s_nehotspot_done = false;
    if (atomic_load_explicit(&s_nehotspot_done, memory_order_acquire)) {
        return;
    }
    Class hotCls = objc_getClass("NEHotspotNetwork");
    if (hotCls == Nil) {
        static dispatch_once_t obsOnce;
        dispatch_once(&obsOnce, ^{
            [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                              object:nil
                                                               queue:nil
                                                          usingBlock:^(NSNotification * _Nonnull note) {
                (void)note;
                if (!atomic_load_explicit(&s_nehotspot_done, memory_order_acquire) &&
                    objc_getClass("NEHotspotNetwork") != Nil) {
                    ps_install_nehotspot_hooks_if_loaded();
                }
            }];
        });
        return;
    }
    static dispatch_once_t hotOnce;
    dispatch_once(&hotOnce, ^{
        SEL sel = sel_registerName("fetchCurrentWithCompletionHandler:");
        if (class_getClassMethod(hotCls, sel) != NULL) {
            ps_swizzle_class_method(hotCls, sel, @selector(pm_ps_ne_fetchCurrentWithCompletionHandler:));
        }
        atomic_store_explicit(&s_nehotspot_done, true, memory_order_release);
    });
}

__attribute__((visibility("hidden"))) void ps_install_coretelephony_hooks_if_loaded(void) {
    static _Atomic bool s_ct_hooks_done = false;
    if (atomic_load_explicit(&s_ct_hooks_done, memory_order_acquire)) {
        return;
    }
    Class infoCls = objc_getClass("CTTelephonyNetworkInfo");
    Class carrierCls = objc_getClass("CTCarrier");
    Class cellDataCls = objc_getClass("CTCellularData");
    if (infoCls == Nil && carrierCls == Nil && cellDataCls == Nil) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        static const pt_net_swizzle_spec_t kInfoSpecs[] = {
            { "serviceSubscriberCellularProviders", "pm_ps_ct_serviceSubscriberCellularProviders", NO, YES },
            { "subscriberCellularProvider", "pm_ps_ct_subscriberCellularProvider", NO, YES },
            { "dataServiceIdentifier", "pm_ps_ct_dataServiceIdentifier", NO, YES },
            { "serviceCurrentRadioAccessTechnology", "pm_ps_ct_serviceCurrentRadioAccessTechnology", NO, YES },
            { "currentRadioAccessTechnology", "pm_ps_ct_currentRadioAccessTechnology", NO, YES },
        };
        static const pt_net_swizzle_spec_t kCarrierSpecs[] = {
            { "allowsVOIP", "pm_ps_ct_allowsVOIP", NO, YES },
            { "carrierName", "pm_ps_ct_carrierName", NO, YES },
            { "isoCountryCode", "pm_ps_ct_isoCountryCode", NO, YES },
            { "mobileCountryCode", "pm_ps_ct_mobileCountryCode", NO, YES },
            { "mobileNetworkCode", "pm_ps_ct_mobileNetworkCode", NO, YES },
        };
        static const pt_net_swizzle_spec_t kCellDataSpecs[] = {
            { "restrictedState", "pm_ps_ct_restrictedState", NO, YES },
            { "setCellularDataRestrictionDidUpdateNotifier:", "pm_ps_ct_setCellularDataRestrictionDidUpdateNotifier:", NO, YES },
        };
        ps_apply_net_swizzles(infoCls, kInfoSpecs, sizeof(kInfoSpecs) / sizeof(kInfoSpecs[0]));
        ps_apply_net_swizzles(carrierCls, kCarrierSpecs, sizeof(kCarrierSpecs) / sizeof(kCarrierSpecs[0]));
        ps_apply_net_swizzles(cellDataCls, kCellDataSpecs, sizeof(kCellDataSpecs) / sizeof(kCellDataSpecs[0]));
        atomic_store_explicit(&s_ct_hooks_done, true, memory_order_release);
    });
}

static CFDictionaryRef pt_CFNetworkCopySystemProxySettings(void) {
    @autoreleasepool {
        const void *caller = __builtin_return_address(0);
        PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
        if (snap != nil && snap.hideProxyFromApp &&
            pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
            pt_shield_hit(PT_SHIELD_CFNET_PROXY_CLOAK);
            return CFDictionaryCreateCopy(kCFAllocatorDefault, (__bridge CFDictionaryRef)@{});
        }
        CFDictionaryRef orig = CFNetworkCopySystemProxySettings();
        if (snap != nil && snap.activeProxyDictionary.count > 0) {
            NSMutableDictionary *merged = ps_copy_merged_proxy_dictionary(orig, snap);
            if (orig != NULL) CFRelease(orig);
            return CFDictionaryCreateCopy(kCFAllocatorDefault, (__bridge CFDictionaryRef)merged);
        }
        if (orig != NULL &&
            pt_is_bypass_enabled() &&
            !ps_is_effective_system_or_playtools_caller(caller)) {
            NSDictionary *origDict = (__bridge NSDictionary *)orig;
            id scopedObj = origDict[@"__SCOPED__"];
            if ([scopedObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *scopedDict = (NSDictionary *)scopedObj;
                NSMutableDictionary *cleanedScoped = [NSMutableDictionary dictionaryWithCapacity:scopedDict.count];
                [scopedDict enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                    (void)stop;
                    if ([key isKindOfClass:[NSString class]] &&
                        pt_is_hidden_network_ifname([(NSString *)key UTF8String])) {
                        return;
                    }
                    if ([obj isKindOfClass:[NSDictionary class]] && [(NSDictionary *)obj count] == 0) {
                        return;
                    }
                    cleanedScoped[key] = obj;
                }];
                if (cleanedScoped.count != scopedDict.count) {
                    pt_shield_hit(PT_SHIELD_CFNET_PROXY_CLOAK);
                    NSMutableDictionary *mut = [origDict mutableCopy];
                    if (cleanedScoped.count > 0) {
                        mut[@"__SCOPED__"] = [cleanedScoped copy];
                    } else {
                        [mut removeObjectForKey:@"__SCOPED__"];
                    }
                    CFRelease(orig);
                    return CFDictionaryCreateCopy(kCFAllocatorDefault, (__bridge CFDictionaryRef)mut);
                }
            }
        }
        return orig;
    }
}

static CFArrayRef pt_CFNetworkCopyProxiesForURL(CFURLRef url, CFDictionaryRef proxySettings) {
    @autoreleasepool {
        const void *caller = __builtin_return_address(0);
        PSNetworkRuleSnapshot *snap = [PTSafeMode isActive] ? nil : ps_get_network_snapshot();
        if (snap != nil && snap.hideProxyFromApp &&
            pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
            NSArray *hidden = @[ @{ (__bridge NSString *)kCFProxyTypeKey: (__bridge NSString *)kCFProxyTypeNone } ];
            return CFArrayCreateCopy(kCFAllocatorDefault, (__bridge CFArrayRef)hidden);
        }
        CFDictionaryRef effectiveSettings = proxySettings;
        CFDictionaryRef synthesizedSettings = NULL;
        if (snap != nil && snap.activeProxyDictionary.count > 0 && !ps_is_loopback_proxy_url(url, snap)) {
            NSDictionary *inDict = (__bridge NSDictionary *)proxySettings;
            if (!ps_dict_has_active_proxy(inDict)) {
                NSMutableDictionary *merged = ps_copy_merged_proxy_dictionary(proxySettings, snap);
                synthesizedSettings = CFDictionaryCreateCopy(kCFAllocatorDefault, (__bridge CFDictionaryRef)merged);
                effectiveSettings = synthesizedSettings;
            }
        }
        if (effectiveSettings == NULL) {
            synthesizedSettings = CFDictionaryCreateCopy(kCFAllocatorDefault, (__bridge CFDictionaryRef)@{});
            effectiveSettings = synthesizedSettings;
        }
        CFArrayRef orig = CFNetworkCopyProxiesForURL(url, effectiveSettings);
        if (synthesizedSettings != NULL) {
            CFRelease(synthesizedSettings);
        }
        if (snap != nil && snap.activeProxyDictionary.count > 0 && !ps_is_loopback_proxy_url(url, snap)) {
            NSURL *nsurl = (__bridge NSURL *)url;
            NSString *scheme = nsurl.scheme.lowercaseString;
            NSString *proxyType = snap.proxyIsSOCKS5
                ? (__bridge NSString *)kCFProxyTypeSOCKS
                : (([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"])
                   ? (__bridge NSString *)kCFProxyTypeHTTPS
                   : (__bridge NSString *)kCFProxyTypeHTTP);
            NSDictionary *injectedEntry = @{
                (__bridge NSString *)kCFProxyTypeKey: proxyType,
                (__bridge NSString *)kCFProxyHostNameKey: snap.proxyHost,
                (__bridge NSString *)kCFProxyPortNumberKey: @(snap.proxyPort)
            };
            NSArray *origArr = (__bridge NSArray *)orig;
            NSDictionary *first = ([origArr.firstObject isKindOfClass:[NSDictionary class]]) ? origArr.firstObject : nil;
            NSString *firstHost = [first[(__bridge NSString *)kCFProxyHostNameKey] isKindOfClass:[NSString class]]
                ? first[(__bridge NSString *)kCFProxyHostNameKey]
                : nil;
            NSNumber *firstPort = [first[(__bridge NSString *)kCFProxyPortNumberKey] respondsToSelector:@selector(integerValue)]
                ? first[(__bridge NSString *)kCFProxyPortNumberKey]
                : nil;
            if (firstHost == nil || ![firstHost isEqualToString:snap.proxyHost] || firstPort.integerValue != snap.proxyPort) {
                NSMutableArray *updated = [NSMutableArray arrayWithObject:injectedEntry];
                for (id item in origArr) {
                    if ([item isKindOfClass:[NSDictionary class]]) {
                        NSString *t = item[(__bridge NSString *)kCFProxyTypeKey];
                        if ([t isKindOfClass:[NSString class]] && [t isEqualToString:(__bridge NSString *)kCFProxyTypeNone]) {
                            continue;
                        }
                    }
                    [updated addObject:item];
                }
                if (orig != NULL) CFRelease(orig);
                return CFArrayCreateCopy(kCFAllocatorDefault, (__bridge CFArrayRef)updated);
            }
        }
        return orig;
    }
}

PT_INTERPOSE(pt_SecTrustCreateWithCertificates, SecTrustCreateWithCertificates)
PT_INTERPOSE(pt_SecTrustSetAnchorCertificates, SecTrustSetAnchorCertificates)
PT_INTERPOSE(pt_SecTrustSetAnchorCertificatesOnly, SecTrustSetAnchorCertificatesOnly)
PT_INTERPOSE(pt_SecTrustGetTrustResult, SecTrustGetTrustResult)
PT_INTERPOSE(pt_SecTrustCopyKey, SecTrustCopyKey)
PT_INTERPOSE(pt_SecTrustCopyCertificateChain, SecTrustCopyCertificateChain)
PT_INTERPOSE(pt_SecTrustCopyResult, SecTrustCopyResult)
PT_INTERPOSE(pt_SecTrustEvaluateWithError, SecTrustEvaluateWithError)
PT_INTERPOSE(pt_SecTrustEvaluateAsyncWithError, SecTrustEvaluateAsyncWithError)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_SecTrustCopyPublicKey, SecTrustCopyPublicKey)
PT_INTERPOSE(pt_SecTrustGetCertificateCount, SecTrustGetCertificateCount)
PT_INTERPOSE(pt_SecTrustGetCertificateAtIndex, SecTrustGetCertificateAtIndex)
PT_INTERPOSE(pt_SecTrustEvaluate, SecTrustEvaluate)
PT_INTERPOSE(pt_SecTrustEvaluateAsync, SecTrustEvaluateAsync)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_nw_tls_create_options, nw_tls_create_options)
PT_INTERPOSE(pt_nw_parameters_create_secure_tcp, nw_parameters_create_secure_tcp)
PT_INTERPOSE(pt_nw_connection_create, nw_connection_create)
PT_INTERPOSE(pt_nw_interface_get_name, nw_interface_get_name)
PT_INTERPOSE(pt_nw_interface_get_type, nw_interface_get_type)
PT_INTERPOSE(pt_nw_path_uses_interface_type, nw_path_uses_interface_type)
PT_INTERPOSE(pt_nw_path_enumerate_interfaces, nw_path_enumerate_interfaces)
PT_INTERPOSE(pt_nw_path_monitor_create_with_type, nw_path_monitor_create_with_type)
PT_INTERPOSE(pt_nw_path_monitor_set_update_handler, nw_path_monitor_set_update_handler)
PT_INTERPOSE(pt_nw_path_monitor_prohibit_interface_type, nw_path_monitor_prohibit_interface_type)
PT_INTERPOSE(pt_nw_parameters_set_required_interface_type, nw_parameters_set_required_interface_type)
PT_INTERPOSE(pt_nw_parameters_prohibit_interface_type, nw_parameters_prohibit_interface_type)
PT_INTERPOSE(pt_nw_path_copy_effective_local_endpoint, nw_path_copy_effective_local_endpoint)
PT_INTERPOSE(pt_nw_path_copy_effective_remote_endpoint, nw_path_copy_effective_remote_endpoint)
PT_INTERPOSE_WEAK_NAMED(pt_CNCopySupportedInterfaces, pt_orig_CNCopySupportedInterfaces, "CNCopySupportedInterfaces")
PT_INTERPOSE_WEAK_NAMED(pt_CNCopyCurrentNetworkInfo, pt_orig_CNCopyCurrentNetworkInfo, "CNCopyCurrentNetworkInfo")
PT_INTERPOSE(pt_CFNetworkCopySystemProxySettings, CFNetworkCopySystemProxySettings)
PT_INTERPOSE(pt_CFNetworkCopyProxiesForURL, CFNetworkCopyProxiesForURL)
