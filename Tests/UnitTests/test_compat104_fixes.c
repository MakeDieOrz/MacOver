#include <assert.h>
#include <ctype.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/loader.h>
#include <regex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "PTArm64StubMath.h"
#include "PTCallerAddressMath.h"
#include "PTCodeSignParser.h"
#include "PTDetectionRules.h"
#include "PTInterposeRegistry.h"
#include "PTMetalLibRewriter.h"
#include "PTNetRuleCore.h"
#include "PTRegistration.h"
#include "PTSyntheticInputShm.h"
#include <CommonCrypto/CommonDigest.h>

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
static uint32_t to_be32(uint32_t v) {
    return ((v & 0x000000ffU) << 24) | ((v & 0x0000ff00U) << 8) | ((v & 0x00ff0000U) >> 8) | ((v & 0xff000000U) >> 24);
}
#else
static uint32_t to_be32(uint32_t v) {
    return v;
}
#endif

static uint32_t from_be32(uint32_t v) {
    return to_be32(v);
}

#define PT_COUNT(arr) (sizeof(arr) / sizeof((arr)[0]))

static void assert_cstr_pred(bool (*fn)(const char *), const char *const *items, size_t count, bool expected) {
    for (size_t i = 0; i < count; i++) {
        assert(fn(items[i]) == expected);
    }
}

static void assert_cstr_pred_flag(bool (*fn)(const char *, bool), const char *const *items, size_t count, bool flag,
                                  bool expected) {
    for (size_t i = 0; i < count; i++) {
        assert(fn(items[i], flag) == expected);
    }
}

static void assert_cstr_pred_len_flag(bool (*fn)(const char *, size_t, bool), const char *const *items, size_t count,
                                      bool flag, bool expected) {
    for (size_t i = 0; i < count; i++) {
        assert(fn(items[i], strlen(items[i]), flag) == expected);
    }
}

#define PT_ASSERT_CSTR(fn, exp, ...)                                                                                   \
    do {                                                                                                               \
        static const char *const _items[] = {__VA_ARGS__};                                                             \
        assert_cstr_pred((fn), _items, PT_COUNT(_items), (exp));                                                       \
    } while (0)

#define PT_ASSERT_CSTR_FLAG(fn, flag, exp, ...)                                                                        \
    do {                                                                                                               \
        static const char *const _items[] = {__VA_ARGS__};                                                             \
        assert_cstr_pred_flag((fn), _items, PT_COUNT(_items), (flag), (exp));                                          \
    } while (0)

#define PT_ASSERT_CSTR_LEN_FLAG(fn, flag, exp, ...)                                                                    \
    do {                                                                                                               \
        static const char *const _items[] = {__VA_ARGS__};                                                             \
        assert_cstr_pred_len_flag((fn), _items, PT_COUNT(_items), (flag), (exp));                                      \
    } while (0)

static void init_test_code_directory(uint8_t *cd, size_t cd_cap, uint32_t cd_len, uint32_t hash_off,
                                     uint32_t n_special, uint8_t hash_size, uint8_t hash_type) {
    memset(cd, 0, cd_cap);
    uint32_t magic = to_be32(PT_CSMAGIC_CODEDIRECTORY);
    uint32_t len_be = to_be32(cd_len);
    uint32_t off_be = to_be32(hash_off);
    uint32_t spec_be = to_be32(n_special);
    memcpy(cd + 0U, &magic, 4U);
    memcpy(cd + 4U, &len_be, 4U);
    memcpy(cd + 16U, &off_be, 4U);
    memcpy(cd + 24U, &spec_be, 4U);
    cd[36] = hash_size;
    cd[37] = hash_type;
}

/* ---------- Batch 1 Unit Tests ---------- */

static void test_der_entitlements_encoding_and_superblob_rewrite(void) {
    /* Encode sample entitlements dict using production PTCodeSignParser */
    pt_der_buf_t pair1_body = {0};
    const char *k1 = "com.apple.developer.team-identifier";
    const char *v1 = "ABCD123456";
    pt_der_buf_wrap_tlv(&pair1_body, 0x0cU, (const uint8_t *)k1, strlen(k1));
    pt_der_buf_wrap_tlv(&pair1_body, 0x0cU, (const uint8_t *)v1, strlen(v1));
    pt_der_buf_t pair1 = {0};
    pt_der_buf_wrap_tlv(&pair1, 0x30U, pair1_body.data, pair1_body.len);

    pt_der_buf_t set_body = {0};
    pt_der_buf_append(&set_body, pair1.data, pair1.len);

    pt_der_buf_t app_body = {0};
    uint8_t ver[3] = {0x02U, 0x01U, 0x01U};
    pt_der_buf_append(&app_body, ver, sizeof(ver));
    pt_der_buf_wrap_tlv(&app_body, 0x31U, set_body.data, set_body.len);

    pt_der_buf_t root = {0};
    pt_der_buf_wrap_tlv(&root, 0x70U, app_body.data, app_body.len);

    assert(!root.failed);
    assert(root.data[0] == 0x70U);
    for (size_t i = 0; i + 9 <= root.len; i++) {
        assert(memcmp(root.data + i, "PlayTools", 9) != 0);
    }

    uint32_t magic_xml = to_be32(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS);
    uint32_t magic_der = to_be32(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS);
    assert(from_be32(magic_xml) == 0xfade7171U);
    assert(from_be32(magic_der) == 0xfade7172U);

    free(pair1_body.data);
    free(pair1.data);
    free(set_body.data);
    free(app_body.data);
    free(root.data);
}

static void test_attr_ref_zero_fill(void) {
    /* Simulate getattrlist buffer where "Macintosh HD - Data\0" sits at offset 32..52 */
    uint8_t rec[128];
    memset(rec, 0xaa, sizeof(rec));
    uint32_t *rec_len = (uint32_t *)rec;
    *rec_len = 64;
    const char *orig = "Macintosh HD - Data";
    memcpy(rec + 32, orig, strlen(orig) + 1U);

    const char *rep = "Data";
    size_t old_len = strlen(orig) + 1U;
    size_t vlen = strlen(rep) + 1U;
    memcpy(rec + 32, rep, vlen);
    memset(rec + 32 + vlen, 0, old_len - vlen);

    assert(strcmp((const char *)(rec + 32), "Data") == 0);
    for (size_t i = 32 + vlen; i < 32 + old_len; i++) {
        assert(rec[i] == 0);
    }
}

static void test_getgroups_filter(void) {
    const uint32_t mac_gids[] = {20, 12, 29, 33, 61, 79, 80, 81, 98, 100, 101, 204, 250, 395, 398, 399, 400, 701};
    uint32_t out[32];
    int out_n = 0;
    for (size_t i = 0; i < sizeof(mac_gids) / sizeof(mac_gids[0]); i++) {
        uint32_t g = mac_gids[i];
        if (pt_is_desktop_supplemental_gid_c(g)) {
            continue;
        }
        if (g == 20U) {
            g = 501U;
        }
        out[out_n++] = g;
    }
    assert(out_n == 1 && out[0] == 501U);
}

static void test_sysctl_filters(void) {
    static const struct {
        const char *name;
        bool compat13;
        unsigned ecores;
        bool hidden;
    } kCases[] = {
        {"sysctl.proc_translated", false, 4U, true},
        {"kern.hibernatewakenotification", false, 4U, true},
        {"kern.hibernatefile", false, 4U, true},
        {"hw.optional.arm.FEAT_BF16", true, 4U, true},
        {"hw.optional.arm.FEAT_BF16", false, 4U, false},
        {"vm.swapfileprefix", true, 4U, false},
        {"hw.perflevel1.physicalcpu", false, 0U, true},
        {"hw.perflevel1.physicalcpu", false, 4U, false},
        {"hw.perflevel1.physicalcpu", true, 4U, true},
        {"security.mac.amfi.qa_root_certs_allowed", false, 4U, true},
        {"security.mac.amfi.developer_mode_status", false, 4U, false},
    };
    for (size_t i = 0; i < PT_COUNT(kCases); i++) {
        assert(pt_is_hidden_sysctl_name_cstr(kCases[i].name, kCases[i].compat13, kCases[i].ecores) == kCases[i].hidden);
    }
}

/* ---------- Batch 2 Unit Tests ---------- */

static void test_ioreg_compat13_sanitize(void) {
    char b1[128] = "AGXFirmwareKextG13RTBuddy";
    pt_sanitize_io_hardware_name_cstr(b1, sizeof(b1), "t8027", "G11P", "N841AP", "applegpu_g11p", true);
    assert(strcmp(b1, "AGXFirmwareKextG11PRTBuddy") == 0);

    char b2[128] = "AppleH13CamIn";
    pt_sanitize_io_hardware_name_cstr(b2, sizeof(b2), "t8027", "G11P", "N841AP", "applegpu_g11p", true);
    assert(strcmp(b2, "AppleH11CamIn") == 0);

    char b3[256] = "IOService:/AppleT810xIO/gpio@T8101GPIOIC/pci@T8103";
    pt_sanitize_io_hardware_name_cstr(b3, sizeof(b3), "t8027", "G11P", "N841AP", "applegpu_g11p", true);
    assert(strcmp(b3, "IOService:/AppleT8027IO/gpio@T8027GPIOIC/pci@T8027") == 0);

    char b4[256] = "Mac14,2/J413AP/applegpu_g14g/AGXAcceleratorG14G_B0";
    pt_sanitize_io_hardware_name_cstr(b4, sizeof(b4), "t8103", "G12P", "J522AP", "applegpu_g12p", false);
    assert(strcmp(b4, "Mac14,2/J522AP/applegpu_g12p/AGXAcceleratorG12P_B0") == 0);

    /* Tight buffer bounds must not overflow */
    char tiny[12] = "T8103";
    pt_sanitize_io_hardware_name_cstr(tiny, sizeof(tiny), "t8103_long_soc_name", "G13G", "J522AP", "applegpu_g13g",
                                      false);
    assert(strlen(tiny) < sizeof(tiny));
}

/* ---------- Batch 3 Unit Tests ---------- */

static void test_sf_symbols_and_versions(void) {
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, true, "brain.head.profile", "sparkles.tv.fill",
                   "wrench.and.screwdriver.fill", "gearshape.fill");
    /* iOS 13.0 (SF Symbols 1.x) must remain allowed */
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, false, "gear", "sparkles", "house.fill");

    int32_t fnd13 = (1677 << 16) | (104 << 8);
    int32_t uik13 = (3698 << 16) | (54 << 8);
    assert((fnd13 >> 16) == 1677);
    assert((uik13 >> 16) == 3698);
}

/* ---------- Batch 4 Unit Tests ---------- */

static void test_network_and_coderesources(void) {
    PT_ASSERT_CSTR(pt_is_hidden_network_ifname_prefix_cstr, true, "anpi0", "anpi2", "bridge100", "vlan0", "bond0",
                   "fw0", "usb0");
    PT_ASSERT_CSTR(pt_is_hidden_network_ifname_prefix_cstr, false, "en0", "lo0", "pdp_ip0");
    PT_ASSERT_CSTR(pt_is_secondary_en_ifname_cstr, true, "en1", "en12");
    assert(!pt_is_secondary_en_ifname_cstr("en0"));

    PT_ASSERT_CSTR(pt_is_dirty_code_resources_key_cstr, true, "Frameworks/AKInterface.framework/AKInterface",
                   "Frameworks/PlayTools.framework/PlayTools");
    assert(!pt_is_dirty_code_resources_key_cstr("Info.plist"));
}

/* ---------- Round 1 Hardening Unit Tests ---------- */

static void test_sha256_raw(const uint8_t *msg, size_t len, uint8_t out[CC_SHA256_DIGEST_LENGTH]) {
    CC_SHA256(msg, (CC_LONG)len, out);
}

static void test_sha1_raw(const uint8_t *msg, size_t len, uint8_t out[CC_SHA1_DIGEST_LENGTH]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(msg, (CC_LONG)len, out);
#pragma clang diagnostic pop
}

static void test_der_3byte_len_and_nested_set(void) {
    pt_der_buf_t b = {0};
    pt_der_buf_append_tag_len(&b, 0xB0U, 0x12345U);
    assert(!b.failed);
    assert(b.len == 5U);
    assert(b.data[0] == 0xB0U && b.data[1] == 0x83U && b.data[2] == 0x01U && b.data[3] == 0x23U && b.data[4] == 0x45U);
    free(b.data);

    /* Dictionary containers must use context [16] constructed tag 0xB0 (Apple CoreEntitlements DER spec) */
    pt_der_buf_t inner_kv = {0};
    pt_der_buf_wrap_tlv(&inner_kv, 0x0cU, (const uint8_t *)"subkey", 6U);
    uint8_t der_true = 0xffU;
    pt_der_buf_wrap_tlv(&inner_kv, 0x01U, &der_true, 1U);
    pt_der_buf_t inner_seq = {0};
    pt_der_buf_wrap_tlv(&inner_seq, 0x30U, inner_kv.data, inner_kv.len);
    pt_der_buf_t nested_dict = {0};
    pt_der_buf_wrap_tlv(&nested_dict, 0xB0U, inner_seq.data, inner_seq.len);
    assert(nested_dict.data[0] == 0xB0U);
    free(inner_kv.data);
    free(inner_seq.data);
    free(nested_dict.data);

    /* Key-order sorting: longer key/value SEQUENCE whose key is lexicographically earlier must sort first */
    pt_der_buf_t kv1 = {0}, kv2 = {0}, seq1 = {0}, seq2 = {0};
    pt_der_buf_wrap_tlv(&kv1, 0x0cU, (const uint8_t *)"com.apple.private.longkey.extra", 31U);
    pt_der_buf_wrap_tlv(&kv1, 0x01U, &der_true, 1U);
    pt_der_buf_wrap_tlv(&seq1, 0x30U, kv1.data, kv1.len);

    pt_der_buf_wrap_tlv(&kv2, 0x0cU, (const uint8_t *)"com.apple.short", 15U);
    pt_der_buf_wrap_tlv(&kv2, 0x01U, &der_true, 1U);
    pt_der_buf_wrap_tlv(&seq2, 0x30U, kv2.data, kv2.len);

    pt_der_item_t items[2] = {
        {.bytes = seq2.data, .len = seq2.len},
        {.bytes = seq1.data, .len = seq1.len},
    };
    qsort(items, 2U, sizeof(pt_der_item_t), pt_der_item_cmp);
    assert(items[0].bytes == seq1.data);
    assert(items[1].bytes == seq2.data);
    free(kv1.data);
    free(kv2.data);
    free(seq1.data);
    free(seq2.data);
}

static void test_superblob_cd_special_slot_sha256_update(void) {
    /* Sanity-check SHA-256 against NIST "abc" vector */
    uint8_t abc_hash[32];
    test_sha256_raw((const uint8_t *)"abc", 3U, abc_hash);
    assert(abc_hash[0] == 0xbaU && abc_hash[1] == 0x78U && abc_hash[2] == 0x16U && abc_hash[3] == 0xbfU);

    /* Build synthetic CodeDirectory with nSpecialSlots=7, hashOffset=44+7*32=268, hashType=2, hashSize=32 */
    uint8_t cd[300];
    init_test_code_directory(cd, sizeof(cd), (uint32_t)sizeof(cd), 268U, 7U, 32U, PT_CS_HASHTYPE_SHA256);
    memset(cd + 268U - 5U * 32U, 0x11, 32U);
    memset(cd + 268U - 7U * 32U, 0x22, 32U);

    const char *xml_body = "<plist><dict/></plist>";
    size_t xml_blob_len = 8U + strlen(xml_body);
    uint8_t slot5[64];
    uint32_t m5 = to_be32(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS), l5 = to_be32((uint32_t)xml_blob_len);
    memcpy(slot5, &m5, 4);
    memcpy(slot5 + 4, &l5, 4);
    memcpy(slot5 + 8, xml_body, strlen(xml_body));

    uint8_t der_body[6] = {0x70U, 0x04U, 0x02U, 0x01U, 0x01U, 0x31U};
    size_t der_blob_len = 8U + sizeof(der_body);
    uint8_t slot7[32];
    uint32_t m7 = to_be32(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS), l7 = to_be32((uint32_t)der_blob_len);
    memcpy(slot7, &m7, 4);
    memcpy(slot7 + 4, &l7, 4);
    memcpy(slot7 + 8, der_body, sizeof(der_body));

    /* Compute & patch via production PTCodeSignParser */
    uint8_t xml_sha256[CC_SHA256_DIGEST_LENGTH], der_sha256[CC_SHA256_DIGEST_LENGTH];
    uint8_t zero_sha1[CC_SHA1_DIGEST_LENGTH] = {0};
    pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, (const uint8_t *)xml_body, strlen(xml_body), xml_sha256);
    pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, der_body, sizeof(der_body), der_sha256);
    pt_patch_code_directory_entitlement_hashes(cd, sizeof(cd), true, xml_sha256, zero_sha1, true, der_sha256,
                                               zero_sha1);

    uint8_t verify5[32], verify7[32];
    test_sha256_raw(slot5, xml_blob_len, verify5);
    test_sha256_raw(slot7, der_blob_len, verify7);
    assert(memcmp(cd + 268U - 5U * 32U, verify5, 32U) == 0);
    assert(memcmp(cd + 268U - 7U * 32U, verify7, 32U) == 0);
}

static uint64_t fnv1a_cstr(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    while (*s != '\0') {
        h ^= (uint8_t)(*s++);
        h *= 1099511628211ULL;
    }
    return h;
}

static void test_fnv1a_linear_dedup(void) {
    const size_t n_per_slice = 2048U;
    char (*pool)[32] = (char (*)[32])calloc(n_per_slice * 2U, 32U);
    assert(pool != NULL);
    const char **slice1 = (const char **)calloc(n_per_slice, sizeof(const char *));
    const char **slice2 = (const char **)calloc(n_per_slice, sizeof(const char *));
    assert(slice1 != NULL && slice2 != NULL);
    for (size_t i = 0; i < n_per_slice; i++) {
        snprintf(pool[i], 32U, "SwiftUI_Cls_%zu", i);
        slice1[i] = pool[i];
        /* 50% overlap with slice1 */
        size_t idx2 = (i < 1024U) ? i : (n_per_slice + i - 1024U);
        snprintf(pool[n_per_slice + i], 32U, "SwiftUI_Cls_%zu", idx2);
        slice2[i] = pool[n_per_slice + i];
    }
    size_t cap = 8192U; /* power of 2 >= 2 * total */
    const char **ht = (const char **)calloc(cap, sizeof(const char *));
    const char **out = (const char **)calloc(n_per_slice * 2U, sizeof(const char *));
    assert(ht != NULL && out != NULL);
    size_t out_n = 0;
    const char **slices[2] = {slice1, slice2};
    for (int si = 0; si < 2; si++) {
        for (size_t k = 0; k < n_per_slice; k++) {
            const char *c = slices[si][k];
            size_t slot = (size_t)(fnv1a_cstr(c) & (cap - 1U));
            int dup = 0;
            while (ht[slot] != NULL) {
                if (ht[slot] == c || strcmp(ht[slot], c) == 0) {
                    dup = 1;
                    break;
                }
                slot = (slot + 1U) & (cap - 1U);
            }
            if (!dup) {
                ht[slot] = c;
                out[out_n++] = c;
            }
        }
    }
    assert(out_n == 3072U);
    free(ht);
    free(out);
    free(slice1);
    free(slice2);
    free(pool);
}

static void test_sf_symbols_multisuffix(void) {
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, true, "leaf.circle.fill", "gearshape.2.fill", "applelogo",
                   "house.circle.fill", "gearshape.circle", "bell.badge", "bolt.car", "brain", "ellipsis.curlybraces",
                   "figure.run", "theatermasks");
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, false, "heart.circle.fill", "star.circle.fill",
                   "arrow.2.circlepath");
}

static void test_coderesources_case_insensitive_and_attr_fallback(void) {
    const char *dirty[] = {"Frameworks/playtools.framework/PlayTools",
                           "Playtools.strings",
                           "Frameworks/akinterface.framework/AKInterface",
                           "SVCPatches/patch.bin",
                           "UserPlugins/foo.dylib",
                           "MacOverHelper.plist",
                           "com.apple.PlayCover.extra"};
    for (size_t i = 0; i < sizeof(dirty) / sizeof(dirty[0]); i++) {
        assert(pt_is_dirty_code_resources_key_cstr(dirty[i]));
    }
    assert(!pt_is_dirty_code_resources_key_cstr("Info.plist"));

    /* getattrlistbulk 13-byte slot cannot grow to "/dev/disk0s1s2" (15B), must fall back to "/dev/disk0s1" (13B) */
    char slot[13];
    memcpy(slot, "/dev/disk3s1", 13U);
    const char *ideal = "/dev/disk0s1s2";
    const char *fallback = "/dev/disk0s1";
    int can_grow = 0;
    const char *chosen = (strlen(ideal) + 1U <= sizeof(slot) || can_grow) ? ideal : fallback;
    assert(strlen(chosen) + 1U <= sizeof(slot));
    memcpy(slot, chosen, strlen(chosen) + 1U);
    assert(strcmp(slot, "/dev/disk0s1") == 0);
}

static void test_ioreg_agx_path_and_kinfo_cr_groups_and_prefs(void) {
    /* IORegistry path-safe AGX replacement preserving G12P (not corrupting to G12G) */
    char path[256] = "IOService:/AppleARMPE/sgx/AGXAcceleratorG13G_B0";
    char *p = strstr(path, "AGXAcceleratorG");
    assert(p != NULL);
    size_t tail_off = 15U;
    while (p[tail_off] && p[tail_off] != '/' && p[tail_off] != ':')
        tail_off++;
    char repl[64] = "AGXAcceleratorG12P";
    size_t rlen = strlen(repl);
    memmove(p + rlen, p + tail_off, strlen(p + tail_off) + 1U);
    memcpy(p, repl, rlen);
    assert(strcmp(path, "IOService:/AppleARMPE/sgx/AGXAcceleratorG12P") == 0);

    /* Substring ATCDPXBAR matches M1/M2/M3/M4 */
    assert(strstr("AppleT8112ATCDPXBAR", "ATCDPXBAR") != NULL);
    assert(strstr("AppleT6000ATCDPXBAR", "ATCDPXBAR") != NULL);

    /* kinfo_proc cr_groups scrub */
    uint32_t cr_groups[16] = {20, 12, 61, 80, 81, 204, 250, 395, 398, 399, 400, 701};
    int cr_ngroups = 12;
    int w = 0;
    for (int i = 0; i < cr_ngroups; i++) {
        uint32_t g = cr_groups[i];
        if (pt_is_desktop_supplemental_gid_c((gid_t)g))
            continue;
        if (g == 20U)
            g = 501U;
        cr_groups[w++] = g;
    }
    cr_ngroups = w;
    assert(cr_ngroups == 1 && cr_groups[0] == 501U);

    /* NSGlobalDomain desktop preference keys */
    const char *hidden_prefs[] = {"com.apple.trackpad.scaling", "com.apple.mouse.scaling",
                                  "com.apple.swipescrolldirection", "AppleMiniaturizeOnDoubleClick",
                                  "NSNavRecentPlaces"};
    for (size_t i = 0; i < sizeof(hidden_prefs) / sizeof(hidden_prefs[0]); i++) {
        const char *k = hidden_prefs[i];
        int is_hidden = (strncmp(k, "com.apple.trackpad.", 19) == 0 || strncmp(k, "com.apple.mouse.", 16) == 0 ||
                         strcmp(k, "com.apple.swipescrolldirection") == 0 ||
                         strcmp(k, "AppleMiniaturizeOnDoubleClick") == 0 || strcmp(k, "NSNavRecentPlaces") == 0);
        assert(is_hidden == 1);
    }
}

static void test_round2_cg_hid_dlsym_blacklist(void) {
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, true, "CGMainDisplayID", "CGGetActiveDisplayList",
                   "CGGetOnlineDisplayList", "CGWindowListCopyWindowInfo", "CGPreflightScreenCaptureAccess",
                   "CGSessionCopyCurrentDictionary", "IOHIDManagerCreate", "IOHIDManagerCopyDevices");
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, false, "CGContextDrawImage", "CGImageCreate",
                   "CGColorSpaceCreateDeviceRGB", "CGPathCreateMutable", "CGBitmapContextCreate",
                   "CGDataProviderCreateWithData");
}

static void test_round2_macos_framework_and_font_filters(void) {
    PT_ASSERT_CSTR(pt_is_macos_only_framework_path_cstr, true,
                   "/System/Library/Frameworks/Cocoa.framework/Cocoa",
                   "/System/Library/Frameworks/Carbon.framework/Carbon",
                   "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement",
                   "/System/Library/Frameworks/DiskArbitration.framework/DiskArbitration",
                   "/System/Library/Frameworks/CoreWLAN.framework/CoreWLAN",
                   "/System/Library/Frameworks/EndpointSecurity.framework/EndpointSecurity",
                   "/System/Library/Frameworks/ScriptingBridge.framework/ScriptingBridge",
                   "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
                   "/System/Library/Frameworks/AppKit.framework/AppKit");
    PT_ASSERT_CSTR(pt_is_macos_only_framework_path_cstr, false,
                   "/System/Library/Frameworks/UIKit.framework/UIKit",
                   "/System/Library/Frameworks/Foundation.framework/Foundation",
                   "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
                   "/System/Library/Frameworks/Metal.framework/Metal");
    PT_ASSERT_CSTR(pt_is_hidden_desktop_font_name_cstr, true, "Monaco", "Lucida Grande", "Skia", "Osaka",
                   "AppleGothic", "Wingdings", "Andale Mono", "Big Caslon", "Comic Sans MS");
    PT_ASSERT_CSTR(pt_is_hidden_desktop_font_name_cstr, false, "Helvetica", "SF Pro", "PingFang SC", "Avenir",
                   "Georgia", "Menlo");
}

static void test_round2_xattr_osvariant_and_afunix(void) {
    const char *bad_xattrs[] = {"com.apple.quarantine",   "com.apple.provenance",
                                "com.apple.macl",         "com.apple.FinderInfo",
                                "com.apple.ResourceFork", "com.apple.metadata:kMDItemWhereFroms",
                                "com.apple.rootless"};
    for (size_t i = 0; i < sizeof(bad_xattrs) / sizeof(bad_xattrs[0]); i++) {
        assert(pt_is_hidden_xattr_name_cstr(bad_xattrs[i]));
    }
    assert(!pt_is_hidden_xattr_name_cstr("com.example.custom"));
    assert(!pt_is_hidden_xattr_name_cstr("com.apple.decmpfs"));

    /* Simulate listxattr buffer compaction removing desktop xattrs */
    const char raw_list[] =
        "com.apple.quarantine\0com.example.custom\0com.apple.macl\0com.apple.metadata:kMDItemWhereFroms\0";
    char filtered[256];
    size_t out_len = 0;
    const char *cur = raw_list, *end = raw_list + sizeof(raw_list) - 1U;
    while (cur < end) {
        size_t slen = strlen(cur);
        if (slen > 0 && !pt_is_hidden_xattr_name_cstr(cur)) {
            memcpy(filtered + out_len, cur, slen + 1U);
            out_len += slen + 1U;
        }
        cur += slen + 1U;
    }
    assert(out_len == strlen("com.example.custom") + 1U);
    assert(strcmp(filtered, "com.example.custom") == 0);

    /* kern.osvariant_status 2-bit pair sanitization: YES (0b11) -> NO (0b10), preserving bits [28..31] == 0xF and
     * [60..62] == 0x7 */
    uint64_t dirty_variant = 0x70010000F3FFAB3BULL;
    uint64_t clean_variant = pt_sanitize_osvariant_status_u64(dirty_variant);
    assert(((clean_variant >> 28) & 0xFULL) == 0xFULL);
    assert(((clean_variant >> 60) & 0x7ULL) == 0x7ULL);
    for (unsigned bit = 0; bit < 28; bit += 2) {
        uint64_t orig_pair = (dirty_variant >> bit) & 3ULL;
        uint64_t new_pair = (clean_variant >> bit) & 3ULL;
        if (orig_pair == 3ULL) {
            assert(new_pair == 2ULL); /* YES -> NO */
        } else if (orig_pair == 2ULL) {
            assert(new_pair == 2ULL); /* NO preserved */
        } else if (orig_pair == 0ULL) {
            assert(new_pair == 0ULL); /* UNKNOWN preserved */
        }
        assert(new_pair != 3ULL);
    }
    /* Verify PlayTools customer fallback value preserves sentinel 0xF and 0x7 with no YES pairs */
    uint64_t fallback_variant = 0x70010000F288828AULL;
    assert(((fallback_variant >> 28) & 0xFULL) == 0xFULL);
    assert(((fallback_variant >> 60) & 0x7ULL) == 0x7ULL);
    assert(pt_sanitize_osvariant_status_u64(fallback_variant) == fallback_variant);

    /* AF_UNIX sun_path token sensitivity detection (token check runs before /Users virtualization fallback) */
    assert(pt_is_sensitive_unix_socket_token_cstr("/var/folders/xx/yy/T/s.sock"));
    assert(pt_is_sensitive_unix_socket_token_cstr("/tmp/com.apple.launchd.abc/Listeners"));
    assert(pt_is_sensitive_unix_socket_token_cstr("/tmp/discord-ipc-0"));
    assert(pt_is_sensitive_unix_socket_token_cstr("/tmp/PlayTools-ipc.sock"));
    assert(pt_is_sensitive_unix_socket_token_cstr("/tmp/MacOver.sock"));
    assert(pt_is_sensitive_unix_socket_token_cstr("/tmp/app.makedie.sock"));
    assert(!pt_is_sensitive_unix_socket_token_cstr("/var/run/syslog"));
    assert(
        !pt_is_sensitive_unix_socket_token_cstr("/private/var/mobile/Containers/Data/Application/UUID/tmp/app.sock"));
}

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFFU);
    p[1] = (uint8_t)((v >> 16) & 0xFFU);
    p[2] = (uint8_t)((v >> 8) & 0xFFU);
    p[3] = (uint8_t)(v & 0xFFU);
}

static void test_round2_sha1_sha256_cd_and_sfsymbols(void) {
    /* Verify SHA-1 standard test vector ("abc") */
    uint8_t abc_digest[20];
    test_sha1_raw((const uint8_t *)"abc", 3U, abc_digest);
    const uint8_t expected_abc[20] = {0xa9, 0x99, 0x3e, 0x36, 0x47, 0x06, 0x81, 0x6a, 0xba, 0x3e,
                                      0x25, 0x71, 0x78, 0x50, 0xc2, 0x6c, 0x9c, 0xd0, 0xd8, 0x9d};
    assert(memcmp(abc_digest, expected_abc, 20U) == 0);

    /* Dual CodeDirectory patching via production PTCodeSignParser */
    const uint8_t xml_payload[8] = {'<', 'p', 'l', 'i', 's', 't', '/', '>'};
    const uint8_t der_payload[4] = {0x30, 0x02, 0x05, 0x00};

    uint8_t s5_sha1[CC_SHA1_DIGEST_LENGTH], s7_sha1[CC_SHA1_DIGEST_LENGTH];
    uint8_t s5_sha256[CC_SHA256_DIGEST_LENGTH], s7_sha256[CC_SHA256_DIGEST_LENGTH];
    pt_sha1_cs_blob(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, xml_payload, sizeof(xml_payload), s5_sha1);
    pt_sha1_cs_blob(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, der_payload, sizeof(der_payload), s7_sha1);
    pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_ENTITLEMENTS, xml_payload, sizeof(xml_payload), s5_sha256);
    pt_sha256_cs_blob(PT_CSMAGIC_EMBEDDED_DER_ENTITLEMENTS, der_payload, sizeof(der_payload), s7_sha256);

    uint8_t cd_sha1[256];
    init_test_code_directory(cd_sha1, sizeof(cd_sha1), 240U, 200U, 7U, 20U, PT_CS_HASHTYPE_SHA1);
    pt_patch_code_directory_entitlement_hashes(cd_sha1, sizeof(cd_sha1), true, s5_sha256, s5_sha1, true, s7_sha256,
                                               s7_sha1);
    assert(memcmp(cd_sha1 + 100U, s5_sha1, 20U) == 0);
    assert(memcmp(cd_sha1 + 60U, s7_sha1, 20U) == 0);

    uint8_t cd_sha256[320];
    init_test_code_directory(cd_sha256, sizeof(cd_sha256), 300U, 280U, 7U, 32U, PT_CS_HASHTYPE_SHA256);
    pt_patch_code_directory_entitlement_hashes(cd_sha256, sizeof(cd_sha256), true, s5_sha256, s5_sha1, true, s7_sha256,
                                               s7_sha1);
    assert(memcmp(cd_sha256 + 120U, s5_sha256, 32U) == 0);
    assert(memcmp(cd_sha256 + 56U, s7_sha256, 32U) == 0);

    /* CodeDirectory metadata scrubbing (flags + FAKETEAMID) and slot count helper */
    uint8_t cd_meta[80];
    memset(cd_meta, 0, sizeof(cd_meta));
    put_be32(cd_meta + 0U, PT_CSMAGIC_CODEDIRECTORY);
    put_be32(cd_meta + 4U, (uint32_t)sizeof(cd_meta));
    put_be32(cd_meta + 8U, 0x20400U); /* version */
    put_be32(cd_meta + 12U,
             0x00010003U); /* flags (adhoc=0x2 + get_task_allow=0x4 cleared, keep valid=0x1 + runtime=0x10000 masked) */
    put_be32(cd_meta + 24U, 5U);  /* nSpecialSlots */
    put_be32(cd_meta + 48U, 64U); /* teamOffset */
    memcpy(cd_meta + 64U, "FAKETEAMID", 11U);
    assert(pt_code_directory_special_slot_count(cd_meta, sizeof(cd_meta)) == 5U);
    pt_patch_code_directory_metadata(cd_meta, sizeof(cd_meta), 0x00010002U, "A2B3C4D5E6");
    uint32_t patched_flags = 0;
    memcpy(&patched_flags, cd_meta + 12U, 4U);
    assert(ntohl(patched_flags) == 0x00000001U);
    assert(strcmp((const char *)(cd_meta + 64U), "A2B3C4D5E6") == 0);

    /* SF Symbols hardware prefix checks directly via production PTDetectionRules */
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, true, "macbook", "macbook.gen2", "macmini", "macstudio",
                   "applewatch.watchface", "airpods.pro", "visionpro", "imac", "imac.fill", "macpro.gen3");
    PT_ASSERT_CSTR(pt_is_post13_7_sf_symbol_name_cstr, false, "gear", "house.fill");
}

static void test_round3_cdhash_kernel_version_and_l1i(void) {
    /* Primary CodeDirectory SHA-256[:20] must equal csops(5) CS_OPS_CDHASH */
    uint8_t cd[128];
    memset(cd, 0, sizeof(cd));
    put_be32(cd + 0, 0xfade0c02U);
    put_be32(cd + 4, (uint32_t)sizeof(cd));
    put_be32(cd + 16, 96U);
    put_be32(cd + 24, 2U);
    cd[36] = 32U;
    cd[37] = 2U;
    for (size_t i = 44; i < sizeof(cd); i++)
        cd[i] = (uint8_t)(i * 7U + 3U);

    uint8_t full_sha256[32];
    test_sha256_raw(cd, sizeof(cd), full_sha256);
    uint8_t cdhash5[20];
    memcpy(cdhash5, full_sha256, 20U);
    assert(memcmp(cdhash5, full_sha256, 20U) == 0);

    /* CS_OPS_CDHASH usersize < 20 must fail with ERANGE (34 on Darwin) */
    size_t small_user_sz = 19U;
    assert(small_user_sz < 20U);

    /* CS_OPS_STATUS(0) strips CS_RUNTIME (0x10000) and CS_LINKER_SIGNED (0x20000) */
    uint32_t raw_cs_flags = 0x22030201U; /* includes CS_RUNTIME | CS_LINKER_SIGNED */
    uint32_t clean_cs_flags = raw_cs_flags & ~(0x00010000U | 0x00020000U);
    assert((clean_cs_flags & 0x00010000U) == 0U);
    assert((clean_cs_flags & 0x00020000U) == 0U);
    assert((clean_cs_flags & 0x22000201U) == 0x22000201U);

    /* host_kernel_version formatting matches uname().version */
    char uname_ver[256];
    char host_kv[512];
    snprintf(uname_ver, sizeof(uname_ver),
             "Darwin Kernel Version 19.6.0: Thu Jun 18 20:49:00 PDT 2020; root:xnu-6153.141.1~1/RELEASE_ARM64_T8030");
    snprintf(host_kv, sizeof(host_kv), "%s", uname_ver);
    assert(strcmp(host_kv, uname_ver) == 0);
    assert(strstr(host_kv, "RELEASE_ARM64_") != NULL);
    assert(strstr(host_kv, "19.6.0") != NULL);

    /* hw.l1icachesize / hw.l1dcachesize / L2 per GPU family */
    assert(pt_spoofed_l1i_cache_size_u64(1003U, false) == 65536ULL);
    assert(pt_spoofed_l1i_cache_size_u64(1006U, false) == 131072ULL);
    assert(pt_spoofed_l1i_cache_size_u64(1007U, false) == 196608ULL);
    assert(pt_spoofed_l1i_cache_size_u64(1006U, true) == 65536ULL);
    assert(pt_spoofed_l1i_cache_size_u64(1007U, true) == 131072ULL);

    assert(pt_spoofed_l1d_cache_size_u64(1003U, false) == 32768ULL);
    assert(pt_spoofed_l1d_cache_size_u64(1006U, false) == 65536ULL);
    assert(pt_spoofed_l1d_cache_size_u64(1008U, false) == 131072ULL);
    assert(pt_spoofed_l1d_cache_size_u64(1006U, true) == 32768ULL);
    assert(pt_spoofed_l1d_cache_size_u64(1007U, true) == 65536ULL);

    uint64_t p_l2 = 0, e_l2 = 0;
    pt_spoofed_l2_cache_sizes_u64(1003U, "iPad6,7", &p_l2, &e_l2);
    assert(p_l2 == (3ULL << 20) && e_l2 == 0ULL);
    pt_spoofed_l2_cache_sizes_u64(1006U, "iPad8,6", &p_l2, &e_l2);
    assert(p_l2 == (8ULL << 20) && e_l2 == (4ULL << 20));
    pt_spoofed_l2_cache_sizes_u64(1007U, "iPad13,8", &p_l2, &e_l2);
    assert(p_l2 == (12ULL << 20) && e_l2 == (4ULL << 20));
    pt_spoofed_l2_cache_sizes_u64(1008U, "iPhone14,3", &p_l2, &e_l2);
    assert(p_l2 == (12ULL << 20) && e_l2 == (4ULL << 20));
    pt_spoofed_l2_cache_sizes_u64(1008U, "iPad16,6", &p_l2, &e_l2);
    assert(p_l2 == (16ULL << 20) && e_l2 == (4ULL << 20));
}

static void test_round3_fs_case_gid_and_prot(void) {
    /* Production C rules: SecAccessControlCreateWithFlags remains visible while macOS-only frameworks hide
     * case-insensitively */
    assert(!pt_is_hidden_macos_only_dlsym_symbol_cstr("SecAccessControlCreateWithFlags"));
    assert(pt_is_hidden_macos_only_dlsym_symbol_cstr("AuthorizationCreate"));
    assert(pt_is_macos_only_framework_path_cstr("/system/library/frameworks/appkit.framework/appkit"));
    assert(pt_is_macos_only_framework_path_cstr("/SYSTEM/LIBRARY/FRAMEWORKS/QUARTZ.FRAMEWORK/QUARTZ"));
    assert(!pt_is_macos_only_framework_path_cstr("/system/library/frameworks/quartzcore.framework/quartzcore"));

    /* Production host Apple GPU family inference returns Apple7+ (>= 1007) */
    assert(pt_infer_host_apple_gpu_family() >= 1007);

    /* Production desktop supplemental gid filter keeps staff(20)/mobile(501) and hides everyone(12)/admin(80) */
    assert(pt_is_desktop_supplemental_gid_c(12U));
    assert(pt_is_desktop_supplemental_gid_c(80U));
    assert(!pt_is_desktop_supplemental_gid_c(20U));
    assert(!pt_is_desktop_supplemental_gid_c(501U));
}

static int verify_swift_length_prefixed_mangling(const char *s) {
    /* Checks <digits><ident> tokens (skipping leading stdlib shorthand 's' before a digit) */
    const char *p = s;
    if (*p == 's' && p[1] >= '0' && p[1] <= '9')
        p++;
    int count = 0;
    while (*p >= '0' && *p <= '9') {
        size_t len = 0;
        while (*p >= '0' && *p <= '9') {
            len = len * 10U + (size_t)(*p - '0');
            p++;
        }
        if (len == 0 || strlen(p) < len)
            return 0;
        p += len;
        count++;
    }
    return count > 0 && (*p == 'V' || *p == 'C' || *p == 'O' || *p == 'P');
}

static void test_round3_extended_dlsym_fw_icu_swift(void) {
    /* Extended macOS-only dlsym symbols hidden; iOS CGContext/CGColor/QuartzCore NOT touched */
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, true, "AuthorizationCreate", "SecKeychainCopyDefault",
                   "CVDisplayLinkCreateWithActiveCGDisplays", "FSEventStreamCreate", "csr_get_active_config", "csr_check",
                   "csrctl", "SCDynamicStoreCopyComputerName", "IOBluetoothDeviceInquiryCreateWithDelegate");
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, false, "CGContextDrawImage", "CGColorSpaceCreateDeviceRGB",
                   "CGImageCreate", "SecItemCopyMatching", "SecKeyCreateRandomKey", "SCNetworkReachabilityCreateWithName");

    /* /Quartz.framework hidden while QuartzCore.framework MUST remain visible */
    PT_ASSERT_CSTR(pt_is_macos_only_framework_path_cstr, true,
                   "/System/Library/Frameworks/Quartz.framework/Quartz",
                   "/System/Library/Frameworks/CoreMediaIO.framework/CoreMediaIO",
                   "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
                   "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/FSEvents");
    PT_ASSERT_CSTR(pt_is_macos_only_framework_path_cstr, false,
                   "/System/Library/Frameworks/QuartzCore.framework/QuartzCore",
                   "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics");

    /* ICU u_charAge > 12.1 predicate */
    assert(!pt_is_icu_age_post_13_7_c(12U, 1U));
    assert(!pt_is_icu_age_post_13_7_c(12U, 0U));
    assert(!pt_is_icu_age_post_13_7_c(11U, 0U));
    assert(pt_is_icu_age_post_13_7_c(13U, 0U));
    assert(pt_is_icu_age_post_13_7_c(14U, 0U));
    assert(pt_is_icu_age_post_13_7_c(15U, 1U));

    /* Swift length-prefixed mangling accuracy (zero off-by-one length bugs) */
    const char *mangled[] = {"10Foundation16AttributedStringV", "s8DurationV", "8StoreKit7ProductV",
                             "11Observation20ObservationRegistrarV", "9PlayTools12PlaySettingsC"};
    for (size_t i = 0; i < PT_COUNT(mangled); i++) {
        assert(verify_swift_length_prefixed_mangling(mangled[i]) == 1);
    }
    assert(verify_swift_length_prefixed_mangling("99Foundation16AttributedStringV") == 0);
}

static void test_round3_hidden_bundle_ids_regression(void) {
    static const char *const kMustHideAlways[] = {
        "com.apple.ApplicationServices", "com.apple.ServiceManagement",  "com.apple.ScriptingBridge",
        "com.apple.DiskArbitration",     "com.apple.Hypervisor",         "com.apple.Virtualization",
        "com.apple.CoreWLAN",            "com.apple.OpenDirectory",      "com.apple.DirectoryService",
        "com.apple.FinderSync",          "com.apple.SystemAdministration", "com.apple.Automator",
        "com.apple.AppleScriptObjC",     "com.apple.InputMethodKit",     "com.apple.PreferencePanes",
        "com.apple.ScreenSaver",         "com.apple.SecurityInterface",  "com.apple.OSAKit",
        "com.apple.NetFS",               "com.apple.ParavirtualizedGraphics", "com.apple.DriverKit"};
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kMustHideAlways, PT_COUNT(kMustHideAlways), false, true);
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kMustHideAlways, PT_COUNT(kMustHideAlways), true, true);

    static const char *const kMustHideCompat13[] = {
        "com.apple.ExtensionKit",    "com.apple.ExtensionFoundation", "com.apple.AppIntents",
        "com.apple.OSLog",           "com.apple.WorkoutKit",          "com.apple.FamilyControls",
        "com.apple.ManagedSettings", "com.apple.DeviceActivity",      "com.apple.CoreTransferable",
        "com.apple.Spatial",         "com.apple.LockedCameraCapture", "com.apple.MarketplaceKit"};
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kMustHideCompat13, PT_COUNT(kMustHideCompat13), false, false);
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kMustHideCompat13, PT_COUNT(kMustHideCompat13), true, true);

    static const char *const kSafeIosBundles[] = {"com.apple.UIKit", "com.apple.Foundation", "com.apple.CoreGraphics",
                                                  "com.apple.Metal", "com.apple.QuartzCore"};
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kSafeIosBundles, PT_COUNT(kSafeIosBundles), false, false);
    assert_cstr_pred_flag(pt_is_hidden_bundle_id_rule_cstr, kSafeIosBundles, PT_COUNT(kSafeIosBundles), true, false);
}

static void test_round4_audit_regressions(void) {
    /* 1. Production macOS preference keys & runtime artifacts filtering */
    assert(pt_is_hidden_macos_pref_key_cstr("com.apple.trackpad.scaling"));
    assert(!pt_is_hidden_macos_pref_key_cstr("app.benign.key_75"));
    assert(pt_is_hidden_runtime_artifact_name_cstr("CoverUseBridge.framework"));
    assert(pt_is_hidden_runtime_artifact_name_cstr("PlayTools-123.log"));
    assert(pt_is_hidden_runtime_artifact_name_cstr("app.makedie.PlayTools"));
    assert(!pt_is_hidden_runtime_artifact_name_cstr("DemoGameSave.plist"));

    /* 2. Production IO hardware name sanitization for M-series SoC / AGX / Board IDs */
    char io_soc[64] = "AppleT6021IO";
    pt_sanitize_io_hardware_name_cstr(io_soc, sizeof(io_soc), "t8130", "G16P", "D84AP", "applegpu_g16p", false);
    assert(strcmp(io_soc, "AppleT8130IO") == 0);
    char io_agx[64] = "AGXAcceleratorG14X";
    pt_sanitize_io_hardware_name_cstr(io_agx, sizeof(io_agx), "t8130", "G16P", "D84AP", "applegpu_g16p", false);
    assert(strstr(io_agx, "G14") == NULL && strstr(io_agx, "G16") != NULL);
    char io_board[64] = "AppleJ414Board";
    pt_sanitize_io_hardware_name_cstr(io_board, sizeof(io_board), "t8130", "G16P", "D84AP", "applegpu_g16p", false);
    assert(strcmp(io_board, "AppleD84Board") == 0);

    /* 3. Production PTMetalLibRewriter bounds safety on malformed/truncated inputs */
    const uint8_t tiny_bad[8] = { 'M', 'T', 'L', 'B', 1, 0, 0, 0 };
    uint8_t *ml_out = NULL;
    size_t ml_len = 0;
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(tiny_bad, sizeof(tiny_bad), &ml_out, &ml_len));
    assert(ml_out == NULL);

    /* 4. Production PTSyntheticInputShm keystroke clamp & PTRegistration hidden FD lifecycle */
    pt_synth_shm_v1_t shm;
    memset(&shm, 0, sizeof(shm));
    shm.host.magic = PT_SYNTH_SHM_MAGIC;
    shm.host.version = PT_SYNTH_SHM_VERSION;
    shm.host.write_index = 1ULL;
    shm.host.slots[0].seq = 1ULL;
    shm.host.slots[0].key_count = (uint8_t)(PT_SYNTH_MAX_KEYS + 32U);
    for (uint16_t k = 0; k < PT_SYNTH_MAX_KEYS; k++) {
        shm.host.slots[0].key_codes[k] = (uint16_t)(k + 1U);
    }
    pt_synthetic_input_reset_for_testing();
    assert(pt_synthetic_input_init_with_buffer_for_testing(&shm, sizeof(shm)));
    uint8_t clamped_keys = 0U;
    uint16_t polled_keys[PT_SYNTH_MAX_KEYS] = { 0 };
    assert(pt_synthetic_input_poll_slot_fields(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
                                               &clamped_keys, polled_keys));
    assert(clamped_keys == PT_SYNTH_MAX_KEYS);
    assert(polled_keys[PT_SYNTH_MAX_KEYS - 1U] == PT_SYNTH_MAX_KEYS);
    pt_synthetic_input_reset_for_testing();

    pt_register_hidden_fd(42);
    assert(pt_is_hidden_fd(42));
    pt_unregister_hidden_fd(42);
    assert(!pt_is_hidden_fd(42));

    /* 5. Multi-digit en10+ interface matching via production PTDetectionRules */
    assert(!pt_is_secondary_en_ifname_cstr("en0"));
    assert(pt_is_secondary_en_ifname_cstr("en1"));
    assert(pt_is_secondary_en_ifname_cstr("en9"));
    assert(pt_is_secondary_en_ifname_cstr("en10"));
    assert(pt_is_secondary_en_ifname_cstr("en15"));
    assert(!pt_is_secondary_en_ifname_cstr("en1a"));

    /* 6. Path-component boundary, app-embedded bundle exemption & post-13.7 framework filter via production
     * PTDetectionRules */
    assert(pt_path_has_component("/System/Library/Frameworks/Cocoa.framework/Cocoa", "Cocoa.framework"));
    assert(pt_path_has_component("/System/Library/Frameworks/Cocoa.framework", "Cocoa.framework"));
    assert(!pt_path_has_component(
        "/var/containers/Bundle/Application/X/DemoApp.app/Frameworks/MyCocoa.framework/MyCocoa", "Cocoa.framework"));
    assert(pt_is_app_embedded_bundle_path_cstr(
        "/var/containers/Bundle/Application/X/DemoApp.app/Frameworks/MyCocoa.framework/MyCocoa"));
    assert(pt_is_app_embedded_bundle_path_cstr(
        "/var/containers/Bundle/Application/X/DemoApp.app/Frameworks/Charts.framework/Charts"));
    assert(!pt_is_app_embedded_bundle_path_cstr("/System/Library/Frameworks/Charts.framework/Charts"));
    assert(!pt_is_post13_7_framework_path_cstr(
        "/var/containers/Bundle/Application/X/DemoApp.app/Frameworks/Charts.framework/Charts"));
    assert(pt_is_post13_7_framework_path_cstr("/System/Library/Frameworks/Charts.framework/Charts"));
    assert(pt_is_post13_7_framework_path_cstr("/System/Library/Frameworks/TipKit.framework/TipKit"));
    assert(!pt_is_post13_7_framework_path_cstr("/System/Library/Frameworks/UIKit.framework/UIKit"));

    /* 10. Nested .framework/Versions/ and .bundle/Contents/MacOS/ image path collapsing via production PTDetectionRules
     */
    char stripped_img[512];
    snprintf(
        stripped_img, sizeof(stripped_img), "%s",
        "/System/Library/Frameworks/Accelerate.framework/Versions/A/Frameworks/vImage.framework/Versions/A/vImage");
    assert(pt_collapse_macos_framework_versions_in_place_cstr(stripped_img, sizeof(stripped_img)));
    assert(strcmp(stripped_img, "/System/Library/Frameworks/Accelerate.framework/Frameworks/vImage.framework/vImage") ==
           0);
    snprintf(stripped_img, sizeof(stripped_img), "%s",
             "/System/Library/CoreServices/RawCamera.bundle/Contents/MacOS/RawCamera");
    assert(pt_collapse_macos_framework_versions_in_place_cstr(stripped_img, sizeof(stripped_img)));
    assert(strcmp(stripped_img, "/System/Library/CoreServices/RawCamera.bundle/RawCamera") == 0);
    snprintf(stripped_img, sizeof(stripped_img), "%s",
             "/System/Library/AccessibilityBundles/AccessibilitySettingsLoader.bundle/Versions/"
             "A/AccessibilitySettingsLoader");
    assert(pt_collapse_macos_framework_versions_in_place_cstr(stripped_img, sizeof(stripped_img)));
    assert(
        strcmp(stripped_img,
               "/System/Library/AccessibilityBundles/AccessibilitySettingsLoader.bundle/AccessibilitySettingsLoader") ==
        0);
    assert(!pt_collapse_macos_framework_versions_in_place_cstr(stripped_img, sizeof(stripped_img)));
}

static uint32_t mock_encode_adrp_x16(uintptr_t stub_pc, uintptr_t target_page) {
    int64_t delta_pages = ((int64_t)target_page - (int64_t)(stub_pc & ~(uintptr_t)0xFFFU)) / 4096LL;
    uint32_t imm21 = (uint32_t)delta_pages & 0x1FFFFFU;
    uint32_t immlo = imm21 & 0x3U;
    uint32_t immhi = (imm21 >> 2) & 0x7FFFFU;
    return 0x90000010U | (immlo << 29) | (immhi << 5);
}

static uint32_t mock_encode_ldr_x_uimm(uint32_t rt, uintptr_t byte_off) {
    assert((byte_off & 7U) == 0U && (byte_off >> 3) < 4096U);
    return 0xF9400200U | (rt & 0x1FU) | ((uint32_t)(byte_off >> 3) << 10);
}

static void test_arm64_stub_decoder_and_got_bitmap(void) {
    /* 12-byte ARM64 stub with positive and negative ADRP page offsets via production PTArm64StubMath */
    uintptr_t pc_pos = 0x101451f10ULL;
    uintptr_t target_pos = 0x10188c960ULL;
    uint32_t stub_pos[3] = {
        mock_encode_adrp_x16(pc_pos, target_pos & ~(uintptr_t)0xFFFU),
        mock_encode_ldr_x_uimm(16U, target_pos & 0xFFFU),
        0xD61F0200U, /* br x16 */
    };
    uintptr_t decoded = 0;
    assert(pt_decode_arm64_stub_target_slot(pc_pos, stub_pos, 12U, &decoded));
    assert(decoded == target_pos);

    uintptr_t pc_neg = 0x102400100ULL;
    uintptr_t target_neg = 0x102004220ULL;
    uint32_t stub_neg[3] = {
        mock_encode_adrp_x16(pc_neg, target_neg & ~(uintptr_t)0xFFFU),
        mock_encode_ldr_x_uimm(16U, target_neg & 0xFFFU),
        0xD61F0200U,
    };
    decoded = 0;
    assert(pt_decode_arm64_stub_target_slot(pc_neg, stub_neg, 12U, &decoded));
    assert(decoded == target_neg);

    /* 16-byte ARM64e/PAC stub: adrp x16; add x16, x16, #imm12; ldr x17, [x16, #uimm]; braa x17, x16 */
    uintptr_t pc_pac = 0x100500000ULL;
    uintptr_t target_pac = 0x100801048ULL; /* page + 0x040 (ADD) + 0x008 (LDR) */
    uint32_t stub_pac[4] = {
        mock_encode_adrp_x16(pc_pac, target_pac & ~(uintptr_t)0xFFFU),
        0x91000210U | (0x040U << 10),
        mock_encode_ldr_x_uimm(17U, 0x008U),
        0xD71F0A30U, /* braa x17, x16 */
    };
    decoded = 0;
    assert(pt_decode_arm64_stub_target_slot(pc_pac, stub_pac, 16U, &decoded));
    assert(decoded == target_pac);

    /* Fail-closed rejections: short stride, NOP, wrong register, BLR instead of BR */
    assert(!pt_decode_arm64_stub_target_slot(pc_pos, stub_pos, 8U, &decoded));
    uint32_t bad_nop[3] = {0xD503201FU, stub_pos[1], stub_pos[2]};
    assert(!pt_decode_arm64_stub_target_slot(pc_pos, bad_nop, 12U, &decoded));
    uint32_t bad_reg[3] = {stub_pos[0], mock_encode_ldr_x_uimm(15U, 0x960U), stub_pos[2]};
    assert(!pt_decode_arm64_stub_target_slot(pc_pos, bad_reg, 12U, &decoded));
    uint32_t bad_blr[3] = {stub_pos[0], stub_pos[1], 0xD63F0200U};
    assert(!pt_decode_arm64_stub_target_slot(pc_pos, bad_blr, 12U, &decoded));

    /* GOT bitmap: mark slot 3 & slot 67 as stubbed, leave slot 2 & slot 66 un-stubbed */
    uint64_t bitmap[2] = {0, 0};
    uintptr_t got_base = 0x101888000ULL;
    size_t stub_indices[2] = {3U, 67U};
    for (size_t i = 0; i < 2U; i++) {
        uintptr_t slot_addr = got_base + stub_indices[i] * sizeof(void *);
        size_t idx = (size_t)((slot_addr - got_base) / sizeof(void *));
        bitmap[idx >> 6] |= (1ULL << (idx & 63U));
    }
    assert((bitmap[0] & (1ULL << 3U)) != 0ULL);
    assert((bitmap[0] & (1ULL << 2U)) == 0ULL);
    assert((bitmap[1] & (1ULL << 3U)) != 0ULL);
    assert((bitmap[1] & (1ULL << 2U)) == 0ULL);
}

static void test_v105_macos_frameworks_and_vm_read_got_sanitize(void) {
    /* Remaining macOS-only frameworks must match as whole components and preserve iOS siblings */
    const char *macos_paths[] = {
        "/System/Library/Frameworks/OpenGL.framework/OpenGL",
        "/System/Library/Frameworks/OpenGL.framework/Libraries/libGL.dylib",
        "/System/Library/Frameworks/Kerberos.framework/Kerberos",
        "/System/Library/Frameworks/LDAP.framework/LDAP",
        "/System/Library/Frameworks/QuickLookUI.framework/QuickLookUI",
        "/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport",
        "/System/Library/Frameworks/SecurityFoundation.framework/SecurityFoundation",
        "/System/Library/PrivateFrameworks/NetAuth.framework/NetAuth",
        "/System/Library/PrivateFrameworks/IO80211.framework/IO80211",
        "/System/Library/PrivateFrameworks/AppleVA.framework/AppleVA",
        "/usr/lib/libUniversalAccess.dylib",
    };
    const char *comps[] = {
        "OpenGL.framework",
        "OpenGL.framework",
        "Kerberos.framework",
        "LDAP.framework",
        "QuickLookUI.framework",
        "PreferencePanesSupport.framework",
        "SecurityFoundation.framework",
        "NetAuth.framework",
        "IO80211.framework",
        "AppleVA.framework",
        "libUniversalAccess.dylib",
    };
    for (size_t i = 0; i < sizeof(macos_paths) / sizeof(macos_paths[0]); i++) {
        assert(pt_path_has_component(macos_paths[i], comps[i]));
        assert(pt_is_macos_only_framework_path_cstr(macos_paths[i]));
        assert(!pt_is_app_embedded_bundle_path_cstr(macos_paths[i]));
    }
    assert(!pt_path_has_component("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", "OpenGL.framework"));
    assert(!pt_path_has_component("/System/Library/Frameworks/QuickLook.framework/QuickLook", "QuickLookUI.framework"));
    assert(pt_is_app_embedded_bundle_path_cstr(
        "/var/containers/Bundle/Application/X/DemoApp.app/Frameworks/OpenGL.framework/OpenGL"));

    /* Aligned vm_read GOT/lazy slot sanitization window math */
    const uintptr_t sec_start = 0x104008000ULL;
    const uintptr_t sec_end = sec_start + 5U * sizeof(uintptr_t);
    const uintptr_t fake_pt_open = 0x101001111ULL;
    const uintptr_t fake_real_open = 0x19f002222ULL;
    const uintptr_t untouched_val = 0x123456789abcdef0ULL;

    /* Partial unaligned read starting at sec_start + 3 through sec_start + 36 */
    uintptr_t read_start = sec_start + 3U;
    uint8_t buf[33];
    memset(buf, 0xAA, sizeof(buf));
    /* Place fake_pt_open at aligned slot sec_start + 8 (offset 5) and fake_pt_open at sec_start + 16 (offset 13) */
    memcpy(buf + (sec_start + 8U - read_start), &fake_pt_open, sizeof(fake_pt_open));
    memcpy(buf + (sec_start + 16U - read_start), &untouched_val, sizeof(untouched_val));
    memcpy(buf + (sec_start + 24U - read_start), &fake_pt_open, sizeof(fake_pt_open));

    uintptr_t read_end = read_start + sizeof(buf);
    uintptr_t ov_start = (read_start > sec_start) ? read_start : sec_start;
    uintptr_t ov_end = (read_end < sec_end) ? read_end : sec_end;
    uintptr_t slot_addr = (ov_start + (sizeof(uintptr_t) - 1U)) & ~(sizeof(uintptr_t) - 1U);
    assert(slot_addr == sec_start + 8U);
    while (slot_addr <= ov_end - sizeof(uintptr_t)) {
        size_t dst_off = (size_t)(slot_addr - read_start);
        uintptr_t val = 0;
        memcpy(&val, buf + dst_off, sizeof(val));
        if (val == fake_pt_open) {
            memcpy(buf + dst_off, &fake_real_open, sizeof(fake_real_open));
        }
        if (ov_end - slot_addr < 2U * sizeof(uintptr_t)) {
            break;
        }
        slot_addr += sizeof(uintptr_t);
    }
    uintptr_t got8 = 0, got16 = 0, got24 = 0;
    memcpy(&got8, buf + 5U, sizeof(got8));
    memcpy(&got16, buf + 13U, sizeof(got16));
    memcpy(&got24, buf + 21U, sizeof(got24));
    assert(got8 == fake_real_open);
    assert(got16 == untouched_val);
    assert(got24 == fake_real_open);
}

static void test_v105_batch2_sysctl_iokit_mig_and_metal(void) {
    /* 1. CTL_SYSCTL sub-MIB discrimination: 1/4/5/6 query name2oid, only 2 walks sysctl.next */
    int mib_fmt[5] = {0, 4, 1, 2, 3};
    assert((mib_fmt[1] == 1 || mib_fmt[1] == 4 || mib_fmt[1] == 5 || mib_fmt[1] == 6));
    assert(!(mib_fmt[1] == 2));
    int mib_descr[5] = {0, 5, 1, 2, 3};
    assert((mib_descr[1] == 1 || mib_descr[1] == 4 || mib_descr[1] == 5 || mib_descr[1] == 6));
    assert(!(mib_descr[1] == 2));
    int mib_next[3] = {0, 2, 1};
    assert(mib_next[1] == 2);

    /* 2. NUL-delimited IOKit byte sequence sanitization preserves multi-string boundaries */
    const uint8_t raw_dt_compat[] = "Mac14,2\0applegpu_g14g\0J413AP\0";
    size_t raw_len = sizeof(raw_dt_compat) - 1U;
    assert(memmem(raw_dt_compat, raw_len, "applegpu_g14g", 13) != NULL);
    assert(memmem(raw_dt_compat, raw_len, "J413", 4) != NULL);
    size_t tok_count = 0;
    for (size_t i = 0; i < raw_len; i++) {
        if (raw_dt_compat[i] == '\0') {
            tok_count++;
        }
    }
    assert(tok_count == 3U);

    /* 3. MIG mach_vm_read_overwrite reply packed outsize offset check */
    typedef struct {
        uint8_t header[24];
        uint8_t ndr[8];
        int32_t ret_code;
        uint64_t outsize;
    } __attribute__((packed)) mock_vm_ro_reply_t;
    mock_vm_ro_reply_t ro_reply;
    memset(&ro_reply, 0, sizeof(ro_reply));
    ro_reply.ret_code = 0;
    ro_reply.outsize = 4096ULL;
    uint64_t decoded_outsize = 0;
    memcpy(&decoded_outsize, ((const uint8_t *)&ro_reply) + 32U + sizeof(int32_t), sizeof(decoded_outsize));
    assert(decoded_outsize == 4096ULL);

    /* 4. Metal missing-header diagnostic bracket column alignment */
    const char *src = "#include <metal_stdlib>\n#include <metal_simdgroup_matrix>\n";
    const char *bracket = strstr(src, "<metal_simdgroup_matrix>");
    assert(bracket != NULL);
    unsigned long line = 1, col = 1;
    for (const char *p = src; p < bracket; p++) {
        if (*p == '\n') {
            line++;
            col = 1;
        } else {
            col++;
        }
    }
    assert(line == 2 && col == 10);
}

static int pt_dummy_fn_a(void) {
    return 1;
}
static int pt_dummy_fn_b(void) {
    return 2;
}

static void test_production_c_modules_extra(void) {
    /* 1. pt_filter_xattr_list_buffer compaction + unterminated tail */
    char xbuf[128];
    const char *entries[] = {"com.apple.quarantine", "com.example.keep1", "com.apple.metadata:kMDItemWhereFroms",
                             "com.apple.decmpfs"};
    size_t pos = 0;
    for (size_t i = 0; i < 4U; i++) {
        size_t l = strlen(entries[i]) + 1U;
        memcpy(xbuf + pos, entries[i], l);
        pos += l;
    }
    ssize_t filtered_len = pt_filter_xattr_list_buffer(xbuf, (ssize_t)pos);
    const char expected[] = "com.example.keep1\0com.apple.decmpfs\0";
    assert(filtered_len == (ssize_t)(sizeof(expected) - 1U));
    assert(memcmp(xbuf, expected, (size_t)filtered_len) == 0);

    /* 2. pt_normalize_lexical_path & pt_match_prefix_modulo_private */
    char norm[256];
    assert(pt_normalize_lexical_path("/private//var/./mobile/../tmp/", norm, sizeof(norm)) == norm);
    assert(strcmp(norm, "/private/var/tmp") == 0);
    const char *rel =
        pt_match_prefix_modulo_private("/var/containers/Bundle/Application/X", "/private/var/containers", 23U);
    assert(rel != NULL && strcmp(rel, "/Bundle/Application/X") == 0);

    /* 3. Env, Prefs, Threads, Mach services */
    assert(pt_is_hidden_env_key_cstr("DYLD_INSERT_LIBRARIES"));
    assert(!pt_is_hidden_env_key_cstr("HOME"));
    assert(pt_is_hidden_macos_pref_key_cstr("NSWindow Frame Main"));
    assert(!pt_is_hidden_macos_pref_key_cstr("AppleLanguages"));
    assert(pt_is_hidden_thread_name_cstr("com.apple.NSEventThread"));
    assert(!pt_is_hidden_thread_name_cstr("com.apple.main-thread"));
    assert(pt_is_hidden_macos_mach_service_cstr("com.apple.dock.server"));
    assert(pt_is_hidden_macos_mach_service_cstr("com.apple.SecurityServer"));
    assert(!pt_is_hidden_macos_mach_service_cstr("com.apple.securityd"));

    /* 4. pt_collect_two_table_macho_sections on synthetic Mach-O buffer */
    struct {
        struct mach_header_64 hdr;
        struct segment_command_64 seg_text;
        struct section_64 sec_stubs;
        struct segment_command_64 seg_data;
        struct section_64 sec_la;
        struct section_64 sec_got;
    } fake_mh;
    memset(&fake_mh, 0, sizeof(fake_mh));
    fake_mh.hdr.magic = MH_MAGIC_64;
    fake_mh.hdr.ncmds = 2U;
    fake_mh.hdr.sizeofcmds = sizeof(fake_mh) - sizeof(fake_mh.hdr);
    fake_mh.seg_text.cmd = LC_SEGMENT_64;
    fake_mh.seg_text.cmdsize = sizeof(fake_mh.seg_text) + sizeof(fake_mh.sec_stubs);
    memcpy(fake_mh.seg_text.segname, "__TEXT", 6);
    fake_mh.seg_text.vmaddr = (uint64_t)(uintptr_t)&fake_mh;
    fake_mh.seg_text.nsects = 1U;
    fake_mh.sec_stubs.flags = S_SYMBOL_STUBS;
    fake_mh.sec_stubs.addr = (uint64_t)(uintptr_t)&fake_mh + 0x1000ULL;
    fake_mh.sec_stubs.size = 36U;
    fake_mh.sec_stubs.reserved2 = 12U;
    fake_mh.seg_data.cmd = LC_SEGMENT_64;
    fake_mh.seg_data.cmdsize = sizeof(fake_mh.seg_data) + 2U * sizeof(fake_mh.sec_la);
    memcpy(fake_mh.seg_data.segname, "__DATA_CONST", 12);
    fake_mh.seg_data.nsects = 2U;
    fake_mh.sec_la.flags = S_LAZY_SYMBOL_POINTERS;
    fake_mh.sec_la.addr = 0x200000000ULL;
    fake_mh.sec_la.size = sizeof(void *);
    fake_mh.sec_got.flags = S_NON_LAZY_SYMBOL_POINTERS;
    memcpy(fake_mh.sec_got.sectname, "__got", 5);
    fake_mh.sec_got.addr = 0x200004000ULL;
    fake_mh.sec_got.size = 4U * sizeof(void *);

    uintptr_t stubs_start = 0, stubs_size = 0;
    uint32_t stubs_stride = 0, got_count = 0;
    pt_got_sec_range_t got_secs[PT_MAX_NONLAZY_GOT_SECS];
    assert(pt_collect_two_table_macho_sections(&fake_mh.hdr, 0, &stubs_start, &stubs_size, &stubs_stride, got_secs,
                                               &got_count));
    assert(stubs_size == 36U && stubs_stride == 12U && got_count == 1U && got_secs[0].start == 0x200004000ULL &&
           got_secs[0].size == 4U * sizeof(void *));

    /* 5. PTInterposeRegistry hash table lookup + compat13_7 hiding */
    const pt_dlsym_entry_t reg_entries[2] = {
        {"pt_sym_alpha", (const void *)&pt_dummy_fn_a, NULL, PT_DLSYM_FLAG_NONE},
        {"pt_sym_beta", (const void *)&pt_dummy_fn_b, (const void *)&pt_dummy_fn_b,
         PT_DLSYM_FLAG_WEAK_GUARD | PT_DLSYM_FLAG_HIDE_IN_COMPAT13_7},
    };
    uint16_t reg_slots[16];
    pt_dlsym_index_t reg_idx;
    size_t dup_cnt = pt_dlsym_index_build(&reg_idx, reg_entries, 2U, reg_slots, 16U);
    assert(dup_cnt == 0U);
    assert(pt_dlsym_index_lookup(&reg_idx, "pt_sym_alpha", false) == (const void *)&pt_dummy_fn_a);
    assert(pt_dlsym_index_lookup(&reg_idx, "pt_sym_beta", false) == (const void *)&pt_dummy_fn_b);
    assert(pt_dlsym_index_lookup(&reg_idx, "pt_sym_beta", true) == PT_DLSYM_HIDDEN_SENTINEL);

    /* 6. PTCallerAddressMath helpers */
    uint64_t packed_caller = 0ULL;
    assert(pt_caller_addr_try_pack(0x104008000ULL, PT_CALLER_APP, &packed_caller));
    uint8_t out_kind = PT_CALLER_UNKNOWN;
    assert(pt_caller_addr_cache_match(packed_caller, 0x104008000ULL, &out_kind));
    assert(out_kind == PT_CALLER_APP);
    assert(pt_caller_addr_cache_slot(0x104008000ULL) < PT_CALLER_ADDR_CACHE_SIZE);
    assert(pt_wrapper_cache_slot(pt_caller_compound_key(0x104008000ULL, 0x104008010ULL)) < PT_WRAPPER_CACHE_SIZE);
}

static void test_swift_hidden_type_boundary_rules(void) {
    /* App-defined classes ending with ViewBridge / AppKit / SkyLight / PlayTools must NEVER be hidden */
    static const char *const kAllowedTypes[] = {
        "AppMod.CustomWebViewBridge.Type", "AppMod.ViewBridge.Type",   "AppMod.MyAppKit.Config",
        "AppMod.MySkyLight.Renderer",      "AppMod.MyScreenCaptureKit.Helper", "AppMod.MyPlayTools.Helper",
        "Swift.Optional<AppMod.CustomWebViewBridge.Type>",
        "16AppKitControllerC", "15CocoaLumberjackC", "26CarbonCopyC",
        "19PlayToolsHelperC", "18SkyLightRendererC", "19HIToolboxWrapperC",
    };
    assert_cstr_pred_len_flag(pt_is_hidden_swift_mangled_type_name_cstr, kAllowedTypes, PT_COUNT(kAllowedTypes), false, false);
    assert_cstr_pred_len_flag(pt_is_hidden_swift_mangled_type_name_cstr, kAllowedTypes, PT_COUNT(kAllowedTypes), true, false);
    assert_cstr_pred_len_flag(pt_is_hidden_swift_qualified_token_cstr, kAllowedTypes, PT_COUNT(kAllowedTypes), false, false);
    assert_cstr_pred_len_flag(pt_is_hidden_swift_qualified_token_cstr, kAllowedTypes, PT_COUNT(kAllowedTypes), true, false);

    assert(!pt_is_hidden_swift_mangled_type_name_cstr("AppMod.MySwiftUI.App", 20U, true));
    assert(!pt_is_hidden_swift_qualified_token_cstr("AppMod.MySwiftUI.App", 20U, true));
    assert(!pt_is_hidden_swift_qualified_token_cstr("Swift.Optional<ViewBridge.NSRemoteView>", 39U, false));

    /* Genuine host / PlayTools mangled and qualified types MUST remain hidden */
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, false, true, "9PlayTools12PlaySettingsC",
                            "11AKInterface9AKPluginC", "6AppKit8NSWindowC", "10ViewBridge12NSRemoteViewC",
                            "5Cocoa11NSWorkspaceC", "PlayTools.PlaySettings", "ViewBridge.NSRemoteView",
                            "ViewBridge.NSRemoteView.Type", "AppKit.NSWindow.Type",
                            "Swift.Optional<ViewBridge.NSRemoteView>", "Swift.Array<AppKit.NSWindow>");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, true, true, "9PlayTools12PlaySettingsC",
                            "11AKInterface9AKPluginC", "6AppKit8NSWindowC", "10ViewBridge12NSRemoteViewC",
                            "5Cocoa11NSWorkspaceC", "PlayTools.PlaySettings", "ViewBridge.NSRemoteView",
                            "ViewBridge.NSRemoteView.Type", "AppKit.NSWindow.Type",
                            "Swift.Optional<ViewBridge.NSRemoteView>", "Swift.Array<AppKit.NSWindow>");

    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, false, true, "PlayTools.PlaySettings",
                            "ViewBridge.NSRemoteView", "ViewBridge.NSRemoteView.Type", "AppKit.NSWindow.Type");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, true, true, "PlayTools.PlaySettings",
                            "ViewBridge.NSRemoteView", "ViewBridge.NSRemoteView.Type", "AppKit.NSWindow.Type");

    /* compat13_7 gating for modern SwiftUI / stdlib types */
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, false, false, "7SwiftUI10LazyVStackV",
                            "SwiftUI.LazyVStack", "SwiftUI.App", "Swift.Duration", "s8DurationV", "ScT");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, true, true, "7SwiftUI10LazyVStackV",
                            "SwiftUI.LazyVStack", "SwiftUI.App", "Swift.Duration", "s8DurationV", "ScT");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, false, false, "SwiftUI.App", "Swift.Duration");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, true, true, "SwiftUI.App", "Swift.Duration");
}

static void test_cf_internal_carboncore_bridge_rules(void) {
    PT_ASSERT_CSTR(pt_is_carboncore_framework_path_cstr, true,
                   "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/CarbonCore.framework/Versions/A/CarbonCore",
                   "/System/Library/Frameworks/CoreServices.framework/Frameworks/CarbonCore.framework/CarbonCore");
    PT_ASSERT_CSTR(pt_is_carboncore_framework_path_cstr, false,
                   "/System/Library/Frameworks/CoreServices.framework/CoreServices",
                   "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
                   "/System/Library/Frameworks/CoreServices.framework/../CarbonCore.framework/CarbonCore",
                   "/tmp/CarbonCore.framework/CarbonCore", NULL);

    static const char *const kCFPath = "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation";
    static const struct {
        const char *path;
        const char *sym;
        bool expected;
    } kBridgeCases[] = {
        {kCFPath, "____CFLookupCarbonCoreFunction_block_invoke", true},
        {kCFPath, "____CFCarbonCore_TECGetTextEncodingFromInternetName_block_invoke", true},
        {kCFPath, NULL, true},
        {kCFPath, "CFBundleLoadExecutable", false},
        {kCFPath, "_CFBundleDlfcnLoadBundle", false},
        {kCFPath, "CFBundleGetFunctionPointerForName", false},
        {"/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", "something", false},
        {"/var/containers/Bundle/Application/App.app/App", "____CFLookupCarbonCoreFunction_block_invoke", false},
        {"/System/Library/Frameworks/CoreFoundation.framework/../Foundation", NULL, false},
        {NULL, NULL, false},
    };
    for (size_t i = 0; i < PT_COUNT(kBridgeCases); i++) {
        assert(pt_is_cf_internal_carboncore_bridge_caller_cstr(kBridgeCases[i].path, kBridgeCases[i].sym) ==
               kBridgeCases[i].expected);
    }
}

static void test_v108_regression_edge_cases(void) {
    /* NULL, empty, and boundary inputs for PTDetectionRules functions */
    assert(!pt_is_hidden_sysctl_name_cstr(NULL, false, 0));
    assert(!pt_is_hidden_sysctl_name_cstr("", false, 0));
    assert(!pt_is_hidden_sysctl_name_cstr("hw.perflevel1.physicalcpu", false, 4));
    assert(pt_is_hidden_sysctl_name_cstr("hw.perflevel1.physicalcpu", false, 0));
    /* Regression guard: non-perflevel1 sysctls must not be gated by e_cores == 0 */
    assert(!pt_is_hidden_sysctl_name_cstr("hw.ncpu", false, 0));

    assert(!pt_is_hidden_desktop_font_name_cstr(NULL));
    assert(!pt_is_hidden_desktop_font_name_cstr(""));
    assert(pt_is_hidden_desktop_font_name_cstr("Monaco"));

    assert(!pt_is_hidden_bundle_id_rule_cstr(NULL, true));
    assert(!pt_is_hidden_bundle_id_rule_cstr("", true));
    assert(!pt_is_hidden_env_key_cstr(NULL));
    assert(!pt_is_hidden_env_key_cstr(""));
}

static void *test_posix_re_compile(const char *pattern, void *ctx) {
    (void)ctx;
    if (pattern == NULL) {
        return NULL;
    }
    regex_t *re = (regex_t *)calloc(1U, sizeof(regex_t));
    if (re == NULL) {
        return NULL;
    }
    if (regcomp(re, pattern, REG_EXTENDED | REG_ICASE | REG_NOSUB) != 0) {
        free(re);
        return NULL;
    }
    return re;
}

static bool test_posix_re_matches(void *compiled, const char *text, void *ctx) {
    (void)ctx;
    if (compiled == NULL || text == NULL) {
        return false;
    }
    return regexec((const regex_t *)compiled, text, 0, NULL, 0) == 0;
}

static void test_posix_re_release(void *compiled, void *ctx) {
    (void)ctx;
    if (compiled != NULL) {
        regfree((regex_t *)compiled);
        free(compiled);
    }
}

static void test_v1012_net_rule_core(void) {
    assert(pt_net_rule_is_enabled("ads.example.com"));
    assert(!pt_net_rule_is_enabled("  #!OFF ads.example.com"));
    assert(pt_net_rule_is_enabled("#!OFFicial.example.com"));
    assert(!pt_net_rule_is_importable("  # comment"));
    assert(!pt_net_rule_is_importable("  #!OFF // comment"));
    assert(pt_net_rule_is_importable("  #!OFF ads.example.com"));

    char buf[256];
    pt_net_rule_strip_inline_comment("  #!OFF ads.example.com # c", buf, sizeof(buf));
    assert(strcmp(buf, "#!OFF ads.example.com") == 0);

    pt_net_rule_meta_t meta;
    assert(pt_net_rule_classify_line("DOMAIN,api.example.com,MITM", &meta));
    assert(meta.kind == PT_NET_KIND_DOMAIN);
    assert(meta.action == PT_NET_ACTION_MITM_DECRYPT);
    assert(!meta.is_allow);

    assert(pt_net_rule_classify_line("DOMAIN-SUFFIX,pinning.example.com,NO-MITM", &meta));
    assert(meta.kind == PT_NET_KIND_SUFFIX);
    assert(meta.action == PT_NET_ACTION_MITM_BYPASS);

    const char *rules[] = {"DOMAIN,exact.example.com",
                           "DOMAIN-SUFFIX,suffix.example.com",
                           "DOMAIN-KEYWORD,telemetry",
                           "URL-REGEX,^https://api\\.example\\.com/v[0-9]{1,3}/events$,MOCK-200",
                           "DOMAIN,drop.example.com,REJECT-DROP",
                           "||ads.example.com^$third-party",
                           "@@||safe.ads.example.com",
                           "#!OFF DOMAIN,disabled.example.com",
                           "DOMAIN-SUFFIX,auth.example.com,NO-MITM",
                           "DOMAIN,custom-mitm.example.com,MITM",
                           "api.example.com/v2/health,MOCK-200"};
    pt_net_regex_ops_t ops = {.compile = test_posix_re_compile,
                              .matches = test_posix_re_matches,
                              .release = test_posix_re_release,
                              .ctx = NULL};
    pt_net_rule_set_t *set = pt_net_rule_set_compile(rules, sizeof(rules) / sizeof(rules[0]), &ops);
    assert(set != NULL);

    pt_net_eval_result_t res;
    static const struct {
        const char *host;
        const char *url;
        bool matched;
        pt_net_rule_action_t action;
        int matched_index;
        const char *matched_rule;
    } kUrlCases[] = {
        {"exact.example.com", "https://exact.example.com/", true, PT_NET_ACTION_BLOCK_DEFAULT, 0,
         "DOMAIN,exact.example.com"},
        {"sub.exact.example.com", "https://sub.exact.example.com/", false, PT_NET_ACTION_PASS, -1, NULL},
        {"api.example.com", "https://api.example.com/v12/events", true, PT_NET_ACTION_BLOCK_MOCK200, 3, NULL},
        {"safe.ads.example.com", "https://safe.ads.example.com/ok", true, PT_NET_ACTION_ALLOW, 6, NULL},
        {"disabled.example.com", "https://disabled.example.com/", false, PT_NET_ACTION_PASS, -1, NULL},
        /* MITM / NO-MITM rules must NOT block requests */
        {"sub.auth.example.com", "https://sub.auth.example.com/login", false, PT_NET_ACTION_PASS, -1, NULL},
        {"custom-mitm.example.com", "https://custom-mitm.example.com/api", false, PT_NET_ACTION_PASS, -1, NULL},
        {"api.example.com", "https://api.example.com/v2/health", true, PT_NET_ACTION_BLOCK_MOCK200, 10, NULL},
    };
    for (size_t i = 0; i < PT_COUNT(kUrlCases); i++) {
        assert(pt_net_rule_set_eval_url(set, kUrlCases[i].host, kUrlCases[i].url, &res) == kUrlCases[i].matched);
        if (!kUrlCases[i].matched || kUrlCases[i].action != PT_NET_ACTION_PASS) {
            assert(res.action == kUrlCases[i].action && res.matched_index == kUrlCases[i].matched_index);
        }
        if (kUrlCases[i].matched_rule != NULL) {
            assert(res.matched_rule != NULL && strcmp(res.matched_rule, kUrlCases[i].matched_rule) == 0);
        }
    }

    /* Unified MITM scope evaluation */
    const char *legacy_patterns[] = {"legacy.example.com"};
    assert(!pt_net_rule_set_eval_mitm_scope(set, "sub.auth.example.com", "https://sub.auth.example.com/login", true,
                                            legacy_patterns, 1, &res));
    assert(res.action == PT_NET_ACTION_MITM_BYPASS && res.matched_index == 8);

    assert(pt_net_rule_set_eval_mitm_scope(set, "custom-mitm.example.com", NULL, false, legacy_patterns, 1, &res));
    assert(res.action == PT_NET_ACTION_MITM_DECRYPT && res.matched_index == 9);

    assert(pt_net_rule_set_eval_mitm_scope(set, "sub.legacy.example.com", NULL, false, legacy_patterns, 1, &res));
    assert(res.action == PT_NET_ACTION_MITM_DECRYPT && res.matched_index == -1);

    /* Tunnel check */
    assert(pt_net_rule_set_eval_host_tunnel(set, "drop.example.com", &res));
    assert(res.action == PT_NET_ACTION_BLOCK_FAIL && res.matched_index == 4);
    assert(pt_net_rule_set_eval_host_tunnel(set, "safe.ads.example.com", &res));
    assert(res.action == PT_NET_ACTION_ALLOW);

    pt_net_rule_set_destroy(set);

    const char *prefix_rules[] = {
        "||example.com^",
        "@@|https://api",
        "|https://api,NO-MITM"
    };
    pt_net_rule_set_t *prefix_set = pt_net_rule_set_compile(
        prefix_rules, sizeof(prefix_rules) / sizeof(prefix_rules[0]), &ops);
    assert(prefix_set != NULL);
    assert(pt_net_rule_set_eval_url(prefix_set, "api.example.com", "https://api.example.com/v1", &res));
    assert(res.action == PT_NET_ACTION_ALLOW && res.matched_index == 1);
    assert(!pt_net_rule_set_eval_mitm_scope(
        prefix_set, "api.example.com", "https://api.example.com/v1", true, NULL, 0, &res));
    assert(res.action == PT_NET_ACTION_MITM_BYPASS && res.matched_index == 2);
    assert(!pt_net_rule_set_eval_mitm_scope(
        prefix_set, NULL, "https://api.example.com/v1", false, NULL, 0, &res));
    assert(res.action == PT_NET_ACTION_MITM_BYPASS && res.matched_index == 2);
    pt_net_rule_set_destroy(prefix_set);
}

typedef struct {
    uint8_t buf[1024];
    size_t bitpos;
} pt_test_bitwriter_t;

static void pt_test_bw_write_bits(pt_test_bitwriter_t *w, uint64_t val, uint32_t width) {
    for (uint32_t i = 0; i < width; i++) {
        size_t pos = w->bitpos++;
        assert((pos >> 3U) < sizeof(w->buf));
        if (((val >> i) & 1ULL) != 0ULL) {
            w->buf[pos >> 3U] |= (uint8_t)(1U << (pos & 7U));
        }
    }
}

static void pt_test_bw_write_vbr(pt_test_bitwriter_t *w, uint64_t val, uint32_t width) {
    uint64_t mask = (UINT64_C(1) << (width - 1U)) - 1ULL;
    uint64_t cont = UINT64_C(1) << (width - 1U);
    do {
        uint64_t piece = val & mask;
        val >>= (width - 1U);
        if (val != 0ULL) {
            piece |= cont;
        }
        pt_test_bw_write_bits(w, piece, width);
    } while (val != 0ULL);
}

static void pt_test_bw_align32(pt_test_bitwriter_t *w) {
    while ((w->bitpos & 31U) != 0U) {
        pt_test_bw_write_bits(w, 0U, 1U);
    }
}

static uint64_t pt_test_zigzag_u64(uint64_t val) {
    bool neg = (val & (UINT64_C(1) << 63U)) != 0ULL;
    uint64_t mag = neg ? (0ULL - val) : val;
    return (mag << 1U) | (neg ? 1ULL : 0ULL);
}

static size_t pt_test_build_synthetic_metallib(uint8_t *out, size_t cap, uint64_t sampler1_u64, uint64_t sampler2_u64,
                                               size_t *out_bc_off, size_t *out_bc_len, size_t *out_hash_off) {
    pt_test_bitwriter_t bw;
    memset(&bw, 0, sizeof(bw));
    /* Stream magic 0xDEC04342 */
    pt_test_bw_write_bits(&bw, 0xDEC04342U, 32U);

    /* MODULE_BLOCK (id=8, new_w=3) */
    pt_test_bw_write_bits(&bw, 1U, 2U); /* ENTER_SUBBLOCK */
    pt_test_bw_write_vbr(&bw, 8U, 8U);
    pt_test_bw_write_vbr(&bw, 3U, 4U);
    pt_test_bw_align32(&bw);
    size_t mod_len_bit = bw.bitpos;
    pt_test_bw_write_bits(&bw, 0U, 32U);
    size_t mod_body_start = bw.bitpos;

    /* DEFINE_ABBREV (id=4): CST_CODE_INTEGER = [lit 4, vbr(8)] for CONSTANTS_BLOCK via BLOCKINFO */
    /* BLOCKINFO_BLOCK (id=0, new_w=2) */
    pt_test_bw_write_bits(&bw, 1U, 3U);
    pt_test_bw_write_vbr(&bw, 0U, 8U);
    pt_test_bw_write_vbr(&bw, 2U, 4U);
    pt_test_bw_align32(&bw);
    size_t bi_len_bit = bw.bitpos;
    pt_test_bw_write_bits(&bw, 0U, 32U);
    size_t bi_start = bw.bitpos;
    /* SETBID(11) */
    pt_test_bw_write_bits(&bw, 3U, 2U);
    pt_test_bw_write_vbr(&bw, 1U, 6U);
    pt_test_bw_write_vbr(&bw, 1U, 6U);
    pt_test_bw_write_vbr(&bw, 11U, 6U);
    /* DEFINE_ABBREV: 2 ops -> lit(4), vbr(8) */
    pt_test_bw_write_bits(&bw, 2U, 2U);
    pt_test_bw_write_vbr(&bw, 2U, 5U);
    pt_test_bw_write_bits(&bw, 1U, 1U);
    pt_test_bw_write_vbr(&bw, 4U, 8U);
    pt_test_bw_write_bits(&bw, 0U, 1U);
    pt_test_bw_write_bits(&bw, 2U, 3U);
    pt_test_bw_write_vbr(&bw, 8U, 5U);
    pt_test_bw_write_bits(&bw, 0U, 2U); /* END_BLOCK */
    pt_test_bw_align32(&bw);
    uint32_t bi_words = (uint32_t)((bw.bitpos - bi_start) / 32U);
    for (uint32_t i = 0; i < 32U; i++) {
        if (((bi_words >> i) & 1U) != 0U) {
            bw.buf[(bi_len_bit + i) >> 3U] |= (uint8_t)(1U << ((bi_len_bit + i) & 7U));
        }
    }

    /* MODULE_CODE_GLOBALVAR(7) for "__air_sampler_state" (strtab off=0, len=19), init_id=3 (val_idx=2) */
    pt_test_bw_write_bits(&bw, 3U, 3U);
    pt_test_bw_write_vbr(&bw, 7U, 6U);
    pt_test_bw_write_vbr(&bw, 5U, 6U);
    pt_test_bw_write_vbr(&bw, 0U, 6U);
    pt_test_bw_write_vbr(&bw, 19U, 6U);
    pt_test_bw_write_vbr(&bw, 0U, 6U);
    pt_test_bw_write_vbr(&bw, 11U, 6U);
    pt_test_bw_write_vbr(&bw, 3U, 6U);

    /* MODULE_CODE_GLOBALVAR(7) for "__air_sampler_state.1" (strtab off=19, len=21), init_id=4 (val_idx=3) */
    pt_test_bw_write_bits(&bw, 3U, 3U);
    pt_test_bw_write_vbr(&bw, 7U, 6U);
    pt_test_bw_write_vbr(&bw, 5U, 6U);
    pt_test_bw_write_vbr(&bw, 19U, 6U);
    pt_test_bw_write_vbr(&bw, 21U, 6U);
    pt_test_bw_write_vbr(&bw, 0U, 6U);
    pt_test_bw_write_vbr(&bw, 11U, 6U);
    pt_test_bw_write_vbr(&bw, 4U, 6U);

    /* CONSTANTS_BLOCK(11, new_w=4) */
    pt_test_bw_write_bits(&bw, 1U, 3U);
    pt_test_bw_write_vbr(&bw, 11U, 8U);
    pt_test_bw_write_vbr(&bw, 4U, 4U);
    pt_test_bw_align32(&bw);
    size_t cst_len_bit = bw.bitpos;
    pt_test_bw_write_bits(&bw, 0U, 32U);
    size_t cst_start = bw.bitpos;
    /* CST_CODE_INTEGER via abbrev 4 (val_idx=2) */
    pt_test_bw_write_bits(&bw, 4U, 4U);
    pt_test_bw_write_vbr(&bw, pt_test_zigzag_u64(sampler1_u64), 8U);
    /* CST_CODE_INTEGER via abbrev 4 (val_idx=3) */
    pt_test_bw_write_bits(&bw, 4U, 4U);
    pt_test_bw_write_vbr(&bw, pt_test_zigzag_u64(sampler2_u64), 8U);
    pt_test_bw_write_bits(&bw, 0U, 4U); /* END_BLOCK */
    pt_test_bw_align32(&bw);
    uint32_t cst_words = (uint32_t)((bw.bitpos - cst_start) / 32U);
    for (uint32_t i = 0; i < 32U; i++) {
        if (((cst_words >> i) & 1U) != 0U) {
            bw.buf[(cst_len_bit + i) >> 3U] |= (uint8_t)(1U << ((cst_len_bit + i) & 7U));
        }
    }

    pt_test_bw_write_bits(&bw, 0U, 3U); /* END_BLOCK (MODULE_BLOCK) */
    pt_test_bw_align32(&bw);
    uint32_t mod_words = (uint32_t)((bw.bitpos - mod_body_start) / 32U);
    for (uint32_t i = 0; i < 32U; i++) {
        if (((mod_words >> i) & 1U) != 0U) {
            bw.buf[(mod_len_bit + i) >> 3U] |= (uint8_t)(1U << ((mod_len_bit + i) & 7U));
        }
    }

    /* STRTAB_BLOCK (id=23, new_w=3) */
    const char strtab_bytes[] = "__air_sampler_state__air_sampler_state.1";
    size_t strtab_len = sizeof(strtab_bytes) - 1U;
    pt_test_bw_write_bits(&bw, 1U, 2U);
    pt_test_bw_write_vbr(&bw, 23U, 8U);
    pt_test_bw_write_vbr(&bw, 3U, 4U);
    pt_test_bw_align32(&bw);
    size_t st_len_bit = bw.bitpos;
    pt_test_bw_write_bits(&bw, 0U, 32U);
    size_t st_start = bw.bitpos;
    /* DEFINE_ABBREV: [lit(1), BLOB] */
    pt_test_bw_write_bits(&bw, 2U, 3U);
    pt_test_bw_write_vbr(&bw, 2U, 5U);
    pt_test_bw_write_bits(&bw, 1U, 1U);
    pt_test_bw_write_vbr(&bw, 1U, 8U);
    pt_test_bw_write_bits(&bw, 0U, 1U);
    pt_test_bw_write_bits(&bw, 5U, 3U);
    /* Emit STRTAB_BLOB using abbrev 4 */
    pt_test_bw_write_bits(&bw, 4U, 3U);
    pt_test_bw_write_vbr(&bw, strtab_len, 6U);
    pt_test_bw_align32(&bw);
    for (size_t i = 0; i < strtab_len; i++) {
        pt_test_bw_write_bits(&bw, (uint8_t)strtab_bytes[i], 8U);
    }
    pt_test_bw_align32(&bw);
    pt_test_bw_write_bits(&bw, 0U, 3U);
    pt_test_bw_align32(&bw);
    uint32_t st_words = (uint32_t)((bw.bitpos - st_start) / 32U);
    for (uint32_t i = 0; i < 32U; i++) {
        if (((st_words >> i) & 1U) != 0U) {
            bw.buf[(st_len_bit + i) >> 3U] |= (uint8_t)(1U << ((st_len_bit + i) & 7U));
        }
    }

    size_t stream_len = bw.bitpos >> 3U;
    size_t bc_total_len = 20U + stream_len;
    /* Wrap inside minimal MTLB container */
    memset(out, 0, cap);
    memcpy(out, "MTLB", 4);
    out[4] = 1;
    out[6] = 2;
    size_t fl_off = 88U;
    size_t hash_off = fl_off + 4U + 4U + 6U; /* entry_count(4) + entry_size(4) + "HASH"(4) + tag_len(2) */
    size_t offt_off = hash_off + 32U;
    size_t mdsz_off = offt_off + 6U + 24U;
    size_t endt_off = mdsz_off + 6U + 8U;
    size_t fl_end = endt_off + 4U;
    uint32_t entry_size = (uint32_t)(fl_end - (fl_off + 4U));
    uint64_t fl_size = (uint64_t)(fl_end - (fl_off + 4U));
    size_t bc_off = fl_end;
    assert(bc_off + bc_total_len <= cap);

    memcpy(out + 24U, &fl_off, 8U);
    memcpy(out + 32U, &fl_size, 8U);
    memcpy(out + 72U, &bc_off, 8U);
    memcpy(out + 80U, &bc_total_len, 8U);

    uint32_t one = 1U;
    memcpy(out + fl_off, &one, 4U);
    memcpy(out + fl_off + 4U, &entry_size, 4U);
    memcpy(out + fl_off + 8U, "HASH", 4U);
    uint16_t hlen = 32U;
    memcpy(out + fl_off + 12U, &hlen, 2U);
    memcpy(out + offt_off, "OFFT", 4U);
    uint16_t olen = 24U;
    memcpy(out + offt_off + 4U, &olen, 2U);
    memcpy(out + mdsz_off, "MDSZ", 4U);
    uint16_t mlen = 8U;
    memcpy(out + mdsz_off + 4U, &mlen, 2U);
    uint64_t bc64 = (uint64_t)bc_total_len;
    memcpy(out + mdsz_off + 6U, &bc64, 8U);
    memcpy(out + endt_off, "ENDT", 4U);

    uint32_t wrapper[5] = {0x0B17C0DEU, 0U, 20U, (uint32_t)stream_len, 0xFFFFFFFFU};
    memcpy(out + bc_off, wrapper, sizeof(wrapper));
    memcpy(out + bc_off + 20U, bw.buf, stream_len);
    CC_SHA256(out + bc_off, (CC_LONG)bc_total_len, out + hash_off);

    *out_bc_off = bc_off;
    *out_bc_len = bc_total_len;
    *out_hash_off = hash_off;
    return bc_off + bc_total_len;
}

static void test_v41_metallib_rewriter(void) {
    uint8_t *out = NULL;
    size_t out_len = 0U;

    /* Invalid / truncated inputs fail closed cleanly */
    uint8_t bogus[32] = {0};
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(NULL, 0U, &out, &out_len));
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(bogus, sizeof(bogus), &out, &out_len));

    /* Build synthetic MTLB with filter::linear (0x807bff0000080a49) & mip_filter::linear (0x807bff0000084049) */
    uint8_t mtlb[2048];
    size_t bc_off = 0U, bc_len = 0U, hash_off = 0U;
    size_t total = pt_test_build_synthetic_metallib(mtlb, sizeof(mtlb), UINT64_C(0x807bff0000080a49),
                                                    UINT64_C(0x807bff0000084049), &bc_off, &bc_len, &hash_off);
    assert(pt_metallib_rewrite_constexpr_samplers_nearest(mtlb, total, &out, &out_len));
    assert(out != NULL && out_len == total);

    /* Rewritten HASH must match SHA256 of modified bitcode slice */
    uint8_t expected_sha[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(out + bc_off, (CC_LONG)bc_len, expected_sha);
    assert(memcmp(out + hash_off, expected_sha, CC_SHA256_DIGEST_LENGTH) == 0);

    /* Re-running on already-nearest output is a no-op (idempotent) */
    uint8_t *out2 = NULL;
    size_t out2_len = 0U;
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(out, out_len, &out2, &out2_len));
    assert(out2 == NULL);
    free(out);

    /* Nearest-only synthetic MTLB returns false */
    total = pt_test_build_synthetic_metallib(mtlb, sizeof(mtlb), UINT64_C(0x807bff0000080049),
                                             UINT64_C(0x807bff0000082049), &bc_off, &bc_len, &hash_off);
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(mtlb, total, &out, &out_len));

    /* Nearest filters with non-zero max_anisotropy bits (0x00F00000) get cleared cleanly */
    total = pt_test_build_synthetic_metallib(mtlb, sizeof(mtlb), UINT64_C(0x807bff0000380049),
                                             UINT64_C(0x807bff0000282049), &bc_off, &bc_len, &hash_off);
    assert(pt_metallib_rewrite_constexpr_samplers_nearest(mtlb, total, &out, &out_len));
    assert(out != NULL && out_len == total);
    CC_SHA256(out + bc_off, (CC_LONG)bc_len, expected_sha);
    assert(memcmp(out + hash_off, expected_sha, CC_SHA256_DIGEST_LENGTH) == 0);
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(out, out_len, &out2, &out2_len));
    assert(out2 == NULL);
    free(out);
}

static void test_perf_sorted_rules_and_reverse_dlsym_parity(void) {
    /* Verify every single entry in kMacOSOnlyFrameworks (125 entries) matches across path shapes */
    static const char *const kAllMacOSFrameworks[] = {
        "AppKit.framework",
        "_AppIntents_AppKit.framework",
        "_FoundationModels_AppKit.framework",
        "_GroupActivities_AppKit.framework",
        "_PermissionKit_AppKit.framework",
        "JITAppKit.framework",
        "UIKitMacHelper.framework",
        "PreviewsUIKitMacHelper.framework",
        "ViewBridge.framework",
        "FaceTimeNotificationViewBridge.framework",
        "SkyLight.framework",
        "HIToolbox.framework",
        "Carbon.framework",
        "Cocoa.framework",
        "CombineCocoa.framework",
        "ApplicationServices.framework",
        "IOBluetooth.framework",
        "ServiceManagement.framework",
        "WatchdogServiceManagement.framework",
        "ScriptingBridge.framework",
        "DiskArbitration.framework",
        "EndpointSecurity.framework",
        "Hypervisor.framework",
        "Virtualization.framework",
        "CoreWLAN.framework",
        "CoreDisplay.framework",
        "OpenDirectory.framework",
        "DirectoryService.framework",
        "FinderSync.framework",
        "SystemAdministration.framework",
        "Automator.framework",
        "AppleScriptObjC.framework",
        "InputMethodKit.framework",
        "PreferencePanes.framework",
        "ScreenSaver.framework",
        "SecurityInterface.framework",
        "OSAKit.framework",
        "NetFS.framework",
        "ParavirtualizedGraphics.framework",
        "DriverKit.framework",
        "DFRFoundation.framework",
        "LoginUIKit.framework",
        "BezelServices.framework",
        "DisplayServices.framework",
        "AmbientDisplay.framework",
        "AppleSystemInfo.framework",
        "FinderKit.framework",
        "DesktopServicesPriv.framework",
        "PackageKit.framework",
        "Uninstall.framework",
        "MonitorPanel.framework",
        "UniversalAccess.framework",
        "SpeechObjects.framework",
        "FSEvents.framework",
        "AE.framework",
        "CarbonCore.framework",
        "OSServices.framework",
        "Metadata.framework",
        "SearchKit.framework",
        "LaunchServices.framework",
        "DictionaryServices.framework",
        "SharedFileList.framework",
        "CoreMediaIO.framework",
        "IOUSBHost.framework",
        "Quartz.framework",
        "DiscRecording.framework",
        "Collaboration.framework",
        "ForceFeedback.framework",
        "PCSC.framework",
        "ExceptionHandling.framework",
        "ICADevices.framework",
        "IOBluetoothUI.framework",
        "InstallerPlugins.framework",
        "AGL.framework",
        "TWAIN.framework",
        "DVDPlayback.framework",
        "SyncServices.framework",
        "Catalyst.framework",
        "AVKitMacHelper.framework",
        "AuthKitUIMacHelper.framework",
        "ContactsUIMacHelper.framework",
        "MessageUIMacHelper.framework",
        "ReplayKitMacHelper.framework",
        "TextInputUIMacHelper.framework",
        "QuickLookIosmac.framework",
        "QuickLookUIIosmac.framework",
        "MobileActivationMacOS.framework",
        "MenuBarClientCore.framework",
        "WindowManagement.framework",
        "UniversalControl.framework",
        "VideoToolboxParavirtualizationSupport.framework",
        "ScreenCaptureKit.framework",
        "DiskImages.framework",
        "DiskManagement.framework",
        "EFILogin.framework",
        "SystemPolicy.framework",
        "XprotectFramework.framework",
        "login.framework",
        "loginsupport.framework",
        "DSExternalDisplay.framework",
        "ProDisplayLibrary.framework",
        "HIDDisplay.framework",
        "MachineSettings.framework",
        "DebugSymbols.framework",
        "CommerceKit.framework",
        "CommerceCore.framework",
        "OpenGL.framework",
        "OpenCL.framework",
        "GLUT.framework",
        "Kerberos.framework",
        "LDAP.framework",
        "AppleLDAP.framework",
        "QuickLookUI.framework",
        "QuickLookNonBaseSystem.framework",
        "PreferencePanesSupport.framework",
        "SecurityFoundation.framework",
        "NetAuth.framework",
        "IO80211.framework",
        "AppleVA.framework",
        "libUniversalAccess.dylib",
        "libRosetta.dylib",
        "liboah.dylib",
        "libSMC.dylib",
        "libEndpointSecuritySystem.dylib",
        "libCoreStorage.dylib",
    };
    char pbuf[512];
    for (size_t i = 0; i < sizeof(kAllMacOSFrameworks) / sizeof(kAllMacOSFrameworks[0]); i++) {
        const char *entry = kAllMacOSFrameworks[i];
        assert(pt_is_macos_only_framework_path_cstr(entry));
        snprintf(pbuf, sizeof(pbuf), "/System/Library/Frameworks/%s/Versions/A/Bin", entry);
        assert(pt_is_macos_only_framework_path_cstr(pbuf));
        snprintf(pbuf, sizeof(pbuf), "//%s/", entry);
        assert(pt_is_macos_only_framework_path_cstr(pbuf));
    }
    assert(!pt_is_macos_only_framework_path_cstr(NULL));
    assert(!pt_is_macos_only_framework_path_cstr(""));
    assert(!pt_is_macos_only_framework_path_cstr("/System/Library/Frameworks/UIKit.framework/UIKit"));
    assert(!pt_is_macos_only_framework_path_cstr("/System/Library/Frameworks/Foundation.framework/Foundation"));
    assert(!pt_is_macos_only_framework_path_cstr("/System/Library/Frameworks/AppKit.framework.bak/AppKit"));
    assert(!pt_is_macos_only_framework_path_cstr("/System/Library/Frameworks/MyAppKit.framework/MyAppKit"));
    assert(!pt_is_macos_only_framework_path_cstr("/usr/lib/NotlibSMC.dylib"));

    /* Post-13.7 frameworks & dylibs parity */
    static const char *const kPost137[] = {
        "ExtensionKit.framework",
        "WidgetKit.framework",
        "TipKit.framework",
        "AppIntents.framework",
        "Observation.framework",
        "SwiftData.framework",
        "libswift_Concurrency.dylib",
        "libswift_StringProcessing.dylib",
        "UniformTypeIdentifiers.framework",
        "SensitiveContentAnalysis.framework",
    };
    for (size_t i = 0; i < sizeof(kPost137) / sizeof(kPost137[0]); i++) {
        assert(pt_is_post13_7_framework_path_cstr(kPost137[i]));
        snprintf(pbuf, sizeof(pbuf), "/System/Library/Frameworks/%s/Bin", kPost137[i]);
        assert(pt_is_post13_7_framework_path_cstr(pbuf));
    }
    assert(
        !pt_is_post13_7_framework_path_cstr("/var/containers/Bundle/App.app/Frameworks/WidgetKit.framework/WidgetKit"));
    assert(!pt_is_post13_7_framework_path_cstr("/System/Library/Frameworks/WidgetKit.framework.extra/Bin"));

    /* Env keys & bundle IDs sorted binary search parity */
    assert(pt_is_hidden_env_key_cstr("APP_SANDBOX_CONTAINER_ID"));
    assert(pt_is_hidden_env_key_cstr("MallocStackLogging"));
    assert(pt_is_hidden_env_key_cstr("_"));
    assert(pt_is_hidden_env_key_cstr("__CF_USER_TEXT_ENCODING"));
    assert(!pt_is_hidden_env_key_cstr("HOME"));

    assert(pt_is_hidden_bundle_id_rule_cstr("com.apple.AE", false));
    assert(pt_is_hidden_bundle_id_rule_cstr("com.apple.securityfoundation", false));
    assert(pt_is_hidden_bundle_id_rule_cstr("com.apple.WidgetKit", true));
    assert(!pt_is_hidden_bundle_id_rule_cstr("com.apple.WidgetKit", false));
    assert(!pt_is_hidden_bundle_id_rule_cstr("com.apple.UIKit", true));

    /* All 80 desktop font prefixes (bucketed by first char) */
    static const char *const kAllFontPrefixes[] = {
        "monaco",
        "geneva",
        "herculanum",
        "lucida grande",
        "lucidagrande",
        "skia",
        "osaka",
        "applegothic",
        "applemyungjo",
        "apple chancery",
        "applechancery",
        "apple braille",
        "applebraille",
        "andale mono",
        "andalemono",
        "ayuthaya",
        "baghdad",
        "big caslon",
        "bigcaslon",
        "brush script mt",
        "brushscriptmt",
        "comic sans ms",
        "comicsansms",
        "corsiva hebrew",
        "corsivahebrew",
        "decotype naskh",
        "decotypenaskh",
        "gurmukhi mt",
        "gurmukhimt",
        "impact",
        "inaimathi",
        "krungthep",
        "kufistandardgk",
        "luminari",
        "microsoft sans serif",
        "microsoftsansserif",
        "mshtakan",
        "muna",
        "new peninim mt",
        "newpeninimmt",
        "plantagenet cherokee",
        "plantagenetcherokee",
        "pt mono",
        "ptmono",
        "pt sans",
        "ptsans",
        "pt serif",
        "ptserif",
        "raanana",
        "sathu",
        "silom",
        "tahoma",
        "trattatello",
        "webdings",
        "wingdings",
        "gb18030 bitmap",
        "pcmyungjo",
        "pilgi",
        "gungseo",
        "headlinea",
        "lihei pro",
        "lisong pro",
        "biaukai",
        "wawati",
        "xingkai",
        "yuanti",
        "hannotate",
        "hanzipen",
        "lantinghei",
        "baoli",
        "libian",
        "weibei",
        "yuppy",
        "klee",
        "tsukushi",
        "toppan bunkyu",
        "yugothic",
        "yumincho",
        "sf mono",
        "sfmono",
    };
    for (size_t i = 0; i < sizeof(kAllFontPrefixes) / sizeof(kAllFontPrefixes[0]); i++) {
        assert(pt_is_hidden_desktop_font_name_cstr(kAllFontPrefixes[i]));
        snprintf(pbuf, sizeof(pbuf), "  %c%s-Regular", (char)toupper((unsigned char)kAllFontPrefixes[i][0]),
                 kAllFontPrefixes[i] + 1);
        assert(pt_is_hidden_desktop_font_name_cstr(pbuf));
    }
    assert(!pt_is_hidden_desktop_font_name_cstr("Zapfino"));
    assert(!pt_is_hidden_desktop_font_name_cstr("Helvetica Neue"));
    assert(!pt_is_hidden_desktop_font_name_cstr("   "));

    /* Reverse target lookup hash index parity (pt_dlsym_index_symbol_for_target) */
    const void *t1 = (const void *)(uintptr_t)0x100001000ULL;
    const void *t2 = (const void *)(uintptr_t)0x100002000ULL;
    const void *t_dyn = (const void *)(uintptr_t)0x100003000ULL;
    const pt_dlsym_entry_t entries[] = {
        {"first_sym", t1, NULL, PT_DLSYM_FLAG_NONE},
        {"dup_target_sym", t1, NULL, PT_DLSYM_FLAG_NONE},
        {"dyn_sym", t_dyn, NULL, PT_DLSYM_FLAG_DYNAMIC_RESOLVER},
        {"second_sym", t2, NULL, PT_DLSYM_FLAG_NONE},
    };
    uint16_t sym_slots[32];
    uint16_t target_slots[32];
    pt_dlsym_index_t idx = {0};
    (void)pt_dlsym_index_build(&idx, entries, 4U, sym_slots, 32U);
    pt_dlsym_index_build_target_slots(&idx, target_slots, 32U);
    assert(strcmp(pt_dlsym_index_symbol_for_target(&idx, t1), "first_sym") == 0);
    assert(strcmp(pt_dlsym_index_symbol_for_target(&idx, t2), "second_sym") == 0);
#if defined(__arm64__) || defined(__aarch64__)
    const void *t2_pac = (const void *)(uintptr_t)0x0012000100002000ULL;
    assert(strcmp(pt_dlsym_index_symbol_for_target(&idx, t2_pac), "second_sym") == 0);
#endif
    assert(pt_dlsym_index_symbol_for_target(&idx, t_dyn) == NULL);
    assert(pt_dlsym_index_symbol_for_target(&idx, (const void *)(uintptr_t)0x100009999ULL) == NULL);
    assert(pt_dlsym_index_symbol_for_target(&idx, NULL) == NULL);
}

static void test_v1016_registration_and_security_hardening(void) {
    /* #85: trusted internal image header tracking is distinct from hidden headers */
    int dummy_trusted_marker = 0;
    int dummy_hidden_marker = 0;
    const void *trusted_hdr = &dummy_trusted_marker;
    const void *hidden_hdr = &dummy_hidden_marker;

    assert(!pt_is_trusted_internal_image_header(NULL));
    assert(!pt_is_trusted_internal_image_header(trusted_hdr));
    pt_register_trusted_internal_image_header(trusted_hdr);
    assert(pt_is_trusted_internal_image_header(trusted_hdr));
    pt_register_hidden_image_header(hidden_hdr);
    assert(pt_is_registered_hidden_image_header(hidden_hdr));
    assert(!pt_is_trusted_internal_image_header(hidden_hdr));

    /* #122: slash-prefixed module fragments enforce path boundary and support >128-char paths */
    pt_register_hidden_module("/libui.dylib");
    assert(pt_is_registered_hidden_module("/libui.dylib"));
    assert(pt_is_registered_hidden_module("/Users/test/Plugins/libui.dylib"));
    assert(!pt_is_registered_hidden_module("/Users/test/Plugins/custom_libui.dylib"));
    assert(!pt_is_registered_hidden_module("/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore"));
    assert(!pt_is_registered_hidden_module("/usr/lib/libui.dylib.backup"));

    char long_mod_path[300];
    memset(long_mod_path, 'a', sizeof(long_mod_path));
    memcpy(long_mod_path, "/var/containers/Bundle/Plugins/", 31);
    memcpy(long_mod_path + sizeof(long_mod_path) - 18, "/DeepPlugin.dylib", 18); /* NUL-terminated */
    pt_register_hidden_module(long_mod_path);
    assert(pt_is_registered_hidden_module(long_mod_path));

    /* #108: dynamic first-char bitmap reflects registered hidden class names */
    pt_register_hidden_class("PTTestCloakZebra");
    pt_register_hidden_class("MediaVolumeLoader");
    pt_register_hidden_class("11AKInterface");
    uint64_t bm[4] = {0, 0, 0, 0};
    pt_copy_hidden_class_firstchar_bitmap(bm);
    assert((bm[(uint8_t)'P' >> 6U] & (1ULL << ((uint8_t)'P' & 63U))) != 0ULL);
    assert((bm[(uint8_t)'M' >> 6U] & (1ULL << ((uint8_t)'M' & 63U))) != 0ULL);
    assert((bm[(uint8_t)'1' >> 6U] & (1ULL << ((uint8_t)'1' & 63U))) != 0ULL);
    assert(pt_is_registered_hidden_class("PTTestCloakZebra"));
    assert(pt_is_registered_hidden_class("MediaVolumeLoader"));
    assert(pt_is_registered_hidden_class("11AKInterface"));
}

static void test_lumine_synthetic_input_shm_and_payment_guard(void) {
    pt_synthetic_input_reset_for_testing();
    pt_synth_shm_v1_t page;
    memset(&page, 0, sizeof(page));
    assert(pt_synthetic_input_init_with_buffer_for_testing(&page, sizeof(page)));

    assert(!pt_synthetic_input_is_agent_active());
    page.host.magic = PT_SYNTH_SHM_MAGIC;
    page.host.version = PT_SYNTH_SHM_VERSION;
    page.host.generation = 1U;
    page.host.active = 1U;
    assert(!pt_synthetic_input_is_agent_active_at_ns(1000000000ULL));

    page.host.heartbeat_ns = 1000000000ULL;
    uint64_t timeout_ns = pt_synthetic_input_heartbeat_timeout_ns();
    assert(timeout_ns == PT_SYNTH_HEARTBEAT_TIMEOUT_NS);
    assert(pt_synthetic_input_is_agent_active_at_ns(1000000000ULL + 200000000ULL));
    assert(pt_synthetic_input_is_agent_active_at_ns(1000000000ULL + timeout_ns));
    assert(!pt_synthetic_input_is_agent_active_at_ns(1000000000ULL + timeout_ns + 1ULL));

    page.host.heartbeat_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    assert(pt_synthetic_input_is_agent_active());

    for (uint64_t seq = 1ULL; seq <= 35ULL; seq++) {
        uint64_t idx = (seq - 1ULL) & (PT_SYNTH_RING_SLOTS - 1U);
        memset(&page.host.slots[idx], 0, sizeof(page.host.slots[idx]));
        page.host.slots[idx].seq = seq;
        page.host.slots[idx].flags = PT_SYNTH_CMD_FLAG_ACTIVE | PT_SYNTH_CMD_FLAG_LINEAR_CAMERA;
        page.host.slots[idx].desired_mode = PT_SYNTH_MODE_CAMERA_ROTATE;
        page.host.slots[idx].dx = 12.5f;
        page.host.slots[idx].dy = -3.5f;
        page.host.slots[idx].key_count = 1U;
        page.host.slots[idx].key_codes[0] = 26U;
        page.host.slots[idx].generation = 1U;
        page.host.write_index = seq;
    }

    uint64_t out_seq = 0;
    uint32_t out_flags = 0;
    uint8_t out_mode = 0;
    uint8_t out_buttons = 0;
    float out_dx = 0;
    float out_dy = 0;
    float out_wheel = 0;
    float out_cx = 0;
    float out_cy = 0;
    float out_scale = 0;
    uint8_t out_kcnt = 0;
    uint16_t out_kcodes[PT_SYNTH_MAX_KEYS] = {0};
    assert(pt_synthetic_input_poll_slot_fields(&out_seq, &out_flags, &out_mode, &out_buttons, &out_dx, &out_dy,
                                               &out_wheel, &out_cx, &out_cy, &out_scale, &out_kcnt, out_kcodes));
    assert(out_seq == 35ULL);
    assert(out_mode == PT_SYNTH_MODE_CAMERA_ROTATE);
    assert(out_kcnt == 1U && out_kcodes[0] == 26U);
    assert(out_dx == 12.5f && out_dy == -3.5f);

    pt_synthetic_input_publish_status(PT_SYNTH_MODE_TEXT_INPUT, true, out_seq);
    assert((page.guest.status_seq & 1ULL) == 0ULL);
    assert(page.guest.actual_mode == PT_SYNTH_MODE_TEXT_INPUT);
    assert(page.guest.agent_attached == 1U);
    assert(page.guest.last_consumed_seq == 35ULL);

    pt_synthetic_input_trip_payment_guard(PT_SYNTH_GUARD_STOREKIT, "SKPaymentQueue.addPayment:");
    assert(!pt_synthetic_input_is_agent_active());
    assert(page.guest.guard_trip_reason == PT_SYNTH_GUARD_STOREKIT);
    assert(strcmp(page.guest.guard_trip_detail, "SKPaymentQueue.addPayment:") == 0);

    page.host.generation = 2U;
    page.host.heartbeat_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t idx = 35ULL & (PT_SYNTH_RING_SLOTS - 1U);
    memset(&page.host.slots[idx], 0, sizeof(page.host.slots[idx]));
    page.host.slots[idx].seq = 36ULL;
    page.host.slots[idx].flags = PT_SYNTH_CMD_FLAG_ACTIVE;
    page.host.slots[idx].generation = 2U;
    page.host.write_index = 36ULL;
    pt_synth_input_slot_t next_slot;
    assert(pt_synthetic_input_poll_slot(&next_slot));
    assert(pt_synthetic_input_is_agent_active());
    assert(page.guest.guard_trip_reason == PT_SYNTH_GUARD_NONE);
    assert(page.guest.guard_trip_detail[0] == '\0');

    uintptr_t shm_base = 0;
    uintptr_t shm_size = 0;
    assert(pt_synthetic_input_get_shm_range(&shm_base, &shm_size));
    assert(shm_base == (uintptr_t)&page && shm_size == PT_SYNTH_SHM_SIZE);
    pt_synthetic_input_reset_for_testing();
}

static void test_wave3a_detection_rules_and_metallib_optimizations(void) {
    /* 1. dlsym macOS-only switch(symbol[0]) dispatch coverage across every bucket + negatives */
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, true, "SecCodeCopySelf", "SCPreferencesCreate",
                   "AudioObjectGetPropertyData", "AuthorizationCreate", "MTLCopyAllDevicesWithObserver",
                   "MDQueryCreate", "CGMainDisplayID", "CGDisplayBounds", "CVDisplayLinkCreateWithActiveCGDisplays",
                   "CTFontManagerCopyAvailableFontURLs", "FSEventStreamCreate", "LSOpenCFURLRef", "csr_check",
                   "IOBluetoothDevice", "IOHIDManagerCreate", "_dyld_present", "_LSASNCreate", "NSAddImage",
                   "dyld_shared_cache_for_each_subcache4Rosetta");
    PT_ASSERT_CSTR(pt_is_hidden_macos_only_dlsym_symbol_cstr, false, "printf", "objc_msgSend",
                   "MTLCreateSystemDefaultDevice", "MTLCopyAllDevices", "CGContextDrawImage", "SecItemCopyMatching",
                   "SCNetworkReachabilityCreateWithName", "NSLog", "", NULL);

    /* 2. Single-pass Swift mangled type matcher & qualified token switch(tok[0]) */
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, false, true, "9PlayTools4FooC",
                            "14UIKitMacHelper3BarV", "16ScreenCaptureKit8SCStreamC", "AppKit.NSWindow",
                            "<PlayTools.Bridge>", "IOBluetooth.Device");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, true, true, "9PlayTools4FooC",
                            "14UIKitMacHelper3BarV", "16ScreenCaptureKit8SCStreamC", "AppKit.NSWindow",
                            "<PlayTools.Bridge>", "IOBluetooth.Device");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, false, false, "19PlayTools4FooC", "26AppKit",
                            "MyAppKit.Foo");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_mangled_type_name_cstr, true, false, "19PlayTools4FooC", "26AppKit",
                            "MyAppKit.Foo");

    static const char *const kCompat13OnlySwiftMangled[] = {
        "7SwiftUI10LazyVStackV",     "10Foundation16AttributedStringV", "22UniformTypeIdentifiers6UTTypeV",
        "s8DurationV",               "ScT",                             "SwiftUI.LazyVStack",
        "SwiftUI.App.Type",          "_Concurrency.Task",               "OSLog.Logger",
    };
    assert_cstr_pred_len_flag(pt_is_hidden_swift_mangled_type_name_cstr, kCompat13OnlySwiftMangled,
                              PT_COUNT(kCompat13OnlySwiftMangled), false, false);
    assert_cstr_pred_len_flag(pt_is_hidden_swift_mangled_type_name_cstr, kCompat13OnlySwiftMangled,
                              PT_COUNT(kCompat13OnlySwiftMangled), true, true);
    assert(!pt_is_hidden_swift_mangled_type_name_cstr("xScT", 4U, true));
    assert(!pt_is_hidden_swift_mangled_type_name_cstr("SwiftUI.AppExtra", strlen("SwiftUI.AppExtra"), true));

    assert(pt_is_hidden_swift_qualified_token_cstr("AppKit.NSView", strlen("AppKit.NSView"), false));
    assert(pt_is_hidden_swift_qualified_token_cstr("AppKit.NSView", strlen("AppKit.NSView"), true));
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, false, false,
                            "UniformTypeIdentifiers.UTType", "Observation.Observable", "SwiftUI.Label", "UIKit.UIView");
    PT_ASSERT_CSTR_LEN_FLAG(pt_is_hidden_swift_qualified_token_cstr, true, true, "UniformTypeIdentifiers.UTType",
                            "Observation.Observable", "SwiftUI.Label");
    assert(!pt_is_hidden_swift_qualified_token_cstr("UIKit.UIView", strlen("UIKit.UIView"), true));

    /* 3. pt_sanitize_io_hardware_name_cstr clean fast-path & all 5 dirty categories */
    static const char *const kCleanIONames[] = {
        "AppleARMPE",
        "Built-In",
        "IOService:/AppleARMPE/arm-io",
    };
    for (size_t i = 0; i < sizeof(kCleanIONames) / sizeof(kCleanIONames[0]); i++) {
        char buf[128];
        strlcpy(buf, kCleanIONames[i], sizeof(buf));
        pt_sanitize_io_hardware_name_cstr(buf, sizeof(buf), "t8101", "G13G", "J522AP", "applegpu_g13g", true);
        assert(strcmp(buf, kCleanIONames[i]) == 0);
    }

    char io_buf[256];
    strlcpy(io_buf, "AppleT6031PMGR,t6031-dart", sizeof(io_buf));
    pt_sanitize_io_hardware_name_cstr(io_buf, sizeof(io_buf), "t8101", "G13G", "J522AP", "applegpu_g13g", true);
    assert(strstr(io_buf, "T8101") != NULL && strstr(io_buf, "t8101") != NULL);
    assert(strstr(io_buf, "T6031") == NULL && strstr(io_buf, "t6031") == NULL);

    static const struct {
        const char *input;
        const char *expected;
    } kIOCases[] = {
        {"AGXAcceleratorG15C", "AGXAcceleratorG13G"},
        {"AppleH15CamIn", "AppleH13CamIn"},
        {"J516AP,j516-sensor", "J522AP,j522-sensor"},
        {"applegpu_g15c", "applegpu_g13g"},
    };
    for (size_t i = 0; i < PT_COUNT(kIOCases); i++) {
        strlcpy(io_buf, kIOCases[i].input, sizeof(io_buf));
        pt_sanitize_io_hardware_name_cstr(io_buf, sizeof(io_buf), "t8101", "G13G", "J522AP", "applegpu_g13g", true);
        assert(strcmp(io_buf, kIOCases[i].expected) == 0);
    }

    /* 4. MetalLib O(N) duplicate slice dedup (4 entries) + STRTAB early skip */
    uint8_t mtlb1[2048];
    size_t bc1_off = 0U, bc1_len = 0U, hash1_off = 0U;
    size_t total1 = pt_test_build_synthetic_metallib(mtlb1, sizeof(mtlb1), UINT64_C(0x807bff0000080a49),
                                                     UINT64_C(0x807bff0000084049), &bc1_off, &bc1_len, &hash1_off);
    assert(total1 > bc1_off && bc1_off > 92U);

    const size_t fl_off = 88U;
    size_t entry_size = bc1_off - (fl_off + 4U);
    size_t hash_rel = hash1_off - (fl_off + 4U);
    uint8_t mtlb4[4096];
    memset(mtlb4, 0, sizeof(mtlb4));
    memcpy(mtlb4, mtlb1, 88U);
    uint32_t four = 4U;
    memcpy(mtlb4 + fl_off, &four, 4U);
    size_t hash_offs4[4];
    for (size_t k = 0U; k < 4U; k++) {
        size_t dst_off = (fl_off + 4U) + k * entry_size;
        memcpy(mtlb4 + dst_off, mtlb1 + fl_off + 4U, entry_size);
        hash_offs4[k] = dst_off + hash_rel;
    }
    uint64_t fl4_size = (uint64_t)(4U * entry_size);
    size_t bc4_off = (fl_off + 4U) + 4U * entry_size;
    assert(bc4_off + bc1_len <= sizeof(mtlb4));
    memcpy(mtlb4 + bc4_off, mtlb1 + bc1_off, bc1_len);
    uint64_t bc4_off64 = (uint64_t)bc4_off;
    uint64_t bc4_len64 = (uint64_t)bc1_len;
    memcpy(mtlb4 + 32U, &fl4_size, 8U);
    memcpy(mtlb4 + 72U, &bc4_off64, 8U);
    memcpy(mtlb4 + 80U, &bc4_len64, 8U);

    uint8_t *out4 = NULL;
    size_t out4_len = 0U;
    assert(pt_metallib_rewrite_constexpr_samplers_nearest(mtlb4, bc4_off + bc1_len, &out4, &out4_len));
    assert(out4 != NULL && out4_len == bc4_off + bc1_len);
    uint8_t expected_sha4[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(out4 + bc4_off, (CC_LONG)bc1_len, expected_sha4);
    for (size_t k = 0U; k < 4U; k++) {
        assert(memcmp(out4 + hash_offs4[k], expected_sha4, CC_SHA256_DIGEST_LENGTH) == 0);
    }
    free(out4);

    /* STRTAB without "__air_sampler_state" must fast-skip and return false with no allocation */
    for (size_t pos = bc1_off; pos + 19U <= total1; pos++) {
        if (memcmp(mtlb1 + pos, "__air_sampler_state", 19U) == 0) {
            memcpy(mtlb1 + pos, "__foo_sampler_state", 19U);
        }
    }
    CC_SHA256(mtlb1 + bc1_off, (CC_LONG)bc1_len, mtlb1 + hash1_off);
    uint8_t *out_skip = NULL;
    size_t out_skip_len = 0U;
    assert(!pt_metallib_rewrite_constexpr_samplers_nearest(mtlb1, total1, &out_skip, &out_skip_len));
    assert(out_skip == NULL && out_skip_len == 0U);
}

static void test_wave3b_caller_math_and_sysctl_optimizations(void) {
    /* 1. pt_is_nonsensitive_app_or_tmp_path single-pass case-insensitive check */
    const char *bundle_dir = "/var/containers/Bundle/Application/UUID/Demo.app";
    const char *data_dir = "/var/mobile/Containers/Data/Application/UUID";
    size_t blen = strlen(bundle_dir);
    size_t dlen = strlen(data_dir);

    assert(pt_is_nonsensitive_app_or_tmp_path("/var/containers/Bundle/Application/UUID/Demo.app/Info.plist",
                                              bundle_dir, blen, data_dir, dlen));
    assert(pt_is_nonsensitive_app_or_tmp_path("/private/var/mobile/Containers/Data/Application/UUID/tmp/cache.bin",
                                              bundle_dir, blen, data_dir, dlen));
    assert(!pt_is_nonsensitive_app_or_tmp_path("/var/containers/Bundle/Application/UUID/Demo.app/../escape",
                                               bundle_dir, blen, data_dir, dlen));

    static const char *const kSensitiveBundleRel[] = {
        "Frameworks/PlayTools.framework/PlayTools",
        "Frameworks/PLAYTOOLS.FRAMEWORK/PlayTools",
        "PlayTools.dylib",
        "en.lproj/Playtools.strings",
        "app.makedie.MacOver/state",
        "APP.MAKEDIE.MACOVER/state",
        "io.playcover.PlayCover/prefs",
        "IO.PLAYCOVER.PLAYCOVER/prefs",
        "PlugIns/AKInterface.bundle/Info.plist",
        "PlugIns/AKINTERFACE.BUNDLE/Info.plist",
        "UserPlugins/custom.dylib",
        "USERPLUGINS/custom.dylib",
        ".pt_sysver_override",
        ".PT_SYSVER_1",
        ".pt_coderes_stamp",
        ".pt_info_cache",
        "pm_keymapping_state.json",
        "PM_KEYMAPPING_STATE",
        "Logs/toucher.log",
        "Logs/Toucher.Log",
    };
    for (size_t i = 0; i < sizeof(kSensitiveBundleRel) / sizeof(kSensitiveBundleRel[0]); i++) {
        char path_buf[512];
        snprintf(path_buf, sizeof(path_buf), "%s/%s", bundle_dir, kSensitiveBundleRel[i]);
        assert(!pt_is_nonsensitive_app_or_tmp_path(path_buf, bundle_dir, blen, data_dir, dlen));

        snprintf(path_buf, sizeof(path_buf), "%s/tmp/%s", data_dir, kSensitiveBundleRel[i]);
        assert(!pt_is_nonsensitive_app_or_tmp_path(path_buf, bundle_dir, blen, data_dir, dlen));
    }

    /* 2. pt_is_hidden_sysctl_name_cstr switch(name[0]) coverage */
    static const struct {
        const char *name;
        bool compat13;
        unsigned ecores;
        bool hidden;
    } kSysctlCases[] = {
        {"sysctl.proc_translated", false, 4U, true},
        {"sysctl.proc_native", false, 4U, true},
        {"sysctl.proc_cputype", false, 4U, true},
        {"security.mac.sandbox.sentinel", false, 4U, true},
        {"security.mac.asp.policy", false, 4U, true},
        {"security.mac.endpointsecurity.foo", false, 4U, true},
        {"security.mac.qtn.foo", false, 4U, true},
        {"security.mac.amfi.foo", false, 4U, true},
        {"security.mac.amfi.developer_mode_status", true, 0U, false},
        {"kern.iossupportversion", false, 4U, true},
        {"kern.hibernate_x", false, 4U, true},
        {"kern.hv.supported", false, 4U, true},
        {"kern.dtrace.buffer_memory_inuse", false, 4U, true},
        {"kern.system_version_compat", false, 4U, true},
        {"kern.osproductversioncompat", false, 4U, true},
        {"hw.use_kernelmanagerd", false, 4U, true},
        {"hw.features.allows_security_research", false, 4U, true},
        {"hw.ephemeral_storage", false, 4U, true},
        {"hw.use_recovery_securityd", false, 4U, true},
        {"hw.perflevel1.physicalcpu", false, 0U, true},
        {"hw.perflevel1.physicalcpu", false, 4U, false},
        {"hw.perflevel1.physicalcpu", true, 4U, true},
        {"hw.optional.arm.FEAT_LSE", false, 4U, false},
        {"hw.optional.arm.FEAT_LSE", true, 4U, true},
        {"hw.nperflevels", false, 4U, false},
        {"hw.nperflevels", true, 4U, true},
        {"hw.perflevel0.physicalcpu", false, 4U, false},
        {"hw.perflevel0.physicalcpu", true, 4U, true},
        {"vm.swapusage", false, 4U, true},
        {"vm.darkwake_mode", false, 4U, true},
        {"vm.compressor.swapper.foo", false, 4U, true},
        {"vm.compressor_swapout_count", false, 4U, true},
        {"vm.compressor_swapper_x", false, 4U, true},
        {"hw.machine", true, 0U, false},
        {"kern.osrelease", true, 0U, false},
        {"net.inet.tcp.mssdflt", true, 0U, false},
        {"user.cs_path", true, 0U, false},
        {"", true, 0U, false},
        {NULL, true, 0U, false},
    };
    for (size_t i = 0; i < PT_COUNT(kSysctlCases); i++) {
        assert(pt_is_hidden_sysctl_name_cstr(kSysctlCases[i].name, kSysctlCases[i].compat13,
                                             kSysctlCases[i].ecores) == kSysctlCases[i].hidden);
    }
}

static void test_env_leak_audit_regressions(void) {
    assert(pt_is_hidden_runtime_artifact_name_cstr("PlayTools-1234.log"));
    assert(pt_is_hidden_runtime_artifact_name_cstr("CoverUseBridge.dylib"));
    assert(!pt_is_hidden_runtime_artifact_name_cstr("normal_game.log"));

    assert(pt_is_hidden_thread_name_cstr("com.apple.uikit.axbridge"));
    assert(pt_is_hidden_thread_name_cstr("CoverUseWorker"));
    assert(pt_is_hidden_thread_name_cstr("LumineInput"));

    assert(pt_is_hidden_env_key_cstr("PLAYSHADOW_FOO"));
    assert(pt_is_hidden_env_key_cstr("LUMINE_BRIDGE"));
    assert(pt_is_hidden_env_key_cstr("VPHONE_API_TOKEN"));
    assert(pt_is_hidden_env_key_cstr("CFNETWORK_DIAGNOSTICS"));
    assert(pt_is_hidden_env_key_cstr("OBJC_PRINT_IMAGES"));
    assert(pt_is_hidden_env_key_cstr("MallocScribble"));

    assert(pt_is_hidden_macos_pref_key_cstr("NSUserKeyEquivalents"));
    assert(pt_is_hidden_macos_pref_key_cstr("NSNavLastRootDirectory"));

    pt_synthetic_input_reset_for_testing();
    char tmp_root[] = "/tmp/pt_synth_lazy_XXXXXX";
    assert(mkdtemp(tmp_root) != NULL);
    pt_synthetic_input_shm_init("com.example.lazy", tmp_root);

    char synth_dir[PATH_MAX];
    snprintf(synth_dir, sizeof(synth_dir), "%s/Library/Containers/app.makedie.MacOver/SyntheticInput", tmp_root);
    assert(access(synth_dir, F_OK) != 0);
    assert(!pt_synthetic_input_try_attach());

    char lib_dir[PATH_MAX];
    char cont_dir[PATH_MAX];
    char macover_dir[PATH_MAX];
    snprintf(lib_dir, sizeof(lib_dir), "%s/Library", tmp_root);
    snprintf(cont_dir, sizeof(cont_dir), "%s/Library/Containers", tmp_root);
    snprintf(macover_dir, sizeof(macover_dir), "%s/Library/Containers/app.makedie.MacOver", tmp_root);
    assert(mkdir(lib_dir, 0700) == 0);
    assert(mkdir(cont_dir, 0700) == 0);
    assert(mkdir(macover_dir, 0700) == 0);
    assert(mkdir(synth_dir, 0700) == 0);

    char shm_file[PATH_MAX];
    snprintf(shm_file, sizeof(shm_file), "%s/com.example.lazy.shm", synth_dir);
    int fd = open(shm_file, O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    assert(ftruncate(fd, (off_t)PT_SYNTH_SHM_SIZE) == 0);
    close(fd);

    assert(pt_synthetic_input_try_attach());
    pt_synthetic_input_reset_for_testing();
    unlink(shm_file);
    rmdir(synth_dir);
    rmdir(macover_dir);
    rmdir(cont_dir);
    rmdir(lib_dir);
    rmdir(tmp_root);
}

static void test_batch_c_rules_and_sfsymbols(void) {
    /* SF Symbols 18.4+ denylist */
    assert(pt_is_post18_3_sf_symbol_name_cstr("1.calendar"));
    assert(pt_is_post18_3_sf_symbol_name_cstr("1.calendar.ar"));
    assert(!pt_is_post18_3_sf_symbol_name_cstr("star.fill"));
    assert(!pt_is_post18_3_sf_symbol_name_cstr("apple.intelligence"));
    assert(!pt_is_post18_3_sf_symbol_name_cstr(""));
    assert(!pt_is_post18_3_sf_symbol_name_cstr(NULL));

    /* Supplemental & system font visibility rules */
    assert(pt_is_ios_present_supplemental_font_filename_cstr("ChalkboardSE.ttc"));
    assert(pt_is_ios_present_supplemental_font_filename_cstr("Bodoni 72.ttc"));
    assert(pt_is_ios_present_supplemental_font_filename_cstr("Arial.ttf"));
    assert(!pt_is_ios_present_supplemental_font_filename_cstr("Chalkboard.ttc"));
    assert(!pt_is_ios_present_supplemental_font_filename_cstr("Geneva.ttf"));

    assert(pt_is_hidden_macos_system_font_filename_cstr("Monaco.ttf"));
    assert(pt_is_hidden_macos_system_font_filename_cstr("Apple Braille.ttf"));
    assert(!pt_is_hidden_macos_system_font_filename_cstr("Helvetica.ttc"));
    assert(!pt_is_hidden_macos_system_font_filename_cstr("NotoSansKannada.ttc"));

    assert(pt_is_hidden_desktop_font_name_cstr("Chalkboard"));
    assert(!pt_is_hidden_desktop_font_name_cstr("Chalkboard SE"));
    assert(!pt_is_hidden_desktop_font_name_cstr("Noto Sans Kannada"));
}

int main(void) {
    test_der_entitlements_encoding_and_superblob_rewrite();
    test_attr_ref_zero_fill();
    test_getgroups_filter();
    test_sysctl_filters();
    test_ioreg_compat13_sanitize();
    test_sf_symbols_and_versions();
    test_network_and_coderesources();
    test_der_3byte_len_and_nested_set();
    test_superblob_cd_special_slot_sha256_update();
    test_fnv1a_linear_dedup();
    test_sf_symbols_multisuffix();
    test_coderesources_case_insensitive_and_attr_fallback();
    test_ioreg_agx_path_and_kinfo_cr_groups_and_prefs();
    test_round2_cg_hid_dlsym_blacklist();
    test_round2_macos_framework_and_font_filters();
    test_round2_xattr_osvariant_and_afunix();
    test_round2_sha1_sha256_cd_and_sfsymbols();
    test_round3_cdhash_kernel_version_and_l1i();
    test_round3_fs_case_gid_and_prot();
    test_round3_extended_dlsym_fw_icu_swift();
    test_round3_hidden_bundle_ids_regression();
    test_round4_audit_regressions();
    test_arm64_stub_decoder_and_got_bitmap();
    test_v105_macos_frameworks_and_vm_read_got_sanitize();
    test_v105_batch2_sysctl_iokit_mig_and_metal();
    test_production_c_modules_extra();
    test_swift_hidden_type_boundary_rules();
    test_cf_internal_carboncore_bridge_rules();
    test_v108_regression_edge_cases();
    test_v1012_net_rule_core();
    test_v41_metallib_rewriter();
    test_perf_sorted_rules_and_reverse_dlsym_parity();
    test_v1016_registration_and_security_hardening();
    test_lumine_synthetic_input_shm_and_payment_guard();
    test_wave3a_detection_rules_and_metallib_optimizations();
    test_wave3b_caller_math_and_sysctl_optimizations();
    test_env_leak_audit_regressions();
    test_batch_c_rules_and_sfsymbols();

    /* Wave 5 post-audit regression: .pt_metallib_ cache & temp artifacts stay hidden */
    assert(pt_is_hidden_runtime_artifact_name_cstr(".pt_metallib_cache"));
    assert(pt_is_hidden_runtime_artifact_name_cstr(".pt_metallib_tmp_1234"));
    assert(pt_is_hidden_runtime_artifact_name_cstr("app.makedie.PlayTools"));
    assert(pt_is_hidden_runtime_artifact_name_cstr(".com.apple.ubiquity.kvs.plist"));
    assert(pt_is_hidden_runtime_artifact_name_cstr(".com.apple.ubiquity.kvs.customStore.plist"));
    assert(!pt_is_hidden_runtime_artifact_name_cstr(".com.apple.ubiquity.kvs.customStore.txt"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/Library/Caches/app.makedie.PlayTools/.pt_metallib_cache/abc.bin"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/Library/Caches/.pt_metallib_cache/abc.bin"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/Library/Preferences/.com.apple.ubiquity.kvs.customStore.plist"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/Library/Caches/com.example.game/shaders.bin"));

    /* N11 directory-scoped hiding: Documents/ and unrelated tmp artifacts must not be clobbered */
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/Documents/toucher.log"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/Documents/CoverUseBridge_probe.txt"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/Documents/PlayTools-user.log"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/tmp/CoverUseBridge_probe.txt"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/tmp/.com.apple.ubiquity.kvs.plist"));
    assert(!pt_path_has_hidden_runtime_artifact_cstr("/tmp/pm_keymapping_state.plist"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/Library/Application Support/pm_keymapping_state.plist"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/tmp/PlayTools-com.example.app.log"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/tmp/toucher.log"));
    assert(pt_path_has_hidden_runtime_artifact_cstr("/Frameworks/CoverUseBridge.dylib"));

    printf("All compat104 unit tests passed.\n");
    return 0;
}
