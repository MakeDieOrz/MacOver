//
//  PTFSPathResolver.m
//  PlayTools
//

#import "PTFSInternal.h"
#import "PTSystemSpooferInternal.h"
#import "PTDyldInternal.h"

static os_unfair_lock s_image_path_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_image_path_ptr_cache = NULL;
static CFMutableDictionaryRef s_image_path_str_cache = NULL;

#define PT_FW_REDIRECT_CACHE_SLOTS 128U
#define PT_FW_REDIRECT_MAX_LEN 256U

typedef struct {
    uint64_t hash;
    uint16_t key_len;
    uint16_t val_len;
    BOOL valid;
    char key[PT_FW_REDIRECT_MAX_LEN];
    char val[PT_FW_REDIRECT_MAX_LEN];
} pt_fw_redirect_cache_entry_t;

static os_unfair_lock s_fw_redirect_lock = OS_UNFAIR_LOCK_INIT;
static pt_fw_redirect_cache_entry_t s_fw_redirect_cache[PT_FW_REDIRECT_CACHE_SLOTS];

static uint64_t pt_fnv1a_cstr(const char *s, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)(unsigned char)s[i];
        h *= 1099511628211ULL;
    }
    return h;
}

__attribute__((visibility("hidden"))) BOOL pt_is_path_inside_app_containers(const char *abs_path);

static inline const char *pt_strip_data_vol_prefix(const char *p) {
    return (p != NULL && strncasecmp(p, "/System/Volumes/Data/", 21) == 0) ? (p + 20) : p;
}

static inline const char *pt_strip_data_vol_and_trim(const char *p, size_t *out_len) {
    p = pt_strip_data_vol_prefix(p);
    size_t len = strlen(p);
    while (len > 1 && p[len - 1] == '/') {
        len--;
    }
    *out_len = len;
    return p;
}

static inline const char *pt_maybe_lex_norm(const char *p, char *buf, size_t cap, BOOL *out_norm) {
    BOOL did_norm = NO;
    if (p != NULL && p[0] == '/' && pt_needs_lexical_norm(p)) {
        const char *collapsed = pt_normalize_lexical_path(p, buf, cap);
        if (collapsed != NULL) {
            p = collapsed;
            did_norm = YES;
        }
    }
    if (out_norm != NULL) {
        *out_norm = did_norm;
    }
    return p;
}

static inline BOOL pt_copy_lex_normalized(const char *src, char *dst, size_t dst_cap) {
    if (pt_needs_lexical_norm(src)) {
        return pt_normalize_lexical_path(src, dst, dst_cap) != NULL;
    }
    return strlcpy(dst, src, dst_cap) < dst_cap;
}

static inline const char *pt_match_dir_ci(const char *path, const char *prefix, size_t plen) {
    if (plen > 0 && strncasecmp(path, prefix, plen) == 0 &&
        (path[plen] == '/' || path[plen] == '\0')) {
        return path + plen;
    }
    return NULL;
}

static inline const char *pt_match_virtual_pair(const char *work,
                                                const char *p1, size_t l1,
                                                const char *p2, size_t l2) {
    const char *m = pt_match_dir_ci(work, p1, l1);
    return (m != NULL) ? m : pt_match_dir_ci(work, p2, l2);
}

static BOOL pt_is_valid_group_entry_name(const char *name, size_t len) {
    if (name == NULL || len == 0U || len > 255U || name[0] == '.') {
        return NO;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)name[i];
        BOOL ok = ((c >= '0' && c <= '9') ||
                   (c >= 'A' && c <= 'Z') ||
                   (c >= 'a' && c <= 'z') ||
                   c == '.' || c == '-' || c == '_');
        if (!ok) {
            return NO;
        }
        if (c == '.' && i + 1U < len && name[i + 1U] == '.') {
            return NO;
        }
    }
    return YES;
}

static BOOL pt_is_valid_app_group_bundle_id(const char *bid) {
    if (bid == NULL || !pt_is_valid_group_entry_name(bid, strlen(bid))) {
        return NO;
    }
    static const char * const kReservedPrefixes[] = { "app.makedie", "io.playcover", "com.apple" };
    for (size_t i = 0; i < sizeof(kReservedPrefixes) / sizeof(kReservedPrefixes[0]); i++) {
        const char *rp = kReservedPrefixes[i];
        size_t rlen = strlen(rp);
        if (strncasecmp(bid, rp, rlen) == 0 && (bid[rlen] == '\0' || bid[rlen] == '.')) {
            return NO;
        }
    }
    return YES;
}

static void pt_maybe_init_test_group_root_locked(void) {
    if (atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire) > 0) {
        return;
    }
    const char *test_group_root = pt_raw_getenv("PLAYTOOLS_TEST_GROUP_CONTAINERS_ROOT");
    if (test_group_root != NULL && test_group_root[0] == '/') {
        size_t glen = 0;
        test_group_root = pt_strip_data_vol_and_trim(test_group_root, &glen);
        if (glen > 0 && glen < sizeof(s_real_group_containers_root)) {
            memcpy(s_real_group_containers_root, test_group_root, glen);
            s_real_group_containers_root[glen] = '\0';
            atomic_store_explicit(&s_real_group_containers_root_len, glen, memory_order_release);
        }
    }
}

static _Thread_local int s_tls_data_map_init_depth = 0;

__attribute__((visibility("hidden"))) BOOL pt_ensure_data_container_map(void) {
    int st = atomic_load_explicit(&s_data_map_state, memory_order_acquire);
    if (st != 0) {
        return (st == 1);
    }
    if (s_tls_data_map_init_depth > 0) {
        return NO;
    }
    os_unfair_lock_lock(&s_container_map_lock);
    st = atomic_load_explicit(&s_data_map_state, memory_order_relaxed);
    if (st != 0) {
        os_unfair_lock_unlock(&s_container_map_lock);
        return (st == 1);
    }
    pt_enter_internal_scope();
    pt_enter_early_init_no_getpwuid();
    s_tls_data_map_init_depth++;

    pt_maybe_init_test_group_root_locked();

    const char *test_data = pt_raw_getenv("PLAYTOOLS_TEST_DATA_CONTAINER");
    const char *raw_home = NULL;
    BOOL is_test_override = NO;
    if (test_data != NULL && test_data[0] != '\0') {
        raw_home = test_data;
        is_test_override = YES;
    } else {
        raw_home = pt_raw_getenv("CFFIXED_USER_HOME");
        if (raw_home == NULL || raw_home[0] == '\0') {
            raw_home = pt_raw_getenv("HOME");
        }
    }

    BOOL ready = NO;
    if ((is_test_override && raw_home[0] == '/') ||
        (raw_home != NULL && strstr(raw_home, "/Library/Containers/") != NULL)) {
        size_t home_len = 0;
        raw_home = pt_strip_data_vol_and_trim(raw_home, &home_len);
        if (home_len > 0 && home_len < sizeof(s_real_data_container_dir)) {
            memcpy(s_real_data_container_dir, raw_home, home_len);
            s_real_data_container_dir[home_len] = '\0';
            s_real_data_container_len = home_len;

            char real_tmp[PATH_MAX];
            snprintf(real_tmp, sizeof(real_tmp), "%s/tmp", s_real_data_container_dir);
            mkdir(real_tmp, 0755);

            char data_uuid[40];
            pt_format_deterministic_uuid(s_real_data_container_dir,
                                         0x517cc1b727220a95ULL,
                                         0x2545f4914f6cdd1dULL,
                                         data_uuid);

            snprintf(s_virtual_var_data_dir, sizeof(s_virtual_var_data_dir),
                     "/var/mobile/Containers/Data/Application/%s", data_uuid);
            s_virtual_var_data_len = strlen(s_virtual_var_data_dir);

            snprintf(s_virtual_private_data_dir, sizeof(s_virtual_private_data_dir),
                     "/private/var/mobile/Containers/Data/Application/%s", data_uuid);
            s_virtual_private_data_len = strlen(s_virtual_private_data_dir);

            snprintf(s_virtual_tmpdir, sizeof(s_virtual_tmpdir),
                     "%s/tmp/", s_virtual_private_data_dir);

            if (atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire) == 0) {
                const char *containers_marker = strstr(s_real_data_container_dir, "/Library/Containers/");
                char bid[256];
                bid[0] = '\0';
                (void)pt_read_main_bundle_id_early(bid, sizeof(bid));
                if (bid[0] == '\0' && containers_marker != NULL) {
                    const char *cid_start = containers_marker + 20;
                    const char *cid_end = strchr(cid_start, '/');
                    size_t cid_len = (cid_end != NULL) ? (size_t)(cid_end - cid_start) : strlen(cid_start);
                    if (cid_len > 0 && cid_len < sizeof(bid)) {
                        memcpy(bid, cid_start, cid_len);
                        bid[cid_len] = '\0';
                    }
                }
                if (pt_is_valid_app_group_bundle_id(bid)) {
                    int gn = 0;
                    if (containers_marker != NULL && containers_marker > s_real_data_container_dir) {
                        size_t prefix_len = (size_t)(containers_marker - s_real_data_container_dir);
                        gn = snprintf(s_real_group_containers_root, sizeof(s_real_group_containers_root),
                                      "%.*s/Library/Containers/app.makedie.MacOver/AppGroups/%s",
                                      (int)prefix_len, s_real_data_container_dir, bid);
                    } else {
                        const char *host_root = pt_get_host_user_root_cstr();
                        if (host_root != NULL && host_root[0] == '/') {
                            gn = snprintf(s_real_group_containers_root, sizeof(s_real_group_containers_root),
                                          "%s/Library/Containers/app.makedie.MacOver/AppGroups/%s",
                                          host_root, bid);
                        }
                    }
                    if (gn > 0 && (size_t)gn < sizeof(s_real_group_containers_root)) {
                        atomic_store_explicit(&s_real_group_containers_root_len, (size_t)gn, memory_order_release);
                    }
                }
            }

            atomic_store_explicit(&s_data_map_state, 1, memory_order_release);
            ready = YES;
        }
    }
    s_tls_data_map_init_depth--;
    pt_leave_early_init_no_getpwuid();
    pt_leave_internal_scope();
    os_unfair_lock_unlock(&s_container_map_lock);
    return ready;
}

static const pt_group_container_entry_t *pt_group_register_dir_locked(const char *real_group_dir) {
    if (real_group_dir == NULL || real_group_dir[0] != '/') {
        return NULL;
    }
    size_t len = 0;
    const char *p = pt_strip_data_vol_and_trim(real_group_dir, &len);
    if (len <= 1 || len >= PATH_MAX) {
        return NULL;
    }
    for (size_t i = 0; i < s_group_map_count; i++) {
        if (s_group_map[i].real_len == len &&
            strncmp(s_group_map[i].real_dir, p, len) == 0) {
            return &s_group_map[i];
        }
    }
    if (s_group_map_count >= PT_MAX_GROUP_CONTAINERS) {
        return NULL;
    }
    pt_group_container_entry_t *entry = &s_group_map[s_group_map_count];
    memcpy(entry->real_dir, p, len);
    entry->real_dir[len] = '\0';
    entry->real_len = len;

    const char *slash = strrchr(entry->real_dir, '/');
    const char *group_id = (slash != NULL && slash[1] != '\0') ? (slash + 1) : entry->real_dir;
    pt_format_deterministic_uuid(group_id,
                                 0x94d049bb133111ebULL,
                                 0xbf58476d1ce4e5b9ULL,
                                 entry->uuid);

    snprintf(entry->virt_var, sizeof(entry->virt_var),
             "/var/mobile/Containers/Shared/AppGroup/%s", entry->uuid);
    entry->virt_var_len = strlen(entry->virt_var);

    snprintf(entry->virt_priv, sizeof(entry->virt_priv),
             "/private/var/mobile/Containers/Shared/AppGroup/%s", entry->uuid);
    entry->virt_priv_len = strlen(entry->virt_priv);

    s_group_map_count++;
    atomic_store_explicit(&s_group_map_nonempty, true, memory_order_release);
    return entry;
}

static const char *pt_group_format_virtual(const pt_group_container_entry_t *entry,
                                           const char *suffix,
                                           char *buf,
                                           size_t bufsize,
                                           BOOL use_private_prefix) {
    if (entry == NULL || buf == NULL || bufsize == 0) {
        return NULL;
    }
    const char *prefix = use_private_prefix ? entry->virt_priv : entry->virt_var;
    int n = snprintf(buf, bufsize, "%s%s", prefix, (suffix != NULL) ? suffix : "");
    return (n >= 0 && (size_t)n < bufsize) ? buf : NULL;
}

static const char *pt_group_match_known_locked(const char *cand,
                                                 char *buf,
                                                 size_t bufsize,
                                                 BOOL use_private_prefix) {
    if (cand == NULL || cand[0] != '/') {
        return NULL;
    }
    for (size_t i = 0; i < s_group_map_count; i++) {
        const pt_group_container_entry_t *e = &s_group_map[i];
        const char *suffix = pt_match_prefix_modulo_private(cand, e->real_dir, e->real_len);
        if (suffix != NULL) {
            return pt_group_format_virtual(e, suffix, buf, bufsize, use_private_prefix);
        }
    }
    return NULL;
}

static BOOL pt_group_extract_root_candidate(const char *cand,
                                            size_t root_len,
                                            char out_group_dir[PATH_MAX],
                                            const char **out_suffix) {
    if (cand == NULL || cand[0] != '/' || root_len == 0) {
        return NO;
    }
    const char *sub = pt_match_prefix_modulo_private(cand, s_real_group_containers_root, root_len);
    if (sub == NULL || sub[0] != '/') {
        return NO;
    }
    const char *gid = sub + 1;
    if (gid[0] == '\0' || gid[0] == '/') {
        return NO;
    }
    const char *slash = strchr(gid, '/');
    size_t gid_len = (slash != NULL) ? (size_t)(slash - gid) : strlen(gid);
    if (!pt_is_valid_group_entry_name(gid, gid_len)) {
        return NO;
    }
    int n = snprintf(out_group_dir, PATH_MAX, "%s/%.*s",
                     s_real_group_containers_root, (int)gid_len, gid);
    if (n <= 0 || (size_t)n >= PATH_MAX) {
        return NO;
    }
    if (out_suffix != NULL) {
        *out_suffix = (slash != NULL) ? slash : "";
    }
    return YES;
}

static const char *pt_group_try_virtualize_known_or_root(const char *p,
                                                        char *buf,
                                                        size_t bufsize,
                                                        BOOL use_private_prefix) {
    if (p == NULL || p[0] != '/' || buf == NULL || bufsize == 0) {
        return NULL;
    }
    if (strncmp(p, "/System/", 8) == 0 || strncmp(p, "/usr/", 5) == 0 || strncmp(p, "/dev/", 5) == 0) {
        return NULL;
    }
    BOOL suspended = pt_other_threads_may_be_suspended();
    BOOL has_known = atomic_load_explicit(&s_group_map_nonempty, memory_order_acquire);
    size_t root_len = atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire);
    if (!has_known) {
        if (suspended || root_len == 0 ||
            pt_match_prefix_modulo_private(p, s_real_group_containers_root, root_len) == NULL) {
            return NULL;
        }
    }
    if (suspended) {
        if (!os_unfair_lock_trylock(&s_group_map_lock)) {
            return NULL;
        }
    } else {
        os_unfair_lock_lock(&s_group_map_lock);
    }
    const char *res = pt_group_match_known_locked(p, buf, bufsize, use_private_prefix);
    if (res == NULL && strncmp(p, "/private/", 9) == 0) {
        res = pt_group_match_known_locked(p + 8, buf, bufsize, use_private_prefix);
    }
    os_unfair_lock_unlock(&s_group_map_lock);
    if (res != NULL || suspended || root_len == 0) {
        return res;
    }
    char group_dir[PATH_MAX];
    const char *suffix = NULL;
    if (!pt_group_extract_root_candidate(p, root_len, group_dir, &suffix) &&
        !(strncmp(p, "/private/", 9) == 0 &&
          pt_group_extract_root_candidate(p + 8, root_len, group_dir, &suffix))) {
        return NULL;
    }
    pt_enter_internal_scope();
    struct stat gst;
    BOOL valid_dir = (lstat(group_dir, &gst) == 0 && S_ISDIR(gst.st_mode));
    pt_leave_internal_scope();
    if (!valid_dir) {
        return NULL;
    }
    os_unfair_lock_lock(&s_group_map_lock);
    const pt_group_container_entry_t *entry = pt_group_register_dir_locked(group_dir);
    if (entry != NULL) {
        res = pt_group_format_virtual(entry, suffix, buf, bufsize, use_private_prefix);
    }
    os_unfair_lock_unlock(&s_group_map_lock);
    return res;
}

static os_unfair_lock s_group_scan_lock = OS_UNFAIR_LOCK_INIT;
static _Thread_local int s_tls_group_scan_depth = 0;

static void pt_collect_declared_app_groups_unlocked(size_t root_len,
                                                    char (*out_dirs)[PATH_MAX],
                                                    size_t max_dirs,
                                                    size_t *inout_count) {
    const char *user_root = pt_get_host_user_root_cstr();
    char bid[256];
    bid[0] = '\0';
    @autoreleasepool {
        NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
        if (mainBid.length > 0) {
            strlcpy(bid, [mainBid UTF8String], sizeof(bid));
        } else {
            (void)pt_read_main_bundle_id_early(bid, sizeof(bid));
        }
        if (user_root == NULL || bid[0] == '\0' || root_len == 0) {
            return;
        }
        char ent_path[PATH_MAX];
        int en = snprintf(ent_path, sizeof(ent_path),
                          "%s/Library/Containers/app.makedie.MacOver/Entitlements/%s.plist",
                          user_root, bid);
        if (en <= 0 || (size_t)en >= sizeof(ent_path)) {
            return;
        }
        pt_enter_internal_scope();
        int fd = open(ent_path, O_RDONLY | O_NOFOLLOW);
        size_t len = 0;
        size_t map_size = 0;
        uint8_t *bytes = (fd >= 0) ? pt_read_fd_plist_bytes(fd, &len, &map_size) : NULL;
        if (fd >= 0) {
            close(fd);
        }
        pt_leave_internal_scope();
        if (bytes != NULL && len > 0) {
            NSData *data = [NSData dataWithBytes:bytes length:len];
            munmap(bytes, map_size);
            id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                 options:NSPropertyListImmutable
                                                                  format:nil
                                                                   error:nil];
            if ([plist isKindOfClass:[NSDictionary class]]) {
                id groupsObj = ((NSDictionary *)plist)[@"com.apple.security.application-groups"];
                if ([groupsObj isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)groupsObj) {
                        if (*inout_count >= max_dirs) {
                            break;
                        }
                        if (![item isKindOfClass:[NSString class]]) {
                            continue;
                        }
                        const char *gid = [(NSString *)item UTF8String];
                        if (gid == NULL) {
                            continue;
                        }
                        size_t gid_len = strlen(gid);
                        if (!pt_is_valid_group_entry_name(gid, gid_len)) {
                            continue;
                        }
                        int gn = snprintf(out_dirs[*inout_count], PATH_MAX, "%s/%s",
                                          s_real_group_containers_root, gid);
                        if (gn > 0 && (size_t)gn < PATH_MAX) {
                            (*inout_count)++;
                        }
                    }
                }
            }
        } else if (bytes != NULL) {
            munmap(bytes, map_size);
        }
    }
}

static void pt_scan_group_containers_root_once(void) {
    size_t root_len = atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire);
    if (atomic_load_explicit(&s_group_root_scanned, memory_order_acquire) ||
        root_len == 0 ||
        s_tls_group_scan_depth > 0) {
        return;
    }
    os_unfair_lock_lock(&s_group_scan_lock);
    if (atomic_load_explicit(&s_group_root_scanned, memory_order_acquire)) {
        os_unfair_lock_unlock(&s_group_scan_lock);
        return;
    }
    s_tls_group_scan_depth++;
    char (*found_dirs)[PATH_MAX] = (char (*)[PATH_MAX])calloc(PT_MAX_GROUP_CONTAINERS, PATH_MAX);
    size_t found_count = 0;
    if (found_dirs != NULL) {
        pt_collect_declared_app_groups_unlocked(root_len, found_dirs, PT_MAX_GROUP_CONTAINERS, &found_count);
        pt_enter_internal_scope();
        DIR *dirp = opendir(s_real_group_containers_root);
        if (dirp != NULL) {
            struct dirent *ent = NULL;
            while ((ent = readdir(dirp)) != NULL && found_count < PT_MAX_GROUP_CONTAINERS) {
                if (ent->d_name[0] == '.') {
                    continue;
                }
                if (ent->d_type != DT_DIR && ent->d_type != DT_UNKNOWN && ent->d_type != DT_LNK) {
                    continue;
                }
                size_t dlen = strlen(ent->d_name);
                if (!pt_is_valid_group_entry_name(ent->d_name, dlen)) {
                    continue;
                }
                char child[PATH_MAX];
                int n = snprintf(child, sizeof(child), "%s/%s", s_real_group_containers_root, ent->d_name);
                if (n > 0 && (size_t)n < sizeof(child)) {
                    struct stat st;
                    if (lstat(child, &st) != 0 || !S_ISDIR(st.st_mode)) {
                        continue;
                    }
                    strlcpy(found_dirs[found_count], child, PATH_MAX);
                    found_count++;
                }
            }
            closedir(dirp);
        }
        pt_leave_internal_scope();
        if (found_count > 0) {
            os_unfair_lock_lock(&s_group_map_lock);
            for (size_t i = 0; i < found_count; i++) {
                pt_group_register_dir_locked(found_dirs[i]);
            }
            os_unfair_lock_unlock(&s_group_map_lock);
        }
        free(found_dirs);
    }
    atomic_store_explicit(&s_group_root_scanned, true, memory_order_release);
    s_tls_group_scan_depth--;
    os_unfair_lock_unlock(&s_group_scan_lock);
}

static BOOL pt_lookup_virtual_group_container(const char *work,
                                              char *out_real_dir,
                                              size_t out_real_dir_size,
                                              const char **out_suffix) {
    if (work == NULL) {
        return NO;
    }
    BOOL is_priv = (strncasecmp(work, "/private/var/mobile/Containers/Shared/AppGroup/", 47) == 0);
    BOOL is_var = (!is_priv && strncasecmp(work, "/var/mobile/Containers/Shared/AppGroup/", 39) == 0);
    if (!is_priv && !is_var) {
        return NO;
    }

    for (int pass = 0; pass < 2; pass++) {
        os_unfair_lock_lock(&s_group_map_lock);
        for (size_t i = 0; i < s_group_map_count; i++) {
            const pt_group_container_entry_t *e = &s_group_map[i];
            const char *vprefix = is_priv ? e->virt_priv : e->virt_var;
            size_t vlen = is_priv ? e->virt_priv_len : e->virt_var_len;
            if (pt_match_dir_ci(work, vprefix, vlen) != NULL) {
                if (out_real_dir != NULL && out_real_dir_size > 0) {
                    strlcpy(out_real_dir, e->real_dir, out_real_dir_size);
                }
                if (out_suffix != NULL) {
                    *out_suffix = work + vlen;
                }
                os_unfair_lock_unlock(&s_group_map_lock);
                return YES;
            }
        }
        os_unfair_lock_unlock(&s_group_map_lock);
        if (pass == 0 &&
            !atomic_load_explicit(&s_group_root_scanned, memory_order_acquire) &&
            atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire) > 0) {
            pt_scan_group_containers_root_once();
        } else {
            break;
        }
    }
    return NO;
}

__attribute__((visibility("hidden")))
const char *pt_register_and_virtualize_group_container(const char *real_group_path,
                                                       char *buf,
                                                       size_t bufsize,
                                                       BOOL use_private_prefix) {
    if (real_group_path == NULL || real_group_path[0] == '\0' || buf == NULL || bufsize == 0) {
        return real_group_path;
    }
    pt_ensure_data_container_map();

    char lex_buf[PATH_MAX];
    size_t len = 0;
    const char *p = pt_strip_data_vol_and_trim(pt_maybe_lex_norm(real_group_path, lex_buf, sizeof(lex_buf), NULL), &len);
    if (p[0] != '/' || len <= 1 || len >= PATH_MAX) {
        return real_group_path;
    }
    char clean[PATH_MAX];
    memcpy(clean, p, len);
    clean[len] = '\0';

    const char *existing = pt_group_try_virtualize_known_or_root(clean, buf, bufsize, use_private_prefix);
    if (existing != NULL) {
        return existing;
    }

    os_unfair_lock_lock(&s_group_map_lock);
    const pt_group_container_entry_t *entry = pt_group_register_dir_locked(clean);
    const char *virt = pt_group_format_virtual(entry, "", buf, bufsize, use_private_prefix);
    os_unfair_lock_unlock(&s_group_map_lock);
    return (virt != NULL) ? virt : real_group_path;
}

__attribute__((visibility("hidden")))
const char *pt_get_virtual_home_cstr(void) {
    if (!pt_ensure_data_container_map()) {
        return NULL;
    }
    return (s_real_data_container_len > 0) ? s_virtual_var_data_dir : NULL;
}

__attribute__((visibility("hidden")))
const char *pt_get_virtual_private_home_cstr(void) {
    if (!pt_ensure_data_container_map()) {
        return NULL;
    }
    return (s_real_data_container_len > 0) ? s_virtual_private_data_dir : NULL;
}

__attribute__((visibility("hidden")))
const char *pt_get_virtual_tmpdir_cstr(void) {
    if (!pt_ensure_data_container_map()) {
        return NULL;
    }
    return (s_real_data_container_len > 0) ? s_virtual_tmpdir : NULL;
}

static BOOL pt_is_clean_virtual_ancestor_dir(const char *p) {
    if (p == NULL || p[0] != '/') {
        return NO;
    }
    if (strncasecmp(p, "/private/", 9) == 0) {
        p += 8;
    }
    if (strncasecmp(p, "/var/", 5) != 0) {
        return NO;
    }
    size_t len = strlen(p);
    while (len > 1 && p[len - 1] == '/') {
        len--;
    }
    if (len >= 128) {
        return NO;
    }
    char clean[128];
    memcpy(clean, p, len);
    clean[len] = '\0';

    static const char * const kVirtualAncestors[] = {
        "/var/mobile",
        "/var/mobile/Containers",
        "/var/mobile/Containers/Data",
        "/var/mobile/Containers/Data/Application",
        "/var/mobile/Containers/Shared",
        "/var/mobile/Containers/Shared/AppGroup",
        "/var/containers",
        "/var/containers/Bundle",
        "/var/containers/Bundle/Application"
    };
    for (size_t i = 0; i < sizeof(kVirtualAncestors) / sizeof(kVirtualAncestors[0]); i++) {
        if (strcasecmp(clean, kVirtualAncestors[i]) == 0) {
            return YES;
        }
    }
    if (strncasecmp(clean, "/var/containers/Bundle/Application/", 35) == 0) {
        pt_ensure_bundle_path_map();
        if (s_virtual_bundle_uuid_parent_var[0] != '\0' &&
            strcasecmp(clean, s_virtual_bundle_uuid_parent_var) == 0) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_is_virtual_container_ancestor_dir(const char *path) {
    if (path == NULL || path[0] != '/') {
        return NO;
    }
    char lex_buf[PATH_MAX];
    return pt_is_clean_virtual_ancestor_dir(pt_maybe_lex_norm(path, lex_buf, sizeof(lex_buf), NULL));
}

static _Atomic bool s_has_synth_sysver = false;
static os_unfair_lock s_synth_sysver_lock = OS_UNFAIR_LOCK_INIT;
static char s_synth_sysver_path[PATH_MAX] = {0};
static char s_synth_sysver_ver[32] = {0};
static char s_synth_sysver_build[32] = {0};
static _Atomic dev_t s_synth_sysver_dev = 0;
static _Atomic ino_t s_synth_sysver_ino = 0;

__attribute__((visibility("hidden"))) BOOL pt_is_synth_system_version_path(const char *p) {
    if (p == NULL || !atomic_load_explicit(&s_has_synth_sysver, memory_order_acquire) ||
        strstr(p, ".pt_sysver_") == NULL) {
        return NO;
    }
    BOOL match = NO;
    os_unfair_lock_lock(&s_synth_sysver_lock);
    if (s_synth_sysver_path[0] != '\0') {
        const char *rem = pt_match_prefix_modulo_private(p, s_synth_sysver_path, strlen(s_synth_sysver_path));
        match = (rem != NULL && rem[0] == '\0');
    }
    os_unfair_lock_unlock(&s_synth_sysver_lock);
    return match;
}

__attribute__((visibility("hidden"))) BOOL pt_is_synth_system_version_stat(dev_t dev, ino_t ino) {
    if (!atomic_load_explicit(&s_has_synth_sysver, memory_order_acquire) || ino == 0) {
        return NO;
    }
    return (dev == atomic_load_explicit(&s_synth_sysver_dev, memory_order_relaxed) &&
            ino == atomic_load_explicit(&s_synth_sysver_ino, memory_order_relaxed));
}

__attribute__((visibility("hidden"))) void pt_normalize_synth_sysver_stat(struct stat *buf) {
    if (buf == NULL) {
        return;
    }
    static dev_t s_root_dev = 0;
    static dispatch_once_t s_root_once;
    dispatch_once(&s_root_once, ^{
        struct stat rst;
        if (stat("/", &rst) == 0) {
            s_root_dev = rst.st_dev;
        }
    });
    buf->st_uid = 0;
    buf->st_gid = 0;
    buf->st_mode = (buf->st_mode & ~(mode_t)07777) | (mode_t)0444;
    if (s_root_dev != 0) {
        buf->st_dev = s_root_dev;
    }
}

__attribute__((visibility("hidden")))
extern const char *pt_orig_dyld_shared_cache_file_path(void)
    __asm__("_dyld_shared_cache_file_path") __attribute__((weak_import));
extern bool pt_orig_dyld_shared_cache_contains_path(const char *path)
    __asm("__dyld_shared_cache_contains_path") __attribute__((weak_import));

static BOOL pt_dsc_match_prefix_suffix(const char *p, const char *base, const char **out_suffix) {
    if (p == NULL || base == NULL || base[0] == '\0') {
        return NO;
    }
    size_t blen = strlen(base);
    if (strncmp(p, base, blen) != 0) {
        return NO;
    }
    const char *rest = p + blen;
    if (*rest == '\0' || (*rest == '.' && strchr(rest, '/') == NULL)) {
        if (out_suffix != NULL) *out_suffix = rest;
        return YES;
    }
    return NO;
}

static BOOL pt_is_virtual_ios_dsc_file_path(const char *p, const char **out_suffix) {
    static const char *const kPrefixes[] = {
        "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e",
        "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64",
        "/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e",
        "/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64",
    };
    for (size_t i = 0; i < sizeof(kPrefixes) / sizeof(kPrefixes[0]); i++) {
        if (pt_dsc_match_prefix_suffix(p, kPrefixes[i], out_suffix)) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden"))) BOOL pt_is_host_dsc_file_path(const char *p, const char **out_suffix) {
    if (&pt_orig_dyld_shared_cache_file_path != NULL) {
        const char *host_dsc = pt_orig_dyld_shared_cache_file_path();
        if (host_dsc != NULL && pt_dsc_match_prefix_suffix(p, host_dsc, out_suffix)) {
            return YES;
        }
    }
    static const char *const kHostPrefixes[] = {
        "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64e",
        "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64",
    };
    for (size_t i = 0; i < sizeof(kHostPrefixes) / sizeof(kHostPrefixes[0]); i++) {
        if (pt_dsc_match_prefix_suffix(p, kHostPrefixes[i], out_suffix)) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden"))) BOOL pt_is_internal_redirect_path(const char *p) {
    if (p == NULL) {
        return NO;
    }
    if (pt_is_active_app_backup_file_path(p) ||
        pt_is_synth_system_version_path(p) ||
        pt_is_synth_code_resources_path(p) ||
        pt_is_synth_info_plist_path(p) ||
        pt_is_host_dsc_file_path(p, NULL) ||
        strcasecmp(p, "/System/Library/CoreServices/iOSSystemVersion.plist") == 0 ||
        strncasecmp(p, "/System/iOSSupport/", 19) == 0) {
        return YES;
    }
    if (strncasecmp(p, "/System/Library/Fonts/Supplemental/", 35) == 0) {
        const char *file = p + 35;
        return (file[0] != '\0' && pt_is_ios_present_supplemental_font_filename_cstr(file));
    }
    if (strncasecmp(p, "/System/Library/Fonts/", 22) == 0 && strchr(p + 22, '/') == NULL) {
        const char *file = p + 22;
        return (file[0] != '\0' && !pt_is_hidden_macos_system_font_filename_cstr(file));
    }
    return NO;
}

const char *pt_virtualize_path_for_app(const char *path, char *buf, size_t bufsize, BOOL use_private_prefix) {
    if (path == NULL || buf == NULL || bufsize == 0) {
        return path;
    }
    const char *dsc_sfx = NULL;
    if (pt_is_host_dsc_file_path(path, &dsc_sfx)) {
        const char *base = pt_ios_shared_cache_base_path();
        int n = snprintf(buf, bufsize, "%s%s", base, dsc_sfx != NULL ? dsc_sfx : "");
        return (n > 0 && (size_t)n < bufsize) ? buf : path;
    }
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    if (pt_is_virtual_ios_dsc_file_path(path, NULL)) {
        return path;
    }
    const char *p = pt_strip_data_vol_prefix(path);
    if (strncasecmp(p, "/System/iOSSupport/", 19) == 0) {
        p += 18;
    }
    if (pt_is_synth_system_version_path(p)) {
        size_t n = strlcpy(buf, "/System/Library/CoreServices/SystemVersion.plist", bufsize);
        return (n < bufsize) ? buf : path;
    }
    const char *synth_bundle_rel = pt_is_synth_code_resources_path(p)
        ? "/_CodeSignature/CodeResources"
        : (pt_is_synth_info_plist_path(p) ? "/Info.plist" : NULL);
    if (synth_bundle_rel != NULL) {
        const char *bprefix = use_private_prefix ? s_virtual_private_bundle_dir : s_virtual_var_bundle_dir;
        size_t bplen = use_private_prefix ? s_virtual_private_bundle_len : s_virtual_var_bundle_len;
        if (bplen > 0) {
            const char *joined = pt_join_path_fast(buf, bufsize, bprefix, bplen, synth_bundle_rel);
            if (joined != NULL) {
                return joined;
            }
        }
    }
    if (s_real_data_container_len > 0) {
        const char *suffix = pt_match_prefix_modulo_private(p, s_real_data_container_dir, s_real_data_container_len);
        if (suffix != NULL) {
            const char *prefix = use_private_prefix ? s_virtual_private_data_dir : s_virtual_var_data_dir;
            size_t plen = use_private_prefix ? s_virtual_private_data_len : s_virtual_var_data_len;
            const char *joined = pt_join_path_fast(buf, bufsize, prefix, plen, suffix);
            return (joined != NULL) ? joined : path;
        }
    }
    if (s_real_app_bundle_len > 0) {
        const char *suffix = pt_match_prefix_modulo_private(p, s_real_app_bundle_dir, s_real_app_bundle_len);
        if (suffix != NULL) {
            const char *prefix = use_private_prefix ? s_virtual_private_bundle_dir : s_virtual_var_bundle_dir;
            size_t plen = use_private_prefix ? s_virtual_private_bundle_len : s_virtual_var_bundle_len;
            const char *joined = pt_join_path_fast(buf, bufsize, prefix, plen, suffix);
            return (joined != NULL) ? joined : path;
        }
    }
    const char *backup_virt = pt_virtualize_app_backup_path(p, buf, bufsize, use_private_prefix);
    if (backup_virt != NULL) {
        return backup_virt;
    }
    const char *group_virt = pt_group_try_virtualize_known_or_root(p, buf, bufsize, use_private_prefix);
    if (group_virt != NULL) {
        return group_virt;
    }
    if (strcasecmp(p, "/System/Library/CoreServices/iOSSystemVersion.plist") == 0) {
        size_t n = strlcpy(buf, "/System/Library/CoreServices/SystemVersion.plist", bufsize);
        return (n < bufsize) ? buf : path;
    }
    if (strncasecmp(p, "/System/", 8) == 0 || strncasecmp(p, "/Library/", 9) == 0) {
        size_t plen = strlen(p);
        if (plen < bufsize) {
            memcpy(buf, p, plen + 1U);
            if (pt_collapse_macos_framework_versions_in_place_cstr(buf, bufsize) || p != path) {
                return buf;
            }
            return path;
        }
    }
    if (p != path) {
        size_t n = strlcpy(buf, p, bufsize);
        return (n < bufsize) ? buf : path;
    }
    return path;
}

__attribute__((visibility("hidden"))) BOOL pt_is_sensitive_host_fd_path(const char *path, const void *caller) {
    if (path == NULL || path[0] == '\0' || !pt_is_bypass_enabled()) {
        return NO;
    }
    if (pt_is_host_dsc_file_path(path, NULL) || pt_is_virtual_ios_dsc_file_path(path, NULL)) {
        return NO;
    }
    const char *p = pt_strip_data_vol_prefix(path);
    if (strncasecmp(p, "/System/iOSSupport/System/Library/", 34) == 0 ||
        strncasecmp(p, "/System/iOSSupport/usr/", 23) == 0) {
        p += 18;
    }
    if (pt_is_active_app_backup_file_path(p) ||
        pt_is_synth_system_version_path(p) ||
        pt_is_synth_code_resources_path(p) ||
        pt_is_synth_info_plist_path(p) ||
        strcasecmp(p, "/System/Library/CoreServices/iOSSystemVersion.plist") == 0) {
        return NO;
    }
    int is_sys_caller = -1;
    if (pt_is_hidden_normalized_path_cached_caller(p, caller, &is_sys_caller)) {
        return YES;
    }
    if (pt_is_hidden_dyld_image_name(p)) {
        return YES;
    }
    if (pt_is_path_inside_app_containers(p)) {
        return NO;
    }
    if (strncasecmp(p, "/Library/Application Support/MacOver", 36) == 0 ||
        strncasecmp(p, "/Library/Application Support/PlayCover", 38) == 0) {
        return YES;
    }
    static const char * const kHostSensitiveSubstrs[] = {
        "/Library/Containers/app.makedie.",
        "/Library/Preferences/app.makedie.",
        "/Library/Containers/io.playcover.",
        "/Library/Preferences/io.playcover."
    };
    for (size_t i = 0; i < sizeof(kHostSensitiveSubstrs) / sizeof(kHostSensitiveSubstrs[0]); i++) {
        if (strcasestr(p, kHostSensitiveSubstrs[i]) != NULL) {
            return YES;
        }
    }
    const char *user_root = pt_get_host_user_root_cstr();
    if (user_root != NULL) {
        size_t ur_len = strlen(user_root);
        if (ur_len > 1 && pt_match_dir_ci(p, user_root, ur_len) != NULL) {
            return YES;
        }
    }
    return NO;
}

// Lock-free write-once fast cache for immortal dyld image string pointers (zero TLV / zero lock on hit).
static _Atomic(const char *) s_img_fast_keys[256];
static _Atomic(const char *) s_img_fast_vals[256];

static inline void pt_img_fast_cache_try_publish(size_t slot, const char *raw_path, const char *sanitized) {
    if (raw_path == NULL || raw_path == (const char *)1 || sanitized == NULL) {
        return;
    }
    const char *expected = NULL;
    if (atomic_compare_exchange_strong_explicit(&s_img_fast_keys[slot],
                                                &expected,
                                                (const char *)1,
                                                memory_order_acq_rel,
                                                memory_order_relaxed)) {
        atomic_store_explicit(&s_img_fast_vals[slot], sanitized, memory_order_relaxed);
        atomic_store_explicit(&s_img_fast_keys[slot], raw_path, memory_order_release);
    }
}

#define PT_CSTR_SANITIZE_RING_SLOTS 8U
static _Thread_local char s_tls_cstr_sanitize_ring[PT_CSTR_SANITIZE_RING_SLOTS][PATH_MAX];
static _Thread_local size_t s_tls_cstr_sanitize_idx = 0;

static Boolean pt_cstr_cf_equal(const void *v1, const void *v2) {
    return strcmp((const char *)v1, (const char *)v2) == 0;
}

static CFHashCode pt_cstr_cf_hash(const void *v) {
    const char *s = (const char *)v;
    return (CFHashCode)pt_fnv1a_cstr(s, strlen(s));
}

static const CFDictionaryKeyCallBacks kPTImagePathCStrKeyCallBacks = {
    0, NULL, NULL, NULL, pt_cstr_cf_equal, pt_cstr_cf_hash
};

static const char *pt_copy_to_tls_cstr_ring(const char *src) {
    if (src == NULL) {
        return NULL;
    }
    size_t slot = s_tls_cstr_sanitize_idx;
    s_tls_cstr_sanitize_idx = (slot + 1U) % PT_CSTR_SANITIZE_RING_SLOTS;
    char *dst = s_tls_cstr_sanitize_ring[slot];
    strlcpy(dst, src, PATH_MAX);
    return dst;
}

static const char *pt_compute_sanitized_image_path(const char *raw_path,
                                                   char *transformed,
                                                   size_t transformed_cap,
                                                   BOOL *out_used_buf) {
    *out_used_buf = NO;
    const char *p = raw_path;
    for (int pass = 0; pass < 4; pass++) {
        if (strncmp(p, "/System/Volumes/Preboot/Cryptexes/OS/", 37) == 0) {
            p += 36;
        } else if (strncmp(p, "/System/Cryptexes/OS/", 21) == 0) {
            p += 20;
        } else if (strncmp(p, "/System/Volumes/Data/", 21) == 0) {
            p += 20;
        } else if (strncmp(p, "/System/iOSSupport/", 19) == 0) {
            p += 18;
        } else {
            break;
        }
    }

    const char *candidate = p;
    const char *bundle_suf = (s_real_app_bundle_len > 0) ? pt_match_prefix_modulo_private(p, s_real_app_bundle_dir, s_real_app_bundle_len) : NULL;
    const char *data_suf = (bundle_suf == NULL && s_real_data_container_len > 0) ? pt_match_prefix_modulo_private(p, s_real_data_container_dir, s_real_data_container_len) : NULL;
    if (bundle_suf != NULL) {
        int n = snprintf(transformed, transformed_cap, "%s%s",
                         s_virtual_private_bundle_dir, bundle_suf);
        if (n >= 0 && (size_t)n < transformed_cap) {
            candidate = transformed;
            *out_used_buf = YES;
        }
    } else if (data_suf != NULL) {
        int n = snprintf(transformed, transformed_cap, "%s%s",
                         s_virtual_private_data_dir, data_suf);
        if (n >= 0 && (size_t)n < transformed_cap) {
            candidate = transformed;
            *out_used_buf = YES;
        }
    } else if ((strncmp(p, "/System/", 8) == 0 || strncmp(p, "/Library/", 9) == 0)) {
        size_t plen = strlen(p);
        if (plen < transformed_cap) {
            char work[PATH_MAX];
            if (plen < sizeof(work)) {
                memcpy(work, p, plen + 1U);
                if (pt_collapse_macos_framework_versions_in_place_cstr(work, sizeof(work))) {
                    strlcpy(transformed, work, transformed_cap);
                    candidate = transformed;
                    *out_used_buf = YES;
                }
            }
        }
    } else {
        const char *group_virt = pt_group_try_virtualize_known_or_root(p, transformed, transformed_cap, YES);
        if (group_virt != NULL) {
            candidate = group_virt;
            *out_used_buf = YES;
        }
    }
    return candidate;
}

__attribute__((visibility("hidden")))
const char *pt_sanitize_image_path_for_app(const char *raw_path) {
    if (raw_path == NULL) {
        return NULL;
    }
    uintptr_t raw_u = (uintptr_t)raw_path;
    size_t fast_slot = (size_t)(((raw_u >> 3) ^ (raw_u >> 12)) & 255U);
    const char *k = atomic_load_explicit(&s_img_fast_keys[fast_slot], memory_order_acquire);
    if (k == raw_path) {
        return atomic_load_explicit(&s_img_fast_vals[fast_slot], memory_order_relaxed);
    }

    if (pt_other_threads_may_be_suspended()) {
        char transformed[PATH_MAX];
        BOOL used_buf = NO;
        const char *candidate = pt_compute_sanitized_image_path(raw_path, transformed, sizeof(transformed), &used_buf);
        if (!used_buf) {
            return candidate;
        }
        return pt_copy_to_tls_cstr_ring(candidate);
    }

    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();

    os_unfair_lock_lock(&s_image_path_lock);
    if (s_image_path_ptr_cache != NULL) {
        const void *cached = CFDictionaryGetValue(s_image_path_ptr_cache, raw_path);
        if (cached != NULL) {
            os_unfair_lock_unlock(&s_image_path_lock);
            pt_img_fast_cache_try_publish(fast_slot, raw_path, (const char *)cached);
            return (const char *)cached;
        }
    }
    os_unfair_lock_unlock(&s_image_path_lock);

    char transformed[PATH_MAX];
    BOOL used_buf = NO;
    const char *candidate = pt_compute_sanitized_image_path(raw_path, transformed, sizeof(transformed), &used_buf);

    os_unfair_lock_lock(&s_image_path_lock);
    if (s_image_path_ptr_cache == NULL) {
        s_image_path_ptr_cache = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
        s_image_path_str_cache = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kPTImagePathCStrKeyCallBacks, NULL);
    }
    const char *interned = NULL;
    if (!used_buf) {
        // candidate is either raw_path or a suffix pointer inside immortal raw_path.
        interned = candidate;
    } else if (s_image_path_str_cache != NULL) {
        const void *existing = CFDictionaryGetValue(s_image_path_str_cache, candidate);
        if (existing != NULL) {
            interned = (const char *)existing;
        } else if (CFDictionaryGetCount(s_image_path_str_cache) < 4096) {
            char *dup = strdup(candidate);
            if (dup != NULL) {
                CFDictionarySetValue(s_image_path_str_cache, dup, dup);
                interned = dup;
            }
        }
    }
    if (interned != NULL && s_image_path_ptr_cache != NULL &&
        CFDictionaryGetCount(s_image_path_ptr_cache) < 4096) {
        CFDictionarySetValue(s_image_path_ptr_cache, raw_path, interned);
        pt_img_fast_cache_try_publish(fast_slot, raw_path, interned);
    }
    os_unfair_lock_unlock(&s_image_path_lock);

    if (interned != NULL) {
        return interned;
    }
    // Cache full or allocation failed: return sanitized path in TLS ring without poisoning pointer caches.
    return pt_copy_to_tls_cstr_ring(candidate);
}

__attribute__((visibility("hidden")))
const char *pt_sanitize_image_path_for_cstr(const char *raw_path) {
    if (raw_path == NULL) {
        return NULL;
    }
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();

    size_t slot = s_tls_cstr_sanitize_idx;
    char *slot_buf = s_tls_cstr_sanitize_ring[slot];
    BOOL used_buf = NO;
    const char *candidate = pt_compute_sanitized_image_path(raw_path, slot_buf, PATH_MAX, &used_buf);
    if (candidate == raw_path) {
        return raw_path;
    }
    if (used_buf) {
        s_tls_cstr_sanitize_idx = (slot + 1U) % PT_CSTR_SANITIZE_RING_SLOTS;
        return slot_buf;
    }
    return pt_copy_to_tls_cstr_ring(candidate);
}

__attribute__((visibility("hidden")))
BOOL pt_is_virtual_container_path(const char *path) {
    if (path == NULL || path[0] != '/') {
        return NO;
    }
    char lex_buf[PATH_MAX];
    const char *work = pt_maybe_lex_norm(path, lex_buf, sizeof(lex_buf), NULL);
    if (strncasecmp(work, "/var/", 5) != 0 && strncasecmp(work, "/private/var/", 13) != 0) {
        return NO;
    }
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    if (s_real_data_container_len > 0 &&
        pt_match_virtual_pair(work, s_virtual_var_data_dir, s_virtual_var_data_len,
                              s_virtual_private_data_dir, s_virtual_private_data_len) != NULL) {
        return YES;
    }
    if (s_real_app_bundle_len > 0 &&
        pt_match_virtual_pair(work, s_virtual_private_bundle_dir, s_virtual_private_bundle_len,
                              s_virtual_var_bundle_dir, s_virtual_var_bundle_len) != NULL) {
        return YES;
    }
    return pt_lookup_virtual_group_container(work, NULL, 0, NULL);
}

static const char *pt_try_map_clean_virtual_container_path(const char *work, char *buf, size_t bufsize) {
    if (work == NULL || buf == NULL || bufsize == 0) {
        return NULL;
    }
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    if (s_real_data_container_len > 0) {
        const char *data_rel = pt_match_virtual_pair(work, s_virtual_var_data_dir, s_virtual_var_data_len,
                                                     s_virtual_private_data_dir, s_virtual_private_data_len);
        if (data_rel != NULL) {
            return pt_join_path_fast(buf, bufsize, s_real_data_container_dir, s_real_data_container_len, data_rel);
        }
    }
    if (s_real_app_bundle_len > 0) {
        const char *bundle_rel = pt_match_virtual_pair(work, s_virtual_private_bundle_dir, s_virtual_private_bundle_len,
                                                       s_virtual_var_bundle_dir, s_virtual_var_bundle_len);
        if (bundle_rel != NULL) {
            if (s_app_info_plist_in_contents && strcasecmp(bundle_rel, "/Info.plist") == 0) {
                bundle_rel = "/Contents/Info.plist";
            }
            return pt_join_path_fast(buf, bufsize, s_real_app_bundle_dir, s_real_app_bundle_len, bundle_rel);
        }
    }
    char real_group_dir[PATH_MAX];
    const char *suffix = NULL;
    if (pt_lookup_virtual_group_container(work, real_group_dir, sizeof(real_group_dir), &suffix)) {
        int n = snprintf(buf, bufsize, "%s%s", real_group_dir, (suffix != NULL) ? suffix : "");
        return (n >= 0 && (size_t)n < bufsize) ? buf : NULL;
    }
    return NULL;
}

__attribute__((visibility("hidden"))) BOOL pt_is_reverse_mapped_iossupport(const char *orig_path, const char *resolved_path) {
    if (orig_path == NULL || resolved_path == NULL || orig_path == resolved_path) {
        return NO;
    }
    return (strncasecmp(resolved_path, "/System/iOSSupport/System/Library/", 34) == 0 &&
            strncasecmp(orig_path, "/System/iOSSupport", 18) != 0);
}

static const char *pt_try_resolve_virtual_core_font_path(const char *path, char *buf, size_t bufsize) {
    if (path == NULL || buf == NULL || bufsize == 0 ||
        strncasecmp(path, "/System/Library/Fonts/Core/", 27) != 0) {
        return NULL;
    }
    const char *file = path + 27;
    if (file[0] == '\0' || strchr(file, '/') != NULL ||
        strcmp(file, ".") == 0 || strcmp(file, "..") == 0) {
        return NULL;
    }
    if (!pt_is_hidden_macos_system_font_filename_cstr(file)) {
        int n = snprintf(buf, bufsize, "/System/Library/Fonts/%s", file);
        if (n > 0 && (size_t)n < bufsize && access(buf, F_OK) == 0) {
            return buf;
        }
    }
    if (pt_is_ios_present_supplemental_font_filename_cstr(file)) {
        int n = snprintf(buf, bufsize, "/System/Library/Fonts/Supplemental/%s", file);
        if (n > 0 && (size_t)n < bufsize && access(buf, F_OK) == 0) {
            return buf;
        }
    }
    return NULL;
}

__attribute__((visibility("hidden")))
const char *pt_resolve_virtual_path(const char *path, char *buf, size_t bufsize) {
    if (path == NULL || buf == NULL || bufsize == 0 || path[0] != '/') {
        return path;
    }
    char lex_buf[PATH_MAX];
    BOOL was_normalized = NO;
    const char *work = pt_maybe_lex_norm(path, lex_buf, sizeof(lex_buf), &was_normalized);
    if (strncasecmp(work, "/var/", 5) == 0 || strncasecmp(work, "/private/var/", 13) == 0) {
        const char *mapped = pt_try_map_clean_virtual_container_path(work, buf, bufsize);
        if (mapped != NULL) {
            return mapped;
        }
        if (was_normalized && pt_is_clean_virtual_ancestor_dir(work)) {
            size_t wlen = strlen(work);
            if (wlen < bufsize) {
                memcpy(buf, work, wlen + 1);
                return buf;
            }
        }
        return path;
    }
    if ((strncasecmp(work, "/System/Library/Frameworks/", 27) == 0 ||
         strncasecmp(work, "/System/Library/PrivateFrameworks/", 34) == 0) &&
        access(work, F_OK) != 0) {
        int n = snprintf(buf, bufsize, "/System/iOSSupport%s", work);
        if (n > 0 && (size_t)n < bufsize &&
            (access(buf, F_OK) == 0 ||
             (&pt_orig_dyld_shared_cache_contains_path != NULL &&
              pt_orig_dyld_shared_cache_contains_path(buf)))) {
            return buf;
        }
    }
    const char *font_resolved = pt_try_resolve_virtual_core_font_path(work, buf, bufsize);
    if (font_resolved != NULL) {
        return font_resolved;
    }
    return path;
}

__attribute__((visibility("hidden")))
const char *pt_resolve_virtual_bundle_path(const char *path, char *buf, size_t bufsize) {
    return pt_resolve_virtual_path(path, buf, bufsize);
}


__attribute__((visibility("hidden"))) _Atomic uint8_t ue_status = 0;

__attribute__((visibility("hidden"))) const char *pt_fs_ue_fix_filename(const char *filename) {
    if (filename == NULL || atomic_load_explicit(&ue_status, memory_order_relaxed) != 2) {
        return filename;
    }
    static char UE_PATTERN[1024] = "//Users/";
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        getlogin_r(UE_PATTERN + 8, sizeof(UE_PATTERN) - 8);
    });
    char const* p = filename;
    char const* last_p = p;
    while ((p = strstr(p, UE_PATTERN))) {
        last_p = ++p;
    }
    return last_p;
}

__attribute__((visibility("hidden"))) BOOL pt_fd_is_sensitive(int fd, const void *caller) {
    if (fd < 0) {
        return NO;
    }
    if (pt_is_hidden_fd(fd)) {
        return !pt_is_effective_system_or_playtools_caller(caller);
    }
    if (!pt_is_bypass_enabled()) {
        return NO;
    }
    if (pt_is_effective_system_or_playtools_caller(caller)) {
        return NO;
    }
    int saved_errno = errno;
    char fd_path[PATH_MAX];
    if (fcntl(fd, F_GETPATH, fd_path) == -1) {
        errno = saved_errno;
        return NO;
    }
    BOOL sens = pt_is_sensitive_host_fd_path(fd_path, caller);
    errno = saved_errno;
    return sens;
}

static size_t pt_count_path_components(const char *p) {
    size_t count = 0;
    if (p == NULL) {
        return 0;
    }
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        count++;
        while (*p != '\0' && *p != '/') {
            p++;
        }
    }
    return count;
}

static const char *pt_strip_private_vol_prefix(const char *p) {
    if (p == NULL) {
        return NULL;
    }
    p = pt_strip_data_vol_prefix(p);
    if (strncmp(p, "/private/", 9) == 0) {
        p += 8;
    }
    return p;
}

static BOOL pt_is_true_prefix_ancestor(const char *real_base,
                                       const char *norm_work,
                                       size_t *out_common) {
    const char *rb = pt_strip_private_vol_prefix(real_base);
    const char *nw = pt_strip_private_vol_prefix(norm_work);
    if (rb == NULL || nw == NULL || nw[0] != '/' || nw[1] == '\0') {
        return NO;
    }
    size_t i = 0;
    while (rb[i] != '\0' && nw[i] != '\0' &&
           tolower((unsigned char)rb[i]) == tolower((unsigned char)nw[i])) {
        i++;
    }
    if (nw[i] == '\0' && (rb[i] == '/' || rb[i] == '\0')) {
        if (out_common != NULL) {
            *out_common = i;
        }
        return YES;
    }
    return NO;
}

static BOOL pt_compute_escaped_virtual_ancestor(const char *real_base,
                                                const char *virt_base,
                                                const char *norm_work,
                                                char *vbuf,
                                                size_t vbuf_size) {
    size_t common = 0;
    if (!pt_is_true_prefix_ancestor(real_base, norm_work, &common)) {
        return NO;
    }
    if (vbuf == NULL || vbuf_size == 0) {
        return YES;
    }
    const char *rb = pt_strip_private_vol_prefix(real_base);
    size_t up_levels = (rb != NULL && common < strlen(rb)) ? pt_count_path_components(rb + common) : 1;
    if (up_levels == 0) {
        up_levels = 1;
    }
    strlcpy(vbuf, virt_base, vbuf_size);
    for (size_t k = 0; k < up_levels; k++) {
        char *slash = strrchr(vbuf, '/');
        if (slash == NULL || slash <= vbuf + 12) { // keep at least "/private/var"
            break;
        }
        *slash = '\0';
    }
    return YES;
}

static _Atomic int s_has_ios_sysver_plist = -1;

static BOOL pt_has_ios_system_version_plist(void) {
    int cached = atomic_load_explicit(&s_has_ios_sysver_plist, memory_order_acquire);
    if (cached >= 0) {
        return cached == 1;
    }
    BOOL exists = (access("/System/Library/CoreServices/iOSSystemVersion.plist", F_OK) == 0);
    atomic_store_explicit(&s_has_ios_sysver_plist, exists ? 1 : 0, memory_order_release);
    return exists;
}

static BOOL pt_write_all_fd(int fd, const char *data, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = write(fd, data + written, len - written);
        if (n > 0) {
            written += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return NO;
        }
    }
    return YES;
}

static _Atomic uint32_t s_synth_sysver_staging_seq = 0U;

static BOOL pt_ensure_synthesized_system_version_plist(const char *ver,
                                                       const char *build,
                                                       char *out_buf,
                                                       size_t out_cap) {
    if (ver == NULL || ver[0] == '\0' || build == NULL || build[0] == '\0' ||
        out_buf == NULL || out_cap == 0) {
        return NO;
    }

    char cached_path[PATH_MAX] = {0};
    dev_t cached_dev = 0;
    ino_t cached_ino = 0;
    os_unfair_lock_lock(&s_synth_sysver_lock);
    if (s_synth_sysver_path[0] != '\0' &&
        strcmp(s_synth_sysver_ver, ver) == 0 &&
        strcmp(s_synth_sysver_build, build) == 0) {
        strlcpy(cached_path, s_synth_sysver_path, sizeof(cached_path));
        cached_dev = atomic_load_explicit(&s_synth_sysver_dev, memory_order_relaxed);
        cached_ino = atomic_load_explicit(&s_synth_sysver_ino, memory_order_relaxed);
    }
    os_unfair_lock_unlock(&s_synth_sysver_lock);

    if (cached_path[0] != '\0') {
        pt_enter_internal_scope();
        struct stat st;
        BOOL alive = (stat(cached_path, &st) == 0 && st.st_dev == cached_dev && st.st_ino == cached_ino);
        pt_leave_internal_scope();
        if (alive) {
            return strlcpy(out_buf, cached_path, out_cap) < out_cap;
        }
    }

    int copyright_year = 2025;
    if (pt_is_compat13_7_active()) {
        copyright_year = 2020;
    } else {
        int ver_major = (ver != NULL) ? atoi(ver) : 0;
        if (ver_major >= 26 && ver_major <= 99) {
            copyright_year = 2000 + ver_major;
        } else if (ver_major >= 14 && ver_major <= 25) {
            copyright_year = 2007 + ver_major;
        } else if (ver_major > 0 && ver_major <= 13) {
            copyright_year = 2020;
        } else {
            time_t now = time(NULL);
            struct tm gtm;
            if (gmtime_r(&now, &gtm) != NULL) {
                int cur_year = gtm.tm_year + 1900;
                if (cur_year >= 2025) {
                    copyright_year = cur_year;
                }
            }
        }
    }
    char copyright[32];
    snprintf(copyright, sizeof(copyright), "1983-%d Apple Inc.", copyright_year);
    char xml[1024];
    int xml_len = snprintf(xml, sizeof(xml),
                           "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                           "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                           "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                           "<plist version=\"1.0\">\n"
                           "<dict>\n"
                           "\t<key>ProductBuildVersion</key>\n"
                           "\t<string>%s</string>\n"
                           "\t<key>ProductCopyright</key>\n"
                           "\t<string>%s</string>\n"
                           "\t<key>ProductName</key>\n"
                           "\t<string>iPhone OS</string>\n"
                           "\t<key>ProductUserVisibleVersion</key>\n"
                           "\t<string>%s</string>\n"
                           "\t<key>ProductVersion</key>\n"
                           "\t<string>%s</string>\n"
                           "</dict>\n"
                           "</plist>\n",
                           build, copyright, ver, ver);
    if (xml_len <= 0 || (size_t)xml_len >= sizeof(xml)) {
        return NO;
    }

    pt_ensure_data_container_map();
    char container_tmp[PATH_MAX];
    char container_caches[PATH_MAX];
    char env_tmp_buf[PATH_MAX];
    char darwin_tmp_buf[PATH_MAX];
    const char *dirs[5] = { NULL, NULL, NULL, NULL, "/tmp" };
    if (s_real_data_container_len > 0) {
        int dn = snprintf(container_tmp, sizeof(container_tmp), "%s/tmp", s_real_data_container_dir);
        if (dn > 0 && (size_t)dn < sizeof(container_tmp)) {
            dirs[0] = container_tmp;
        }
        int cn = snprintf(container_caches, sizeof(container_caches), "%s/Library/Caches", s_real_data_container_dir);
        if (cn > 0 && (size_t)cn < sizeof(container_caches)) {
            dirs[1] = container_caches;
        }
    }
    const char *env_tmp = pt_raw_getenv("TMPDIR");
    if (env_tmp != NULL && env_tmp[0] == '/') {
        strlcpy(env_tmp_buf, env_tmp, sizeof(env_tmp_buf));
        size_t elen = strlen(env_tmp_buf);
        while (elen > 1 && env_tmp_buf[elen - 1] == '/') {
            env_tmp_buf[--elen] = '\0';
        }
        dirs[2] = env_tmp_buf;
    }
    size_t dlen = confstr(_CS_DARWIN_USER_TEMP_DIR, darwin_tmp_buf, sizeof(darwin_tmp_buf));
    if (dlen > 0 && dlen < sizeof(darwin_tmp_buf) && darwin_tmp_buf[0] == '/') {
        size_t tlen = strlen(darwin_tmp_buf);
        while (tlen > 1 && darwin_tmp_buf[tlen - 1] == '/') {
            darwin_tmp_buf[--tlen] = '\0';
        }
        dirs[3] = darwin_tmp_buf;
    }

    BOOL ok = NO;
    char chosen_path[PATH_MAX] = {0};
    struct stat chosen_st;
    memset(&chosen_st, 0, sizeof(chosen_st));
    pid_t pid = getpid();
    uint32_t seq = atomic_fetch_add_explicit(&s_synth_sysver_staging_seq, 1U, memory_order_relaxed);

    pt_enter_internal_scope();
    for (size_t i = 0; i < 5 && !ok; i++) {
        const char *dir = dirs[i];
        if (dir == NULL || dir[0] != '/') {
            continue;
        }
        if (i <= 1) {
            (void)mkdir(dir, 0700);
        }
        char target[PATH_MAX];
        char staging[PATH_MAX];
        int tn = snprintf(target, sizeof(target), "%s/.pt_sysver_%d_%s_%s.plist",
                          dir, (int)pid, ver, build);
        int sn = snprintf(staging, sizeof(staging), "%s/.pt_sysver_%d_%u_tmp.plist",
                          dir, (int)pid, (unsigned)seq);
        if (tn <= 0 || (size_t)tn >= sizeof(target) ||
            sn <= 0 || (size_t)sn >= sizeof(staging)) {
            continue;
        }
        int fd = pt_orig_open_nocancel(staging, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0) {
            continue;
        }
        BOOL wrote = pt_write_all_fd(fd, xml, (size_t)xml_len);
        (void)fchmod(fd, 0444);
        (void)close(fd);
        if (wrote && rename(staging, target) == 0 && stat(target, &chosen_st) == 0) {
            strlcpy(chosen_path, target, sizeof(chosen_path));
            ok = YES;
        } else {
            (void)unlink(staging);
        }
    }
    pt_leave_internal_scope();

    if (!ok) {
        return NO;
    }

    os_unfair_lock_lock(&s_synth_sysver_lock);
    strlcpy(s_synth_sysver_path, chosen_path, sizeof(s_synth_sysver_path));
    strlcpy(s_synth_sysver_ver, ver, sizeof(s_synth_sysver_ver));
    strlcpy(s_synth_sysver_build, build, sizeof(s_synth_sysver_build));
    atomic_store_explicit(&s_synth_sysver_dev, chosen_st.st_dev, memory_order_relaxed);
    atomic_store_explicit(&s_synth_sysver_ino, chosen_st.st_ino, memory_order_relaxed);
    atomic_store_explicit(&s_has_synth_sysver, 1, memory_order_release);
    size_t n = strlcpy(out_buf, s_synth_sysver_path, out_cap);
    os_unfair_lock_unlock(&s_synth_sysver_lock);
    return n < out_cap;
}

__attribute__((visibility("hidden"))) BOOL pt_is_path_inside_app_containers(const char *abs_path) {
    if (abs_path == NULL || abs_path[0] != '/') {
        return NO;
    }
    const char *work = pt_strip_data_vol_prefix(abs_path);
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    if (s_real_data_container_len > 0 &&
        pt_match_prefix_modulo_private(work, s_real_data_container_dir, s_real_data_container_len) != NULL) {
        return YES;
    }
    if (s_real_app_bundle_len > 0 &&
        pt_match_prefix_modulo_private(work, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) {
        return YES;
    }
    if (atomic_load_explicit(&s_group_map_nonempty, memory_order_acquire)) {
        BOOL in_group = NO;
        if (pt_other_threads_may_be_suspended()) {
            if (!os_unfair_lock_trylock(&s_group_map_lock)) {
                return NO;
            }
        } else {
            os_unfair_lock_lock(&s_group_map_lock);
        }
        for (size_t i = 0; i < s_group_map_count; i++) {
            if (s_group_map[i].real_len > 0 &&
                pt_match_prefix_modulo_private(work, s_group_map[i].real_dir, s_group_map[i].real_len) != NULL) {
                in_group = YES;
                break;
            }
        }
        os_unfair_lock_unlock(&s_group_map_lock);
        if (in_group) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_getattrlist_fullpath_raw(const char *path, char *out_buf, size_t out_cap) {
    if (path == NULL || path[0] == '\0' || out_buf == NULL || out_cap == 0) {
        return NO;
    }
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_FULLPATH;

    struct {
        uint32_t length;
        attrreference_t fullpath_ref;
        char space[PATH_MAX + 64];
    } abuf;
    abuf.length = 0U;
    abuf.fullpath_ref.attr_dataoffset = 0;
    abuf.fullpath_ref.attr_length = 0U;

    int saved_errno = errno;
    pt_enter_internal_scope();
    int rc = getattrlist(path, &al, &abuf, sizeof(abuf), 0);
    int gl_errno = errno;
    pt_leave_internal_scope();
    if (rc != 0) {
        errno = (gl_errno != 0) ? gl_errno : saved_errno;
        return NO;
    }
    errno = saved_errno;

    if (abuf.length < sizeof(uint32_t) + sizeof(attrreference_t) || abuf.length > sizeof(abuf)) {
        return NO;
    }
    if (abuf.fullpath_ref.attr_dataoffset <= 0 || abuf.fullpath_ref.attr_length == 0) {
        return NO;
    }
    uintptr_t ref_addr = (uintptr_t)&abuf.fullpath_ref;
    uintptr_t str_addr = ref_addr + (uintptr_t)abuf.fullpath_ref.attr_dataoffset;
    uintptr_t buf_end = (uintptr_t)&abuf + sizeof(abuf);
    if (str_addr < (uintptr_t)&abuf || str_addr >= buf_end) {
        return NO;
    }
    size_t max_avail = (size_t)(buf_end - str_addr);
    size_t copy_n = (abuf.fullpath_ref.attr_length < max_avail)
        ? (size_t)abuf.fullpath_ref.attr_length
        : max_avail;
    if (copy_n >= out_cap) {
        copy_n = out_cap - 1U;
    }
    memcpy(out_buf, (const void *)str_addr, copy_n);
    out_buf[copy_n] = '\0';
    return (out_buf[0] == '/');
}

static BOOL pt_canonicalize_container_escape(const char *norm, char *out_canon, size_t out_cap) {
    if (norm == NULL || norm[0] != '/' || out_canon == NULL || out_cap == 0 ||
        !pt_is_path_inside_app_containers(norm)) {
        return NO;
    }
    char real_buf[PATH_MAX];
    int saved_errno = errno;
    if (pt_getattrlist_fullpath_raw(norm, real_buf, sizeof(real_buf))) {
        errno = saved_errno;
        if (pt_is_path_inside_app_containers(real_buf)) {
            return NO;
        }
        return (strlcpy(out_canon, real_buf, out_cap) < out_cap);
    }
    if (errno != ENOENT) {
        errno = saved_errno;
        return NO;
    }

    char probe[PATH_MAX];
    if (strlcpy(probe, norm, sizeof(probe)) >= sizeof(probe)) {
        errno = saved_errno;
        return NO;
    }
    size_t norm_len = strlen(norm);
    for (;;) {
        char *slash = strrchr(probe, '/');
        if (slash == NULL || slash == probe) {
            errno = saved_errno;
            return NO;
        }
        *slash = '\0';
        size_t prefix_len = (size_t)(slash - probe);
        if (!pt_is_path_inside_app_containers(probe)) {
            errno = saved_errno;
            return NO;
        }
        char anc_buf[PATH_MAX];
        if (pt_getattrlist_fullpath_raw(probe, anc_buf, sizeof(anc_buf))) {
            errno = saved_errno;
            if (pt_is_path_inside_app_containers(anc_buf)) {
                return NO;
            }
            const char *tail = (prefix_len < norm_len) ? (norm + prefix_len) : "";
            char joined[PATH_MAX];
            int jn = snprintf(joined, sizeof(joined), "%s%s",
                              (strcmp(anc_buf, "/") == 0 && tail[0] == '/') ? "" : anc_buf,
                              tail);
            if (jn <= 0 || (size_t)jn >= sizeof(joined)) {
                return NO;
            }
            return pt_copy_lex_normalized(joined, out_canon, out_cap);
        }
        if (errno != ENOENT) {
            errno = saved_errno;
            return NO;
        }
    }
}

static _Atomic uint64_t s_fs_path_cache_gen = 1;

__attribute__((visibility("hidden"))) void pt_fs_invalidate_path_caches(void) {
    atomic_fetch_add_explicit(&s_fs_path_cache_gen, 1ULL, memory_order_acq_rel);
    pt_invalidate_cached_cwd();
}

__attribute__((visibility("hidden"))) uint64_t pt_fs_path_cache_generation(void) {
    return atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire);
}

#define PT_SAFE_DIR_CACHE_SLOTS 256U
#define PT_SAFE_DIR_MAX_LEN 512U

typedef struct {
    uint64_t gen;
    uint64_t hash;
    uint16_t len;
    char path[PT_SAFE_DIR_MAX_LEN];
} pt_safe_dir_cache_entry_t;

static os_unfair_lock s_safe_dir_lock = OS_UNFAIR_LOCK_INIT;
static pt_safe_dir_cache_entry_t s_safe_dir_cache[PT_SAFE_DIR_CACHE_SLOTS];

#define PT_INO_CACHE_SLOTS 8192U
#define PT_INO_CACHE_STRIPES 16U
#define PT_TLS_INO_CACHE_SLOTS 256U

typedef struct {
    uint64_t gen;
    dev_t dev;
    ino_t ino;
} pt_ino_cache_entry_t;

static os_unfair_lock s_ino_cache_locks[PT_INO_CACHE_STRIPES] = {
    OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT,
    OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT,
    OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT,
    OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT, OS_UNFAIR_LOCK_INIT
};
static pt_ino_cache_entry_t s_ino_cache[PT_INO_CACHE_SLOTS];
static _Thread_local pt_ino_cache_entry_t s_tls_ino_cache[PT_TLS_INO_CACHE_SLOTS];

static inline uint64_t pt_ino_cache_hash(dev_t dev, ino_t ino) {
    return ((uint64_t)ino * UINT64_C(11400714819323198485)) ^
           ((uint64_t)(uint32_t)dev * UINT64_C(2654435761));
}

__attribute__((visibility("hidden"))) BOOL pt_fs_is_cached_nonsensitive_ino(dev_t dev, ino_t ino) {
    if (ino == 0) {
        return NO;
    }
    uint64_t gen = atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire);
    uint64_t h = pt_ino_cache_hash(dev, ino);
    size_t tls_slot = (size_t)(h & (PT_TLS_INO_CACHE_SLOTS - 1U));
    pt_ino_cache_entry_t *te = &s_tls_ino_cache[tls_slot];
    if (te->gen == gen && te->dev == dev && te->ino == ino) {
        return YES;
    }
    size_t slot = (size_t)(h & (PT_INO_CACHE_SLOTS - 1U));
    os_unfair_lock *lk = &s_ino_cache_locks[slot & (PT_INO_CACHE_STRIPES - 1U)];
    os_unfair_lock_lock(lk);
    const pt_ino_cache_entry_t *e = &s_ino_cache[slot];
    BOOL hit = (e->gen == gen && e->dev == dev && e->ino == ino);
    os_unfair_lock_unlock(lk);
    if (hit) {
        te->gen = gen;
        te->dev = dev;
        te->ino = ino;
    }
    return hit;
}

__attribute__((visibility("hidden"))) void pt_fs_record_nonsensitive_ino(dev_t dev, ino_t ino, uint64_t expected_gen) {
    if (ino == 0) {
        return;
    }
    uint64_t cur_gen = atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire);
    if (cur_gen != expected_gen) {
        return;
    }
    uint64_t h = pt_ino_cache_hash(dev, ino);
    size_t tls_slot = (size_t)(h & (PT_TLS_INO_CACHE_SLOTS - 1U));
    s_tls_ino_cache[tls_slot].gen = expected_gen;
    s_tls_ino_cache[tls_slot].dev = dev;
    s_tls_ino_cache[tls_slot].ino = ino;
    size_t slot = (size_t)(h & (PT_INO_CACHE_SLOTS - 1U));
    os_unfair_lock *lk = &s_ino_cache_locks[slot & (PT_INO_CACHE_STRIPES - 1U)];
    os_unfair_lock_lock(lk);
    if (atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire) == expected_gen) {
        s_ino_cache[slot].gen = expected_gen;
        s_ino_cache[slot].dev = dev;
        s_ino_cache[slot].ino = ino;
    }
    os_unfair_lock_unlock(lk);
}

static _Atomic uint64_t s_cwd_inval_gen = 1;
static _Atomic bool s_cwd_cache_valid = false;
static os_unfair_lock s_cwd_cache_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t s_cached_cwd_gen = 0ULL;
static char s_cached_cwd[PATH_MAX];
static size_t s_cached_cwd_len = 0U;
static _Thread_local bool s_tls_per_thread_cwd = false;
static _Thread_local uint64_t s_tls_cwd_gen = 0ULL;
static _Thread_local size_t s_tls_cwd_len = 0U;
static _Thread_local char s_tls_cwd_buf[PATH_MAX];

__attribute__((visibility("hidden"))) void pt_set_tls_per_thread_cwd(BOOL active) {
    s_tls_per_thread_cwd = active ? true : false;
    s_tls_cwd_gen = 0ULL;
}

__attribute__((visibility("hidden"))) BOOL pt_has_tls_per_thread_cwd(void) {
    return s_tls_per_thread_cwd ? YES : NO;
}

__attribute__((visibility("hidden"))) void pt_invalidate_cached_cwd(void) {
    atomic_fetch_add_explicit(&s_cwd_inval_gen, 1ULL, memory_order_acq_rel);
    atomic_store_explicit(&s_cwd_cache_valid, false, memory_order_release);
    os_unfair_lock_lock(&s_cwd_cache_lock);
    s_cached_cwd_len = 0U;
    s_cached_cwd_gen = 0ULL;
    s_cached_cwd[0] = '\0';
    atomic_store_explicit(&s_cwd_cache_valid, false, memory_order_release);
    os_unfair_lock_unlock(&s_cwd_cache_lock);
}

__attribute__((visibility("hidden"))) BOOL pt_get_cached_cwd(char *out_buf, size_t out_cap) {
    if (out_buf == NULL || out_cap < 2U) {
        return NO;
    }
    bool per_thread_cwd = s_tls_per_thread_cwd;
    if (!per_thread_cwd && atomic_load_explicit(&s_cwd_cache_valid, memory_order_acquire)) {
        uint64_t cur_gen = atomic_load_explicit(&s_cwd_inval_gen, memory_order_acquire);
        if (s_tls_cwd_gen == cur_gen && s_tls_cwd_len > 0U && s_tls_cwd_len < out_cap) {
            memcpy(out_buf, s_tls_cwd_buf, s_tls_cwd_len + 1U);
            return YES;
        }
        os_unfair_lock_lock(&s_cwd_cache_lock);
        uint64_t locked_gen = atomic_load_explicit(&s_cwd_inval_gen, memory_order_acquire);
        if (atomic_load_explicit(&s_cwd_cache_valid, memory_order_relaxed) &&
            s_cached_cwd_gen != 0ULL && s_cached_cwd_gen == locked_gen &&
            s_cached_cwd_len > 0U && s_cached_cwd_len < out_cap) {
            memcpy(out_buf, s_cached_cwd, s_cached_cwd_len + 1U);
            memcpy(s_tls_cwd_buf, s_cached_cwd, s_cached_cwd_len + 1U);
            s_tls_cwd_len = s_cached_cwd_len;
            s_tls_cwd_gen = s_cached_cwd_gen;
            os_unfair_lock_unlock(&s_cwd_cache_lock);
            return YES;
        }
        os_unfair_lock_unlock(&s_cwd_cache_lock);
    }

    uint64_t gen_before = per_thread_cwd ? 0ULL : atomic_load_explicit(&s_cwd_inval_gen, memory_order_acquire);
    int saved_errno = errno;
    char resolved[PATH_MAX];
    resolved[0] = '\0';
    pt_enter_internal_scope();
    int cfd = pt_orig_open_nocancel(".", O_RDONLY | O_DIRECTORY);
    if (cfd < 0) {
        cfd = pt_orig_open_nocancel(".", O_RDONLY);
    }
    if (cfd >= 0) {
        if (fcntl(cfd, F_GETPATH, resolved) == -1) {
            resolved[0] = '\0';
        }
        close(cfd);
    }
    if (resolved[0] != '/' && getcwd(resolved, sizeof(resolved)) == NULL) {
        resolved[0] = '\0';
    }
    pt_leave_internal_scope();
    errno = saved_errno;

    if (resolved[0] != '/') {
        return NO;
    }
    size_t rlen = strlen(resolved);
    if (rlen >= out_cap) {
        return NO;
    }
    memcpy(out_buf, resolved, rlen + 1U);

    if (!per_thread_cwd && atomic_load_explicit(&s_cwd_inval_gen, memory_order_acquire) == gen_before) {
        os_unfair_lock_lock(&s_cwd_cache_lock);
        if (atomic_load_explicit(&s_cwd_inval_gen, memory_order_relaxed) == gen_before) {
            memcpy(s_cached_cwd, resolved, rlen + 1U);
            s_cached_cwd_len = rlen;
            s_cached_cwd_gen = gen_before;
            atomic_store_explicit(&s_cwd_cache_valid, true, memory_order_release);
        }
        os_unfair_lock_unlock(&s_cwd_cache_lock);
    }
    return YES;
}

static inline BOOL pt_rel_path_is_clean(const char *p) {
    if (p == NULL || p[0] == '\0' || p[0] == '/') {
        return NO;
    }
    const char *seg_start = p;
    for (const char *cur = p; ; cur++) {
        char c = *cur;
        if (c == '/' || c == '\0') {
            size_t seg_len = (size_t)(cur - seg_start);
            if (seg_len == 0U ||
                (seg_len == 1U && seg_start[0] == '.') ||
                (seg_len == 2U && seg_start[0] == '.' && seg_start[1] == '.')) {
                return NO;
            }
            if (c == '\0') {
                break;
            }
            seg_start = cur + 1;
        }
    }
    return YES;
}

#define PT_TLS_SAFE_DIR_SLOTS 4U
static _Thread_local pt_safe_dir_cache_entry_t s_tls_safe_dir_cache[PT_TLS_SAFE_DIR_SLOTS];

static inline void pt_safe_dir_cache_store(pt_safe_dir_cache_entry_t *dst,
                                             uint64_t gen,
                                             uint64_t hash,
                                             const char *dir_path,
                                             size_t dir_len) {
    dst->gen = gen;
    dst->hash = hash;
    dst->len = (uint16_t)dir_len;
    memcpy(dst->path, dir_path, dir_len);
    dst->path[dir_len] = '\0';
}

static BOOL pt_is_verified_safe_container_dir(const char *dir_path, size_t dir_len) {
    if (dir_path == NULL || dir_len == 0U || dir_len >= PT_SAFE_DIR_MAX_LEN || dir_path[0] != '/') {
        return NO;
    }
    uint64_t gen = atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire);
    uint64_t h = pt_fnv1a_cstr(dir_path, dir_len);
    size_t tls_slot = (size_t)(h & (PT_TLS_SAFE_DIR_SLOTS - 1U));
    pt_safe_dir_cache_entry_t *tc = &s_tls_safe_dir_cache[tls_slot];
    if (tc->gen == gen && tc->hash == h && tc->len == (uint16_t)dir_len &&
        memcmp(tc->path, dir_path, dir_len) == 0) {
        return YES;
    }
    size_t slot = (size_t)(h & (PT_SAFE_DIR_CACHE_SLOTS - 1U));

    os_unfair_lock_lock(&s_safe_dir_lock);
    const pt_safe_dir_cache_entry_t *cached = &s_safe_dir_cache[slot];
    if (cached->gen == gen && cached->hash == h && cached->len == (uint16_t)dir_len &&
        memcmp(cached->path, dir_path, dir_len) == 0) {
        os_unfair_lock_unlock(&s_safe_dir_lock);
        pt_safe_dir_cache_store(tc, gen, h, dir_path, dir_len);
        return YES;
    }
    os_unfair_lock_unlock(&s_safe_dir_lock);

    char dir_cstr[PT_SAFE_DIR_MAX_LEN];
    memcpy(dir_cstr, dir_path, dir_len);
    dir_cstr[dir_len] = '\0';

    const char *work = pt_strip_data_vol_prefix(dir_cstr);
    BOOL in_primary = (s_real_data_container_len > 0U &&
                       pt_match_prefix_modulo_private(work, s_real_data_container_dir,
                                                      s_real_data_container_len) != NULL) ||
                      (s_real_app_bundle_len > 0U &&
                       pt_match_prefix_modulo_private(work, s_real_app_bundle_dir,
                                                      s_real_app_bundle_len) != NULL);
    if (!in_primary) {
        return NO;
    }

    char real_buf[PATH_MAX];
    int saved_errno = errno;
    BOOL ok = pt_getattrlist_fullpath_raw(dir_cstr, real_buf, sizeof(real_buf));
    errno = saved_errno;
    if (!ok) {
        return NO;
    }
    if (!pt_is_path_inside_app_containers(real_buf)) {
        return NO;
    }
    const char *norm_stripped = pt_strip_private_vol_prefix(dir_cstr);
    const char *real_stripped = pt_strip_private_vol_prefix(real_buf);
    if (norm_stripped == NULL || real_stripped == NULL || strcasecmp(real_stripped, norm_stripped) != 0) {
        return NO;
    }

    if (atomic_load_explicit(&s_fs_path_cache_gen, memory_order_acquire) == gen) {
        os_unfair_lock_lock(&s_safe_dir_lock);
        pt_safe_dir_cache_store(&s_safe_dir_cache[slot], gen, h, dir_path, dir_len);
        os_unfair_lock_unlock(&s_safe_dir_lock);
        pt_safe_dir_cache_store(tc, gen, h, dir_path, dir_len);
    }
    return YES;
}

static BOOL pt_check_container_escape_to_virtual_ancestor(const char *start_path,
                                                        const char *collapsed_path,
                                                        const void *caller,
                                                        int *inout_is_sys_caller,
                                                        char *vbuf,
                                                        size_t vbuf_size,
                                                        const char **out_path) {
    if (!pt_is_bypass_enabled()) {
        return NO;
    }
    const char *raw_work = pt_strip_data_vol_prefix(start_path);
    const char *real_base = NULL;
    size_t real_len = 0;
    const char *virt_base = NULL;
    char grp_real[PATH_MAX];
    char grp_virt[136];

    if (s_real_data_container_len > 0 &&
        pt_match_prefix_modulo_private(raw_work, s_real_data_container_dir, s_real_data_container_len) != NULL) {
        real_base = s_real_data_container_dir;
        real_len = s_real_data_container_len;
        virt_base = s_virtual_private_data_dir;
    } else if (s_real_app_bundle_len > 0 &&
               pt_match_prefix_modulo_private(raw_work, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) {
        real_base = s_real_app_bundle_dir;
        real_len = s_real_app_bundle_len;
        virt_base = s_virtual_private_bundle_dir;
    } else if (atomic_load_explicit(&s_group_map_nonempty, memory_order_acquire)) {
        grp_real[0] = '\0';
        grp_virt[0] = '\0';
        BOOL locked = pt_other_threads_may_be_suspended()
            ? os_unfair_lock_trylock(&s_group_map_lock)
            : (os_unfair_lock_lock(&s_group_map_lock), YES);
        if (locked) {
            for (size_t i = 0; i < s_group_map_count; i++) {
                if (s_group_map[i].real_len > 0 &&
                    pt_match_prefix_modulo_private(raw_work, s_group_map[i].real_dir, s_group_map[i].real_len) != NULL) {
                    strlcpy(grp_real, s_group_map[i].real_dir, sizeof(grp_real));
                    strlcpy(grp_virt, s_group_map[i].virt_priv, sizeof(grp_virt));
                    real_base = grp_real;
                    real_len = strlen(grp_real);
                    virt_base = grp_virt;
                    break;
                }
            }
            os_unfair_lock_unlock(&s_group_map_lock);
        }
    }
    if (real_base == NULL) {
        return NO;
    }
    const char *norm_work = pt_strip_data_vol_prefix(collapsed_path);
    if (pt_match_prefix_modulo_private(norm_work, real_base, real_len) != NULL) {
        return NO;
    }
    if (*inout_is_sys_caller < 0) {
        *inout_is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
    }
    if (*inout_is_sys_caller == 0 &&
        pt_compute_escaped_virtual_ancestor(real_base, virt_base, norm_work, vbuf, vbuf_size)) {
        if (vbuf != NULL && vbuf_size > 0) {
            *out_path = vbuf;
        }
        return YES;
    }
    return NO;
}

__attribute__((noinline))
static BOOL pt_check_abs_escaped_virtual_ancestor_cold(const char *cleaned,
                                                      const void *caller,
                                                      char *vbuf,
                                                      size_t vbuf_size,
                                                      char *lex_buf,
                                                      size_t lex_buf_size,
                                                      const char **out_norm,
                                                      const char **out_path,
                                                      int *inout_is_sys_caller) {
    const char *collapsed = pt_normalize_lexical_path(cleaned, lex_buf, lex_buf_size);
    if (collapsed == NULL) {
        return NO;
    }
    *out_norm = collapsed;
    return pt_check_container_escape_to_virtual_ancestor(
        cleaned, collapsed, caller, inout_is_sys_caller, vbuf, vbuf_size, out_path);
}

static pt_fs_path_disposition_t pt_prepare_fs_path_abs_cached_caller_ex(const char *cleaned,
                                                                         const void *caller,
                                                                         char *vbuf,
                                                                         size_t vbuf_size,
                                                                         const char **out_path,
                                                                         int *inout_is_sys_caller,
                                                                         BOOL for_readonly,
                                                                         BOOL skip_safe_dir_fastpath,
                                                                         BOOL *out_container_parent_safe) {
    *out_path = cleaned;
    if (out_container_parent_safe != NULL) {
        *out_container_parent_safe = NO;
    }
    if (cleaned == NULL || cleaned[0] == '\0' || pt_is_in_internal_scope()) {
        return PT_FS_PATH_NORMAL;
    }

    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();

    char lex_buf[PATH_MAX];
    const char *norm = cleaned;
    BOOL was_normalized = NO;
    if (cleaned[0] == '/' && pt_needs_lexical_norm(cleaned)) {
        was_normalized = YES;
        if (pt_check_abs_escaped_virtual_ancestor_cold(
                cleaned, caller, vbuf, vbuf_size, lex_buf, sizeof(lex_buf),
                &norm, out_path, inout_is_sys_caller)) {
            return PT_FS_PATH_VIRTUAL_ANCESTOR;
        }
    }

    if (norm[0] == '/' &&
        (strncasecmp(norm, "/var/", 5) == 0 || strncasecmp(norm, "/private/var/", 13) == 0)) {
        const char *mapped = pt_try_map_clean_virtual_container_path(norm, vbuf, vbuf_size);
        if (mapped != NULL) {
            *out_path = mapped;
            norm = mapped;
        } else if (pt_is_clean_virtual_ancestor_dir(norm)) {
            if (vbuf != NULL && vbuf_size > 0) {
                strlcpy(vbuf, norm, vbuf_size);
                *out_path = vbuf;
            }
            return PT_FS_PATH_VIRTUAL_ANCESTOR;
        }
    }

    char canon_escape_buf[PATH_MAX];
    BOOL escaped_container_symlink = NO;
    BOOL parent_verified_safe = NO;
    BOOL can_fast_parent = !was_normalized;
    if (pt_is_bypass_enabled() && pt_is_path_inside_app_containers(norm)) {
        if (*inout_is_sys_caller < 0) {
            *inout_is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
        }
        if (*inout_is_sys_caller == 0) {
            BOOL checked_safe_parent = NO;
            if (!skip_safe_dir_fastpath && out_container_parent_safe != NULL &&
                can_fast_parent && norm[0] == '/') {
                const char *last_slash = strrchr(norm, '/');
                if (last_slash != NULL && last_slash > norm &&
                    pt_is_verified_safe_container_dir(norm, (size_t)(last_slash - norm))) {
                    checked_safe_parent = YES;
                    parent_verified_safe = YES;
                }
            }
            if (!checked_safe_parent &&
                pt_canonicalize_container_escape(norm, canon_escape_buf, sizeof(canon_escape_buf))) {
                norm = canon_escape_buf;
                escaped_container_symlink = YES;
            }
        }
    }

    BOOL used_internal_redirect = NO;
    if (for_readonly) {
        const char *backup = pt_lookup_app_backup_redirect_for_caller(
            norm, caller, vbuf, vbuf_size, inout_is_sys_caller);
        if (backup != NULL) {
            *out_path = backup;
            return PT_FS_PATH_NORMAL;
        }
    }

    if (!escaped_container_symlink &&
        pt_is_nonsensitive_app_or_tmp_path(norm,
                                           s_real_app_bundle_dir,
                                           s_real_app_bundle_len,
                                           s_real_data_container_dir,
                                           s_real_data_container_len)) {
        if (out_container_parent_safe != NULL && parent_verified_safe) {
            *out_container_parent_safe = YES;
        }
        return PT_FS_PATH_NORMAL;
    }

    if (for_readonly && pt_is_bypass_enabled() && vbuf != NULL && vbuf_size > 0) {
        const char *dsc_sfx = NULL;
        if (pt_is_virtual_ios_dsc_file_path(norm, &dsc_sfx)) {
            if (*inout_is_sys_caller < 0) {
                *inout_is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            }
            if (*inout_is_sys_caller == 0 && &pt_orig_dyld_shared_cache_file_path != NULL) {
                const char *host_dsc = pt_orig_dyld_shared_cache_file_path();
                if (host_dsc != NULL && host_dsc[0] == '/') {
                    int n = snprintf(vbuf, vbuf_size, "%s%s", host_dsc, dsc_sfx != NULL ? dsc_sfx : "");
                    if (n > 0 && (size_t)n < vbuf_size) {
                        *out_path = vbuf;
                        return PT_FS_PATH_NORMAL;
                    }
                }
            }
        }
    }

    if (pt_is_hidden_normalized_path_cached_caller(norm, caller, inout_is_sys_caller)) {
        return PT_FS_PATH_HIDDEN;
    }

    if (for_readonly && pt_is_bypass_enabled() && vbuf != NULL && vbuf_size > 0) {
        const char *sv_norm = pt_strip_data_vol_prefix(norm);
        if (strcasecmp(sv_norm, "/System/Library/CoreServices/SystemVersion.plist") == 0) {
            if (*inout_is_sys_caller < 0) {
                *inout_is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            }
            if (*inout_is_sys_caller == 0) {
                const char *eff_ver = NULL;
                const char *eff_build = NULL;
                pt_get_effective_ios_version_and_build(&eff_ver, &eff_build);
                if (eff_ver != NULL && eff_build != NULL &&
                    pt_ensure_synthesized_system_version_plist(eff_ver, eff_build, vbuf, vbuf_size)) {
                    *out_path = vbuf;
                    return PT_FS_PATH_NORMAL;
                }
                if (pt_get_reported_ios_version_override(NULL) == NULL &&
                    pt_has_ios_system_version_plist()) {
                    strlcpy(vbuf, "/System/Library/CoreServices/iOSSystemVersion.plist", vbuf_size);
                    *out_path = vbuf;
                    return PT_FS_PATH_NORMAL;
                }
            }
        }
    }

    if (norm[0] == '/' && (norm[1] | 0x20U) == 's' && strncasecmp(norm, "/System/Library/", 16) == 0) {
        if (for_readonly && vbuf != NULL && vbuf_size > 0 &&
            strncasecmp(norm + 16, "Fonts/Core/", 11) == 0) {
            const char *font_resolved = pt_try_resolve_virtual_core_font_path(norm, vbuf, vbuf_size);
            if (font_resolved != NULL) {
                *out_path = font_resolved;
                return PT_FS_PATH_NORMAL;
            }
        }
        BOOL is_fw = (strncmp(norm + 16, "Frameworks/", 11) == 0);
        BOOL is_pfw = (!is_fw && strncmp(norm + 16, "PrivateFrameworks/", 18) == 0);
        if (is_fw || is_pfw) {
            size_t nlen = strlen(norm);
            if (vbuf != NULL && vbuf_size > 0 && nlen < PT_FW_REDIRECT_MAX_LEN) {
                uint64_t h = pt_fnv1a_cstr(norm, nlen);
                size_t slot = (size_t)(h & (PT_FW_REDIRECT_CACHE_SLOTS - 1U));
                os_unfair_lock_lock(&s_fw_redirect_lock);
                pt_fw_redirect_cache_entry_t *entry = &s_fw_redirect_cache[slot];
                if (entry->valid &&
                    entry->hash == h &&
                    entry->key_len == (uint16_t)nlen &&
                    memcmp(entry->key, norm, nlen) == 0) {
                    uint16_t val_len = entry->val_len;
                    if (val_len > 0 && (size_t)val_len < vbuf_size) {
                        memcpy(vbuf, entry->val, (size_t)val_len + 1U);
                        *out_path = vbuf;
                    }
                    os_unfair_lock_unlock(&s_fw_redirect_lock);
                    return PT_FS_PATH_NORMAL;
                }
                os_unfair_lock_unlock(&s_fw_redirect_lock);
            }

            static const char kFwInfoSuffix[] = ".framework/Info.plist";
            static const size_t kFwInfoSuffixLen = sizeof(kFwInfoSuffix) - 1;
            BOOL handled_info = NO;
            BOOL matched_redirect = NO;
            if (nlen > kFwInfoSuffixLen &&
                norm[nlen - 1] == 't' &&
                memcmp(norm + nlen - kFwInfoSuffixLen, kFwInfoSuffix, kFwInfoSuffixLen) == 0 &&
                strstr(norm + 16, "/Versions/") == NULL &&
                strstr(norm + 16, "/Resources/") == NULL &&
                access(norm, F_OK) != 0 &&
                vbuf != NULL &&
                vbuf_size > 0) {
                size_t fw_dir_len = nlen - 11; // strip "/Info.plist"
                int n = snprintf(vbuf, vbuf_size, "%.*s/Resources/Info.plist",
                                 (int)fw_dir_len, norm);
                if (n > 0 && (size_t)n < vbuf_size && access(vbuf, F_OK) == 0) {
                    *out_path = vbuf;
                    handled_info = YES;
                    matched_redirect = YES;
                } else {
                    n = snprintf(vbuf, vbuf_size, "/System/iOSSupport%.*s/Resources/Info.plist",
                                 (int)fw_dir_len, norm);
                    if (n > 0 && (size_t)n < vbuf_size && access(vbuf, F_OK) == 0) {
                        *out_path = vbuf;
                        handled_info = YES;
                        matched_redirect = YES;
                    }
                }
            }
            if (!handled_info && vbuf != NULL && vbuf_size > 0 && access(norm, F_OK) != 0) {
                int n = snprintf(vbuf, vbuf_size, "/System/iOSSupport%s", norm);
                if (n > 0 && (size_t)n < vbuf_size && access(vbuf, F_OK) == 0) {
                    *out_path = vbuf;
                    matched_redirect = YES;
                }
            }

            if (matched_redirect) {
                used_internal_redirect = YES;
            }
            if (vbuf != NULL && vbuf_size > 0 && nlen < PT_FW_REDIRECT_MAX_LEN) {
                size_t redir_len = matched_redirect ? strlen(vbuf) : 0U;
                if (!matched_redirect || redir_len < PT_FW_REDIRECT_MAX_LEN) {
                    uint64_t h = pt_fnv1a_cstr(norm, nlen);
                    size_t slot = (size_t)(h & (PT_FW_REDIRECT_CACHE_SLOTS - 1U));
                    os_unfair_lock_lock(&s_fw_redirect_lock);
                    pt_fw_redirect_cache_entry_t *entry = &s_fw_redirect_cache[slot];
                    entry->hash = h;
                    entry->key_len = (uint16_t)nlen;
                    memcpy(entry->key, norm, nlen + 1U);
                    entry->val_len = (uint16_t)redir_len;
                    if (matched_redirect) {
                        memcpy(entry->val, vbuf, redir_len + 1U);
                    } else {
                        entry->val[0] = '\0';
                    }
                    entry->valid = YES;
                    os_unfair_lock_unlock(&s_fw_redirect_lock);
                }
            }
        }
    }

    if (out_container_parent_safe != NULL && parent_verified_safe && !used_internal_redirect) {
        *out_container_parent_safe = YES;
    }
    return PT_FS_PATH_NORMAL;
}

static pt_fs_path_disposition_t pt_prepare_fs_path_abs_cached_caller(const char *cleaned,
                                                                      const void *caller,
                                                                      char *vbuf,
                                                                      size_t vbuf_size,
                                                                      const char **out_path,
                                                                      int *inout_is_sys_caller,
                                                                      BOOL for_readonly) {
    return pt_prepare_fs_path_abs_cached_caller_ex(
        cleaned, caller, vbuf, vbuf_size, out_path, inout_is_sys_caller,
        for_readonly, NO, NULL);
}

static BOOL pt_resolve_base_dir_for_fd(int dirfd,
                                         char *out_base,
                                         size_t out_cap,
                                         BOOL *out_invalid_non_dir) {
    if (out_base == NULL || out_cap == 0U) {
        return NO;
    }
    out_base[0] = '\0';
    if (out_invalid_non_dir != NULL) {
        *out_invalid_non_dir = NO;
    }
    int saved_errno = errno;
    pt_enter_internal_scope();
    if (dirfd >= 0 && dirfd != AT_FDCWD) {
        if (fcntl(dirfd, F_GETPATH, out_base) == -1) {
            out_base[0] = '\0';
            if (out_invalid_non_dir != NULL) {
                struct stat dst;
                if (fstat(dirfd, &dst) != 0 || !S_ISDIR(dst.st_mode)) {
                    *out_invalid_non_dir = YES;
                }
            }
        }
    } else if (!pt_get_cached_cwd(out_base, out_cap)) {
        out_base[0] = '\0';
    }
    pt_leave_internal_scope();
    errno = saved_errno;
    return (out_base[0] == '/');
}

__attribute__((visibility("hidden"))) pt_fs_path_disposition_t pt_prepare_fs_path_at_cached_caller_ex(
    int dirfd,
    const char *raw_path,
    const void *caller,
    char *vbuf,
    size_t vbuf_size,
    const char **out_path,
    int *inout_is_sys_caller,
    BOOL for_readonly,
    BOOL skip_safe_dir_fastpath,
    BOOL *out_container_parent_safe) {
    const char *cleaned = pt_fs_ue_fix_filename(raw_path);
    *out_path = cleaned;
    if (out_container_parent_safe != NULL) {
        *out_container_parent_safe = NO;
    }
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) || pt_is_in_internal_scope()) {
        return PT_FS_PATH_NORMAL;
    }
    if (cleaned == NULL || cleaned[0] == '\0') {
        if (dirfd != AT_FDCWD && dirfd >= 0 && pt_is_bypass_enabled() && pt_fd_is_sensitive(dirfd, caller)) {
            return PT_FS_PATH_HIDDEN;
        }
        return PT_FS_PATH_NORMAL;
    }
    if (cleaned[0] != '/') {
        if (*inout_is_sys_caller < 0) {
            *inout_is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
        }
        if (dirfd == AT_FDCWD && *inout_is_sys_caller == 1 && strstr(cleaned, "Info.plist") == NULL) {
            return PT_FS_PATH_NORMAL;
        }
        if (dirfd >= 0 && dirfd != AT_FDCWD && *inout_is_sys_caller == 0 && pt_is_hidden_fd(dirfd)) {
            return PT_FS_PATH_HIDDEN;
        }
        static _Thread_local int tls_rel_resolve = 0;
        BOOL invalid_non_dir_fd = NO;
        if (tls_rel_resolve == 0) {
            tls_rel_resolve = 1;
            char base_dir[PATH_MAX];
            if (pt_resolve_base_dir_for_fd(dirfd, base_dir, sizeof(base_dir), &invalid_non_dir_fd)) {
                const char *base_use = pt_strip_data_vol_prefix(base_dir);
                char rel_joined[2 * PATH_MAX];
                const char *base_prefix = (base_use[0] == '/' && base_use[1] == '\0') ? "" : base_use;
                size_t base_len = strlen(base_prefix);
                size_t rel_len = strlen(cleaned);
                size_t total_len = base_len + 1U + rel_len;
                int n = -1;
                if (total_len < sizeof(rel_joined)) {
                    if (base_len > 0U) {
                        memcpy(rel_joined, base_prefix, base_len);
                    }
                    rel_joined[base_len] = '/';
                    memcpy(rel_joined + base_len + 1U, cleaned, rel_len + 1U);
                    n = (int)total_len;
                }
                if (n > 0 && (size_t)n < sizeof(rel_joined)) {
                    const char *abs_candidate = NULL;
                    char rel_norm[2 * PATH_MAX];
                    if ((size_t)n < PATH_MAX) {
                        abs_candidate = rel_joined;
                    } else {
                        const char *collapsed = pt_normalize_lexical_path(rel_joined, rel_norm, sizeof(rel_norm));
                        if (collapsed != NULL) {
                            if (pt_is_bypass_enabled() && *inout_is_sys_caller == 0) {
                                pt_ensure_bundle_path_map();
                                pt_ensure_data_container_map();
                                if (pt_check_container_escape_to_virtual_ancestor(
                                        base_use, collapsed, caller, inout_is_sys_caller,
                                        vbuf, vbuf_size, out_path)) {
                                    tls_rel_resolve = 0;
                                    return PT_FS_PATH_VIRTUAL_ANCESTOR;
                                }
                            }
                            if (strlen(collapsed) < PATH_MAX) {
                                abs_candidate = collapsed;
                            }
                        }
                    }
                    if (abs_candidate != NULL) {
                        const char *resolved_out = NULL;
                        BOOL raw_rel_clean = pt_rel_path_is_clean(cleaned);
                        BOOL abs_parent_safe = NO;
                        pt_fs_path_disposition_t disp = pt_prepare_fs_path_abs_cached_caller_ex(
                            abs_candidate,
                            caller,
                            vbuf,
                            vbuf_size,
                            &resolved_out,
                            inout_is_sys_caller,
                            for_readonly,
                            skip_safe_dir_fastpath || !raw_rel_clean,
                            (out_container_parent_safe != NULL && raw_rel_clean) ? &abs_parent_safe : NULL);
                        tls_rel_resolve = 0;
                        if (disp != PT_FS_PATH_NORMAL) {
                            if (resolved_out != abs_candidate) {
                                *out_path = resolved_out;
                            }
                            return disp;
                        }
                        if (resolved_out != abs_candidate) {
                            *out_path = resolved_out;
                        } else if (out_container_parent_safe != NULL && abs_parent_safe && raw_rel_clean) {
                            *out_container_parent_safe = YES;
                        }
                        return PT_FS_PATH_NORMAL;
                    }
                }
            }
            tls_rel_resolve = 0;
        }
        // Fail closed for app callers when a relative path cannot be canonicalized to an
        // absolute path (e.g. PATH_MAX padding overflow or unreadable CWD), unless dirfd
        // itself is invalid/non-directory (kernel will reject with EBADF/ENOTDIR).
        if (!invalid_non_dir_fd && *inout_is_sys_caller == 0 && pt_is_bypass_enabled()) {
            return PT_FS_PATH_HIDDEN;
        }
    }
    return pt_prepare_fs_path_abs_cached_caller_ex(
        cleaned, caller, vbuf, vbuf_size, out_path, inout_is_sys_caller,
        for_readonly, skip_safe_dir_fastpath, out_container_parent_safe);
}

__attribute__((visibility("hidden"))) pt_fs_path_disposition_t pt_prepare_fs_path_at_cached_caller(int dirfd,
                                                                     const char *raw_path,
                                                                     const void *caller,
                                                                     char *vbuf,
                                                                     size_t vbuf_size,
                                                                     const char **out_path,
                                                                     int *inout_is_sys_caller,
                                                                     BOOL for_readonly) {
    return pt_prepare_fs_path_at_cached_caller_ex(
        dirfd, raw_path, caller, vbuf, vbuf_size, out_path, inout_is_sys_caller,
        for_readonly, NO, NULL);
}

__attribute__((visibility("hidden"))) pt_fs_path_disposition_t pt_prepare_fs_path_cached_caller(const char *raw_path,
                                                                         const void *caller,
                                                                         char *vbuf,
                                                                         size_t vbuf_size,
                                                                         const char **out_path,
                                                                         int *inout_is_sys_caller) {
    return pt_prepare_fs_path_at_cached_caller(AT_FDCWD, raw_path, caller, vbuf, vbuf_size, out_path, inout_is_sys_caller, NO);
}


__attribute__((visibility("hidden"))) BOOL pt_fs_symlink_target_is_allowed(int dirfd2,
                                                                   const char *path2,
                                                                   const char *path1,
                                                                   const void *caller) {
    if (!pt_is_bypass_enabled() || pt_is_in_internal_scope() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return YES;
    }
    if (path1 == NULL || path1[0] == '\0' || path2 == NULL || path2[0] == '\0') {
        return NO;
    }

    char abs_link[PATH_MAX];
    abs_link[0] = '\0';
    if (path2[0] == '/') {
        char tmp2[PATH_MAX];
        if (!pt_copy_lex_normalized(pt_resolve_virtual_path(path2, tmp2, sizeof(tmp2)), abs_link, sizeof(abs_link))) {
            return NO;
        }
    } else {
        char base_dir[PATH_MAX];
        if (!pt_resolve_base_dir_for_fd(dirfd2, base_dir, sizeof(base_dir), NULL)) {
            return NO;
        }
        const char *base_use = pt_strip_data_vol_prefix(base_dir);
        char joined[PATH_MAX];
        int jn = snprintf(joined, sizeof(joined), "%s/%s",
                          (strcmp(base_use, "/") == 0) ? "" : base_use, path2);
        if (jn <= 0 || (size_t)jn >= sizeof(joined) ||
            !pt_copy_lex_normalized(joined, abs_link, sizeof(abs_link))) {
            return NO;
        }
    }

    char abs_target[PATH_MAX];
    abs_target[0] = '\0';
    if (path1[0] == '/') {
        char map1[PATH_MAX];
        const char *mapped1 = NULL;
        int is_sys = 0;
        pt_fs_path_disposition_t disp1 = pt_prepare_fs_path_abs_cached_caller(
            path1, caller, map1, sizeof(map1), &mapped1, &is_sys, YES);
        if (disp1 == PT_FS_PATH_HIDDEN || disp1 == PT_FS_PATH_VIRTUAL_ANCESTOR || mapped1 == NULL ||
            !pt_copy_lex_normalized(mapped1, abs_target, sizeof(abs_target))) {
            return NO;
        }
    } else {
        char parent_link[PATH_MAX];
        if (strlcpy(parent_link, abs_link, sizeof(parent_link)) >= sizeof(parent_link)) {
            return NO;
        }
        char *last_slash = strrchr(parent_link, '/');
        if (last_slash == NULL) {
            return NO;
        }
        if (last_slash == parent_link) {
            parent_link[1] = '\0';
        } else {
            *last_slash = '\0';
        }
        char canon_parent[PATH_MAX];
        const char *parent_use = pt_getattrlist_fullpath_raw(parent_link, canon_parent, sizeof(canon_parent))
            ? canon_parent
            : parent_link;
        parent_use = pt_strip_data_vol_prefix(parent_use);
        char joined[PATH_MAX];
        int jn = snprintf(joined, sizeof(joined), "%s/%s",
                          (strcmp(parent_use, "/") == 0) ? "" : parent_use, path1);
        if (jn <= 0 || (size_t)jn >= sizeof(joined) ||
            !pt_copy_lex_normalized(joined, abs_target, sizeof(abs_target))) {
            return NO;
        }
    }

    char esc_buf[PATH_MAX];
    const char *check_target = abs_target;
    if (pt_is_path_inside_app_containers(abs_target) &&
        pt_canonicalize_container_escape(abs_target, esc_buf, sizeof(esc_buf))) {
        check_target = esc_buf;
    }
    check_target = pt_strip_data_vol_prefix(check_target);
    int is_sys_chk = 0;
    if (pt_is_hidden_normalized_path_cached_caller(check_target, caller, &is_sys_chk)) {
        return NO;
    }
    return (pt_is_path_inside_app_containers(check_target) ||
            strcmp(check_target, "/dev/null") == 0);
}

__attribute__((visibility("hidden"))) void pt_virtual_ancestor_meta(const char *virtual_path,
                                                                    uint64_t *out_ino,
                                                                    uid_t *out_uid,
                                                                    gid_t *out_gid,
                                                                    uint32_t *out_entry_count) {
    const char *vp = (virtual_path != NULL && virtual_path[0] == '/') ? virtual_path : "/var/mobile";
    if (strncasecmp(vp, "/private/", 9) == 0) {
        vp += 8;
    }
    size_t vlen = strlen(vp);
    while (vlen > 1 && vp[vlen - 1] == '/') {
        vlen--;
    }
    char clean[128];
    if (vlen >= sizeof(clean)) {
        vlen = sizeof(clean) - 1U;
    }
    memcpy(clean, vp, vlen);
    clean[vlen] = '\0';
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < vlen; i++) {
        h ^= (uint64_t)(unsigned char)tolower((unsigned char)clean[i]);
        h *= 1099511628211ULL;
    }
    if (out_ino != NULL) {
        *out_ino = 0x7000000000000000ULL | (h & 0x0FFFFFFFFFFFFFFFULL);
    }
    BOOL is_containers = (strncasecmp(clean, "/var/containers", 15) == 0 &&
                          (clean[15] == '\0' || clean[15] == '/'));
    if (out_uid != NULL) {
        *out_uid = is_containers ? 0U : 501U;
    }
    if (out_gid != NULL) {
        *out_gid = is_containers ? 0U : 501U;
    }
    if (out_entry_count != NULL) {
        uint32_t ec = 1U;
        if (strcasecmp(clean, "/var/mobile/Containers") == 0) {
            ec = 2U;
        } else if (strcasecmp(clean, "/var/mobile/Containers/Shared/AppGroup") == 0) {
            ec = 0U;
        }
        *out_entry_count = ec;
    }
}

__attribute__((visibility("hidden"))) int pt_stat_virtual_ancestor(const char *virtual_path,
                                                                   struct stat *buf,
                                                                   const void *caller) {
    pt_ensure_data_container_map();
    const char *backing = (s_real_data_container_len > 0) ? s_real_data_container_dir : "/private/var";
    int rc = stat(backing, buf);
    if (rc == 0 && buf != NULL) {
        pt_sanitize_stat_buf(buf, caller);
        buf->st_mode = (buf->st_mode & ~S_IFMT) | S_IFDIR;
        buf->st_mode &= ~(S_IWUSR | S_IWGRP | S_IWOTH);
        uint64_t anc_ino = 0;
        uid_t anc_uid = 501U;
        gid_t anc_gid = 501U;
        uint32_t anc_ec = 1U;
        pt_virtual_ancestor_meta(virtual_path, &anc_ino, &anc_uid, &anc_gid, &anc_ec);
        buf->st_ino = (ino_t)anc_ino;
        buf->st_uid = anc_uid;
        buf->st_gid = anc_gid;
        buf->st_nlink = (nlink_t)(2U + anc_ec);
    }
    return rc;
}
