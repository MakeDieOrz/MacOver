//
//  PTEntitlements.m
//  PlayTools
//

#import "PTInternal.h"
#import "../PTCallerAddressMath.h"
#import "PTCodeSignParser.h"
#import "PTDetectionRules.h"
#include <CommonCrypto/CommonDigest.h>
#include <mach-o/loader.h>

static BOOL pt_nsstr_has_host_brand(NSString *s, BOOL includeMakedie) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) {
        return NO;
    }
    return ([s rangeOfString:@"PlayCover" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@"MacOver" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            (includeMakedie &&
             [s rangeOfString:@"app.makedie" options:NSCaseInsensitiveSearch].location != NSNotFound));
}

static uint8_t *pt_mmap_file_bytes(const char *path, size_t *out_len, size_t *out_map_size) {
    if (out_len != NULL) *out_len = 0;
    if (out_map_size != NULL) *out_map_size = 0;
    if (path == NULL || path[0] == '\0') {
        return NULL;
    }
    int fd = pt_orig_open_nocancel(path, O_RDONLY);
    if (fd < 0) {
        return NULL;
    }
    uint8_t *bytes = pt_read_fd_plist_bytes(fd, out_len, out_map_size);
    close(fd);
    return bytes;
}

static NSDictionary *pt_get_fallback_entitlements_dict(void) {
    static NSDictionary *s_fallback_entitlements = nil;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        const char *user_root = pt_get_host_user_root_cstr();
        if (user_root == NULL) {
            return;
        }
        char bid[256];
        bid[0] = '\0';
        NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
        if (mainBid.length > 0) {
            strlcpy(bid, [mainBid UTF8String], sizeof(bid));
        } else {
            (void)pt_read_main_bundle_id_early(bid, sizeof(bid));
        }
        if (bid[0] == '\0') {
            return;
        }
        char ent_path[PATH_MAX];
        int n = snprintf(ent_path, sizeof(ent_path),
                         "%s/Library/Containers/app.makedie.MacOver/Entitlements/%s.plist",
                         user_root, bid);
        if (n <= 0 || (size_t)n >= sizeof(ent_path)) {
            return;
        }
        size_t len = 0, map_size = 0;
        uint8_t *bytes = pt_mmap_file_bytes(ent_path, &len, &map_size);
        if (bytes != NULL) {
            if (len > 0) {
                NSData *data = [NSData dataWithBytes:bytes length:len];
                id obj = [NSPropertyListSerialization propertyListWithData:data
                                                                   options:NSPropertyListImmutable
                                                                    format:nil
                                                                     error:nil];
                if ([obj isKindOfClass:[NSDictionary class]]) {
                    s_fallback_entitlements = (NSDictionary *)obj;
                }
            }
            munmap(bytes, map_size);
        }
    });
    return s_fallback_entitlements;
}

static BOOL pt_is_hidden_entitlement_key(NSString *key) {
    if (key == nil) {
        return NO;
    }
    if ([key isEqualToString:@"com.apple.security.application-groups"]) {
        return NO;
    }
    return ([key isEqualToString:@"get-task-allow"] ||
            [key isEqualToString:@"com.apple.private.tcc.allow"] ||
            [key hasPrefix:@"com.apple.security."]);
}

#define PT_CS_OPS_STATUS 0
#define PT_CS_OPS_CDHASH 5U
#define PT_CS_OPS_ENTITLEMENTS_BLOB 7
#define PT_CS_OPS_BLOB 10U
#define PT_CS_OPS_IDENTITY 11
#define PT_CS_OPS_TEAMID 14
#define PT_CS_OPS_CLEAR_LV 15U
#define PT_CS_OPS_DER_ENTITLEMENTS_BLOB 16U
#define PT_CS_OPS_VALIDATION_CATEGORY 17U
#define PT_CS_VALIDATION_CATEGORY_APPSTORE 3U
#define PT_CS_VALID 0x00000001U
#define PT_CS_ADHOC 0x00000002U
#define PT_CS_GET_TASK_ALLOW 0x00000004U
#define PT_CS_RUNTIME 0x00010000U
#define PT_CS_LINKER_SIGNED 0x00020000U
#define PT_CS_DESKTOP_CLEAR_MASK (PT_CS_ADHOC | PT_CS_GET_TASK_ALLOW | PT_CS_RUNTIME | PT_CS_LINKER_SIGNED)
#define PT_ERR_SEC_CS_NO_SUCH_CODE ((OSStatus)-67068)

static BOOL pt_get_or_compute_spoofed_primary_cdhash(uint8_t out_hash[20], NSData **out_cd_data);

static BOOL pt_is_valid_apple_team_id_str(const char *s, size_t len) {
    if (s == NULL || len != 10) {
        return NO;
    }
    for (size_t i = 0; i < 10; i++) {
        char c = s[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) {
            return NO;
        }
    }
    if (strncmp(s, "FAKETEAMID", 10) == 0) {
        return NO;
    }
    return YES;
}

static void pt_read_nonbrand_bundle_id_cstr(char *out_bid, size_t out_size) {
    if (out_bid == NULL || out_size == 0) {
        return;
    }
    out_bid[0] = '\0';
    NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
    if (mainBid.length > 0 && !pt_nsstr_has_host_brand(mainBid, NO)) {
        strlcpy(out_bid, [mainBid UTF8String], out_size);
    } else {
        (void)pt_read_main_bundle_id_early(out_bid, out_size);
    }
}

static void pt_get_effective_bundle_id_cstr(char *out_bid, size_t out_size) {
    pt_read_nonbrand_bundle_id_cstr(out_bid, out_size);
    if (out_bid != NULL && out_size > 0 && out_bid[0] == '\0') {
        strlcpy(out_bid, "com.apple.mobile.application", out_size);
    }
}

static BOOL pt_extract_team_id_from_mobileprovision(char out_team[16]) {
    char vbuf[PATH_MAX];
    const char *vpath = pt_copy_virtual_mobileprovision_path(vbuf, sizeof(vbuf));
    if (vpath == NULL || vpath[0] == '\0') {
        return NO;
    }
    char rbuf[PATH_MAX];
    const char *rpath = pt_resolve_virtual_path(vpath, rbuf, sizeof(rbuf));
    char bbuf[PATH_MAX];
    int sys_flag = 0;
    const char *bpath = pt_lookup_app_backup_redirect_for_caller(
        rpath != NULL ? rpath : vpath, NULL, bbuf, sizeof(bbuf), &sys_flag);
    const char *open_path = (bpath != NULL) ? bpath : rpath;
    if (open_path == NULL || open_path[0] != '/') {
        return NO;
    }
    size_t len = 0, map_sz = 0;
    uint8_t *bytes = pt_mmap_file_bytes(open_path, &len, &map_sz);
    if (bytes == NULL || len < 32) {
        if (bytes != NULL) {
            munmap(bytes, map_sz);
        }
        return NO;
    }
    BOOL found = NO;
    const char *needle = "<key>TeamIdentifier</key>";
    size_t nlen = strlen(needle);
    for (size_t i = 0; i + nlen + 24 < len; i++) {
        if (memcmp(bytes + i, needle, nlen) == 0) {
            const char *s = (const char *)(bytes + i + nlen);
            const char *end = (const char *)(bytes + ((i + nlen + 256 < len) ? (i + nlen + 256) : len));
            const char *tag = "<string>";
            for (const char *p = s; p + 18 < end; p++) {
                if (memcmp(p, tag, 8) == 0) {
                    const char *val = p + 8;
                    if (pt_is_valid_apple_team_id_str(val, 10) && val[10] == '<') {
                        memcpy(out_team, val, 10);
                        out_team[10] = '\0';
                        found = YES;
                    }
                    break;
                }
            }
            break;
        }
    }
    munmap(bytes, map_sz);
    return found;
}

static const char *pt_get_effective_team_id_cstr(void) {
    static char s_team_id[16] = {0};
    static dispatch_once_t s_team_once;
    dispatch_once(&s_team_once, ^{
        NSDictionary *fb = pt_get_fallback_entitlements_dict();
        id tObj = fb[@"com.apple.developer.team-identifier"];
        if ([tObj isKindOfClass:[NSString class]]) {
            const char *tc = [(NSString *)tObj UTF8String];
            if (tc != NULL && pt_is_valid_apple_team_id_str(tc, strlen(tc))) {
                strlcpy(s_team_id, tc, sizeof(s_team_id));
                return;
            }
        }
        id appIdObj = fb[@"application-identifier"];
        if ([appIdObj isKindOfClass:[NSString class]]) {
            const char *ac = [(NSString *)appIdObj UTF8String];
            const char *dot = (ac != NULL) ? strchr(ac, '.') : NULL;
            if (dot != NULL && pt_is_valid_apple_team_id_str(ac, (size_t)(dot - ac))) {
                memcpy(s_team_id, ac, 10);
                s_team_id[10] = '\0';
                return;
            }
        }
        if (pt_extract_team_id_from_mobileprovision(s_team_id)) {
            return;
        }
        char bid[256];
        pt_get_effective_bundle_id_cstr(bid, sizeof(bid));
        static const char kAlpha[] = "ABCDEFGHJKLMNPQRSTUVWXYZ";
        static const char kAlnum[] = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
        uint64_t h1 = 14695981039346656037ULL;
        for (const unsigned char *p = (const unsigned char *)bid; *p != '\0'; p++) {
            h1 ^= (uint64_t)(*p);
            h1 *= 1099511628211ULL;
        }
        uint64_t h2 = h1 ^ 0x9E3779B97F4A7C15ULL;
        h2 *= 0xBF58476D1CE4E5B9ULL;
        s_team_id[0] = kAlpha[h1 % 24ULL];
        for (int i = 1; i < 10; i++) {
            uint64_t v = (i < 6) ? (h1 >> (i * 6)) : (h2 >> ((i - 6) * 6));
            s_team_id[i] = kAlnum[v & 31ULL];
        }
        s_team_id[10] = '\0';
    });
    return s_team_id;
}

static id pt_sanitize_entitlement_value_for_key(NSString *key, id val) {
    if (key == nil || val == nil) {
        return val;
    }
    const char *team = pt_get_effective_team_id_cstr();
    char bid[256];
    pt_get_effective_bundle_id_cstr(bid, sizeof(bid));
    NSString *teamStr = (team != NULL && strlen(team) == 10U) ? [NSString stringWithUTF8String:team] : nil;
    NSString *bidStr = (bid[0] != '\0') ? [NSString stringWithUTF8String:bid] : nil;
    if (teamStr.length != 10) {
        return val;
    }
    if ([key isEqualToString:@"com.apple.developer.team-identifier"]) {
        if ([val isKindOfClass:[NSString class]]) {
            return teamStr;
        }
        return val;
    }
    if ([key isEqualToString:@"application-identifier"] ||
        [key isEqualToString:@"com.apple.application-identifier"]) {
        if ([val isKindOfClass:[NSString class]] && bidStr.length > 0) {
            return [NSString stringWithFormat:@"%@.%@", teamStr, bidStr];
        }
        return val;
    }
    if ([key isEqualToString:@"keychain-access-groups"] && [val isKindOfClass:[NSArray class]]) {
        NSMutableArray *mapped = nil;
        NSArray *arr = (NSArray *)val;
        NSString *expectedAppGroup = (bidStr.length > 0)
            ? [NSString stringWithFormat:@"%@.%@", teamStr, bidStr]
            : nil;
        for (NSUInteger i = 0; i < arr.count; i++) {
            id entry = arr[i];
            if (![entry isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *s = (NSString *)entry;
            NSString *replacement = s;
            if ([s hasPrefix:@"$(AppIdentifierPrefix)"]) {
                NSString *rest = [s substringFromIndex:22];
                if ([rest hasPrefix:@"."]) {
                    replacement = [teamStr stringByAppendingString:rest];
                } else if (rest.length > 0) {
                    replacement = [NSString stringWithFormat:@"%@.%@", teamStr, rest];
                } else if (expectedAppGroup != nil) {
                    replacement = expectedAppGroup;
                }
            } else if ([s hasPrefix:@"FAKETEAMID."]) {
                NSString *rest = [s substringFromIndex:11];
                replacement = (rest.length > 0)
                    ? [NSString stringWithFormat:@"%@.%@", teamStr, rest]
                    : (expectedAppGroup ?: s);
            } else if (pt_nsstr_has_host_brand(s, YES)) {
                replacement = expectedAppGroup ?: s;
            } else if (expectedAppGroup != nil && bidStr.length > 0) {
                NSRange dot = [s rangeOfString:@"."];
                if (dot.location == 10) {
                    NSString *suffix = [s substringFromIndex:11];
                    if ([suffix isEqualToString:bidStr] && ![s isEqualToString:expectedAppGroup]) {
                        replacement = expectedAppGroup;
                    }
                }
            }
            if (![replacement isEqualToString:s]) {
                if (mapped == nil) {
                    mapped = [arr mutableCopy];
                }
                mapped[i] = replacement;
            }
        }
        return (mapped != nil) ? [mapped copy] : val;
    }
    return val;
}

static NSDictionary *pt_get_synthesized_app_entitlements_dict(void) {
    static NSDictionary *s_synth_ent = nil;
    static dispatch_once_t s_synth_once;
    dispatch_once(&s_synth_once, ^{
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        NSDictionary *fb = pt_get_fallback_entitlements_dict();
        for (NSString *k in fb) {
            if ([k isKindOfClass:[NSString class]] && !pt_is_hidden_entitlement_key(k)) {
                m[k] = pt_sanitize_entitlement_value_for_key(k, fb[k]);
            }
        }
        const char *team = pt_get_effective_team_id_cstr();
        char bid[256];
        pt_get_effective_bundle_id_cstr(bid, sizeof(bid));
        NSString *teamStr = [NSString stringWithUTF8String:team];
        NSString *bidStr = [NSString stringWithUTF8String:bid];
        if (teamStr.length == 10) {
            m[@"com.apple.developer.team-identifier"] = teamStr;
            if (bidStr.length > 0) {
                m[@"application-identifier"] = [NSString stringWithFormat:@"%@.%@", teamStr, bidStr];
                if (m[@"keychain-access-groups"] == nil) {
                    m[@"keychain-access-groups"] = @[ [NSString stringWithFormat:@"%@.%@", teamStr, bidStr] ];
                }
            }
        }
        s_synth_ent = [m copy];
    });
    return s_synth_ent;
}

static NSData *pt_get_synthesized_entitlements_xml_data(void) {
    static NSData *s_xml_data = nil;
    static dispatch_once_t s_xml_once;
    dispatch_once(&s_xml_once, ^{
        NSDictionary *ent = pt_get_synthesized_app_entitlements_dict();
        if (ent != nil) {
            s_xml_data = [NSPropertyListSerialization dataWithPropertyList:ent
                                                                    format:NSPropertyListXMLFormat_v1_0
                                                                   options:0
                                                                     error:nil];
        }
    });
    return s_xml_data;
}

static BOOL pt_der_encode_objc_value(id val, pt_der_buf_t *out);

static void pt_der_encode_dict_pairs(NSDictionary *dict, uint8_t container_tag, pt_der_buf_t *out) {
    if (out == NULL || out->failed) {
        return;
    }
    NSArray *keys = [dict allKeys];
    size_t count = keys.count;
    pt_der_item_t *items = (count > 0) ? (pt_der_item_t *)calloc(count, sizeof(pt_der_item_t)) : NULL;
    if (count > 0 && items == NULL) {
        out->failed = YES;
        return;
    }
    size_t item_count = 0;
    for (id rawKey in keys) {
        if (![rawKey isKindOfClass:[NSString class]]) {
            continue;
        }
        id v = dict[rawKey];
        if (v == nil) {
            continue;
        }
        pt_der_buf_t pair_body = {0};
        const char *kutf = [(NSString *)rawKey UTF8String];
        if (kutf == NULL) {
            continue;
        }
        pt_der_buf_wrap_tlv(&pair_body, 0x0cU, (const uint8_t *)kutf, strlen(kutf));
        if (pt_der_encode_objc_value(v, &pair_body) && !pair_body.failed && pair_body.data != NULL) {
            pt_der_buf_t pair_seq = {0};
            pt_der_buf_wrap_tlv(&pair_seq, 0x30U, pair_body.data, pair_body.len);
            if (!pair_seq.failed && pair_seq.data != NULL) {
                items[item_count].bytes = pair_seq.data;
                items[item_count].len = pair_seq.len;
                item_count++;
            } else {
                free(pair_seq.data);
            }
        }
        free(pair_body.data);
    }
    if (item_count > 1U) {
        qsort(items, item_count, sizeof(pt_der_item_t), pt_der_item_cmp);
    }
    pt_der_buf_t inner = {0};
    for (size_t i = 0; i < item_count; i++) {
        pt_der_buf_append(&inner, items[i].bytes, items[i].len);
        free(items[i].bytes);
    }
    free(items);
    if (!inner.failed) {
        pt_der_buf_wrap_tlv(out, container_tag, inner.data, inner.len);
    } else {
        out->failed = YES;
    }
    free(inner.data);
}

static BOOL pt_der_encode_objc_value(id val, pt_der_buf_t *out) {
    if (val == nil || out == NULL || out->failed) {
        return NO;
    }
    if (CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID()) {
        uint8_t b = [(NSNumber *)val boolValue] ? 0xffU : 0x00U;
        pt_der_buf_wrap_tlv(out, 0x01U, &b, 1U);
        return !out->failed;
    }
    if ([val isKindOfClass:[NSNumber class]]) {
        int64_t iv = [(NSNumber *)val longLongValue];
        uint8_t raw[8];
        for (int i = 7; i >= 0; i--) {
            raw[7 - i] = (uint8_t)(((uint64_t)iv >> (i * 8)) & 0xffULL);
        }
        size_t start = 0;
        while (start < 7U) {
            if ((iv >= 0 && raw[start] == 0x00U && (raw[start + 1U] & 0x80U) == 0) ||
                (iv < 0 && raw[start] == 0xffU && (raw[start + 1U] & 0x80U) != 0)) {
                start++;
            } else {
                break;
            }
        }
        pt_der_buf_wrap_tlv(out, 0x02U, raw + start, 8U - start);
        return !out->failed;
    }
    if ([val isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)val UTF8String];
        if (s == NULL) {
            return NO;
        }
        pt_der_buf_wrap_tlv(out, 0x0cU, (const uint8_t *)s, strlen(s));
        return !out->failed;
    }
    if ([val isKindOfClass:[NSData class]]) {
        NSData *d = (NSData *)val;
        pt_der_buf_wrap_tlv(out, 0x04U, (const uint8_t *)d.bytes, d.length);
        return !out->failed;
    }
    if ([val isKindOfClass:[NSArray class]]) {
        pt_der_buf_t body = {0};
        for (id elem in (NSArray *)val) {
            (void)pt_der_encode_objc_value(elem, &body);
        }
        if (!body.failed) {
            pt_der_buf_wrap_tlv(out, 0x30U, body.data, body.len);
        } else {
            out->failed = YES;
        }
        free(body.data);
        return !out->failed;
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        pt_der_encode_dict_pairs((NSDictionary *)val, 0xB0U, out);
        return !out->failed;
    }
    return NO;
}

static NSData *pt_encode_entitlements_der(NSDictionary *ent) {
    if (ent == nil) {
        return nil;
    }
    pt_der_buf_t root_body = {0};
    uint8_t ver_tlv[3] = { 0x02U, 0x01U, 0x01U };
    pt_der_buf_append(&root_body, ver_tlv, sizeof(ver_tlv));
    pt_der_encode_dict_pairs(ent, 0xB0U, &root_body);
    pt_der_buf_t root = {0};
    if (!root_body.failed && root_body.data != NULL) {
        pt_der_buf_wrap_tlv(&root, 0x70U, root_body.data, root_body.len);
    }
    free(root_body.data);
    NSData *derData = nil;
    if (!root.failed && root.data != NULL && root.len > 0) {
        derData = [NSData dataWithBytes:root.data length:root.len];
    }
    free(root.data);
    return derData;
}

static NSData *pt_get_synthesized_entitlements_der_data(void) {
    static NSData *s_der_data = nil;
    static dispatch_once_t s_der_once;
    dispatch_once(&s_der_once, ^{
        s_der_data = pt_encode_entitlements_der(pt_get_synthesized_app_entitlements_dict());
    });
    return s_der_data;
}

static int pt_csops_write_blob_or_erange(uint32_t host_magic,
                                         const void *payload,
                                         size_t payload_len,
                                         void *useraddr,
                                         size_t usersize) {
    if (usersize > 0 && useraddr == NULL) {
        errno = EFAULT;
        return -1;
    }
    size_t total_len = 8U + payload_len;
    if (usersize < 8U) {
        errno = ERANGE;
        return -1;
    }
    uint32_t hdr[2];
    hdr[0] = htonl(host_magic);
    hdr[1] = htonl((uint32_t)total_len);
    memcpy(useraddr, hdr, 8U);
    if (usersize < total_len) {
        errno = ERANGE;
        return -1;
    }
    if (payload_len > 0 && payload != NULL) {
        memcpy((uint8_t *)useraddr + 8U, payload, payload_len);
    }
    return 0;
}

static inline BOOL pt_cf_commit_error(CFErrorRef *outErr, CFErrorRef CF_CONSUMED localErr, BOOL clearErr) {
    if (clearErr) {
        if (localErr != NULL) {
            CFRelease(localErr);
        }
        if (outErr != NULL) {
            *outErr = NULL;
        }
        return NO;
    }
    BOOL hadErr = (localErr != NULL);
    if (outErr != NULL) {
        *outErr = localErr;
    } else if (localErr != NULL) {
        CFRelease(localErr);
    }
    return hadErr;
}

static NSMutableDictionary *pt_sanitize_entitlements_dict_mutable(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSMutableDictionary *clean = nil;
    for (NSString *key in dict) {
        if (![key isKindOfClass:[NSString class]]) {
            continue;
        }
        if (pt_is_hidden_entitlement_key(key)) {
            if (clean == nil) {
                clean = [dict mutableCopy];
            }
            [clean removeObjectForKey:key];
        } else {
            id cur = dict[key];
            id san = pt_sanitize_entitlement_value_for_key(key, cur);
            if (san != cur && ![san isEqual:cur]) {
                if (clean == nil) {
                    clean = [dict mutableCopy];
                }
                clean[key] = san;
            }
        }
    }
    return clean;
}

static NSData *pt_wrap_cs_blob_data(uint32_t magic, NSData *payload) {
    if (payload.length == 0 || payload.length > (size_t)UINT32_MAX - 8U) {
        return nil;
    }
    NSMutableData *blob = [NSMutableData dataWithLength:8U + payload.length];
    uint32_t hdr[2] = { htonl(magic), htonl((uint32_t)(8U + payload.length)) };
    memcpy(blob.mutableBytes, hdr, sizeof(hdr));
    memcpy((uint8_t *)blob.mutableBytes + 8U, payload.bytes, payload.length);
    return [blob copy];
}

static CFTypeRef pt_SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error) {
    if (entitlement == NULL) {
        if (error != NULL) {
            *error = NULL;
        }
        return NULL;
    }
    NSString *key = (__bridge NSString *)entitlement;
    BOOL bypass = pt_is_bypass_enabled();
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (bypass && key != nil && !is_sys && pt_is_hidden_entitlement_key(key)) {
        pt_shield_hit(PT_SHIELD_SECTASK_ENTITLEMENT_CLOAK);
        PT_DEBUG_TRACE("entitlements", "hid SecTask entitlement=%s", [key UTF8String] ?: "<nil>");
        if (error != NULL) {
            *error = NULL;
        }
        return NULL;
    }
    CFErrorRef localErr = NULL;
    CFTypeRef val = SecTaskCopyValueForEntitlement(task, entitlement, error != NULL ? &localErr : NULL);
    if (val != NULL && bypass && !is_sys && key != nil) {
        id sanVal = pt_sanitize_entitlement_value_for_key(key, (__bridge id)val);
        if (sanVal != (__bridge id)val && ![sanVal isEqual:(__bridge id)val]) {
            pt_shield_hit(PT_SHIELD_SECTASK_ENTITLEMENT_CLOAK);
            CFRelease(val);
            val = CFBridgingRetain(sanVal);
        }
    }
    if (val == NULL && key != nil && !is_sys && (!bypass || !pt_is_hidden_entitlement_key(key))) {
        id fallback = bypass ? pt_get_synthesized_app_entitlements_dict()[key]
                             : pt_get_fallback_entitlements_dict()[key];
        if (fallback != nil) {
            pt_shield_hit(PT_SHIELD_SECTASK_ENTITLEMENT_CLOAK);
            pt_cf_commit_error(error, localErr, YES);
            return CFBridgingRetain(fallback);
        }
    }
    pt_cf_commit_error(error, localErr, NO);
    return val;
}

static CFDictionaryRef pt_SecTaskCopyValuesForEntitlements(SecTaskRef task, CFArrayRef entitlements, CFErrorRef *error) {
    BOOL bypass = pt_is_bypass_enabled();
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    CFErrorRef localErr = NULL;
    CFDictionaryRef orig = SecTaskCopyValuesForEntitlements(task, entitlements, error != NULL ? &localErr : NULL);
    if (!is_sys) {
        NSDictionary *dict = (__bridge NSDictionary *)orig;
        NSMutableDictionary *clean = (bypass && dict != nil) ? pt_sanitize_entitlements_dict_mutable(dict) : nil;
        if (entitlements != NULL) {
            NSDictionary *fb = bypass ? pt_get_synthesized_app_entitlements_dict()
                                      : pt_get_fallback_entitlements_dict();
            if (fb.count > 0) {
                for (id reqKey in (__bridge NSArray *)entitlements) {
                    if ([reqKey isKindOfClass:[NSString class]] &&
                        (!bypass || !pt_is_hidden_entitlement_key((NSString *)reqKey))) {
                        id curVal = (clean != nil) ? clean[reqKey] : dict[reqKey];
                        if (curVal == nil && fb[reqKey] != nil) {
                            if (clean == nil) {
                                clean = (dict != nil) ? [dict mutableCopy] : [NSMutableDictionary dictionary];
                            }
                            clean[reqKey] = fb[reqKey];
                        }
                    }
                }
            }
        }
        if (clean != nil) {
            if (orig != NULL) {
                CFRelease(orig);
            }
            pt_cf_commit_error(error, localErr, YES);
            return (__bridge_retained CFDictionaryRef)[clean copy];
        }
    }
    pt_cf_commit_error(error, localErr, NO);
    return orig;
}

static uint32_t pt_SecTaskGetCodeSignStatus(SecTaskRef task) {
    uint32_t flags = SecTaskGetCodeSignStatus(task);
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        flags &= ~PT_CS_DESKTOP_CLEAR_MASK;
        flags |= PT_CS_VALID;
    }
    return flags;
}

static CFStringRef pt_SecTaskCopySigningIdentifier(SecTaskRef task, CFErrorRef *error) {
    CFErrorRef localErr = NULL;
    CFStringRef ident = SecTaskCopySigningIdentifier(task, error != NULL ? &localErr : NULL);
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (ident == NULL || pt_nsstr_has_host_brand((__bridge NSString *)ident, YES))) {
        char bid[256];
        pt_read_nonbrand_bundle_id_cstr(bid, sizeof(bid));
        if (bid[0] != '\0') {
            if (ident != NULL) {
                CFRelease(ident);
            }
            pt_cf_commit_error(error, localErr, YES);
            return CFStringCreateWithCString(kCFAllocatorDefault, bid, kCFStringEncodingUTF8);
        }
    }
    pt_cf_commit_error(error, localErr, NO);
    return ident;
}

static BOOL pt_static_code_is_hidden(SecStaticCodeRef staticCode,
                                      const void *caller,
                                      BOOL *out_in_app_bundle,
                                      BOOL *out_is_main_app) {
    if (out_in_app_bundle != NULL) {
        *out_in_app_bundle = NO;
    }
    if (out_is_main_app != NULL) {
        *out_is_main_app = NO;
    }
    if (staticCode == NULL) {
        return NO;
    }
    CFURLRef codeURL = NULL;
    if (SecCodeCopyPath(staticCode, 0, &codeURL) != 0 || codeURL == NULL) {
        return NO;
    }
    UInt8 raw[PATH_MAX];
    BOOL hidden = NO;
    if (CFURLGetFileSystemRepresentation(codeURL, true, raw, sizeof(raw))) {
        const char *path = (const char *)raw;
        char vbuf[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(path, vbuf, sizeof(vbuf), YES);
        const char *check_path = (virt != NULL) ? virt : path;
        hidden = (pt_is_hidden_path(check_path, caller) || pt_is_hidden_dyld_image_name(check_path));
        if (!hidden) {
            pt_ensure_bundle_path_map();
            if (s_real_app_bundle_len > 0 &&
                strncmp(path, s_real_app_bundle_dir, s_real_app_bundle_len) == 0 &&
                (path[s_real_app_bundle_len] == '/' || path[s_real_app_bundle_len] == '\0')) {
                if (out_in_app_bundle != NULL) {
                    *out_in_app_bundle = YES;
                }
                if (out_is_main_app != NULL) {
                    BOOL isMain = (path[s_real_app_bundle_len] == '\0');
                    if (!isMain) {
                        NSString *execPath = [[NSBundle mainBundle] executablePath];
                        const char *execCStr = execPath.fileSystemRepresentation;
                        if (execCStr != NULL && execCStr[0] != '\0') {
                            char execReal[PATH_MAX];
                            char pathReal[PATH_MAX];
                            const char *eCmp = realpath(execCStr, execReal) ? execReal : execCStr;
                            const char *pCmp = realpath(path, pathReal) ? pathReal : path;
                            isMain = (strcmp(pCmp, eCmp) == 0);
                        }
                    }
                    *out_is_main_app = isMain;
                }
            }
        }
    }
    CFRelease(codeURL);
    return hidden;
}

static BOOL pt_code_is_hidden(SecCodeRef code,
                              const void *caller,
                              BOOL *out_in_app_bundle,
                              BOOL *out_is_main_app) {
    if (code == NULL) {
        return NO;
    }
    SecStaticCodeRef sc = NULL;
    if (SecCodeCopyStaticCode(code, 0, &sc) != 0 || sc == NULL) {
        return NO;
    }
    BOOL hidden = pt_static_code_is_hidden(sc, caller, out_in_app_bundle, out_is_main_app);
    CFRelease(sc);
    return hidden;
}

static OSStatus pt_SecCodeCopySelf(SecCSFlags flags, SecCodeRef *self) {
    return SecCodeCopySelf(flags, self);
}

static OSStatus pt_SecCodeCopyStaticCode(SecCodeRef code, SecCSFlags flags, SecStaticCodeRef *staticCode) {
    return SecCodeCopyStaticCode(code, flags, staticCode);
}

static OSStatus pt_SecCodeCopyPath(SecStaticCodeRef staticCode, SecCSFlags flags, CFURLRef *path) {
    OSStatus st = SecCodeCopyPath(staticCode, flags, path);
    if (st == 0 && path != NULL && *path != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        *path = pt_sanitize_cfbundle_returned_url(*path, __builtin_return_address(0));
        if (*path == NULL) {
            return PT_ERR_SEC_CS_NO_SUCH_CODE;
        }
    }
    return st;
}

static OSStatus pt_playchain_set_osstatus_error(CFErrorRef *error, OSStatus st, NSString *desc);
static BOOL pt_get_or_compute_spoofed_primary_cdhash(uint8_t out_hash[20], NSData **out_cd_data);

static void pt_filter_resource_directory_dict(NSMutableDictionary *resDict) {
    if (![resDict isKindOfClass:[NSMutableDictionary class]]) {
        return;
    }
    static NSString *const kFileTables[] = { @"files", @"files2" };
    for (size_t i = 0; i < 2U; i++) {
        NSDictionary *table = resDict[kFileTables[i]];
        if (![table isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSMutableDictionary *filtered = [NSMutableDictionary dictionaryWithCapacity:table.count];
        [table enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
            (void)stop;
            if ([key isKindOfClass:[NSString class]] && !pt_nsstr_has_host_brand((NSString *)key, NO)) {
                filtered[key] = obj;
            }
        }];
        resDict[kFileTables[i]] = [filtered copy];
    }
}

static OSStatus pt_SecCodeCopySigningInformation(SecStaticCodeRef code, SecCSFlags flags, CFDictionaryRef *information) {
    const void *caller = __builtin_return_address(0);
    BOOL app_caller = (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
    BOOL in_app_bundle = NO;
    BOOL is_main_app_code = NO;
    if (app_caller && pt_static_code_is_hidden(code, caller, &in_app_bundle, &is_main_app_code)) {
        if (information != NULL) {
            *information = NULL;
        }
        return PT_ERR_SEC_CS_NO_SUCH_CODE;
    }
    OSStatus st = SecCodeCopySigningInformation(code, flags, information);
    if (st == 0 && information != NULL && *information != NULL && app_caller) {
        NSDictionary *dict = (__bridge NSDictionary *)(*information);
        if ([dict isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *clean = [dict mutableCopy];
            id mainExec = clean[@"main-executable"];
            if (mainExec != nil && CFGetTypeID((__bridge CFTypeRef)mainExec) == CFURLGetTypeID()) {
                CFURLRef virtURL = pt_sanitize_cfbundle_returned_url(
                    (CFURLRef)CFRetain((__bridge CFTypeRef)mainExec), caller);
                if (virtURL != NULL) {
                    clean[@"main-executable"] = (__bridge_transfer NSURL *)virtURL;
                } else {
                    [clean removeObjectForKey:@"main-executable"];
                }
            }
            id infoPlist = clean[@"info-plist"];
            if ([infoPlist isKindOfClass:[NSDictionary class]] && pt_info_dict_needs_sanitize(infoPlist)) {
                NSDictionary *sanPlist = pt_build_sanitized_info_dict(infoPlist);
                if (sanPlist != nil) {
                    clean[@"info-plist"] = sanPlist;
                }
            }
            NSDictionary *origEntDict = [clean[@"entitlements-dict"] isKindOfClass:[NSDictionary class]]
                ? (NSDictionary *)clean[@"entitlements-dict"]
                : nil;
            NSMutableDictionary *cleanEnt = pt_sanitize_entitlements_dict_mutable(origEntDict);
            NSDictionary *effectiveEnt = cleanEnt ?: origEntDict;
            if (is_main_app_code) {
                BOOL wantsEnt = ((flags & 2U) != 0U || effectiveEnt != nil ||
                                 clean[@"entitlements"] != nil || clean[@"entitlements-DER"] != nil);
                NSMutableDictionary *mergedEnt = wantsEnt
                    ? [pt_get_synthesized_app_entitlements_dict() mutableCopy]
                    : nil;
                if (mergedEnt != nil) {
                    if (effectiveEnt != nil) {
                        [mergedEnt addEntriesFromDictionary:effectiveEnt];
                    }
                    NSDictionary *entForBlob = [mergedEnt copy];
                    clean[@"entitlements-dict"] = entForBlob;
                    NSData *xmlPayload = [NSPropertyListSerialization dataWithPropertyList:entForBlob
                                                                                    format:NSPropertyListXMLFormat_v1_0
                                                                                   options:0
                                                                                     error:nil];
                    NSData *xmlBlob = pt_wrap_cs_blob_data(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, xmlPayload);
                    if (xmlBlob != nil) {
                        clean[@"entitlements"] = xmlBlob;
                    } else {
                        [clean removeObjectForKey:@"entitlements"];
                    }
                    NSData *derBlob = !pt_is_compat13_7_active()
                        ? pt_wrap_cs_blob_data(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, pt_encode_entitlements_der(entForBlob))
                        : nil;
                    if (derBlob != nil) {
                        clean[@"entitlements-DER"] = derBlob;
                    } else {
                        [clean removeObjectForKey:@"entitlements-DER"];
                    }
                } else {
                    [clean removeObjectForKey:@"entitlements-dict"];
                    [clean removeObjectForKey:@"entitlements"];
                    [clean removeObjectForKey:@"entitlements-DER"];
                }
            } else {
                if (effectiveEnt != nil) {
                    clean[@"entitlements-dict"] = [effectiveEnt copy];
                }
                [clean removeObjectForKey:@"entitlements"];
                [clean removeObjectForKey:@"entitlements-DER"];
            }
            [clean removeObjectForKey:@"changed-files"];
            id flagsObj = clean[@"flags"];
            if ([flagsObj isKindOfClass:[NSNumber class]]) {
                uint32_t f = [(NSNumber *)flagsObj unsignedIntValue];
                f &= ~PT_CS_DESKTOP_CLEAR_MASK;
                clean[@"flags"] = @(f);
            }
            id statusObj = clean[@"status"];
            if ([statusObj isKindOfClass:[NSNumber class]]) {
                uint32_t s = [(NSNumber *)statusObj unsignedIntValue];
                s &= ~PT_CS_DESKTOP_CLEAR_MASK;
                s |= PT_CS_VALID;
                clean[@"status"] = @(s);
            }
            if (is_main_app_code) {
                if (clean[@"cdhash"] != nil || clean[@"cdhashes"] != nil ||
                    clean[@"unique"] != nil || clean[@"CodeDirectory"] != nil) {
                    uint8_t cdhash[20];
                    NSData *spoofedCD = nil;
                    if (pt_get_or_compute_spoofed_primary_cdhash(cdhash, &spoofedCD)) {
                        NSData *cdData = [NSData dataWithBytes:cdhash length:sizeof(cdhash)];
                        if (clean[@"cdhash"] != nil) {
                            clean[@"cdhash"] = cdData;
                        }
                        if (clean[@"unique"] != nil) {
                            clean[@"unique"] = cdData;
                        }
                        if (clean[@"cdhashes"] != nil) {
                            clean[@"cdhashes"] = @[ cdData ];
                        }
                        if (clean[@"CodeDirectory"] != nil && spoofedCD != nil) {
                            clean[@"CodeDirectory"] = spoofedCD;
                        }
                    }
                }
                [clean removeObjectForKey:@"cdhashes-full"];
                if (clean[@"ValidationCategory"] != nil) {
                    if (pt_is_compat13_7_active()) {
                        [clean removeObjectForKey:@"ValidationCategory"];
                    } else {
                        clean[@"ValidationCategory"] = @(PT_CS_VALIDATION_CATEGORY_APPSTORE);
                    }
                }
            }
            if (in_app_bundle) {
                id diskRep = clean[@"DiskRepInfo"];
                if ([diskRep isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *sanRep = [(NSDictionary *)diskRep mutableCopy];
                    id verPlat = sanRep[@"VersionPlatform"];
                    if ([verPlat isKindOfClass:[NSNumber class]] && [(NSNumber *)verPlat intValue] != 2) {
                        sanRep[@"VersionPlatform"] = @(2);
                    }
                    clean[@"DiskRepInfo"] = [sanRep copy];
                }
                id resDir = clean[@"ResourceDirectory"];
                if ([resDir isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *sanRes = [(NSDictionary *)resDir mutableCopy];
                    pt_filter_resource_directory_dict(sanRes);
                    clean[@"ResourceDirectory"] = [sanRes copy];
                }
            }
            id platObj = clean[@"platform-identifier"];
            if ([platObj isKindOfClass:[NSNumber class]] && [(NSNumber *)platObj intValue] > 0) {
                clean[@"platform-identifier"] = @(2);
            }
            NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
            NSString *effectiveBid = (mainBid.length > 0 && !pt_nsstr_has_host_brand(mainBid, NO)) ? mainBid : nil;
            if (is_main_app_code) {
                id curId = clean[@"identifier"];
                if (effectiveBid != nil &&
                    (curId == nil ||
                     ![curId isKindOfClass:[NSString class]] ||
                     [(NSString *)curId length] == 0 ||
                     pt_nsstr_has_host_brand(curId, YES))) {
                    clean[@"identifier"] = effectiveBid;
                }
            } else if (effectiveBid != nil && pt_nsstr_has_host_brand(clean[@"identifier"], YES)) {
                clean[@"identifier"] = effectiveBid;
            }
            if (in_app_bundle) {
                id curId = clean[@"identifier"];
                NSString *codeBid = ([curId isKindOfClass:[NSString class]] &&
                                     [(NSString *)curId length] > 0 &&
                                     !pt_nsstr_has_host_brand(curId, YES))
                    ? (NSString *)curId
                    : (is_main_app_code ? effectiveBid : nil);
                id reqObj = clean[@"requirements"];
                if (codeBid != nil &&
                    [reqObj isKindOfClass:[NSString class]] &&
                    [(NSString *)reqObj rangeOfString:@"cdhash H\""].location != NSNotFound) {
                    clean[@"requirements"] = [NSString stringWithFormat:@"identifier \"%@\"", codeBid];
                }
            }
            {
                const char *team = pt_get_effective_team_id_cstr();
                if (team != NULL && strlen(team) == 10U) {
                    NSString *teamStr = [NSString stringWithUTF8String:team];
                    id curTeam = clean[@"teamid"];
                    if (in_app_bundle ||
                        (curTeam != nil &&
                         [curTeam isKindOfClass:[NSString class]] &&
                         ([(NSString *)curTeam isEqualToString:@"FAKETEAMID"] ||
                          pt_nsstr_has_host_brand(curTeam, YES)))) {
                        clean[@"teamid"] = teamStr;
                    }
                }
            }
            CFRelease(*information);
            *information = (__bridge_retained CFDictionaryRef)[clean copy];
        }
    }
    return st;
}

static OSStatus pt_sec_static_code_create_impl(CFURLRef path,
                                               SecCSFlags flags,
                                               BOOL hasAttrs,
                                               CFDictionaryRef attributes,
                                               SecStaticCodeRef *staticCode,
                                               const void *caller) {
    BOOL blocked = NO;
    CFURLRef resolvedURL = pt_resolve_cfbundle_input_url(path, caller, &blocked);
    if (blocked) {
        if (resolvedURL != NULL) {
            CFRelease(resolvedURL);
        }
        if (staticCode != NULL) {
            *staticCode = NULL;
        }
        return PT_ERR_SEC_CS_NO_SUCH_CODE;
    }
    CFURLRef effURL = (resolvedURL != NULL) ? resolvedURL : path;
    OSStatus st = hasAttrs
        ? SecStaticCodeCreateWithPathAndAttributes(effURL, flags, attributes, staticCode)
        : SecStaticCodeCreateWithPath(effURL, flags, staticCode);
    if (resolvedURL != NULL) {
        CFRelease(resolvedURL);
    }
    return st;
}

static OSStatus pt_SecStaticCodeCreateWithPath(CFURLRef path, SecCSFlags flags, SecStaticCodeRef *staticCode) {
    return pt_sec_static_code_create_impl(path, flags, NO, NULL, staticCode, __builtin_return_address(0));
}

static OSStatus pt_SecStaticCodeCreateWithPathAndAttributes(CFURLRef path,
                                                            SecCSFlags flags,
                                                            CFDictionaryRef attributes,
                                                            SecStaticCodeRef *staticCode) {
    return pt_sec_static_code_create_impl(path, flags, YES, attributes, staticCode, __builtin_return_address(0));
}

static OSStatus pt_sec_check_validity_impl(BOOL is_static,
                                           CFTypeRef code,
                                           SecCSFlags flags,
                                           SecRequirementRef requirement,
                                           CFErrorRef *errors,
                                           const void *caller) {
    BOOL app_caller = (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
    BOOL in_app_bundle = NO;
    BOOL hidden = app_caller && (is_static
        ? pt_static_code_is_hidden((SecStaticCodeRef)code, caller, &in_app_bundle, NULL)
        : pt_code_is_hidden((SecCodeRef)code, caller, &in_app_bundle, NULL));
    if (app_caller && hidden) {
        if (errors != NULL) {
            *errors = NULL;
        }
        return PT_ERR_SEC_CS_NO_SUCH_CODE;
    }
    CFErrorRef localErr = NULL;
    CFErrorRef *errPtr = (errors != NULL) ? &localErr : NULL;
    OSStatus st = is_static
        ? SecStaticCodeCheckValidityWithErrors((SecStaticCodeRef)code, flags, requirement, errPtr)
        : SecCodeCheckValidityWithErrors((SecCodeRef)code, flags, requirement, errPtr);
    if (st != 0 && app_caller && in_app_bundle && requirement == NULL) {
        pt_cf_commit_error(errors, localErr, YES);
        return 0;
    }
    pt_cf_commit_error(errors, localErr, NO);
    return st;
}

static OSStatus pt_SecCodeCheckValidityWithErrors(SecCodeRef code,
                                                  SecCSFlags flags,
                                                  SecRequirementRef requirement,
                                                  CFErrorRef *errors) {
    return pt_sec_check_validity_impl(NO, code, flags, requirement, errors, __builtin_return_address(0));
}

static OSStatus pt_SecCodeCheckValidity(SecCodeRef code, SecCSFlags flags, SecRequirementRef requirement) {
    return pt_sec_check_validity_impl(NO, code, flags, requirement, NULL, __builtin_return_address(0));
}

static OSStatus pt_SecStaticCodeCheckValidityWithErrors(SecStaticCodeRef staticCode,
                                                        SecCSFlags flags,
                                                        SecRequirementRef requirement,
                                                        CFErrorRef *errors) {
    return pt_sec_check_validity_impl(YES, staticCode, flags, requirement, errors, __builtin_return_address(0));
}

static OSStatus pt_SecStaticCodeCheckValidity(SecStaticCodeRef staticCode,
                                              SecCSFlags flags,
                                              SecRequirementRef requirement) {
    return pt_sec_check_validity_impl(YES, staticCode, flags, requirement, NULL, __builtin_return_address(0));
}

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
extern int csops_audittoken(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token);

static os_unfair_lock s_spoofed_cdhash_lock = OS_UNFAIR_LOCK_INIT;
static uint8_t s_spoofed_primary_cdhash[20];
static NSData *s_spoofed_primary_cd_data = nil;
static BOOL s_spoofed_primary_cdhash_valid = NO;
static BOOL s_spoofed_primary_cdhash_compat13 = NO;

static void pt_store_spoofed_primary_cdhash(const uint8_t *cd_bytes, size_t cd_len, BOOL compat13) {
    if (cd_bytes == NULL || cd_len < 40U || cd_len > (16U << 20)) {
        return;
    }
    uint8_t hash_type = cd_bytes[37];
    uint8_t out20[20];
    if (hash_type == PT_CS_HASHTYPE_SHA1) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CC_SHA1(cd_bytes, (CC_LONG)cd_len, out20);
#pragma clang diagnostic pop
    } else {
        uint8_t full[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(cd_bytes, (CC_LONG)cd_len, full);
        memcpy(out20, full, sizeof(out20));
    }
    NSData *cdCopy = [NSData dataWithBytes:cd_bytes length:cd_len];
    os_unfair_lock_lock(&s_spoofed_cdhash_lock);
    memcpy(s_spoofed_primary_cdhash, out20, sizeof(out20));
    s_spoofed_primary_cd_data = cdCopy;
    s_spoofed_primary_cdhash_compat13 = compat13;
    s_spoofed_primary_cdhash_valid = YES;
    os_unfair_lock_unlock(&s_spoofed_cdhash_lock);
}

static int pt_handle_spoofed_csops_blob(pid_t pid,
                                        void *useraddr,
                                        size_t usersize,
                                        BOOL use_audittoken,
                                        audit_token_t *token);

static BOOL pt_get_or_compute_spoofed_primary_cdhash(uint8_t out_hash[20], NSData **out_cd_data) {
    if (out_hash == NULL) {
        return NO;
    }
    BOOL compat13 = pt_is_compat13_7_active();
    os_unfair_lock_lock(&s_spoofed_cdhash_lock);
    if (s_spoofed_primary_cdhash_valid && s_spoofed_primary_cdhash_compat13 == compat13) {
        memcpy(out_hash, s_spoofed_primary_cdhash, 20U);
        if (out_cd_data != NULL) {
            *out_cd_data = s_spoofed_primary_cd_data;
        }
        os_unfair_lock_unlock(&s_spoofed_cdhash_lock);
        return YES;
    }
    os_unfair_lock_unlock(&s_spoofed_cdhash_lock);

    int saved_errno = errno;
    uint8_t probe[8] = {0};
    (void)pt_handle_spoofed_csops_blob(getpid(), probe, sizeof(probe), NO, NULL);
    errno = saved_errno;

    os_unfair_lock_lock(&s_spoofed_cdhash_lock);
    BOOL ok = (s_spoofed_primary_cdhash_valid && s_spoofed_primary_cdhash_compat13 == compat13);
    if (ok) {
        memcpy(out_hash, s_spoofed_primary_cdhash, 20U);
        if (out_cd_data != NULL) {
            *out_cd_data = s_spoofed_primary_cd_data;
        }
    }
    os_unfair_lock_unlock(&s_spoofed_cdhash_lock);
    return ok;
}

static inline uint32_t pt_read_be32(const uint8_t *p) {
    uint32_t v = 0;
    memcpy(&v, p, sizeof(v));
    return ntohl(v);
}

static inline void pt_write_be32(uint8_t *p, uint32_t v) {
    uint32_t be = htonl(v);
    memcpy(p, &be, sizeof(be));
}

static inline BOOL pt_is_cs_cd_slot(uint32_t stype) {
    return (stype == PT_CSSLOT_CODEDIRECTORY ||
            (stype >= PT_CSSLOT_ALTERNATE_CODEDIRECTORIES &&
             stype < PT_CSSLOT_ALTERNATE_CODEDIRECTORIES + PT_CSSLOT_ALTERNATE_CODEDIRECTORY_MAX));
}

static inline int pt_csops_call_raw(pid_t pid,
                                    unsigned int ops,
                                    void *addr,
                                    size_t sz,
                                    BOOL use_au,
                                    audit_token_t *tok) {
    return use_au ? csops_audittoken(pid, ops, addr, sz, tok) : csops(pid, ops, addr, sz);
}

typedef struct {
    uint32_t type;
    uint32_t magic_override;
    uint8_t *mutable_bytes;
    const uint8_t *bytes;
    size_t len;
} pt_sb_slot_t;

static void pt_sb_append_data_slot(pt_sb_slot_t *slots,
                                   uint32_t *out_count,
                                   size_t *payload_total,
                                   uint32_t stype,
                                   uint32_t magic,
                                   NSData *data) {
    slots[*out_count] = (pt_sb_slot_t){
        .type = stype,
        .magic_override = magic,
        .mutable_bytes = NULL,
        .bytes = (const uint8_t *)data.bytes,
        .len = data.length,
    };
    *payload_total += 8U + data.length;
    (*out_count)++;
}

static os_unfair_lock s_spoofed_superblob_lock = OS_UNFAIR_LOCK_INIT;
static NSData *s_cached_spoofed_superblob = nil;
static BOOL s_cached_spoofed_superblob_compat13 = NO;

static int pt_build_spoofed_csops_blob_opts(pid_t pid,
                                            void *useraddr,
                                            size_t usersize,
                                            BOOL use_audittoken,
                                            audit_token_t *token,
                                            BOOL allow_team_grow,
                                            BOOL allow_der_override,
                                            BOOL keep_optional_slots) {
    if (usersize > 0 && (useraddr == NULL || !pt_is_valid_user_pointer(useraddr))) {
        errno = EFAULT;
        return -1;
    }
    if (usersize < 8U) {
        errno = ERANGE;
        return -1;
    }
    BOOL can_cache = (!use_audittoken && allow_team_grow && allow_der_override && keep_optional_slots &&
                      (pid == 0 || pid == getpid()));
    BOOL compat13 = pt_is_compat13_7_active();
    if (can_cache) {
        os_unfair_lock_lock(&s_spoofed_superblob_lock);
        NSData *cached = (s_cached_spoofed_superblob_compat13 == compat13) ? s_cached_spoofed_superblob : nil;
        os_unfair_lock_unlock(&s_spoofed_superblob_lock);
        if (cached != nil && cached.length >= 12U) {
            if (usersize < cached.length) {
                uint8_t hdr[8];
                pt_write_be32(hdr, PT_CSMAGIC_EMBEDDED_SIGNATURE);
                pt_write_be32(hdr + 4U, (uint32_t)cached.length);
                memcpy(useraddr, hdr, sizeof(hdr));
                errno = ERANGE;
                return -1;
            }
            memcpy(useraddr, cached.bytes, cached.length);
            return 0;
        }
    }
    int saved_errno = errno;
    uint32_t probe[2] = {0, 0};
    errno = 0;
    int pr = pt_csops_call_raw(pid, PT_CS_OPS_BLOB, probe, sizeof(probe), use_audittoken, token);
    int probe_errno = errno;
    if (pr < 0 && probe_errno != ERANGE) {
        errno = probe_errno;
        return -1;
    }
    uint32_t raw_magic = ntohl(probe[0]);
    uint32_t raw_len = ntohl(probe[1]);
    // XNU leaves probe[0] == 0 on ERANGE while writing the required length into probe[1].
    if ((raw_magic != 0U && raw_magic != PT_CSMAGIC_EMBEDDED_SIGNATURE) ||
        raw_len < 12U || raw_len > (16U << 20)) {
        errno = saved_errno;
        return pt_csops_call_raw(pid, PT_CS_OPS_BLOB, useraddr, usersize, use_audittoken, token);
    }
    uint8_t *raw_buf = (uint8_t *)malloc(raw_len);
    if (raw_buf == NULL) {
        errno = ENOMEM;
        return -1;
    }
    if (pt_csops_call_raw(pid, PT_CS_OPS_BLOB, raw_buf, raw_len, use_audittoken, token) != 0) {
        int saved = errno;
        free(raw_buf);
        errno = saved;
        return -1;
    }
    uint32_t actual_magic = pt_read_be32(raw_buf);
    uint32_t actual_len = pt_read_be32(raw_buf + 4U);
    uint32_t slot_count = (actual_len >= 12U) ? pt_read_be32(raw_buf + 8U) : 0U;
    if (actual_magic != PT_CSMAGIC_EMBEDDED_SIGNATURE || actual_len < 12U || actual_len > raw_len ||
        slot_count == 0U || slot_count > 256U || (size_t)slot_count * 8U > (size_t)(actual_len - 12U)) {
        free(raw_buf);
        errno = saved_errno;
        return pt_csops_call_raw(pid, PT_CS_OPS_BLOB, useraddr, usersize, use_audittoken, token);
    }
    raw_len = actual_len;

    uint32_t max_cd_special_slots = 0;
    for (uint32_t i = 0; i < slot_count; i++) {
        uint32_t stype = pt_read_be32(raw_buf + 12U + i * 8U);
        uint32_t soff = pt_read_be32(raw_buf + 16U + i * 8U);
        if (soff < 12U + slot_count * 8U || soff > raw_len - 8U) {
            continue;
        }
        uint32_t clen = pt_read_be32(raw_buf + soff + 4U);
        if (clen >= 8U && clen <= raw_len - soff && pt_is_cs_cd_slot(stype)) {
            uint32_t sc = pt_code_directory_special_slot_count(raw_buf + soff, (size_t)clen);
            if (sc > max_cd_special_slots) {
                max_cd_special_slots = sc;
            }
        }
    }

    BOOL allow_der_slot = (allow_der_override && !compat13 && max_cd_special_slots >= PT_CSSLOT_DER_ENTITLEMENTS);
    NSData *xmlData = pt_get_synthesized_entitlements_xml_data();
    NSData *derData = allow_der_slot ? pt_get_synthesized_entitlements_der_data() : nil;
    BOOL has_xml = (xmlData != nil && xmlData.length > 0);
    BOOL has_der = (allow_der_slot && derData != nil && derData.length > 0);

    pt_sb_slot_t *slots = (pt_sb_slot_t *)calloc((size_t)slot_count + 2U, sizeof(pt_sb_slot_t));
    if (slots == NULL) {
        free(raw_buf);
        errno = ENOMEM;
        return -1;
    }
    uint32_t out_count = 0;
    size_t payload_total = 0;
    BOOL saw_xml_slot = NO;
    BOOL saw_der_slot = NO;
    for (uint32_t i = 0; i < slot_count; i++) {
        uint32_t stype = pt_read_be32(raw_buf + 12U + i * 8U);
        uint32_t soff = pt_read_be32(raw_buf + 16U + i * 8U);
        if (soff < 12U + slot_count * 8U || soff > raw_len - 8U) {
            continue;
        }
        uint32_t clen = pt_read_be32(raw_buf + soff + 4U);
        if (clen < 8U || clen > raw_len - soff) {
            continue;
        }
        if (stype == PT_CSSLOT_ENTITLEMENTS) {
            saw_xml_slot = YES;
            if (has_xml) {
                pt_sb_append_data_slot(slots, &out_count, &payload_total, stype, PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, xmlData);
            }
        } else if (stype == PT_CSSLOT_DER_ENTITLEMENTS) {
            saw_der_slot = YES;
            if (has_der) {
                pt_sb_append_data_slot(slots, &out_count, &payload_total, stype, PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, derData);
            }
        } else if (keep_optional_slots || (stype != 0x10000U && stype != 2U)) {
            slots[out_count++] = (pt_sb_slot_t){
                .type = stype,
                .magic_override = 0U,
                .mutable_bytes = raw_buf + soff,
                .bytes = raw_buf + soff,
                .len = (size_t)clen,
            };
            payload_total += (size_t)clen;
        }
    }
    if (!saw_xml_slot && has_xml) {
        pt_sb_append_data_slot(slots, &out_count, &payload_total, PT_CSSLOT_ENTITLEMENTS, PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, xmlData);
    }
    if (!saw_der_slot && has_der) {
        pt_sb_append_data_slot(slots, &out_count, &payload_total, PT_CSSLOT_DER_ENTITLEMENTS, PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, derData);
    }

    uint8_t xml_hash[CC_SHA256_DIGEST_LENGTH] = {0};
    uint8_t der_hash[CC_SHA256_DIGEST_LENGTH] = {0};
    uint8_t xml_sha1[CC_SHA1_DIGEST_LENGTH] = {0};
    uint8_t der_sha1[CC_SHA1_DIGEST_LENGTH] = {0};
    if (has_xml) {
        pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, (const uint8_t *)xmlData.bytes, xmlData.length, xml_hash);
        pt_sha1_cs_blob(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, (const uint8_t *)xmlData.bytes, xmlData.length, xml_sha1);
    }
    if (has_der) {
        pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, (const uint8_t *)derData.bytes, derData.length, der_hash);
        pt_sha1_cs_blob(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, (const uint8_t *)derData.bytes, derData.length, der_sha1);
    }
    uint8_t **heap_cd_bufs = (uint8_t **)calloc(out_count > 0 ? out_count : 1U, sizeof(uint8_t *));
    size_t heap_cd_count = 0;
    const char *effective_team_id = pt_get_effective_team_id_cstr();
    const uint8_t *best_cd_bytes = NULL;
    size_t best_cd_len = 0;
    BOOL best_cd_is_sha256 = NO;
    for (uint32_t i = 0; i < out_count; i++) {
        uint32_t stype = slots[i].type;
        if (slots[i].mutable_bytes != NULL && pt_is_cs_cd_slot(stype)) {
            if (allow_team_grow &&
                heap_cd_bufs != NULL &&
                slots[i].len >= 52U &&
                effective_team_id != NULL &&
                strlen(effective_team_id) == 10U) {
                uint32_t cd_ver = pt_read_be32(slots[i].mutable_bytes + 8U);
                uint32_t team_off = pt_read_be32(slots[i].mutable_bytes + 48U);
                if (cd_ver >= 0x20200U && team_off == 0U && slots[i].len <= (size_t)UINT32_MAX - 11U) {
                    size_t new_len = slots[i].len + 11U;
                    uint8_t *grown = (uint8_t *)malloc(new_len);
                    if (grown != NULL) {
                        memcpy(grown, slots[i].mutable_bytes, slots[i].len);
                        memcpy(grown + slots[i].len, effective_team_id, 11U);
                        pt_write_be32(grown + 4U, (uint32_t)new_len);
                        pt_write_be32(grown + 48U, (uint32_t)slots[i].len);
                        payload_total += 11U;
                        slots[i].mutable_bytes = grown;
                        slots[i].bytes = grown;
                        slots[i].len = new_len;
                        heap_cd_bufs[heap_cd_count++] = grown;
                    }
                }
            }
            pt_patch_code_directory_metadata(
                slots[i].mutable_bytes, slots[i].len, PT_CS_DESKTOP_CLEAR_MASK, effective_team_id);
            pt_patch_code_directory_entitlement_hashes(
                slots[i].mutable_bytes, slots[i].len, has_xml, xml_hash, xml_sha1, has_der, der_hash, der_sha1);
            if (slots[i].len >= 40U) {
                uint8_t ht = slots[i].mutable_bytes[37];
                BOOL is_sha256 = (ht == PT_CS_HASHTYPE_SHA256 || ht == PT_CS_HASHTYPE_SHA256_TRUNCATED);
                if ((is_sha256 && !best_cd_is_sha256) ||
                    (best_cd_bytes == NULL && stype == PT_CSSLOT_CODEDIRECTORY)) {
                    best_cd_bytes = slots[i].mutable_bytes;
                    best_cd_len = slots[i].len;
                    best_cd_is_sha256 = is_sha256;
                }
            }
        }
    }
    if (best_cd_bytes != NULL && allow_team_grow && allow_der_override && keep_optional_slots) {
        pt_store_spoofed_primary_cdhash(best_cd_bytes, best_cd_len, compat13);
    }

    int ret = -1;
    int out_errno = saved_errno;
    size_t header_len = 12U + (size_t)out_count * 8U;
    if (payload_total > (size_t)UINT32_MAX - header_len) {
        out_errno = EOVERFLOW;
        goto cleanup;
    }
    size_t out_total = header_len + payload_total;
    if (can_cache) {
        NSMutableData *builtBlob = [NSMutableData dataWithLength:out_total];
        if (builtBlob == nil) {
            out_errno = ENOMEM;
            goto cleanup;
        }
        uint8_t *bdst = (uint8_t *)builtBlob.mutableBytes;
        pt_write_be32(bdst, PT_CSMAGIC_EMBEDDED_SIGNATURE);
        pt_write_be32(bdst + 4U, (uint32_t)out_total);
        pt_write_be32(bdst + 8U, out_count);
        size_t cur_off = header_len;
        for (uint32_t i = 0; i < out_count; i++) {
            pt_write_be32(bdst + 12U + i * 8U, slots[i].type);
            pt_write_be32(bdst + 16U + i * 8U, (uint32_t)cur_off);
            if (slots[i].magic_override != 0U) {
                size_t full_sz = 8U + slots[i].len;
                pt_write_be32(bdst + cur_off, slots[i].magic_override);
                pt_write_be32(bdst + cur_off + 4U, (uint32_t)full_sz);
                memcpy(bdst + cur_off + 8U, slots[i].bytes, slots[i].len);
                cur_off += full_sz;
            } else {
                memcpy(bdst + cur_off, slots[i].bytes, slots[i].len);
                cur_off += slots[i].len;
            }
        }
        NSData *frozen = [builtBlob copy];
        os_unfair_lock_lock(&s_spoofed_superblob_lock);
        s_cached_spoofed_superblob = frozen;
        s_cached_spoofed_superblob_compat13 = compat13;
        os_unfair_lock_unlock(&s_spoofed_superblob_lock);

        if (usersize < out_total) {
            memcpy(useraddr, bdst, 8U);
            out_errno = ERANGE;
            goto cleanup;
        }
        memcpy(useraddr, bdst, out_total);
        ret = 0;
        goto cleanup;
    }

    uint8_t *dst = (uint8_t *)useraddr;
    pt_write_be32(dst, PT_CSMAGIC_EMBEDDED_SIGNATURE);
    pt_write_be32(dst + 4U, (uint32_t)out_total);
    if (usersize < out_total) {
        out_errno = ERANGE;
        goto cleanup;
    }
    pt_write_be32(dst + 8U, out_count);
    size_t cur_off = header_len;
    for (uint32_t i = 0; i < out_count; i++) {
        pt_write_be32(dst + 12U + i * 8U, slots[i].type);
        pt_write_be32(dst + 16U + i * 8U, (uint32_t)cur_off);
        if (slots[i].magic_override != 0U) {
            size_t full_sz = 8U + slots[i].len;
            pt_write_be32(dst + cur_off, slots[i].magic_override);
            pt_write_be32(dst + cur_off + 4U, (uint32_t)full_sz);
            memcpy(dst + cur_off + 8U, slots[i].bytes, slots[i].len);
            cur_off += full_sz;
        } else {
            memcpy(dst + cur_off, slots[i].bytes, slots[i].len);
            cur_off += slots[i].len;
        }
    }
    ret = 0;
cleanup:
    for (size_t hi = 0; hi < heap_cd_count; hi++) {
        free(heap_cd_bufs[hi]);
    }
    free(heap_cd_bufs);
    free(slots);
    free(raw_buf);
    errno = out_errno;
    return ret;
}

static int pt_handle_spoofed_csops_blob(pid_t pid,
                                        void *useraddr,
                                        size_t usersize,
                                        BOOL use_audittoken,
                                        audit_token_t *token) {
    return pt_build_spoofed_csops_blob_opts(pid, useraddr, usersize, use_audittoken, token, YES, YES, YES);
}

static void pt_scrub_mapped_linkedit_entitlement_slots_in_place(uint8_t *mapped, uint32_t datasize) {
    if (mapped == NULL || datasize < 12U) {
        return;
    }
    uint32_t magic = pt_read_be32(mapped);
    uint32_t total_len = pt_read_be32(mapped + 4U);
    uint32_t slot_count = pt_read_be32(mapped + 8U);
    if (magic != PT_CSMAGIC_EMBEDDED_SIGNATURE || total_len < 12U || total_len > datasize ||
        slot_count == 0U || slot_count > 256U || (size_t)slot_count * 8U > (size_t)(total_len - 12U)) {
        return;
    }
    const char *effective_team_id = pt_get_effective_team_id_cstr();
    for (uint32_t i = 0; i < slot_count; i++) {
        uint32_t stype = pt_read_be32(mapped + 12U + i * 8U);
        uint32_t soff = pt_read_be32(mapped + 16U + i * 8U);
        if (soff < 12U + slot_count * 8U || soff > total_len - 8U) {
            continue;
        }
        uint32_t clen = pt_read_be32(mapped + soff + 4U);
        if (clen < 8U || clen > total_len - soff) {
            continue;
        }
        if (stype == PT_CSSLOT_ENTITLEMENTS || stype == PT_CSSLOT_DER_ENTITLEMENTS) {
            if (clen > 8U) {
                memset(mapped + soff + 8U, 0, (size_t)clen - 8U);
            }
        } else if (pt_is_cs_cd_slot(stype)) {
            pt_patch_code_directory_metadata(mapped + soff, (size_t)clen, PT_CS_DESKTOP_CLEAR_MASK, effective_team_id);
        }
    }
}

__attribute__((visibility("hidden")))
void pt_init_linkedit_cs_blob_cloaking(void) {
    if (!pt_is_bypass_enabled()) {
        return;
    }
    const struct mach_header *mh = pt_get_main_executable_header();
    if (mh == NULL) {
        mh = _dyld_get_image_header(0);
    }
    if (mh == NULL || !pt_is_valid_user_pointer(mh)) {
        return;
    }
    const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
    if (mh64->magic != MH_MAGIC_64 ||
        mh64->cputype != CPU_TYPE_ARM64 ||
        mh64->sizeofcmds == 0 ||
        mh64->sizeofcmds > (1U << 20)) {
        return;
    }

    const uint8_t *base = (const uint8_t *)mh64;
    size_t total_hdr = sizeof(struct mach_header_64) + (size_t)mh64->sizeofcmds;
    size_t off = sizeof(struct mach_header_64);
    uint64_t text_vmaddr = 0;
    BOOL has_text = NO;
    struct segment_command_64 linkedit = {0};
    BOOL has_linkedit = NO;
    struct linkedit_data_command sig = {0};
    BOOL has_sig = NO;

    for (uint32_t i = 0; i < mh64->ncmds && off + sizeof(struct load_command) <= total_hdr; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total_hdr) {
            break;
        }
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                text_vmaddr = seg->vmaddr;
                has_text = YES;
            } else if (strncmp(seg->segname, "__LINKEDIT", 16) == 0) {
                linkedit = *seg;
                has_linkedit = YES;
            }
        } else if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
            sig = *(const struct linkedit_data_command *)lc;
            has_sig = YES;
        }
        off += lc->cmdsize;
    }

    if (!has_text || !has_linkedit || !has_sig || sig.datasize < 12U) {
        return;
    }
    uint64_t link_fileoff = 0ULL;
    uint64_t link_span = 0ULL;
    if (!pt_mach_header_64_extract_linkedit_mapped_bounds(mh64, &link_fileoff, &link_span) ||
        sig.dataoff < link_fileoff) {
        return;
    }
    uint64_t sig_rel = (uint64_t)(sig.dataoff - link_fileoff);
    if (sig_rel > link_span || (uint64_t)sig.datasize > link_span - sig_rel) {
        return;
    }
    uintptr_t mh_addr = (uintptr_t)mh64;
    if (mh_addr < (uintptr_t)text_vmaddr) {
        return;
    }
    uintptr_t slide = mh_addr - (uintptr_t)text_vmaddr;
    if ((uint64_t)linkedit.vmaddr > (uint64_t)UINTPTR_MAX - slide) {
        return;
    }
    uintptr_t link_base = (uintptr_t)linkedit.vmaddr + slide;
    if (sig_rel > (uint64_t)UINTPTR_MAX - link_base) {
        return;
    }
    uintptr_t mapped = link_base + (uintptr_t)sig_rel;
    if ((uintptr_t)sig.datasize > UINTPTR_MAX - mapped) {
        return;
    }

    int saved_errno = errno;
    static const struct {
        BOOL allow_team_grow;
        BOOL allow_der;
        BOOL keep_optional;
    } kLinkeditModes[] = {
        { YES, YES, YES },
        { NO,  YES, YES },
        { NO,  NO,  YES },
        { NO,  NO,  NO  },
    };
    uint8_t *sanitized = NULL;
    uint32_t out_total = 0;
    for (size_t m = 0; m < sizeof(kLinkeditModes) / sizeof(kLinkeditModes[0]); m++) {
        uint32_t probe[2] = {0, 0};
        if (pt_build_spoofed_csops_blob_opts(getpid(),
                                             probe,
                                             sizeof(probe),
                                             NO,
                                             NULL,
                                             kLinkeditModes[m].allow_team_grow,
                                             kLinkeditModes[m].allow_der,
                                             kLinkeditModes[m].keep_optional) == 0 ||
            errno != ERANGE) {
            continue;
        }
        uint32_t probe_magic = ntohl(probe[0]);
        uint32_t probe_total = ntohl(probe[1]);
        if (probe_magic != PT_CSMAGIC_EMBEDDED_SIGNATURE ||
            probe_total < 12U ||
            probe_total > sig.datasize ||
            probe_total > (16U << 20)) {
            continue;
        }
        uint8_t *buf = (uint8_t *)malloc(probe_total);
        if (buf == NULL) {
            break;
        }
        if (pt_build_spoofed_csops_blob_opts(getpid(),
                                             buf,
                                             probe_total,
                                             NO,
                                             NULL,
                                             kLinkeditModes[m].allow_team_grow,
                                             kLinkeditModes[m].allow_der,
                                             kLinkeditModes[m].keep_optional) == 0) {
            sanitized = buf;
            out_total = probe_total;
            break;
        }
        free(buf);
    }
    errno = saved_errno;

    uintptr_t page_sz = (vm_page_size > 0) ? (uintptr_t)vm_page_size : 16384U;
    uintptr_t mapped_end = mapped + (uintptr_t)sig.datasize;
    if (mapped_end > UINTPTR_MAX - (page_sz - 1U)) {
        free(sanitized);
        return;
    }
    uintptr_t page_start = mapped & ~(page_sz - 1U);
    uintptr_t page_end = (mapped_end + page_sz - 1U) & ~(page_sz - 1U);
    vm_size_t page_span = (vm_size_t)(page_end - page_start);

    kern_return_t kr = vm_protect(mach_task_self(),
                                  (vm_address_t)page_start,
                                  page_span,
                                  FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        PT_DEBUG_TRACE("entitlements", "linkedit COW vm_protect failed kr=%d", kr);
        free(sanitized);
        return;
    }

    if (sanitized != NULL && out_total >= 12U && out_total <= sig.datasize) {
        memcpy((void *)mapped, sanitized, out_total);
        if ((size_t)sig.datasize > (size_t)out_total) {
            memset((void *)(mapped + out_total), 0, (size_t)sig.datasize - (size_t)out_total);
        }
        PT_DEBUG_TRACE("entitlements",
                       "sanitized mapped __LINKEDIT signature len=%u/%u",
                       out_total,
                       sig.datasize);
    } else {
        // Fallback when even compact SuperBlob exceeds sig.datasize: scrub raw entitlement payloads
        // and desktop CodeDirectory flags in-place so host SBPL strings never remain mapped.
        pt_scrub_mapped_linkedit_entitlement_slots_in_place((uint8_t *)mapped, sig.datasize);
        PT_DEBUG_TRACE("entitlements",
                       "in-place scrubbed oversized mapped __LINKEDIT signature datasize=%u",
                       sig.datasize);
    }
    (void)vm_protect(mach_task_self(),
                     (vm_address_t)page_start,
                     page_span,
                     FALSE,
                     VM_PROT_READ);
    free(sanitized);
}

static int pt_handle_spoofed_csops_query(pid_t pid,
                                         unsigned int ops,
                                         void *useraddr,
                                         size_t usersize,
                                         BOOL use_audittoken,
                                         audit_token_t *token) {
    if (ops == PT_CS_OPS_CDHASH) {
        if (usersize > 0 && useraddr == NULL) {
            errno = EFAULT;
            return -1;
        }
        if (usersize < 20U) {
            errno = ERANGE;
            return -1;
        }
        uint8_t cdhash[20];
        if (pt_get_or_compute_spoofed_primary_cdhash(cdhash, NULL)) {
            memcpy(useraddr, cdhash, sizeof(cdhash));
            return 0;
        }
        return -2;
    }
    if (ops == PT_CS_OPS_VALIDATION_CATEGORY) {
        if (pt_is_compat13_7_active()) {
            errno = EINVAL;
            return -1;
        }
        if (usersize > 0 && useraddr == NULL) {
            errno = EFAULT;
            return -1;
        }
        if (usersize < sizeof(uint32_t)) {
            errno = ERANGE;
            return -1;
        }
        uint32_t cat = PT_CS_VALIDATION_CATEGORY_APPSTORE;
        memcpy(useraddr, &cat, sizeof(cat));
        return 0;
    }
    if (ops == PT_CS_OPS_ENTITLEMENTS_BLOB) {
        NSData *xmlData = pt_get_synthesized_entitlements_xml_data();
        if (xmlData != nil && xmlData.length > 0) {
            return pt_csops_write_blob_or_erange(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS,
                                                 xmlData.bytes,
                                                 xmlData.length,
                                                 useraddr,
                                                 usersize);
        }
        errno = ENOENT;
        return -1;
    }
    if (ops == PT_CS_OPS_DER_ENTITLEMENTS_BLOB) {
        if (pt_is_compat13_7_active()) {
            errno = ENOENT;
            return -1;
        }
        NSData *derData = pt_get_synthesized_entitlements_der_data();
        if (derData != nil && derData.length > 0) {
            return pt_csops_write_blob_or_erange(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS,
                                                 derData.bytes,
                                                 derData.length,
                                                 useraddr,
                                                 usersize);
        }
        errno = ENOENT;
        return -1;
    }
    if (ops == PT_CS_OPS_BLOB) {
        return pt_handle_spoofed_csops_blob(pid, useraddr, usersize, use_audittoken, token);
    }
    if (ops == PT_CS_OPS_TEAMID) {
        const char *team = pt_get_effective_team_id_cstr();
        size_t tlen = (team != NULL) ? strlen(team) : 0;
        if (tlen > 0) {
            return pt_csops_write_blob_or_erange(0U, team, tlen + 1U, useraddr, usersize);
        }
        errno = ENOENT;
        return -1;
    }
    if (ops == PT_CS_OPS_IDENTITY) {
        char bid[256];
        pt_get_effective_bundle_id_cstr(bid, sizeof(bid));
        size_t blen = strlen(bid);
        if (blen > 0) {
            return pt_csops_write_blob_or_erange(0U, bid, blen + 1U, useraddr, usersize);
        }
        errno = ENOENT;
        return -1;
    }
    return -2;
}

static int pt_csops_common_with_caller(pid_t pid,
                                       unsigned int ops,
                                       void *useraddr,
                                       size_t usersize,
                                       BOOL use_audittoken,
                                       audit_token_t *token,
                                       const void *caller) {
    if (use_audittoken && (token == NULL || !pt_is_valid_user_pointer(token))) {
        errno = EFAULT;
        return -1;
    }
    if (atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        (pid == 0 || pid == getpid())) {
        int handled = pt_handle_spoofed_csops_query(pid, ops, useraddr, usersize, use_audittoken, token);
        if (handled != -2) {
            pt_shield_hit(PT_SHIELD_CSOPS_FLAGS_SPOOF);
            return handled;
        }
        int ret = pt_csops_call_raw(pid, ops, useraddr, usersize, use_audittoken, token);
        if (ret == 0 && ops == PT_CS_OPS_STATUS &&
            useraddr != NULL && usersize >= sizeof(uint32_t) && pt_is_valid_user_pointer(useraddr)) {
            pt_shield_hit(PT_SHIELD_CSOPS_FLAGS_SPOOF);
            uint32_t flags = 0;
            memcpy(&flags, useraddr, sizeof(flags));
            flags &= ~PT_CS_DESKTOP_CLEAR_MASK;
            flags |= PT_CS_VALID;
            memcpy(useraddr, &flags, sizeof(flags));
            if (!use_audittoken) {
                PT_DEBUG_TRACE("entitlements", "spoofed csops status pid=%d flags=0x%x", pid, flags);
            }
        }
        return ret;
    }
    return pt_csops_call_raw(pid, ops, useraddr, usersize, use_audittoken, token);
}

__attribute__((visibility("hidden")))
int pt_csops_with_caller(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, const void *caller) {
    return pt_csops_common_with_caller(pid, ops, useraddr, usersize, NO, NULL, caller);
}

static int pt_csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize) {
    return pt_csops_common_with_caller(pid, ops, useraddr, usersize, NO, NULL, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_csops_audittoken_with_caller(pid_t pid,
                                    unsigned int ops,
                                    void *useraddr,
                                    size_t usersize,
                                    audit_token_t *token,
                                    const void *caller) {
    return pt_csops_common_with_caller(pid, ops, useraddr, usersize, YES, token, caller);
}

static int pt_csops_audittoken(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token) {
    return pt_csops_common_with_caller(pid, ops, useraddr, usersize, YES, token, __builtin_return_address(0));
}

extern int ptrace(int request, pid_t pid, caddr_t addr, int data);
#ifndef PT_DENY_ATTACH
#define PT_DENY_ATTACH 31
#endif
__attribute__((visibility("hidden")))
int pt_ptrace_with_caller(int request, pid_t pid, caddr_t addr, int data, const void *caller) {
    (void)caller;
    if (request == PT_DENY_ATTACH && pt_is_bypass_enabled()) {
        pt_shield_hit(PT_SHIELD_ANTI_DEBUG_PTRACE_EXC);
        PT_DEBUG_TRACE("entitlements", "bypassed ptrace PT_DENY_ATTACH pid=%d", pid);
        return 0;
    }
    return ptrace(request, pid, addr, data);
}

static int pt_ptrace(int request, pid_t pid, caddr_t addr, int data) {
    return pt_ptrace_with_caller(request, pid, addr, data, __builtin_return_address(0));
}


// Interpose Apple Keychain functions (SecItemCopyMatching, SecItemAdd, SecItemUpdate, SecItemDelete)
// This allows us to intercept keychain requests and return our own data

static inline BOOL pt_is_playchain_enabled(void) {
    int cached = atomic_load_explicit(&s_playchain_cached, memory_order_acquire);
    if (cached >= 0) {
        return cached != 0;
    }
    BOOL v = NO;
    if (atomic_load_explicit(&s_pt_loaded, memory_order_acquire)) {
        v = [[PlaySettings shared] playChain];
        atomic_store_explicit(&s_playchain_cached, v ? 1 : 0, memory_order_release);
    }
    return v;
}

static inline BOOL pt_is_playchain_debug_enabled(void) {
    int cached = atomic_load_explicit(&s_playchain_debug_cached, memory_order_acquire);
    if (cached >= 0) {
        return cached != 0;
    }
    BOOL v = NO;
    if (atomic_load_explicit(&s_pt_loaded, memory_order_acquire)) {
        v = [[PlaySettings shared] playChainDebugging];
        atomic_store_explicit(&s_playchain_debug_cached, v ? 1 : 0, memory_order_release);
    }
    return v;
}

static void pt_append_unique_strings(NSMutableArray<NSString *> *combined, id value) {
    NSArray *items = [value isKindOfClass:[NSString class]] ? @[ value ]
                   : ([value isKindOfClass:[NSArray class]] ? (NSArray *)value : nil);
    for (id item in items) {
        if ([item isKindOfClass:[NSString class]] &&
            [(NSString *)item length] > 0 &&
            ![combined containsObject:item]) {
            [combined addObject:item];
        }
    }
}

static void pt_merge_entitlement_values(NSMutableDictionary *merged, NSString *key, id value) {
    if (merged == nil || key.length == 0 || value == nil) {
        return;
    }
    NSMutableArray<NSString *> *combined = [NSMutableArray array];
    pt_append_unique_strings(combined, merged[key]);
    pt_append_unique_strings(combined, value);
    if (combined.count > 0) {
        merged[key] = [combined copy];
    }
}

static void pt_merge_application_identifier(NSMutableDictionary *merged, id appIdValue) {
    if (merged == nil || ![appIdValue isKindOfClass:[NSString class]]) {
        return;
    }
    NSString *appId = [(NSString *)appIdValue stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (appId.length == 0 || [appId isEqualToString:@"FAKETEAMID."]) {
        return;
    }
    if (merged[@"application-identifier"] == nil) {
        merged[@"application-identifier"] = appId;
    }
    pt_merge_entitlement_values(merged, @"keychain-access-groups", appId);
}

static void pt_merge_entitlement_dict(NSMutableDictionary *merged, NSDictionary *src) {
    if (![src isKindOfClass:[NSDictionary class]]) {
        return;
    }
    pt_merge_application_identifier(merged, src[@"application-identifier"]);
    pt_merge_entitlement_values(merged, @"keychain-access-groups", src[@"keychain-access-groups"]);
    pt_merge_entitlement_values(merged, @"com.apple.security.application-groups", src[@"com.apple.security.application-groups"]);
}

static void pt_merge_task_entitlement(NSMutableDictionary *merged, SecTaskRef task, CFStringRef key, BOOL isAppId) {
    CFTypeRef val = SecTaskCopyValueForEntitlement(task, key, NULL);
    if (val == NULL) {
        return;
    }
    if (!isAppId || CFGetTypeID(val) == CFStringGetTypeID()) {
        if (isAppId) {
            pt_merge_application_identifier(merged, (__bridge id)val);
        } else {
            pt_merge_entitlement_values(merged, (__bridge NSString *)key, (__bridge id)val);
        }
    }
    CFRelease(val);
}

static NSArray<NSString *> *pt_get_allowed_keychain_access_groups(void) {
    static NSArray<NSString *> *s_allowed_groups = nil;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        NSMutableDictionary *merged = [NSMutableDictionary dictionary];
        NSDictionary *synth = pt_get_synthesized_app_entitlements_dict();
        if (synth != nil) {
            [merged addEntriesFromDictionary:synth];
        }
        pt_merge_entitlement_dict(merged, pt_get_fallback_entitlements_dict());
        SecCodeRef selfCode = NULL;
        if (SecCodeCopySelf(0, &selfCode) == 0 && selfCode != NULL) {
            CFDictionaryRef info = NULL;
            // kSecCSSigningInformation == 2
            if (SecCodeCopySigningInformation(selfCode, 2, &info) == 0 && info != NULL) {
                pt_merge_entitlement_dict(merged, ((__bridge NSDictionary *)info)[@"entitlements-dict"]);
                CFRelease(info);
            }
            CFRelease(selfCode);
        }
        SecTaskRef selfTask = SecTaskCreateFromSelf(kCFAllocatorDefault);
        if (selfTask != NULL) {
            pt_merge_task_entitlement(merged, selfTask, CFSTR("keychain-access-groups"), NO);
            pt_merge_task_entitlement(merged, selfTask, CFSTR("com.apple.security.application-groups"), NO);
            pt_merge_task_entitlement(merged, selfTask, CFSTR("application-identifier"), YES);
            CFRelease(selfTask);
        }
        const char *team = pt_get_effective_team_id_cstr();
        char bid[256];
        pt_get_effective_bundle_id_cstr(bid, sizeof(bid));
        s_allowed_groups = [PTPlayChainPolicyBridge expandAccessGroupPatternsFromEntitlements:merged
                                                                                       teamID:(team ? [NSString stringWithUTF8String:team] : @"") ?: @""
                                                                                     bundleID:[NSString stringWithUTF8String:bid] ?: @""];
    });
    return s_allowed_groups ?: @[];
}

static OSStatus pt_validate_dict_access_group(CFDictionaryRef dictRef, BOOL isReadOnlyQuery) {
    if (dictRef == NULL) {
        return errSecSuccess;
    }
    id requested = ((__bridge NSDictionary *)dictRef)[(__bridge NSString *)kSecAttrAccessGroup];
    if (requested == nil) {
        return errSecSuccess;
    }
    return [PTPlayChainPolicyBridge validateAccessGroup:requested
                                        allowedPatterns:pt_get_allowed_keychain_access_groups()
                                        isReadOnlyQuery:isReadOnlyQuery];
}

static OSStatus pt_validate_key_params_access_groups(CFDictionaryRef parametersRef) {
    if (parametersRef == NULL) {
        return errSecSuccess;
    }
    OSStatus st = pt_validate_dict_access_group(parametersRef, NO);
    if (st != errSecSuccess) {
        return st;
    }
    NSDictionary *params = (__bridge NSDictionary *)parametersRef;
    const CFStringRef subKeys[] = { kSecPrivateKeyAttrs, kSecPublicKeyAttrs };
    for (size_t i = 0; i < sizeof(subKeys) / sizeof(subKeys[0]); i++) {
        id subAttrs = params[(__bridge NSString *)subKeys[i]];
        if ([subAttrs isKindOfClass:[NSDictionary class]]) {
            st = pt_validate_dict_access_group((__bridge CFDictionaryRef)subAttrs, NO);
            if (st != errSecSuccess) {
                return st;
            }
        }
    }
    return errSecSuccess;
}

static NSString *pt_get_default_keychain_access_group(void) {
    NSArray<NSString *> *allowed = pt_get_allowed_keychain_access_groups();
    NSString *preferred = [PTPlayChainPolicyBridge defaultAccessGroupFromAllowedPatterns:allowed];
    if (preferred.length > 0) {
        return preferred;
    }
    return nil;
}

static void pt_playchain_ensure_default_agrp_scoped(void) {
    pt_enter_internal_scope();
    @try {
        static dispatch_once_t s_agrp_once;
        dispatch_once(&s_agrp_once, ^{
            NSString *defGroup = pt_get_default_keychain_access_group();
            if (defGroup.length > 0) {
                [PlayKeychain setDefaultAccessGroup:defGroup];
            }
        });
    } @finally {
        pt_leave_internal_scope();
    }
}

static void pt_playchain_debug_log(NSString *m1, NSString *m2, NSString *m3) {
    pt_enter_internal_scope();
    @try {
        if (m1 != nil) { [PlayKeychain debugLogger:m1]; }
        if (m2 != nil) { [PlayKeychain debugLogger:m2]; }
        if (m3 != nil) { [PlayKeychain debugLogger:m3]; }
    } @finally {
        pt_leave_internal_scope();
    }
}

static BOOL pt_playchain_query_se_key(SecKeyRef key, NSDictionary **outPersisted) {
    BOOL isSE = NO;
    pt_enter_internal_scope();
    @try {
        isSE = [PTPlayChainSecureEnclaveRegistry isSecureEnclaveKey:key];
        if (outPersisted != NULL) {
            *outPersisted = [PTPlayChainSecureEnclaveRegistry persistedAttributesForKey:key];
        }
    } @finally {
        pt_leave_internal_scope();
    }
    return isSE;
}

static OSStatus pt_playchain_set_osstatus_error(CFErrorRef *error, OSStatus st, NSString *desc) {
    if (error != NULL) {
        NSDictionary *info = (desc != nil) ? @{ NSLocalizedDescriptionKey: desc } : nil;
        *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainOSStatus, st, (__bridge CFDictionaryRef)info);
    }
    return st;
}

// Use the implementations from PlayKeychain
static OSStatus pt_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    const void *caller = __builtin_return_address(0);
    OSStatus retval = errSecUnimplemented;
    if (result != NULL) {
        *result = NULL;
    }
    if (pt_is_playchain_enabled()) {
        if (query == NULL) {
            return errSecParam;
        }
        pt_playchain_ensure_default_agrp_scoped();
        BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
        if (!is_sys) {
            OSStatus agrpStatus = pt_validate_dict_access_group(query, YES);
            if (agrpStatus != errSecSuccess) {
                return agrpStatus;
            }
        }
        pt_enter_internal_scope();
        @try {
            retval = [PlayKeychain copyMatching:(__bridge NSDictionary * _Nonnull)(query) result:(void *)result];
        } @finally {
            pt_leave_internal_scope();
        }
        if ((retval == errSecItemNotFound || retval == errSecParam) && is_sys) {
            CFTypeRef secClass = CFDictionaryGetValue(query, kSecClass);
            if ((secClass != NULL && CFEqual(secClass, kSecClassCertificate)) ||
                CFDictionaryContainsKey(query, kSecMatchPolicy) ||
                CFDictionaryContainsKey(query, kSecMatchTrustedOnly)) {
                if (result != NULL) {
                    *result = NULL;
                }
                retval = SecItemCopyMatching(query, result);
            }
        }
    } else {
        retval = SecItemCopyMatching(query, result);
    }
    if (result != NULL && retval == errSecSuccess && pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecItemCopyMatching: %@", query],
                               [NSString stringWithFormat:@"SecItemCopyMatching result: %@", (result && *result) ? (__bridge id)(*result) : @"(null)"],
                               nil);
    }
    return retval;
}

static OSStatus pt_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    const void *caller = __builtin_return_address(0);
    OSStatus retval = errSecUnimplemented;
    if (result != NULL) {
        *result = NULL;
    }
    if (pt_is_playchain_enabled()) {
        if (attributes == NULL) {
            return errSecParam;
        }
        pt_playchain_ensure_default_agrp_scoped();
        NSDictionary *attrsDict = (__bridge NSDictionary *)attributes;
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            id rawToken = attrsDict[(__bridge id)kSecAttrTokenID];
            if ([rawToken isKindOfClass:[NSString class]] &&
                [(NSString *)rawToken isEqualToString:(__bridge NSString *)kSecAttrTokenIDSecureEnclave] &&
                attrsDict[(__bridge id)kSecValueData] != nil) {
                return errSecParam;
            }
            OSStatus agrpStatus = pt_validate_dict_access_group(attributes, NO);
            if (agrpStatus != errSecSuccess) {
                return agrpStatus;
            }
            if (attrsDict[(__bridge id)kSecAttrAccessGroup] == nil) {
                NSString *defGroup = pt_get_default_keychain_access_group();
                if (defGroup.length > 0) {
                    NSMutableDictionary *withAgrp = [attrsDict mutableCopy];
                    withAgrp[(__bridge id)kSecAttrAccessGroup] = defGroup;
                    attrsDict = [withAgrp copy];
                }
            }
        }
        pt_enter_internal_scope();
        @try {
            retval = [PlayKeychain add:attrsDict result:(void *)result];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        retval = SecItemAdd(attributes, result);
    }
    if (result != NULL && retval == errSecSuccess && pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecItemAdd: %@", attributes],
                               [NSString stringWithFormat:@"SecItemAdd result: %@", (result && *result) ? (__bridge id)(*result) : @"(null)"],
                               nil);
    }
    return retval;
}

static OSStatus pt_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    const void *caller = __builtin_return_address(0);
    OSStatus retval = errSecUnimplemented;
    if (pt_is_playchain_enabled()) {
        if (query == NULL || attributesToUpdate == NULL) {
            return errSecParam;
        }
        pt_playchain_ensure_default_agrp_scoped();
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            OSStatus agrpStatus = pt_validate_dict_access_group(query, NO);
            if (agrpStatus == errSecSuccess) {
                agrpStatus = pt_validate_dict_access_group(attributesToUpdate, NO);
            }
            if (agrpStatus != errSecSuccess) {
                return agrpStatus;
            }
        }
        pt_enter_internal_scope();
        @try {
            retval = [PlayKeychain update:(__bridge NSDictionary * _Nonnull)(query) attributesToUpdate:(__bridge NSDictionary * _Nonnull)(attributesToUpdate)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        retval = SecItemUpdate(query, attributesToUpdate);
    }
    if (attributesToUpdate != NULL && pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecItemUpdate: %@", query],
                               [NSString stringWithFormat:@"SecItemUpdate attributesToUpdate: %@", attributesToUpdate],
                               nil);
    }
    return retval;
}

static OSStatus pt_SecItemDelete(CFDictionaryRef query) {
    const void *caller = __builtin_return_address(0);
    OSStatus retval = errSecUnimplemented;
    if (pt_is_playchain_enabled()) {
        if (query == NULL) {
            return errSecParam;
        }
        pt_playchain_ensure_default_agrp_scoped();
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            OSStatus agrpStatus = pt_validate_dict_access_group(query, NO);
            if (agrpStatus != errSecSuccess) {
                return agrpStatus;
            }
        }
        pt_enter_internal_scope();
        @try {
            retval = [PlayKeychain delete:(__bridge NSDictionary * _Nonnull)(query)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        retval = SecItemDelete(query);
    }
    if (pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecItemDelete: %@", query], nil, nil);
    }
    return retval;
}

static SecKeyRef pt_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    const void *caller = __builtin_return_address(0);
    SecKeyRef result = NULL;
    if (error != NULL) {
        *error = NULL;
    }
    if (pt_is_playchain_enabled()) {
        if (parameters == NULL) {
            pt_playchain_set_osstatus_error(error, errSecParam, nil);
            return NULL;
        }
        pt_playchain_ensure_default_agrp_scoped();
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            OSStatus agrpStatus = pt_validate_key_params_access_groups(parameters);
            if (agrpStatus != errSecSuccess) {
                pt_playchain_set_osstatus_error(error, agrpStatus, nil);
                return NULL;
            }
        }
        pt_enter_internal_scope();
        @try {
            result = (SecKeyRef)[PlayKeychain keyCreateRandomKey:(__bridge NSDictionary * _Nonnull)(parameters)
                                                         error:(void *)error];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        result = SecKeyCreateRandomKey(parameters, (void *)error);
    }
    if (pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecKeyCreateRandomKey: %@", parameters],
                               [NSString stringWithFormat:@"SecKeyCreateRandomKey result: %@", result],
                               nil);
    }
    return result;
}

static CFDataRef pt_SecKeyCopyExternalRepresentation(SecKeyRef key, CFErrorRef *error) {
    if (error != NULL) {
        *error = NULL;
    }
    if (key == NULL) {
        pt_playchain_set_osstatus_error(error, errSecParam, nil);
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_playchain_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_playchain_query_se_key(key, NULL)) {
        pt_playchain_set_osstatus_error(error, errSecUnimplemented, @"Secure Enclave private keys cannot be exported.");
        if (pt_is_playchain_debug_enabled()) {
            pt_playchain_debug_log(@"Blocked SecKeyCopyExternalRepresentation on simulated Secure Enclave key", nil, nil);
        }
        return NULL;
    }
    return SecKeyCopyExternalRepresentation(key, error);
}

static CFDictionaryRef pt_SecKeyCopyAttributes(SecKeyRef key) {
    if (key == NULL) {
        return NULL;
    }
    CFDictionaryRef attrs = SecKeyCopyAttributes(key);
    if (attrs == NULL) {
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_playchain_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        NSDictionary *persisted = nil;
        BOOL isSE = pt_playchain_query_se_key(key, &persisted);
        if (isSE || persisted.count > 0) {
            NSDictionary *dict = (__bridge NSDictionary *)attrs;
            if ([dict isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *sanitized = [dict mutableCopy];
                if (persisted != nil) {
                    [sanitized addEntriesFromDictionary:persisted];
                }
                if (isSE) {
                    [sanitized removeObjectForKey:(__bridge id)kSecValueData];
                    sanitized[(__bridge id)kSecAttrTokenID] = (__bridge id)kSecAttrTokenIDSecureEnclave;
                }
                CFRelease(attrs);
                return (__bridge_retained CFDictionaryRef)[sanitized copy];
            }
        }
    }
    return attrs;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
// Deprecated, but some apps might still use it.
static OSStatus pt_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    const void *caller = __builtin_return_address(0);
    OSStatus retval = errSecUnimplemented;
    if (pt_is_playchain_enabled()) {
        if (parameters == NULL) {
            return errSecParam;
        }
        pt_playchain_ensure_default_agrp_scoped();
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            OSStatus agrpStatus = pt_validate_key_params_access_groups(parameters);
            if (agrpStatus != errSecSuccess) {
                return agrpStatus;
            }
        }
        pt_enter_internal_scope();
        @try {
            retval = [PlayKeychain keyGeneratePair:(__bridge NSDictionary * _Nonnull)(parameters) publicKey:(void *)publicKey privateKey:(void *)privateKey];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        retval = SecKeyGeneratePair(parameters, (void *)publicKey, (void *)privateKey);
    }
    if (pt_is_playchain_debug_enabled()) {
        pt_playchain_debug_log([NSString stringWithFormat:@"SecKeyGeneratePair: %@", parameters],
                               [NSString stringWithFormat:@"SecKeyGeneratePair public key result: %@", (retval == errSecSuccess && publicKey != NULL) ? *publicKey : nil],
                               [NSString stringWithFormat:@"SecKeyGeneratePair private key result: %@", (retval == errSecSuccess && privateKey != NULL) ? *privateKey : nil]);
    }
    return retval;
}

PT_INTERPOSE(pt_SecItemCopyMatching, SecItemCopyMatching)
PT_INTERPOSE(pt_SecItemAdd, SecItemAdd)
PT_INTERPOSE(pt_SecItemUpdate, SecItemUpdate)
PT_INTERPOSE(pt_SecItemDelete, SecItemDelete)
PT_INTERPOSE(pt_SecKeyCreateRandomKey, SecKeyCreateRandomKey)
PT_INTERPOSE(pt_SecKeyCopyExternalRepresentation, SecKeyCopyExternalRepresentation)
PT_INTERPOSE(pt_SecKeyCopyAttributes, SecKeyCopyAttributes)
PT_INTERPOSE(pt_SecKeyGeneratePair, SecKeyGeneratePair)
#pragma clang diagnostic pop


extern char *sandbox_extension_issue_file(const char *extension_class, const char *path, uint32_t flags);
extern char *sandbox_extension_issue_file_to_self(const char *extension_class, const char *path, uint32_t flags);
extern char *sandbox_extension_issue_file_to_process(const char *extension_class, const char *path, uint32_t flags, audit_token_t token);
extern char *sandbox_extension_issue_file_to_process_by_pid(const char *extension_class, const char *path, uint32_t flags, pid_t pid);

#define PT_DEFINE_SB_EXT_ISSUE(fn, sig, args) \
    static char *pt_##fn sig { \
        char vbuf[PATH_MAX]; \
        if (!pt_prepare_fs_path_for_modify(AT_FDCWD, path, __builtin_return_address(0), vbuf, sizeof(vbuf), &path, EPERM)) { \
            return NULL; \
        } \
        return fn args; \
    }

PT_DEFINE_SB_EXT_ISSUE(sandbox_extension_issue_file,
                       (const char *extension_class, const char *path, uint32_t flags),
                       (extension_class, path, flags))
PT_DEFINE_SB_EXT_ISSUE(sandbox_extension_issue_file_to_self,
                       (const char *extension_class, const char *path, uint32_t flags),
                       (extension_class, path, flags))
PT_DEFINE_SB_EXT_ISSUE(sandbox_extension_issue_file_to_process,
                       (const char *extension_class, const char *path, uint32_t flags, audit_token_t token),
                       (extension_class, path, flags, token))
PT_DEFINE_SB_EXT_ISSUE(sandbox_extension_issue_file_to_process_by_pid,
                       (const char *extension_class, const char *path, uint32_t flags, pid_t pid),
                       (extension_class, path, flags, pid))
#undef PT_DEFINE_SB_EXT_ISSUE

#ifndef SANDBOX_FILTER_NONE
#define PT_SANDBOX_FILTER_NONE 0
#else
#define PT_SANDBOX_FILTER_NONE SANDBOX_FILTER_NONE
#endif
#ifndef SANDBOX_FILTER_PATH
#define PT_SANDBOX_FILTER_PATH 1
#else
#define PT_SANDBOX_FILTER_PATH SANDBOX_FILTER_PATH
#endif
#ifndef SANDBOX_FILTER_DESCRIPTOR
#define PT_SANDBOX_FILTER_DESCRIPTOR 10
#else
#define PT_SANDBOX_FILTER_DESCRIPTOR SANDBOX_FILTER_DESCRIPTOR
#endif

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_macos_mach_service(const char *name) {
    return pt_is_hidden_macos_mach_service_cstr(name) ? YES : NO;
}

extern int pt_orig_sandbox_check_by_uniqueid(pid_t pid, uint64_t uniqueid, const char *operation, int type, ...)
    __asm__("_sandbox_check_by_uniqueid") __attribute__((weak_import));
extern int pt_orig_sandbox_check_by_reference(void *ref, const char *operation, int type, ...)
    __asm__("_sandbox_check_by_reference") __attribute__((weak_import));
extern int pt_orig_sandbox_check_bulk(const audit_token_t *au,
                                      const char *operation,
                                      int flags,
                                      uint32_t count,
                                      const char *const *paths,
                                      uint8_t *results)
    __asm__("_sandbox_check_bulk") __attribute__((weak_import));

static BOOL pt_cstr_has_host_brand_or_tool(const char *sarg) {
    static const char *const kNeedles[] = {
        "playcover", "macover", "app.makedie", "playtools", "akinterface"
    };
    for (size_t i = 0; i < sizeof(kNeedles) / sizeof(kNeedles[0]); i++) {
        if (strcasestr(sarg, kNeedles[i]) != NULL) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_sb_is_fork_or_exec(const char *operation) {
    return (strncmp(operation, "process-fork", 12) == 0 ||
            strncmp(operation, "process-exec", 12) == 0);
}

static BOOL pt_mac_sandbox_operation_denied(const char *operation) {
    return (operation != NULL &&
            pt_is_valid_user_pointer(operation) &&
            pt_sb_is_fork_or_exec(operation));
}

static BOOL pt_sandbox_filter_str_denied(int filter, const char *sarg) {
    if (sarg == NULL ||
        !pt_is_valid_user_pointer(sarg) ||
        (filter != 2 && filter != 3 && filter != 6 && filter != 9 && filter != 12)) {
        return NO;
    }
    return pt_cstr_has_host_brand_or_tool(sarg) ||
           (filter == 2 && pt_is_hidden_macos_mach_service(sarg));
}

static BOOL pt_mac_sandbox_should_deny(const char *operation,
                                       int type,
                                       uintptr_t arg0,
                                       const void *caller) {
    if (pt_mac_sandbox_operation_denied(operation)) {
        return YES;
    }
    int filter = (type & 0xff);
    if (filter == PT_SANDBOX_FILTER_PATH && arg0 != 0 && pt_is_valid_user_pointer((const void *)arg0)) {
        char vbuf[PATH_MAX];
        const char *resolved = (const char *)arg0;
        int is_sys_flag = 0;
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller(
            resolved, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_flag);
        return (disp == PT_FS_PATH_HIDDEN || disp == PT_FS_PATH_VIRTUAL_ANCESTOR);
    }
    if (filter == PT_SANDBOX_FILTER_DESCRIPTOR) {
        return pt_fd_is_sensitive((int)arg0, caller);
    }
    if (arg0 != 0 && pt_is_valid_user_pointer((const void *)arg0)) {
        return pt_sandbox_filter_str_denied(filter, (const char *)arg0);
    }
    return NO;
}

typedef enum {
    PT_SB_PID = 0,
    PT_SB_AUDIT,
    PT_SB_UNIQUEID,
    PT_SB_REF,
} pt_sb_variant_t;

static int pt_sandbox_call_orig(pt_sb_variant_t variant,
                                pid_t pid,
                                uint64_t uniqueid,
                                audit_token_t au,
                                void *ref,
                                const char *operation,
                                int type,
                                int arg_kind,
                                uintptr_t arg) {
    switch (variant) {
        case PT_SB_PID:
            if (arg_kind == 0) { return sandbox_check(pid, operation, type); }
            if (arg_kind == 2) { return sandbox_check(pid, operation, type, (int)arg); }
            return sandbox_check(pid, operation, type, arg);
        case PT_SB_AUDIT:
            if (arg_kind == 0) { return sandbox_check_by_audit_token(au, operation, type); }
            if (arg_kind == 2) { return sandbox_check_by_audit_token(au, operation, type, (int)arg); }
            return sandbox_check_by_audit_token(au, operation, type, arg);
        case PT_SB_UNIQUEID:
            if (arg_kind == 0) { return pt_orig_sandbox_check_by_uniqueid(pid, uniqueid, operation, type); }
            if (arg_kind == 2) { return pt_orig_sandbox_check_by_uniqueid(pid, uniqueid, operation, type, (int)arg); }
            return pt_orig_sandbox_check_by_uniqueid(pid, uniqueid, operation, type, arg);
        case PT_SB_REF:
            if (arg_kind == 0) { return pt_orig_sandbox_check_by_reference(ref, operation, type); }
            if (arg_kind == 2) { return pt_orig_sandbox_check_by_reference(ref, operation, type, (int)arg); }
            return pt_orig_sandbox_check_by_reference(ref, operation, type, arg);
    }
}

static int pt_sandbox_check_common(pt_sb_variant_t variant,
                                   pid_t pid,
                                   uint64_t uniqueid,
                                   audit_token_t au,
                                   void *ref,
                                   const char *operation,
                                   int type,
                                   va_list ap,
                                   const void *caller) {
    int filter = (type & 0xff);
    BOOL bypass = pt_is_bypass_enabled();
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);

    if (!is_sys && bypass && variant != PT_SB_REF) {
        pid_t target_pid = (variant == PT_SB_AUDIT) ? (pid_t)au.val[5] : pid;
        if (target_pid != 0 && target_pid != getpid()) {
            errno = EPERM;
            return -1;
        }
    }

    if (filter == PT_SANDBOX_FILTER_NONE) {
        if (!is_sys && bypass && pt_mac_sandbox_operation_denied(operation)) {
            return 1;
        }
        int ret = pt_sandbox_call_orig(variant, pid, uniqueid, au, ref, operation, type, 0, 0);
        if (!is_sys && bypass && ret == 0 && (operation == NULL || pt_sb_is_fork_or_exec(operation))) {
            return 1;
        }
        return ret;
    }

    if (filter == PT_SANDBOX_FILTER_PATH) {
        const char *path = va_arg(ap, const char *);
        if (!is_sys && bypass && pt_mac_sandbox_operation_denied(operation)) {
            return 1;
        }
        char vbuf[PATH_MAX];
        const char *resolved = path;
        int is_sys_flag = is_sys ? 1 : 0;
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller(
            path, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_flag);
        if (!is_sys && bypass && (disp == PT_FS_PATH_HIDDEN || disp == PT_FS_PATH_VIRTUAL_ANCESTOR)) {
            return 1;
        }
        return pt_sandbox_call_orig(variant, pid, uniqueid, au, ref, operation, type, 1, (uintptr_t)resolved);
    }

    if (filter == PT_SANDBOX_FILTER_DESCRIPTOR) {
        int fd = va_arg(ap, int);
        if (!is_sys && bypass &&
            (pt_mac_sandbox_operation_denied(operation) || pt_fd_is_sensitive(fd, caller))) {
            return 1;
        }
        return pt_sandbox_call_orig(variant, pid, uniqueid, au, ref, operation, type, 2, (uintptr_t)(intptr_t)fd);
    }

    uintptr_t arg1 = va_arg(ap, uintptr_t);
    if (!is_sys && bypass && pt_mac_sandbox_should_deny(operation, type, arg1, caller)) {
        return 1;
    }
    return pt_sandbox_call_orig(variant, pid, uniqueid, au, ref, operation, type, 1, arg1);
}

static int pt_sandbox_check(pid_t pid, const char *operation, int type, ...) {
    audit_token_t zero_au = {0};
    va_list ap;
    va_start(ap, type);
    int ret = pt_sandbox_check_common(PT_SB_PID, pid, 0, zero_au, NULL, operation, type, ap, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

static int pt_sandbox_check_by_audit_token(audit_token_t au, const char *operation, int type, ...) {
    va_list ap;
    va_start(ap, type);
    int ret = pt_sandbox_check_common(PT_SB_AUDIT, 0, 0, au, NULL, operation, type, ap, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

static int pt_sandbox_check_by_uniqueid(pid_t pid, uint64_t uniqueid, const char *operation, int type, ...) {
    if (&pt_orig_sandbox_check_by_uniqueid == NULL) {
        errno = ENOSYS;
        return -1;
    }
    audit_token_t zero_au = {0};
    va_list ap;
    va_start(ap, type);
    int ret = pt_sandbox_check_common(PT_SB_UNIQUEID, pid, uniqueid, zero_au, NULL, operation, type, ap, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

static int pt_sandbox_check_by_reference(void *ref, const char *operation, int type, ...) {
    if (&pt_orig_sandbox_check_by_reference == NULL) {
        errno = ENOSYS;
        return -1;
    }
    audit_token_t zero_au = {0};
    va_list ap;
    va_start(ap, type);
    int ret = pt_sandbox_check_common(PT_SB_REF, 0, 0, zero_au, ref, operation, type, ap, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

// Clear desktop/development-relaxed AMFI dyld policy output bits while preserving
// normal signed iOS app execution bits (ALLOW_AT_PATH=0x1, ALLOW_FALLBACK_PATHS=0x8).
#define PT_AMFI_DYLD_RELAXED_MASK 0x00000000000000F6ULL

extern int pt_orig_amfi_check_dyld_policy_self(uint64_t, uint64_t *) __asm__("_amfi_check_dyld_policy_self") __attribute__((weak_import));

static int pt_amfi_check_dyld_policy_self(uint64_t in_flags, uint64_t *out_flags) {
    if (&pt_orig_amfi_check_dyld_policy_self == NULL) {
        errno = ENOSYS;
        return -1;
    }
    int ret = pt_orig_amfi_check_dyld_policy_self(in_flags, out_flags);
    if (ret == 0 && out_flags != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        *out_flags &= ~PT_AMFI_DYLD_RELAXED_MASK;
    }
    return ret;
}

extern int pt_orig_mac_syscall(const char *policy, int call, void *arg) __asm("___mac_syscall");

typedef struct {
    const char **rewritten;
    char (*vbufs)[PATH_MAX];
    BOOL *deny_mask;
    size_t count;
} pt_sb_bulk_bufs_t;

static BOOL pt_sandbox_bulk_prepare(const char *const *paths,
                                    size_t count,
                                    const void *caller,
                                    pt_sb_bulk_bufs_t *out) {
    memset(out, 0, sizeof(*out));
    out->rewritten = (const char **)calloc(count, sizeof(const char *));
    out->vbufs = (char (*)[PATH_MAX])malloc(count * PATH_MAX);
    out->deny_mask = (BOOL *)calloc(count, sizeof(BOOL));
    if (out->rewritten == NULL || out->vbufs == NULL || out->deny_mask == NULL) {
        free(out->rewritten);
        free(out->vbufs);
        free(out->deny_mask);
        memset(out, 0, sizeof(*out));
        return NO;
    }
    out->count = count;
    for (size_t i = 0; i < count; i++) {
        const char *resolved = paths[i];
        int is_sys_flag = 0;
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller(
            resolved, caller, out->vbufs[i], PATH_MAX, &resolved, &is_sys_flag);
        if (disp == PT_FS_PATH_HIDDEN || disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            out->deny_mask[i] = YES;
        }
        out->rewritten[i] = resolved;
    }
    return YES;
}

static void pt_sandbox_bulk_finish(pt_sb_bulk_bufs_t *bufs, int ret, uint8_t *results) {
    if (ret == 0 && results != NULL && pt_is_valid_user_pointer(results)) {
        for (size_t i = 0; i < bufs->count; i++) {
            if (bufs->deny_mask[i]) {
                results[i] = 1;
            }
        }
    }
    free(bufs->rewritten);
    free(bufs->vbufs);
    free(bufs->deny_mask);
}

__attribute__((visibility("hidden")))
int pt_mac_syscall_with_caller(const char *policy, int call, void *arg, const void *caller, BOOL *out_handled) {
    if (out_handled != NULL) {
        *out_handled = NO;
    }
    if (policy == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller) ||
        !pt_is_valid_user_pointer(policy)) {
        return 0;
    }
    if (strcmp(policy, "AMFI") == 0 && call == 0x5a && arg != NULL && pt_is_valid_user_pointer(arg)) {
        if (out_handled != NULL) {
            *out_handled = YES;
        }
        int ret = pt_orig_mac_syscall(policy, call, arg);
        if (ret == 0) {
            uint64_t *out_ptr = NULL;
            memcpy(&out_ptr, (const uint8_t *)arg + sizeof(uint64_t), sizeof(out_ptr));
            if (out_ptr != NULL && pt_is_valid_user_pointer(out_ptr)) {
                *out_ptr &= ~PT_AMFI_DYLD_RELAXED_MASK;
            }
        }
        return ret;
    }
    if (strcmp(policy, "Sandbox") == 0 && call == 2 && arg != NULL && pt_is_valid_user_pointer(arg)) {
        struct {
            uint64_t *out_denied;
            int64_t pid;
            const char *operation;
            uint64_t filter_type;
            uint64_t arg0;
            uint64_t flags;
            uint64_t pidversion;
            uint8_t trailing[0xA0U - 0x38U];
        } sb_check_req;
        _Static_assert(sizeof(sb_check_req) == 0xA0U, "Sandbox call 2 struct must match XNU 0xA0 ABI");
        memset(&sb_check_req, 0, sizeof(sb_check_req));
        memcpy(&sb_check_req, arg, sizeof(sb_check_req));
        if (sb_check_req.pid != 0 && (pid_t)sb_check_req.pid != getpid()) {
            if (out_handled != NULL) { *out_handled = YES; }
            errno = EPERM;
            return -1;
        }
        int filter_type_i = (int)(uint32_t)sb_check_req.filter_type;
        if (pt_mac_sandbox_should_deny(sb_check_req.operation, filter_type_i, (uintptr_t)sb_check_req.arg0, caller)) {
            if (out_handled != NULL) { *out_handled = YES; }
            if (sb_check_req.out_denied != NULL && pt_is_valid_user_pointer(sb_check_req.out_denied)) {
                *sb_check_req.out_denied = 1ULL;
            }
            return 0;
        }
        if ((filter_type_i & 0xff) == PT_SANDBOX_FILTER_PATH &&
            sb_check_req.arg0 != 0 &&
            pt_is_valid_user_pointer((const void *)(uintptr_t)sb_check_req.arg0)) {
            char vbuf[PATH_MAX];
            const char *resolved = (const char *)(uintptr_t)sb_check_req.arg0;
            int is_sys_flag = 0;
            (void)pt_prepare_fs_path_cached_caller(
                resolved, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_flag);
            if (resolved != (const char *)(uintptr_t)sb_check_req.arg0) {
                sb_check_req.arg0 = (uint64_t)(uintptr_t)resolved;
                if (out_handled != NULL) { *out_handled = YES; }
                return pt_orig_mac_syscall(policy, call, &sb_check_req);
            }
        }
    } else if (strcmp(policy, "Sandbox") == 0 && call == 21 && arg != NULL && pt_is_valid_user_pointer(arg)) {
        struct {
            uint64_t pid;
            uint64_t pidver;
            const char *operation;
            uint64_t flags;
            uint64_t count;
            const char *const *paths;
            uint8_t *results;
        } sb_bulk;
        memset(&sb_bulk, 0, sizeof(sb_bulk));
        memcpy(&sb_bulk, arg, sizeof(sb_bulk));
        if (sb_bulk.pid != 0 && (pid_t)sb_bulk.pid != getpid()) {
            if (out_handled != NULL) { *out_handled = YES; }
            errno = EPERM;
            return -1;
        }
        if (sb_bulk.count > 65536U) {
            if (out_handled != NULL) { *out_handled = YES; }
            errno = EINVAL;
            return -1;
        }
        if (pt_mac_sandbox_operation_denied(sb_bulk.operation) &&
            sb_bulk.results != NULL &&
            pt_is_valid_user_pointer(sb_bulk.results)) {
            if (out_handled != NULL) { *out_handled = YES; }
            memset(sb_bulk.results, 1, (size_t)sb_bulk.count);
            return 0;
        }
        if (sb_bulk.count > 0 &&
            sb_bulk.paths != NULL &&
            pt_is_valid_user_pointer(sb_bulk.paths)) {
            if (out_handled != NULL) { *out_handled = YES; }
            size_t total = (size_t)sb_bulk.count;
            for (size_t off = 0; off < total; ) {
                size_t chunk = total - off;
                if (chunk > 4096U) {
                    chunk = 4096U;
                }
                pt_sb_bulk_bufs_t bufs;
                if (!pt_sandbox_bulk_prepare(sb_bulk.paths + off, chunk, caller, &bufs)) {
                    errno = ENOMEM;
                    return -1;
                }
                __typeof__(sb_bulk) sb_bulk_copy = sb_bulk;
                sb_bulk_copy.count = (uint64_t)chunk;
                sb_bulk_copy.paths = bufs.rewritten;
                sb_bulk_copy.results = sb_bulk.results ? (sb_bulk.results + off) : NULL;
                int ret = pt_orig_mac_syscall(policy, call, &sb_bulk_copy);
                pt_sandbox_bulk_finish(&bufs, ret, sb_bulk_copy.results);
                if (ret != 0) {
                    return ret;
                }
                off += chunk;
            }
            return 0;
        }
    }
    return 0;
}

static int pt_sandbox_check_bulk(const audit_token_t *au,
                                 const char *operation,
                                 int flags,
                                 uint32_t count,
                                 const char *const *paths,
                                 uint8_t *results) {
    if (&pt_orig_sandbox_check_bulk == NULL) {
        errno = ENOSYS;
        return -1;
    }
    const void *caller = __builtin_return_address(0);
    BOOL bypass = pt_is_bypass_enabled();
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && bypass && au != NULL && pt_is_valid_user_pointer(au)) {
        pid_t au_pid = (pid_t)au->val[5];
        if (au_pid != 0 && au_pid != getpid()) {
            errno = EPERM;
            return -1;
        }
    }
    if (is_sys || !bypass || count == 0) {
        return pt_orig_sandbox_check_bulk(au, operation, flags, count, paths, results);
    }
    if (count > 65536U) {
        errno = EINVAL;
        return -1;
    }
    if (pt_mac_sandbox_operation_denied(operation)) {
        if (results != NULL && pt_is_valid_user_pointer(results)) {
            memset(results, 1, count);
            return 0;
        }
        return pt_orig_sandbox_check_bulk(au, operation, flags, count, paths, results);
    }
    if (paths == NULL || !pt_is_valid_user_pointer(paths)) {
        return pt_orig_sandbox_check_bulk(au, operation, flags, count, paths, results);
    }
    for (uint32_t off = 0; off < count; ) {
        uint32_t chunk = count - off;
        if (chunk > 4096U) {
            chunk = 4096U;
        }
        pt_sb_bulk_bufs_t bufs;
        if (!pt_sandbox_bulk_prepare(paths + off, chunk, caller, &bufs)) {
            errno = ENOMEM;
            return -1;
        }
        uint8_t *chunk_results = (results != NULL) ? (results + off) : NULL;
        int ret = pt_orig_sandbox_check_bulk(au, operation, flags, chunk, bufs.rewritten, chunk_results);
        pt_sandbox_bulk_finish(&bufs, ret, chunk_results);
        if (ret != 0) {
            return ret;
        }
        off += chunk;
    }
    return 0;
}

static int pt_mac_syscall(const char *policy, int call, void *arg) {
    BOOL handled = NO;
    int ret = pt_mac_syscall_with_caller(policy, call, arg, __builtin_return_address(0), &handled);
    if (handled) {
        return ret;
    }
    return pt_orig_mac_syscall(policy, call, arg);
}

PT_INTERPOSE(pt_SecTaskCopyValueForEntitlement, SecTaskCopyValueForEntitlement)
PT_INTERPOSE(pt_SecTaskCopyValuesForEntitlements, SecTaskCopyValuesForEntitlements)
PT_INTERPOSE(pt_SecTaskGetCodeSignStatus, SecTaskGetCodeSignStatus)
PT_INTERPOSE(pt_SecTaskCopySigningIdentifier, SecTaskCopySigningIdentifier)
PT_INTERPOSE_ONLY(pt_SecCodeCopySelf, SecCodeCopySelf)
PT_INTERPOSE_ONLY(pt_SecCodeCopyStaticCode, SecCodeCopyStaticCode)
PT_INTERPOSE_ONLY(pt_SecCodeCopyPath, SecCodeCopyPath)
PT_INTERPOSE_ONLY(pt_SecCodeCopySigningInformation, SecCodeCopySigningInformation)
PT_INTERPOSE_ONLY(pt_SecCodeCheckValidity, SecCodeCheckValidity)
PT_INTERPOSE_ONLY(pt_SecCodeCheckValidityWithErrors, SecCodeCheckValidityWithErrors)
PT_INTERPOSE_ONLY(pt_SecStaticCodeCreateWithPath, SecStaticCodeCreateWithPath)
PT_INTERPOSE_ONLY(pt_SecStaticCodeCreateWithPathAndAttributes, SecStaticCodeCreateWithPathAndAttributes)
PT_INTERPOSE_ONLY(pt_SecStaticCodeCheckValidity, SecStaticCodeCheckValidity)
PT_INTERPOSE_ONLY(pt_SecStaticCodeCheckValidityWithErrors, SecStaticCodeCheckValidityWithErrors)
PT_INTERPOSE(pt_csops, csops)
PT_INTERPOSE(pt_csops_audittoken, csops_audittoken)
extern void pt_orig_raw_ptrace(void) __asm__("___ptrace") __attribute__((weak_import));

PT_INTERPOSE(pt_ptrace, ptrace)
PT_INTERPOSE_WEAK_NAMED(pt_ptrace, pt_orig_raw_ptrace, "__ptrace")
PT_INTERPOSE_WEAK_NAMED(pt_amfi_check_dyld_policy_self, pt_orig_amfi_check_dyld_policy_self, "amfi_check_dyld_policy_self")
PT_INTERPOSE(pt_sandbox_extension_issue_file, sandbox_extension_issue_file)
PT_INTERPOSE(pt_sandbox_extension_issue_file_to_self, sandbox_extension_issue_file_to_self)
PT_INTERPOSE(pt_sandbox_extension_issue_file_to_process, sandbox_extension_issue_file_to_process)
PT_INTERPOSE(pt_sandbox_extension_issue_file_to_process_by_pid, sandbox_extension_issue_file_to_process_by_pid)
PT_INTERPOSE(pt_sandbox_check, sandbox_check)
PT_INTERPOSE(pt_sandbox_check_by_audit_token, sandbox_check_by_audit_token)
PT_INTERPOSE_WEAK_NAMED(pt_sandbox_check_by_uniqueid, pt_orig_sandbox_check_by_uniqueid, "sandbox_check_by_uniqueid")
PT_INTERPOSE_WEAK_NAMED(pt_sandbox_check_by_reference, pt_orig_sandbox_check_by_reference, "sandbox_check_by_reference")
PT_INTERPOSE_WEAK_NAMED(pt_sandbox_check_bulk, pt_orig_sandbox_check_bulk, "sandbox_check_bulk")
PT_INTERPOSE_NAMED(pt_mac_syscall, pt_orig_mac_syscall, "__mac_syscall")
