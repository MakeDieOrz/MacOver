//
//  PTNetworkRules.m
//  PlayTools
//

#import "PSInternal.h"
#include <arpa/inet.h>
#include <time.h>

__attribute__((visibility("hidden")))
@implementation PSNetworkRuleSnapshot
- (void)dealloc {
    if (_ruleSet != NULL) {
        pt_net_rule_set_destroy(_ruleSet);
        _ruleSet = NULL;
    }
}
@end

enum {
    PS_NET_FAST_UNINIT = 0,
    PS_NET_FAST_DISABLED = 1,
    PS_NET_FAST_ENABLED = 2
};

static os_unfair_lock s_net_rule_lock = OS_UNFAIR_LOCK_INIT;
static PSNetworkRuleSnapshot *s_net_rule_snapshot = nil;
static _Atomic time_t s_net_last_check = 0;
static _Atomic int s_net_fast_state = PS_NET_FAST_UNINIT;
__attribute__((visibility("hidden"))) _Atomic bool s_net_mock200_cached = true;
static _Atomic bool s_tls_custom_ca_active = false;
static _Atomic uint16_t s_hidden_proxy_port = 0;
static _Atomic bool s_hidden_proxy_is_loopback = false;
static _Atomic bool s_hidden_proxy_has_ipv4 = false;
static _Atomic uint32_t s_hidden_proxy_ipv4_be = 0;
static _Atomic bool s_hidden_proxy_has_ipv6 = false;
static os_unfair_lock s_hidden_proxy_v6_lock = OS_UNFAIR_LOCK_INIT;
static struct in6_addr s_hidden_proxy_ipv6;
static time_t s_net_last_mtime = 0;
static long s_net_last_mtimensec = 0;
static time_t s_certs_last_mtime = 0;
static long s_certs_last_mtimensec = 0;
static BOOL s_certs_last_exists = NO;

static void *pt_objc_re_compile(const char *pattern, void *ctx) {
    (void)ctx;
    if (pattern == NULL) {
        return NULL;
    }
    NSString *pat = [NSString stringWithUTF8String:pattern];
    if (pat.length == 0) {
        return NULL;
    }
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:nil];
    if (re == nil) {
        return NULL;
    }
    return (void *)CFBridgingRetain(re);
}

static bool pt_objc_re_matches(void *compiled, const char *text, void *ctx) {
    (void)ctx;
    if (compiled == NULL || text == NULL) {
        return false;
    }
    NSRegularExpression *re = (__bridge NSRegularExpression *)compiled;
    NSString *str = [NSString stringWithUTF8String:text];
    if (str.length == 0) {
        return false;
    }
    return [re firstMatchInString:str options:0 range:NSMakeRange(0, str.length)] != nil;
}

static void pt_objc_re_release(void *compiled, void *ctx) {
    (void)ctx;
    if (compiled != NULL) {
        CFRelease(compiled);
    }
}

static pt_net_rule_set_t *pt_compile_ruleset_from_nsarray(NSArray *rawList) {
    if (![rawList isKindOfClass:[NSArray class]] || rawList.count == 0) {
        return pt_net_rule_set_compile(NULL, 0, NULL);
    }
    NSUInteger maxCount = rawList.count;
    const char **cLines = (const char **)calloc(maxCount, sizeof(const char *));
    if (cLines == NULL) {
        return pt_net_rule_set_compile(NULL, 0, NULL);
    }
    size_t validCount = 0;
    for (id item in rawList) {
        if (![item isKindOfClass:[NSString class]]) {
            continue;
        }
        const char *utf8 = [(NSString *)item UTF8String];
        if (utf8 != NULL) {
            cLines[validCount++] = utf8;
        }
    }
    pt_net_regex_ops_t ops = {
        .compile = pt_objc_re_compile,
        .matches = pt_objc_re_matches,
        .release = pt_objc_re_release,
        .ctx = NULL
    };
    pt_net_rule_set_t *compiled = pt_net_rule_set_compile(cLines, validCount, &ops);
    free(cLines);
    return compiled;
}

static void ps_update_hidden_proxy_cache(PSNetworkRuleSnapshot *snap) {
    if (snap == nil || !snap.hideProxyFromApp || snap.proxyPort <= 0 || snap.proxyPort > 65535 ||
        snap.proxyHost.length == 0) {
        atomic_store_explicit(&s_hidden_proxy_port, 0, memory_order_release);
        atomic_store_explicit(&s_hidden_proxy_is_loopback, false, memory_order_release);
        atomic_store_explicit(&s_hidden_proxy_has_ipv4, false, memory_order_release);
        atomic_store_explicit(&s_hidden_proxy_ipv4_be, 0, memory_order_release);
        atomic_store_explicit(&s_hidden_proxy_has_ipv6, false, memory_order_release);
        return;
    }
    const char *host = [snap.proxyHost UTF8String];
    bool isLoopback = false;
    bool hasV4 = false;
    uint32_t v4be = 0;
    bool hasV6 = false;
    struct in6_addr v6;
    memset(&v6, 0, sizeof(v6));
    if (host != NULL) {
        if (strcasecmp(host, "localhost") == 0 || strcmp(host, "127.0.0.1") == 0 || strcmp(host, "::1") == 0) {
            isLoopback = true;
            hasV4 = true;
            v4be = htonl(INADDR_LOOPBACK);
        } else {
            struct in_addr a4;
            if (inet_pton(AF_INET, host, &a4) == 1) {
                hasV4 = true;
                v4be = a4.s_addr;
                if ((ntohl(v4be) & 0xFF000000U) == 0x7F000000U) {
                    isLoopback = true;
                }
            } else if (inet_pton(AF_INET6, host, &v6) == 1) {
                hasV6 = true;
                if (IN6_IS_ADDR_LOOPBACK(&v6)) {
                    isLoopback = true;
                }
            }
        }
    }
    if (hasV6) {
        os_unfair_lock_lock(&s_hidden_proxy_v6_lock);
        s_hidden_proxy_ipv6 = v6;
        os_unfair_lock_unlock(&s_hidden_proxy_v6_lock);
    }
    atomic_store_explicit(&s_hidden_proxy_is_loopback, isLoopback, memory_order_relaxed);
    atomic_store_explicit(&s_hidden_proxy_has_ipv4, hasV4, memory_order_relaxed);
    atomic_store_explicit(&s_hidden_proxy_ipv4_be, v4be, memory_order_relaxed);
    atomic_store_explicit(&s_hidden_proxy_has_ipv6, hasV6, memory_order_relaxed);
    atomic_store_explicit(&s_hidden_proxy_port, (uint16_t)snap.proxyPort, memory_order_release);
}

__attribute__((visibility("hidden")))
BOOL ps_is_hidden_proxy_ipv4_peer(uint32_t addr_be, uint16_t port_host) {
    uint16_t proxy_port = atomic_load_explicit(&s_hidden_proxy_port, memory_order_acquire);
    if (proxy_port == 0 || port_host != proxy_port) {
        return NO;
    }
    if (atomic_load_explicit(&s_hidden_proxy_is_loopback, memory_order_relaxed) &&
        (ntohl(addr_be) & 0xFF000000U) == 0x7F000000U) {
        return YES;
    }
    if (atomic_load_explicit(&s_hidden_proxy_has_ipv4, memory_order_relaxed) &&
        atomic_load_explicit(&s_hidden_proxy_ipv4_be, memory_order_relaxed) == addr_be) {
        return YES;
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL ps_is_hidden_proxy_ipv6_peer(const struct in6_addr *addr6, uint16_t port_host) {
    if (addr6 == NULL) {
        return NO;
    }
    uint16_t proxy_port = atomic_load_explicit(&s_hidden_proxy_port, memory_order_acquire);
    if (proxy_port == 0 || port_host != proxy_port) {
        return NO;
    }
    if (atomic_load_explicit(&s_hidden_proxy_is_loopback, memory_order_relaxed)) {
        if (IN6_IS_ADDR_LOOPBACK(addr6)) {
            return YES;
        }
        if (IN6_IS_ADDR_V4MAPPED(addr6)) {
            uint32_t v4be = 0;
            memcpy(&v4be, &addr6->s6_addr[12], sizeof(v4be));
            if ((ntohl(v4be) & 0xFF000000U) == 0x7F000000U) {
                return YES;
            }
        }
    }
    if (atomic_load_explicit(&s_hidden_proxy_has_ipv4, memory_order_relaxed) && IN6_IS_ADDR_V4MAPPED(addr6)) {
        uint32_t v4be = 0;
        memcpy(&v4be, &addr6->s6_addr[12], sizeof(v4be));
        if (v4be == atomic_load_explicit(&s_hidden_proxy_ipv4_be, memory_order_relaxed)) {
            return YES;
        }
    }
    if (atomic_load_explicit(&s_hidden_proxy_has_ipv6, memory_order_relaxed)) {
        struct in6_addr target;
        os_unfair_lock_lock(&s_hidden_proxy_v6_lock);
        target = s_hidden_proxy_ipv6;
        os_unfair_lock_unlock(&s_hidden_proxy_v6_lock);
        if (memcmp(addr6, &target, sizeof(target)) == 0) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL ps_is_hidden_proxy_sockaddr(const struct sockaddr *sa, socklen_t sa_len) {
    if (sa == NULL) {
        return NO;
    }
    if (sa->sa_family == AF_INET && sa_len >= (socklen_t)sizeof(struct sockaddr_in)) {
        struct sockaddr_in sin;
        memcpy(&sin, sa, sizeof(sin));
        return ps_is_hidden_proxy_ipv4_peer(sin.sin_addr.s_addr, ntohs(sin.sin_port));
    }
    if (sa->sa_family == AF_INET6 && sa_len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 sin6;
        memcpy(&sin6, sa, sizeof(sin6));
        return ps_is_hidden_proxy_ipv6_peer(&sin6.sin6_addr, ntohs(sin6.sin6_port));
    }
    return NO;
}

static NSString *ps_app_runtime_certs_path(NSString *plistPath) {
    const char *explicitCerts = pt_raw_getenv("PLAYTOOLS_CERTS_PATH");
    if (explicitCerts != NULL && explicitCerts[0] == '/') {
        return [NSString stringWithUTF8String:explicitCerts];
    }

    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (bundleID.length == 0 && plistPath.length > 0) {
        NSString *last = plistPath.lastPathComponent;
        if ([last hasSuffix:@".plist"] && last.length > 6) {
            bundleID = [last substringToIndex:(last.length - 6)];
        }
    }

    const char *overridePlist = pt_raw_getenv("PLAYTOOLS_SETTINGS_PLIST");
    BOOL hasPlistOverride = (overridePlist != NULL && overridePlist[0] == '/');
    if (hasPlistOverride && plistPath.length > 0) {
        if (bundleID.length > 0) {
            NSRange macoverRange = [plistPath rangeOfString:@"/Library/Containers/app.makedie.MacOver/"];
            if (macoverRange.location != NSNotFound) {
                NSString *macoverBase = [plistPath substringToIndex:(macoverRange.location + macoverRange.length)];
                NSString *canonical = [NSString stringWithFormat:@"%@Certificates/%@/runtime.certs", macoverBase, bundleID];
                struct stat st;
                if (stat([canonical fileSystemRepresentation], &st) == 0) {
                    return canonical;
                }
            }
        }
        return [plistPath stringByAppendingString:@".certs"];
    }

    if (bundleID.length > 0) {
        NSString *root = nil;
        const char *hostUserRoot = pt_get_host_user_root_cstr();
        if (hostUserRoot != NULL && hostUserRoot[0] == '/') {
            root = [NSString stringWithUTF8String:hostUserRoot];
        } else {
            root = [PlaySettings resolveHostUserRoot];
        }
        if (root.length > 0) {
            return [NSString stringWithFormat:@"%@/Library/Containers/app.makedie.MacOver/Certificates/%@/runtime.certs",
                    root, bundleID];
        }
    }
    return @"";
}

static pthread_mutex_t s_net_reload_mutex = PTHREAD_MUTEX_INITIALIZER;

__attribute__((visibility("hidden"))) BOOL ps_is_network_blocking_possibly_active(void) {
    if ([PTSafeMode isActive]) {
        return NO;
    }
    int st = atomic_load_explicit(&s_net_fast_state, memory_order_acquire);
    if (st == PS_NET_FAST_DISABLED) {
        time_t now = time(NULL);
        time_t last = atomic_load_explicit(&s_net_last_check, memory_order_relaxed);
        if ((now - last) < 10) {
            return NO;
        }
    }
    return YES;
}

__attribute__((visibility("hidden"))) PSNetworkRuleSnapshot *ps_get_network_snapshot(void) {
    if ([PTSafeMode isActive]) {
        return nil;
    }
    time_t now = time(NULL);

    os_unfair_lock_lock(&s_net_rule_lock);
    PSNetworkRuleSnapshot *current = s_net_rule_snapshot;
    time_t lastCheck = atomic_load_explicit(&s_net_last_check, memory_order_relaxed);
    BOOL freshEnough = (current != nil && (now - lastCheck) < 2);
    os_unfair_lock_unlock(&s_net_rule_lock);
    if (freshEnough) {
        return current;
    }

    pthread_mutex_lock(&s_net_reload_mutex);
    @try {
        now = time(NULL);
        os_unfair_lock_lock(&s_net_rule_lock);
        current = s_net_rule_snapshot;
        lastCheck = atomic_load_explicit(&s_net_last_check, memory_order_relaxed);
        if (current != nil && (now - lastCheck) < 2) {
            os_unfair_lock_unlock(&s_net_rule_lock);
            return current;
        }
        os_unfair_lock_unlock(&s_net_rule_lock);

        @autoreleasepool {
            NSString *plistPath = ps_app_settings_plist_path();
            if (plistPath.length == 0) {
                return current;
            }
            NSString *certsPath = ps_app_runtime_certs_path(plistPath);
            struct stat st;
            struct stat certsSt;
            pt_enter_internal_scope();
            BOOL plistExists = (stat([plistPath fileSystemRepresentation], &st) == 0);
            BOOL certsExists = (certsPath.length > 0 && stat([certsPath fileSystemRepresentation], &certsSt) == 0);
            pt_leave_internal_scope();

            if (!plistExists) {
                if (current == nil) {
                    PSNetworkRuleSnapshot *empty = [[PSNetworkRuleSnapshot alloc] init];
                    empty.enabled = NO;
                    empty.mock200 = YES;
                    empty.ruleSet = NULL;
                    empty.hostRuleCount = 0;
                    empty.urlRuleCount = 0;
                    empty.regexRuleCount = 0;
                    empty.hasHostlessAllowRule = NO;
                    empty.mitmAllHosts = YES;
                    empty.hideProxyFromApp = YES;
                    empty.rawMitmHostPatterns = @[];
                    empty.customCertificates = @[];
                    empty.activeProxyDictionary = @{};
                    os_unfair_lock_lock(&s_net_rule_lock);
                    s_net_rule_snapshot = empty;
                    atomic_store_explicit(&s_net_mock200_cached, true, memory_order_relaxed);
                    atomic_store_explicit(&s_tls_custom_ca_active, false, memory_order_release);
                    atomic_store_explicit(&s_net_fast_state, PS_NET_FAST_DISABLED, memory_order_release);
                    pt_telemetry_update_flags(0U, PT_TELEMETRY_FLAG_NET_RULES);
                    atomic_store_explicit(&s_net_last_check, now, memory_order_relaxed);
                    current = empty;
                    os_unfair_lock_unlock(&s_net_rule_lock);
                } else {
                    atomic_store_explicit(&s_net_last_check, now, memory_order_relaxed);
                }
                return current;
            }

            os_unfair_lock_lock(&s_net_rule_lock);
            BOOL plistUnchanged = (current != nil &&
                                   st.st_mtimespec.tv_sec == s_net_last_mtime &&
                                   st.st_mtimespec.tv_nsec == s_net_last_mtimensec);
            BOOL certsUnchanged = (certsExists == s_certs_last_exists &&
                                   (!certsExists ||
                                    (certsSt.st_mtimespec.tv_sec == s_certs_last_mtime &&
                                     certsSt.st_mtimespec.tv_nsec == s_certs_last_mtimensec)));
            BOOL unchanged = plistUnchanged && certsUnchanged;
            if (unchanged) {
                atomic_store_explicit(&s_net_last_check, now, memory_order_relaxed);
            }
            os_unfair_lock_unlock(&s_net_rule_lock);
            if (unchanged) {
                return current;
            }

            pt_enter_internal_scope();
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            pt_leave_internal_scope();
            PSNetworkRuleSnapshot *next = [[PSNetworkRuleSnapshot alloc] init];
            next.enabled = [dict[@"enableNetworkRules"] boolValue];
            NSNumber *mockNum = dict[@"networkBlockMock200"];
            next.mock200 = (mockNum != nil) ? [mockNum boolValue] : YES;

            NSString *proxyMode = [dict[@"networkProxyMode"] isKindOfClass:[NSString class]]
                ? (NSString *)dict[@"networkProxyMode"]
                : @"direct";
            NSString *extProto = [dict[@"externalProxyProtocol"] isKindOfClass:[NSString class]]
                ? (NSString *)dict[@"externalProxyProtocol"]
                : @"http";
            NSString *extHost = [dict[@"externalProxyHost"] isKindOfClass:[NSString class]]
                ? [(NSString *)dict[@"externalProxyHost"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                : @"";
            NSInteger extPort = [dict[@"externalProxyPort"] integerValue];
            NSInteger mitmCfgPort = [dict[@"mitmPort"] integerValue];
            NSInteger mitmRunPort = [dict[@"mitmRuntimePort"] integerValue];
            BOOL isBuiltInMITM = [proxyMode isEqualToString:@"builtInMITM"];

            next.enableCustomCertificates = [dict[@"enableCustomCertificates"] boolValue] || isBuiltInMITM;
            next.isBuiltInMITM = isBuiltInMITM;
            NSNumber *mitmAllNum = dict[@"mitmAllHosts"];
            next.mitmAllHosts = (mitmAllNum != nil) ? [mitmAllNum boolValue] : YES;
            next.mitmAllowPinningBypass = [dict[@"mitmAllowPinningBypass"] boolValue];
            NSNumber *hideProxyNum = dict[@"hideProxyFromApp"];
            next.hideProxyFromApp = (hideProxyNum != nil) ? [hideProxyNum boolValue] : YES;

            NSMutableArray<NSString *> *rawMitmList = [NSMutableArray array];
            NSArray *rawMitmHosts = dict[@"mitmHostPatterns"];
            if ([rawMitmHosts isKindOfClass:[NSArray class]]) {
                for (id entry in rawMitmHosts) {
                    if ([entry isKindOfClass:[NSString class]] && [(NSString *)entry length] > 0) {
                        [rawMitmList addObject:(NSString *)entry];
                    }
                }
            }
            next.rawMitmHostPatterns = [rawMitmList copy];

            NSMutableDictionary<NSString *, id> *proxyDict = [NSMutableDictionary dictionary];
            if (isBuiltInMITM) {
                NSInteger activePort = (mitmRunPort > 0) ? mitmRunPort : mitmCfgPort;
                if (activePort > 0 && activePort <= 65535) {
                    next.proxyHost = @"127.0.0.1";
                    next.proxyPort = activePort;
                    next.proxyIsSOCKS5 = NO;
                    proxyDict[@"HTTPEnable"] = @YES;
                    proxyDict[@"HTTPProxy"] = @"127.0.0.1";
                    proxyDict[@"HTTPPort"] = @(activePort);
                    proxyDict[@"HTTPSEnable"] = @YES;
                    proxyDict[@"HTTPSProxy"] = @"127.0.0.1";
                    proxyDict[@"HTTPSPort"] = @(activePort);
                }
            } else if ([proxyMode isEqualToString:@"external"] && extHost.length > 0 && extPort > 0 && extPort <= 65535) {
                next.proxyHost = extHost;
                next.proxyPort = extPort;
                if ([extProto caseInsensitiveCompare:@"socks5"] == NSOrderedSame) {
                    next.proxyIsSOCKS5 = YES;
                    proxyDict[@"SOCKSEnable"] = @YES;
                    proxyDict[@"SOCKSProxy"] = extHost;
                    proxyDict[@"SOCKSPort"] = @(extPort);
                } else {
                    next.proxyIsSOCKS5 = NO;
                    proxyDict[@"HTTPEnable"] = @YES;
                    proxyDict[@"HTTPProxy"] = extHost;
                    proxyDict[@"HTTPPort"] = @(extPort);
                    proxyDict[@"HTTPSEnable"] = @YES;
                    proxyDict[@"HTTPSProxy"] = extHost;
                    proxyDict[@"HTTPSPort"] = @(extPort);
                }
            }
            next.activeProxyDictionary = [proxyDict copy];

            NSMutableArray *parsedCerts = [NSMutableArray array];
            if (next.enableCustomCertificates && certsExists) {
                pt_enter_internal_scope();
                NSDictionary *certsDict = [NSDictionary dictionaryWithContentsOfFile:certsPath];
                pt_leave_internal_scope();
                NSArray *certDatas = certsDict[@"certificates"];
                if ([certDatas isKindOfClass:[NSArray class]]) {
                    for (id item in certDatas) {
                        if (![item isKindOfClass:[NSData class]]) continue;
                        SecCertificateRef certRef = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)(NSData *)item);
                        if (certRef != NULL) {
                            [parsedCerts addObject:CFBridgingRelease(certRef)];
                        }
                    }
                }
            }
            next.customCertificates = [parsedCerts copy];

            /* Always compile unified ruleSet so MITM / NO-MITM rules work even when enableNetworkRules is NO */
            pt_net_rule_set_t *compiled = pt_compile_ruleset_from_nsarray(dict[@"blockedURLPatterns"]);
            next.ruleSet = compiled;
            next.hostRuleCount = (NSUInteger)pt_net_rule_set_host_block_count(compiled);
            next.urlRuleCount = (NSUInteger)pt_net_rule_set_url_block_count(compiled);
            next.regexRuleCount = (NSUInteger)pt_net_rule_set_regex_block_count(compiled);
            next.hasHostlessAllowRule = pt_net_rule_set_has_hostless_allow(compiled) ? YES : NO;

            os_unfair_lock_lock(&s_net_rule_lock);
            s_net_last_mtime = st.st_mtimespec.tv_sec;
            s_net_last_mtimensec = st.st_mtimespec.tv_nsec;
            s_certs_last_exists = certsExists;
            if (certsExists) {
                s_certs_last_mtime = certsSt.st_mtimespec.tv_sec;
                s_certs_last_mtimensec = certsSt.st_mtimespec.tv_nsec;
            } else {
                s_certs_last_mtime = 0;
                s_certs_last_mtimensec = 0;
            }
            s_net_rule_snapshot = next;
            ps_update_hidden_proxy_cache(next);
            atomic_store_explicit(&s_net_mock200_cached, next.mock200 ? true : false, memory_order_relaxed);
            atomic_store_explicit(&s_tls_custom_ca_active,
                                  next.customCertificates.count > 0 ? true : false,
                                  memory_order_release);
            atomic_store_explicit(&s_net_fast_state,
                                  next.enabled ? PS_NET_FAST_ENABLED : PS_NET_FAST_DISABLED,
                                  memory_order_release);
            pt_telemetry_update_flags(next.enabled ? PT_TELEMETRY_FLAG_NET_RULES : 0U,
                                      next.enabled ? 0U : PT_TELEMETRY_FLAG_NET_RULES);
            atomic_store_explicit(&s_net_last_check, now, memory_order_relaxed);
            os_unfair_lock_unlock(&s_net_rule_lock);
            return next;
        }
    } @finally {
        pthread_mutex_unlock(&s_net_reload_mutex);
    }
}

__attribute__((visibility("hidden"))) PSNetworkRuleSnapshot *ps_get_network_rules(void) {
    time_t now = time(NULL);
    int fastState = atomic_load_explicit(&s_net_fast_state, memory_order_acquire);
    time_t lastCheck = atomic_load_explicit(&s_net_last_check, memory_order_relaxed);
    if (fastState == PS_NET_FAST_DISABLED && (now - lastCheck) < 10) {
        return nil;
    }
    PSNetworkRuleSnapshot *snap = ps_get_network_snapshot();
    return (snap != nil && snap.enabled) ? snap : nil;
}

static NSString *ps_extract_trust_hostname(SecTrustRef trust) {
    if (trust == NULL) return nil;
    CFArrayRef policies = NULL;
    if (SecTrustCopyPolicies(trust, &policies) == errSecSuccess && policies != NULL) {
        CFIndex count = CFArrayGetCount(policies);
        for (CFIndex i = 0; i < count; i++) {
            SecPolicyRef policy = (SecPolicyRef)CFArrayGetValueAtIndex(policies, i);
            if (policy == NULL) continue;
            CFDictionaryRef props = SecPolicyCopyProperties(policy);
            if (props != NULL) {
                NSString *name = [(__bridge NSDictionary *)props objectForKey:(__bridge id)kSecPolicyName];
                if ([name isKindOfClass:[NSString class]] && name.length > 0) {
                    NSString *copy = [name copy];
                    CFRelease(props);
                    CFRelease(policies);
                    return copy;
                }
                CFRelease(props);
            }
        }
        CFRelease(policies);
    }
    return nil;
}

__attribute__((visibility("hidden"))) BOOL ps_host_matches_mitm_scope(NSString *host, PSNetworkRuleSnapshot *snap) {
    if (snap == nil || snap.customCertificates.count == 0) {
        return NO;
    }
    const char *hostCStr = (host.length > 0) ? [host UTF8String] : "";
    NSArray<NSString *> *legacy = snap.rawMitmHostPatterns;
    size_t legacyCount = legacy.count;
    const char *stackPtrs[32];
    const char **heapPtrs = NULL;
    const char **legacyPtrs = NULL;
    if (legacyCount > 0) {
        if (legacyCount <= (sizeof(stackPtrs) / sizeof(stackPtrs[0]))) {
            legacyPtrs = stackPtrs;
        } else {
            heapPtrs = (const char **)calloc(legacyCount, sizeof(const char *));
            legacyPtrs = heapPtrs;
        }
        if (legacyPtrs != NULL) {
            size_t filled = 0;
            for (NSString *pat in legacy) {
                const char *u = [pat UTF8String];
                if (u != NULL) {
                    legacyPtrs[filled++] = u;
                }
            }
            legacyCount = filled;
        } else {
            legacyCount = 0;
        }
    }
    pt_net_eval_result_t res;
    bool decrypt = pt_net_rule_set_eval_mitm_scope(
        snap.ruleSet,
        hostCStr,
        NULL,
        snap.mitmAllHosts ? true : false,
        legacyPtrs,
        legacyCount,
        &res);
    free(heapPtrs);
    return decrypt ? YES : NO;
}

__attribute__((visibility("hidden"))) BOOL ps_should_apply_custom_ca_for_trust(SecTrustRef trust, PSNetworkRuleSnapshot *snap) {
    if (trust == NULL || snap == nil || snap.customCertificates.count == 0 || [PTSafeMode isActive]) {
        return NO;
    }
    if (!snap.mitmAllowPinningBypass && ps_trust_state_is_anchors_only(trust)) {
        return NO;
    }
    NSString *host = ps_extract_trust_hostname(trust);
    if (host.length == 0) {
        return snap.mitmAllHosts;
    }
    return ps_host_matches_mitm_scope(host, snap);
}

__attribute__((visibility("hidden")))
@interface PSTrustCustomState : NSObject
@property (nonatomic, assign) BOOL anchorsOnly;
@property (nonatomic, assign) BOOL hasSyntheticResult;
@property (nonatomic, assign) SecTrustResultType syntheticResult;
@property (nonatomic, strong, nullable) id evaluatedClone;
@end

@implementation PSTrustCustomState
@end

static os_unfair_lock s_trust_state_lock = OS_UNFAIR_LOCK_INIT;
static const char s_ptTrustCustomStateKey = 0;

static PSTrustCustomState *ps_trust_state_get_locked(SecTrustRef trust, BOOL createIfMissing) {
    if (trust == NULL) {
        return nil;
    }
    id trustObj = (__bridge id)trust;
    PSTrustCustomState *state = objc_getAssociatedObject(trustObj, &s_ptTrustCustomStateKey);
    if (state == nil && createIfMissing) {
        state = [[PSTrustCustomState alloc] init];
        state.syntheticResult = kSecTrustResultInvalid;
        objc_setAssociatedObject(trustObj, &s_ptTrustCustomStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

__attribute__((visibility("hidden"))) void ps_trust_state_reset(SecTrustRef trust) {
    if (trust == NULL) return;
    os_unfair_lock_lock(&s_trust_state_lock);
    objc_setAssociatedObject((__bridge id)trust, &s_ptTrustCustomStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    os_unfair_lock_unlock(&s_trust_state_lock);
}

__attribute__((visibility("hidden"))) void ps_trust_state_set_anchors_only(SecTrustRef trust, BOOL anchorsOnly) {
    if (trust == NULL) return;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, YES);
    state.anchorsOnly = anchorsOnly;
    state.hasSyntheticResult = NO;
    state.syntheticResult = kSecTrustResultInvalid;
    state.evaluatedClone = nil;
    os_unfair_lock_unlock(&s_trust_state_lock);
}

__attribute__((visibility("hidden"))) void ps_trust_state_clear_synthetic_result(SecTrustRef trust) {
    if (trust == NULL) return;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, NO);
    if (state != nil) {
        state.hasSyntheticResult = NO;
        state.syntheticResult = kSecTrustResultInvalid;
        state.evaluatedClone = nil;
    }
    os_unfair_lock_unlock(&s_trust_state_lock);
}

__attribute__((visibility("hidden"))) void ps_trust_state_set_synthetic_result(
    SecTrustRef trust,
    SecTrustResultType result,
    SecTrustRef evaluatedClone
) {
    if (trust == NULL) return;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, YES);
    state.hasSyntheticResult = YES;
    state.syntheticResult = result;
    state.evaluatedClone = (evaluatedClone != NULL) ? (__bridge id)evaluatedClone : nil;
    os_unfair_lock_unlock(&s_trust_state_lock);
}

__attribute__((visibility("hidden"))) BOOL ps_trust_state_is_anchors_only(SecTrustRef trust) {
    if (trust == NULL) return NO;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, NO);
    BOOL res = (state != nil) ? state.anchorsOnly : NO;
    os_unfair_lock_unlock(&s_trust_state_lock);
    return res;
}

__attribute__((visibility("hidden"))) BOOL ps_trust_state_get_synthetic_result(SecTrustRef trust, SecTrustResultType *outResult) {
    if (trust == NULL) return NO;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, NO);
    BOOL hasRes = (state != nil && state.hasSyntheticResult);
    SecTrustResultType val = hasRes ? state.syntheticResult : kSecTrustResultInvalid;
    os_unfair_lock_unlock(&s_trust_state_lock);
    if (hasRes && outResult != NULL) {
        *outResult = val;
    }
    return hasRes;
}

__attribute__((visibility("hidden"))) SecTrustRef ps_trust_state_copy_evaluated_clone(SecTrustRef trust) {
    if (trust == NULL) return NULL;
    os_unfair_lock_lock(&s_trust_state_lock);
    PSTrustCustomState *state = ps_trust_state_get_locked(trust, NO);
    SecTrustRef clone = NULL;
    if (state != nil && state.hasSyntheticResult && state.evaluatedClone != nil) {
        clone = (__bridge SecTrustRef)state.evaluatedClone;
        CFRetain(clone);
    }
    os_unfair_lock_unlock(&s_trust_state_lock);
    return clone;
}

__attribute__((visibility("hidden"))) BOOL ps_evaluate_trust_with_custom_anchors(SecTrustRef trust, PSNetworkRuleSnapshot *snap, CFErrorRef *outError) {
    if (trust == NULL || snap == nil || snap.customCertificates.count == 0) {
        return NO;
    }
    CFArrayRef chain = SecTrustCopyCertificateChain(trust);
    if (chain == NULL || CFArrayGetCount(chain) == 0) {
        if (chain != NULL) CFRelease(chain);
        return NO;
    }
    CFArrayRef policies = NULL;
    if (SecTrustCopyPolicies(trust, &policies) != errSecSuccess || policies == NULL) {
        if (policies != NULL) CFRelease(policies);
        CFRelease(chain);
        return NO;
    }

    SecTrustRef clonedTrust = NULL;
    OSStatus createStatus = SecTrustCreateWithCertificates(chain, policies, &clonedTrust);
    CFRelease(chain);
    CFRelease(policies);
    if (createStatus != errSecSuccess || clonedTrust == NULL) {
        if (clonedTrust != NULL) CFRelease(clonedTrust);
        return NO;
    }

    CFAbsoluteTime verifyTime = SecTrustGetVerifyTime(trust);
    if (verifyTime != 0.0) {
        CFDateRef verifyDate = CFDateCreate(kCFAllocatorDefault, verifyTime);
        if (verifyDate != NULL) {
            (void)SecTrustSetVerifyDate(clonedTrust, verifyDate);
            CFRelease(verifyDate);
        }
    }
    Boolean fetchAllowed = false;
    if (SecTrustGetNetworkFetchAllowed(trust, &fetchAllowed) == errSecSuccess) {
        (void)SecTrustSetNetworkFetchAllowed(clonedTrust, fetchAllowed);
    }

    CFArrayRef existingCustomAnchors = NULL;
    BOOL hadExistingCustom = (SecTrustCopyCustomAnchorCertificates(trust, &existingCustomAnchors) == errSecSuccess &&
                              existingCustomAnchors != NULL);

    NSMutableArray *merged = [NSMutableArray arrayWithArray:snap.customCertificates];
    if (hadExistingCustom) {
        [merged addObjectsFromArray:(__bridge NSArray *)existingCustomAnchors];
        CFRelease(existingCustomAnchors);
    }

    if (SecTrustSetAnchorCertificates(clonedTrust, (__bridge CFArrayRef)merged) != errSecSuccess) {
        CFRelease(clonedTrust);
        return NO;
    }
    BOOL preserveAnchorsOnly = (hadExistingCustom && ps_trust_state_is_anchors_only(trust));
    (void)SecTrustSetAnchorCertificatesOnly(clonedTrust, preserveAnchorsOnly ? true : false);

    CFErrorRef evalErr = NULL;
    bool ok = SecTrustEvaluateWithError(clonedTrust, &evalErr);
    if (ok) {
        if (evalErr != NULL) CFRelease(evalErr);
        SecTrustResultType clonedRes = kSecTrustResultUnspecified;
        (void)SecTrustGetTrustResult(clonedTrust, &clonedRes);
        ps_trust_state_set_synthetic_result(trust, clonedRes, clonedTrust);
        CFRelease(clonedTrust);
        if (outError != NULL) *outError = NULL;
        return YES;
    }

    CFRelease(clonedTrust);
    if (outError != NULL) {
        *outError = evalErr;
    } else if (evalErr != NULL) {
        CFRelease(evalErr);
    }
    return NO;
}

__attribute__((visibility("hidden")))
int ps_should_block_host_cstr(const char *hostname) {
    if (hostname == NULL || hostname[0] == '\0' || !ps_is_network_blocking_possibly_active()) return 0;
    @autoreleasepool {
        PSNetworkRuleSnapshot *snap = ps_get_network_rules();
        if (snap == nil || !snap.enabled || snap.ruleSet == NULL) return 0;
        pt_net_eval_result_t res;
        if (!pt_net_rule_set_eval_host_tunnel(snap.ruleSet, hostname, &res)) {
            return 0;
        }
        return (res.action == PT_NET_ACTION_BLOCK_DEFAULT ||
                res.action == PT_NET_ACTION_BLOCK_MOCK200 ||
                res.action == PT_NET_ACTION_BLOCK_FAIL)
            ? 1
            : 0;
    }
}

__attribute__((visibility("hidden"))) BOOL ps_should_block_url_with_rule(NSURL *url, BOOL *outMock200,
                                                                         char *outRule, size_t outRuleCap) {
    if (outRule != NULL && outRuleCap > 0) {
        outRule[0] = '\0';
    }
    if (url == nil || !ps_is_network_blocking_possibly_active()) return NO;
    @autoreleasepool {
        PSNetworkRuleSnapshot *snap = ps_get_network_rules();
        if (snap == nil || !snap.enabled || snap.ruleSet == NULL) return NO;
        if (outMock200 != NULL) {
            *outMock200 = snap.mock200;
        }
        NSString *host = url.host;
        NSString *absStr = url.absoluteString ?: @"";
        const char *hostCStr = (host.length > 0) ? [host UTF8String] : "";
        const char *urlCStr = [absStr UTF8String] ?: "";

        pt_net_eval_result_t res;
        if (!pt_net_rule_set_eval_url(snap.ruleSet, hostCStr, urlCStr, &res)) {
            return NO;
        }
        if (res.action == PT_NET_ACTION_BLOCK_MOCK200 ||
            res.action == PT_NET_ACTION_BLOCK_FAIL ||
            res.action == PT_NET_ACTION_BLOCK_DEFAULT) {
            if (outRule != NULL && outRuleCap > 0 && res.matched_rule != NULL) {
                strlcpy(outRule, res.matched_rule, outRuleCap);
            }
            if (outMock200 != NULL) {
                if (res.action == PT_NET_ACTION_BLOCK_MOCK200) {
                    *outMock200 = YES;
                } else if (res.action == PT_NET_ACTION_BLOCK_FAIL) {
                    *outMock200 = NO;
                } else {
                    *outMock200 = snap.mock200;
                }
            }
            return YES;
        }
        return NO;
    }
}

__attribute__((visibility("hidden"))) BOOL ps_should_block_url(NSURL *url, BOOL *outMock200) {
    return ps_should_block_url_with_rule(url, outMock200, NULL, 0);
}
