//
//  PTSystemSpooferEnvBundle.m
//  PlayTools
//

#import "PTSystemSpooferInternal.h"
#import "PTDetectionRules.h"
#import "PTFSInternal.h"
#import "PTDyldInternal.h"
#import "PTRegistration.h"

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_env_key(const char *name) {
    return pt_is_hidden_env_key_cstr(name) ? YES : NO;
}

static char *pt_getenv(const char *name) {
    if (name == NULL) {
        return NULL;
    }
    char *raw_val = getenv(name);
    if (raw_val == NULL) {
        return NULL;
    }
    if (pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return raw_val;
    }
    BOOL bypass = pt_is_bypass_enabled();
    const char *vh = pt_get_virtual_home_cstr();
    const char *vt = pt_get_virtual_tmpdir_cstr();
    const char *rewritten = NULL;
    pt_env_entry_action_t act = pt_resolve_env_entry(
        name, raw_val, YES, bypass, vh, vt, &rewritten);
    switch (act) {
        case PT_ENV_ENTRY_HIDE:
            PT_DEBUG_TRACE("spoofer", "hid getenv key=%s", name);
            return NULL;
        case PT_ENV_ENTRY_REWRITE:
            PT_DEBUG_TRACE("spoofer", "virtualized getenv %s -> %s", name, rewritten != NULL ? rewritten : "");
            return (char *)rewritten;
        case PT_ENV_ENTRY_KEEP:
        default:
            return raw_val;
    }
}

static char *pt_alloc_env_kv(const char *key, const char *val) {
    size_t klen = strlen(key);
    size_t vlen = strlen(val);
    char *buf = (char *)malloc(klen + 1 + vlen + 1);
    if (buf != NULL) {
        memcpy(buf, key, klen);
        buf[klen] = '=';
        memcpy(buf + klen + 1, val, vlen + 1);
    }
    return buf;
}

#define PT_IMMORTAL_SHADOW_ENV_SLOTS 256U
#define PT_RETIRED_SHADOW_ENV_SLOTS 256U

static pthread_mutex_t s_shadow_env_mutex = PTHREAD_MUTEX_INITIALIZER;
static char **s_shadow_environ = NULL;
static char **s_last_real_environ = NULL;
static size_t s_last_real_env_count = 0;
static char **s_last_real_snapshot = NULL;
static char *s_last_vh = NULL;
static char *s_last_vt = NULL;
static BOOL s_last_bypass = YES;
static BOOL s_has_last_bypass = NO;
static char **s_immortal_shadow_envs[PT_IMMORTAL_SHADOW_ENV_SLOTS] = {0};
static size_t s_immortal_shadow_env_count = 0;
static char **s_retired_shadow_envs[PT_RETIRED_SHADOW_ENV_SLOTS] = {0};
static size_t s_retired_shadow_env_idx = 0;

static inline BOOL pt_nullable_str_diff(const char *a, const char *b) {
    if (a == b) {
        return NO;
    }
    if (a == NULL || b == NULL) {
        return YES;
    }
    return strcmp(a, b) != 0;
}

static void pt_free_env_array(char **env_arr) {
    if (env_arr == NULL) {
        return;
    }
    for (size_t i = 0; env_arr[i] != NULL; i++) {
        free(env_arr[i]);
    }
    free(env_arr);
}

static void pt_free_env_snapshot(char **snap, size_t count) {
    if (snap == NULL) {
        return;
    }
    for (size_t i = 0; i < count; i++) {
        free(snap[i]);
    }
    free(snap);
}

static inline BOOL pt_is_app_bypass_caller(const void *caller) {
    return pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller);
}

static void pt_retire_env_array_pool(char **old_arr,
                                     char ***immortal_pool,
                                     size_t immortal_cap,
                                     size_t *immortal_count,
                                     char ***retired_pool,
                                     size_t retired_cap,
                                     size_t *retired_idx) {
    if (old_arr == NULL) {
        return;
    }
    if (*immortal_count < immortal_cap) {
        immortal_pool[(*immortal_count)++] = old_arr;
    } else {
        pt_free_env_array(retired_pool[*retired_idx]);
        retired_pool[*retired_idx] = old_arr;
        *retired_idx = (*retired_idx + 1U) % retired_cap;
    }
}

static char ***pt_refresh_shadow_environ(char ***real_envp) {
    if (real_envp == NULL || *real_envp == NULL) {
        return real_envp;
    }
    pthread_mutex_lock(&s_shadow_env_mutex);
    char **cur_real = *real_envp;
    size_t real_count = 0;
    while (cur_real[real_count] != NULL) {
        real_count++;
    }
    const char *vh = pt_get_virtual_home_cstr();
    const char *vt = pt_get_virtual_tmpdir_cstr();
    BOOL bypass = pt_is_bypass_enabled();

    BOOL needs_rebuild = (s_shadow_environ == NULL ||
                          !s_has_last_bypass ||
                          bypass != s_last_bypass ||
                          cur_real != s_last_real_environ ||
                          real_count != s_last_real_env_count ||
                          (real_count > 0 && s_last_real_snapshot == NULL) ||
                          pt_nullable_str_diff(vh, s_last_vh) ||
                          pt_nullable_str_diff(vt, s_last_vt));
    if (!needs_rebuild) {
        for (size_t i = 0; i < real_count; i++) {
            const char *cur_entry = cur_real[i];
            const char *snap_entry = s_last_real_snapshot[i];
            if (((cur_entry == NULL) != (snap_entry == NULL)) ||
                (cur_entry != NULL && strcmp(cur_entry, snap_entry) != 0)) {
                needs_rebuild = YES;
                break;
            }
        }
    }

    if (needs_rebuild) {
        char **new_env = (char **)calloc(real_count + 1U, sizeof(char *));
        char **new_real_snapshot = (char **)calloc(real_count + 1, sizeof(char *));
        char *new_vh = (vh != NULL) ? strdup(vh) : NULL;
        char *new_vt = (vt != NULL) ? strdup(vt) : NULL;
        BOOL alloc_ok = (new_env != NULL && new_real_snapshot != NULL &&
                         (vh == NULL || new_vh != NULL) &&
                         (vt == NULL || new_vt != NULL));
        size_t out_idx = 0;
        if (alloc_ok) {
            static const char *const kUniqueEnvKeys[] = {
                "HOME", "CFFIXED_USER_HOME", "TMPDIR", "TMP", "TEMP", "PWD", "PATH"
            };
            uint32_t seen_mask = 0;
            for (size_t i = 0; i < real_count; i++) {
                const char *entry = cur_real[i];
                if (entry == NULL) {
                    continue;
                }
                char *snap_dup = strdup(entry);
                if (snap_dup == NULL) {
                    alloc_ok = NO;
                    break;
                }
                new_real_snapshot[i] = snap_dup;

                const char *eq = strchr(snap_dup, '=');
                if (eq == NULL || eq == snap_dup) {
                    continue;
                }
                size_t klen = (size_t)(eq - snap_dup);
                char stack_key[256];
                char *heap_key = NULL;
                const char *key_ptr = stack_key;
                if (klen < sizeof(stack_key)) {
                    memcpy(stack_key, snap_dup, klen);
                    stack_key[klen] = '\0';
                } else {
                    heap_key = (char *)malloc(klen + 1);
                    if (heap_key == NULL) {
                        alloc_ok = NO;
                        break;
                    }
                    memcpy(heap_key, snap_dup, klen);
                    heap_key[klen] = '\0';
                    key_ptr = heap_key;
                }
                BOOL duplicate_special = NO;
                for (size_t uk = 0; uk < sizeof(kUniqueEnvKeys) / sizeof(kUniqueEnvKeys[0]); uk++) {
                    if (strcmp(key_ptr, kUniqueEnvKeys[uk]) == 0) {
                        uint32_t bit = (1U << uk);
                        duplicate_special = ((seen_mask & bit) != 0);
                        seen_mask |= bit;
                        break;
                    }
                }
                if (duplicate_special) {
                    free(heap_key);
                    continue;
                }
                const char *rewritten = NULL;
                pt_env_entry_action_t act = pt_resolve_env_entry(
                    key_ptr, eq + 1, YES, bypass, vh, vt, &rewritten);
                if (act == PT_ENV_ENTRY_REWRITE && rewritten != NULL) {
                    char *kv = pt_alloc_env_kv(key_ptr, rewritten);
                    free(heap_key);
                    if (kv == NULL) {
                        alloc_ok = NO;
                        break;
                    }
                    new_env[out_idx++] = kv;
                } else if (act == PT_ENV_ENTRY_KEEP) {
                    free(heap_key);
                    char *dup = strdup(snap_dup);
                    if (dup == NULL) {
                        alloc_ok = NO;
                        break;
                    }
                    new_env[out_idx++] = dup;
                } else {
                    free(heap_key);
                }
            }
        }
        if (alloc_ok) {
            new_env[out_idx] = NULL;
            pt_retire_env_array_pool(__atomic_load_n(&s_shadow_environ, __ATOMIC_RELAXED),
                                     s_immortal_shadow_envs,
                                     PT_IMMORTAL_SHADOW_ENV_SLOTS,
                                     &s_immortal_shadow_env_count,
                                     s_retired_shadow_envs,
                                     PT_RETIRED_SHADOW_ENV_SLOTS,
                                     &s_retired_shadow_env_idx);
            __atomic_store_n(&s_shadow_environ, new_env, __ATOMIC_RELEASE);
            pt_free_env_snapshot(s_last_real_snapshot, s_last_real_env_count);
            free(s_last_vh);
            free(s_last_vt);
            s_last_real_environ = cur_real;
            s_last_real_env_count = real_count;
            s_last_real_snapshot = new_real_snapshot;
            s_last_vh = new_vh;
            s_last_vt = new_vt;
            s_last_bypass = bypass;
            s_has_last_bypass = YES;
        } else {
            pt_free_env_array(new_env);
            pt_free_env_snapshot(new_real_snapshot, real_count);
            free(new_vh);
            free(new_vt);
        }
    }
    char **cur_shadow = __atomic_load_n(&s_shadow_environ, __ATOMIC_ACQUIRE);
    char ***ret_ptr = (cur_shadow != NULL) ? &s_shadow_environ : real_envp;
    pthread_mutex_unlock(&s_shadow_env_mutex);
    return ret_ptr;
}

__attribute__((visibility("hidden")))
char ***pt_get_app_shadow_environ_ptr(void) {
    char ***real_envp = _NSGetEnviron();
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        real_envp == NULL || *real_envp == NULL) {
        return real_envp;
    }
    return pt_refresh_shadow_environ(real_envp);
}

static char ***pt_NSGetEnviron(void) {
    char ***real_envp = _NSGetEnviron();
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        real_envp == NULL || *real_envp == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return real_envp;
    }
    return pt_refresh_shadow_environ(real_envp);
}

static const char *const kPTStrippedMacOSLaunchFlags[] = {
    "-NSDocumentRevisionsDebugMode",
    "-ApplePersistenceIgnoreState",
};

static BOOL pt_is_launch_flag_bool_value(const char *val) {
    if (val == NULL || val[0] == '\0') {
        return NO;
    }
    return (strcasecmp(val, "YES") == 0 ||
            strcasecmp(val, "NO") == 0 ||
            strcasecmp(val, "true") == 0 ||
            strcasecmp(val, "false") == 0 ||
            strcmp(val, "1") == 0 ||
            strcmp(val, "0") == 0);
}

__attribute__((visibility("hidden")))
int pt_macos_launch_arg_skip_count(const char *arg, const char *next_arg) {
    if (arg == NULL || arg[0] != '-') {
        return 0;
    }
    for (size_t i = 0; i < sizeof(kPTStrippedMacOSLaunchFlags) / sizeof(kPTStrippedMacOSLaunchFlags[0]); i++) {
        if (strcmp(arg, kPTStrippedMacOSLaunchFlags[i]) == 0) {
            return pt_is_launch_flag_bool_value(next_arg) ? 2 : 1;
        }
    }
    return 0;
}

#define PT_IMMORTAL_SHADOW_ARGV_SLOTS 64U
#define PT_RETIRED_SHADOW_ARGV_SLOTS 64U

static pthread_mutex_t s_shadow_argv_mutex = PTHREAD_MUTEX_INITIALIZER;
static char **s_shadow_argv = NULL;
static char **s_shadow_raw_argv_ptr = NULL;
static char **s_shadow_raw_argv_snapshot = NULL;
static int s_shadow_raw_argc = -1;
static int s_shadow_filtered_argc = 0;
static char **s_immortal_shadow_argvs[PT_IMMORTAL_SHADOW_ARGV_SLOTS] = {0};
static size_t s_immortal_shadow_argv_count = 0;
static char **s_retired_shadow_argvs[PT_RETIRED_SHADOW_ARGV_SLOTS] = {0};
static size_t s_retired_shadow_argv_idx = 0;
static char s_shadow_progname_buf[PATH_MAX];
static char *s_shadow_progname_ptr = NULL;
static pthread_once_t s_shadow_progname_once = PTHREAD_ONCE_INIT;

static void pt_refresh_shadow_argv_locked(char **cur_argv, int raw_argc) {
    if (raw_argc < 0) {
        raw_argc = 0;
    }
    char **cur_shadow = __atomic_load_n(&s_shadow_argv, __ATOMIC_RELAXED);
    BOOL needs_rebuild = (cur_shadow == NULL ||
                          cur_argv != s_shadow_raw_argv_ptr ||
                          raw_argc != s_shadow_raw_argc ||
                          (raw_argc > 0 && s_shadow_raw_argv_snapshot == NULL));
    if (!needs_rebuild) {
        for (int i = 0; i < raw_argc; i++) {
            const char *cur_arg = (cur_argv != NULL && cur_argv[i] != NULL) ? cur_argv[i] : "";
            const char *snap_arg = (s_shadow_raw_argv_snapshot[i] != NULL) ? s_shadow_raw_argv_snapshot[i] : "";
            if (strcmp(cur_arg, snap_arg) != 0) {
                needs_rebuild = YES;
                break;
            }
        }
    }
    if (!needs_rebuild) {
        return;
    }
    char **built = (char **)calloc((size_t)raw_argc + 1U, sizeof(char *));
    char **new_snapshot = (char **)calloc((size_t)raw_argc + 1U, sizeof(char *));
    if (built == NULL || new_snapshot == NULL) {
        free(built);
        free(new_snapshot);
        return;
    }
    BOOL ok = YES;
    int out_idx = 0;
    for (int i = 0; i < raw_argc; i++) {
        const char *arg = (cur_argv != NULL && cur_argv[i] != NULL) ? cur_argv[i] : "";
        new_snapshot[i] = strdup(arg);
        if (new_snapshot[i] == NULL) {
            ok = NO;
            break;
        }
        if (i > 0) {
            const char *next_arg = (i + 1 < raw_argc && cur_argv != NULL) ? cur_argv[i + 1] : NULL;
            int skip = pt_macos_launch_arg_skip_count(arg, next_arg);
            if (skip > 0) {
                if (skip == 2 && i + 1 < raw_argc) {
                    const char *skipped_next = (cur_argv != NULL && cur_argv[i + 1] != NULL) ? cur_argv[i + 1] : "";
                    new_snapshot[i + 1] = strdup(skipped_next);
                    if (new_snapshot[i + 1] == NULL) {
                        ok = NO;
                        break;
                    }
                    i++;
                }
                continue;
            }
        }
        const char *src = arg;
        if (i == 0 && arg[0] != '\0') {
            const char *san = pt_sanitize_image_path_for_cstr(arg);
            if (san != NULL && san[0] != '\0') {
                src = san;
            }
        }
        built[out_idx] = strdup(src);
        if (built[out_idx] == NULL) {
            ok = NO;
            break;
        }
        out_idx++;
    }
    if (ok) {
        built[out_idx] = NULL;
        pt_retire_env_array_pool(cur_shadow,
                                 s_immortal_shadow_argvs,
                                 PT_IMMORTAL_SHADOW_ARGV_SLOTS,
                                 &s_immortal_shadow_argv_count,
                                 s_retired_shadow_argvs,
                                 PT_RETIRED_SHADOW_ARGV_SLOTS,
                                 &s_retired_shadow_argv_idx);
        pt_free_env_snapshot(s_shadow_raw_argv_snapshot,
                             (s_shadow_raw_argc > 0) ? (size_t)s_shadow_raw_argc : 0U);
        s_shadow_raw_argv_ptr = cur_argv;
        s_shadow_raw_argv_snapshot = new_snapshot;
        s_shadow_raw_argc = raw_argc;
        __atomic_store_n(&s_shadow_filtered_argc, out_idx, __ATOMIC_RELEASE);
        __atomic_store_n(&s_shadow_argv, built, __ATOMIC_RELEASE);
    } else {
        pt_free_env_array(built);
        pt_free_env_snapshot(new_snapshot, (size_t)raw_argc);
    }
}

static int pt_resolve_raw_argc(char **cur_argv) {
    int *real_argcp = _NSGetArgc();
    int argc = (real_argcp != NULL && *real_argcp > 0) ? *real_argcp : 0;
    if (argc == 0 && cur_argv != NULL) {
        while (cur_argv[argc] != NULL && argc < 4096) {
            argc++;
        }
    }
    return argc;
}

static BOOL pt_ensure_shadow_argv_ready(char ***real_argvp) {
    if (real_argvp == NULL || *real_argvp == NULL) {
        return NO;
    }
    char **cur_argv = *real_argvp;
    int argc = pt_resolve_raw_argc(cur_argv);
    pthread_mutex_lock(&s_shadow_argv_mutex);
    pt_refresh_shadow_argv_locked(cur_argv, argc);
    BOOL ready = (__atomic_load_n(&s_shadow_argv, __ATOMIC_ACQUIRE) != NULL);
    pthread_mutex_unlock(&s_shadow_argv_mutex);
    return ready;
}

static char ***pt_NSGetArgv(void) {
    char ***real_argvp = _NSGetArgv();
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        real_argvp == NULL || *real_argvp == NULL ||
        !pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return real_argvp;
    }
    return pt_ensure_shadow_argv_ready(real_argvp) ? &s_shadow_argv : real_argvp;
}

static int *pt_NSGetArgc(void) {
    int *real_argcp = _NSGetArgc();
    char ***real_argvp = _NSGetArgv();
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        real_argcp == NULL || real_argvp == NULL || *real_argvp == NULL ||
        !pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return real_argcp;
    }
    return pt_ensure_shadow_argv_ready(real_argvp) ? &s_shadow_filtered_argc : real_argcp;
}

static void pt_init_shadow_progname(void) {
    const char *exec_path = pt_get_main_executable_path();
    const char *base = NULL;
    if (exec_path != NULL && exec_path[0] != '\0') {
        const char *slash = strrchr(exec_path, '/');
        base = (slash != NULL && slash[1] != '\0') ? (slash + 1) : exec_path;
    }
    if (base == NULL || base[0] == '\0') {
        char **real_pn = _NSGetProgname();
        if (real_pn != NULL && *real_pn != NULL && (*real_pn)[0] != '\0') {
            const char *slash = strrchr(*real_pn, '/');
            base = (slash != NULL && slash[1] != '\0') ? (slash + 1) : *real_pn;
        }
    }
    if (base != NULL && base[0] != '\0') {
        strlcpy(s_shadow_progname_buf, base, sizeof(s_shadow_progname_buf));
        s_shadow_progname_ptr = s_shadow_progname_buf;
    }
}

static char **pt_NSGetProgname(void) {
    char **real_pn = _NSGetProgname();
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return real_pn;
    }
    pthread_once(&s_shadow_progname_once, pt_init_shadow_progname);
    return (s_shadow_progname_ptr != NULL) ? &s_shadow_progname_ptr : real_pn;
}

static const char *pt_getprogname(void) {
    if (!atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return getprogname();
    }
    pthread_once(&s_shadow_progname_once, pt_init_shadow_progname);
    return (s_shadow_progname_ptr != NULL) ? s_shadow_progname_ptr : getprogname();
}

extern CFURLRef CFCopyHomeDirectoryURL(void);
extern CFURLRef CFCopyHomeDirectoryURLForUser(CFStringRef uName);
extern CFStringRef CFCopyUserName(void);

static CFURLRef pt_create_dir_cfurl(const char *path) CF_RETURNS_RETAINED {
    return (path != NULL)
        ? CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, (const UInt8 *)path, (CFIndex)strlen(path), true)
        : NULL;
}

static inline BOOL pt_is_mobile_or_nil_user(NSString *u) {
    return (u == nil || [u isEqualToString:@"mobile"]);
}

static CFURLRef pt_CFCopyHomeDirectoryURL(void) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        CFURLRef vurl = pt_create_dir_cfurl(pt_get_virtual_home_cstr());
        if (vurl != NULL) {
            return vurl;
        }
    }
    return CFCopyHomeDirectoryURL();
}

static CFURLRef pt_CFCopyHomeDirectoryURLForUser(CFStringRef uName) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        const char *vh = pt_get_virtual_home_cstr();
        if (vh != NULL) {
            return pt_is_mobile_or_nil_user((__bridge NSString *)uName) ? pt_create_dir_cfurl(vh) : NULL;
        }
    }
    return CFCopyHomeDirectoryURLForUser(uName);
}

static CFStringRef pt_CFCopyUserName(void) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return CFSTR("mobile");
    }
    return CFCopyUserName();
}

static NSString *pt_NSHomeDirectory(void) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        const char *vh = pt_get_virtual_home_cstr();
        if (vh != NULL) {
            return [NSString stringWithUTF8String:vh];
        }
    }
    return NSHomeDirectory();
}

static NSString *pt_NSHomeDirectoryForUser(NSString *userName) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        const char *vh = pt_get_virtual_home_cstr();
        if (vh != NULL) {
            return pt_is_mobile_or_nil_user(userName) ? [NSString stringWithUTF8String:vh] : nil;
        }
    }
    return NSHomeDirectoryForUser(userName);
}

static NSString *pt_NSTemporaryDirectory(void) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        const char *vt = pt_get_virtual_tmpdir_cstr();
        if (vt != NULL) {
            return [NSString stringWithUTF8String:vt];
        }
    }
    return NSTemporaryDirectory();
}

static NSArray<NSString *> *pt_NSSearchPathForDirectoriesInDomains(NSSearchPathDirectory directory,
                                                                   NSSearchPathDomainMask domainMask,
                                                                   BOOL expandTilde) {
    const void *caller = __builtin_return_address(0);
    NSArray<NSString *> *orig = NSSearchPathForDirectoriesInDomains(directory, domainMask, expandTilde);
    if (orig.count > 0 && pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        NSMutableArray<NSString *> *filtered = nil;
        for (NSUInteger i = 0; i < orig.count; i++) {
            NSString *item = orig[i];
            NSString *outItem = item;
            const char *raw = [item fileSystemRepresentation];
            char expBuf[PATH_MAX];
            const char *checkPath = raw;
            if (!expandTilde && raw != NULL && raw[0] == '~' && (raw[1] == '/' || raw[1] == '\0')) {
                (void)pt_ensure_data_container_map();
                const char *realHome = (s_real_data_container_len > 0) ? s_real_data_container_dir : NULL;
                if (realHome == NULL) {
                    pt_enter_internal_scope();
                    NSString *nh = NSHomeDirectory();
                    pt_leave_internal_scope();
                    realHome = [nh fileSystemRepresentation];
                }
                if (realHome != NULL && realHome[0] == '/') {
                    int n = snprintf(expBuf, sizeof(expBuf), "%s%s", realHome, raw + 1);
                    if (n > 0 && (size_t)n < sizeof(expBuf)) {
                        checkPath = expBuf;
                    }
                }
            }
            BOOL hide = (checkPath != NULL && pt_is_hidden_path(checkPath, caller));
            if (!hide && expandTilde && raw != NULL) {
                char vbuf[PATH_MAX];
                const char *virt = pt_virtualize_path_for_app(raw, vbuf, sizeof(vbuf), NO);
                if (virt != NULL && virt != raw) {
                    NSString *virtStr = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:virt
                                                                                                    length:strlen(virt)];
                    if (virtStr != nil) {
                        outItem = virtStr;
                    }
                }
            }
            if ((outItem != item || hide) && filtered == nil) {
                filtered = [NSMutableArray arrayWithCapacity:orig.count];
                for (NSUInteger j = 0; j < i; j++) {
                    [filtered addObject:orig[j]];
                }
            }
            if (filtered != nil && !hide) {
                [filtered addObject:outItem];
            }
        }
        if (filtered != nil) {
            return [filtered copy];
        }
    }
    return orig;
}

__attribute__((visibility("hidden"))) CFURLRef pt_resolve_cfbundle_input_url(CFURLRef url, const void *caller, BOOL *out_blocked) CF_RETURNS_RETAINED {
    if (out_blocked != NULL) {
        *out_blocked = NO;
    }
    if (url == NULL) {
        return NULL;
    }
    UInt8 raw[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, raw, sizeof(raw))) {
        return (CFURLRef)CFRetain(url);
    }
    const char *orig_path = (const char *)raw;
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_hidden_path(orig_path, caller) ||
         pt_is_hidden_dyld_image_name(orig_path) ||
         pt_is_post13_7_hidden_framework_path(orig_path))) {
        if (out_blocked != NULL) {
            *out_blocked = YES;
        }
        return NULL;
    }
    char resolved_buf[PATH_MAX];
    const char *resolved = pt_resolve_virtual_path(orig_path, resolved_buf, sizeof(resolved_buf));
    if (resolved != NULL && resolved != orig_path && strcmp(resolved, orig_path) != 0) {
        Boolean isDir = CFURLHasDirectoryPath(url);
        CFURLRef resolvedURL = CFURLCreateFromFileSystemRepresentation(
            kCFAllocatorDefault, (const UInt8 *)resolved, (CFIndex)strlen(resolved), isDir);
        if (resolvedURL != NULL) {
            return resolvedURL;
        }
    }
    return (CFURLRef)CFRetain(url);
}

__attribute__((visibility("hidden"))) CFURLRef pt_sanitize_cfbundle_returned_url(CFURLRef CF_CONSUMED url, const void *caller) CF_RETURNS_RETAINED {
    if (url == NULL) {
        return NULL;
    }
    if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return url;
    }
    UInt8 raw[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, raw, sizeof(raw))) {
        return url;
    }
    const char *orig_path = (const char *)raw;
    char vbuf[PATH_MAX];
    const char *virt = pt_virtualize_path_for_app(orig_path, vbuf, sizeof(vbuf), YES);
    const char *check_path = (virt != NULL) ? virt : orig_path;
    if (pt_is_hidden_path(check_path, caller) || pt_is_hidden_dyld_image_name(check_path)) {
        CFRelease(url);
        return NULL;
    }
    if (virt != NULL && strcmp(virt, orig_path) != 0) {
        Boolean isDir = CFURLHasDirectoryPath(url);
        CFURLRef virtURL = CFURLCreateFromFileSystemRepresentation(
            kCFAllocatorDefault, (const UInt8 *)virt, (CFIndex)strlen(virt), isDir);
        if (virtURL != NULL) {
            CFRelease(url);
            return virtURL;
        }
    }
    return url;
}

static CFArrayRef pt_sanitize_cfbundle_returned_url_array(CFArrayRef CF_CONSUMED urls, const void *caller) CF_RETURNS_RETAINED {
    if (urls == NULL) {
        return NULL;
    }
    if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return urls;
    }
    CFIndex count = CFArrayGetCount(urls);
    if (count <= 0) {
        return urls;
    }
    CFMutableArrayRef out = CFArrayCreateMutable(kCFAllocatorDefault, count, &kCFTypeArrayCallBacks);
    if (out == NULL) {
        return urls;
    }
    BOOL changed = NO;
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef elem = CFArrayGetValueAtIndex(urls, i);
        if (elem == NULL || CFGetTypeID(elem) != CFURLGetTypeID()) {
            changed = YES;
            continue;
        }
        CFURLRef origURL = (CFURLRef)elem;
        CFURLRef retained = (CFURLRef)CFRetain(origURL);
        CFURLRef sanitized = pt_sanitize_cfbundle_returned_url(retained, caller);
        if (sanitized == NULL) {
            changed = YES;
        } else {
            if (sanitized != origURL) {
                changed = YES;
            }
            CFArrayAppendValue(out, sanitized);
            CFRelease(sanitized);
        }
    }
    if (!changed) {
        CFRelease(out);
        return urls;
    }
    CFRelease(urls);
    return out;
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_bundle_id_cstr(const char *bid) {
    return pt_is_hidden_bundle_id_rule_cstr(bid, pt_is_compat13_7_active() ? true : false) ? YES : NO;
}

static BOOL pt_is_hidden_bundle_identifier(CFStringRef bundleID) {
    if (bundleID == NULL) {
        return NO;
    }
    const char *fast = CFStringGetCStringPtr(bundleID, kCFStringEncodingUTF8);
    if (fast != NULL) {
        return pt_is_hidden_bundle_id_cstr(fast);
    }
    char buf[256];
    if (CFStringGetCString(bundleID, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        return pt_is_hidden_bundle_id_cstr(buf);
    }
    return NO;
}

static BOOL pt_bundle_is_hidden(CFBundleRef bundle, const void *caller) {
    if (bundle == NULL || bundle == CFBundleGetMainBundle()) {
        return NO;
    }
    pt_enter_internal_scope();
    CFStringRef bid = CFBundleGetIdentifier(bundle);
    pt_leave_internal_scope();
    if (bid != NULL && pt_is_hidden_bundle_identifier(bid)) {
        return YES;
    }
    CFURLRef bURL = CFBundleCopyBundleURL(bundle);
    if (bURL != NULL) {
        UInt8 raw[PATH_MAX];
        BOOL hidden = NO;
        if (CFURLGetFileSystemRepresentation(bURL, true, raw, sizeof(raw))) {
            char vbuf[PATH_MAX];
            const char *virt = pt_virtualize_path_for_app((const char *)raw, vbuf, sizeof(vbuf), YES);
            const char *check_path = (virt != NULL) ? virt : (const char *)raw;
            hidden = (pt_is_hidden_path(check_path, caller) || pt_is_hidden_dyld_image_name(check_path));
        }
        CFRelease(bURL);
        return hidden;
    }
    return NO;
}

static pthread_once_t s_info_min_os_once = PTHREAD_ONCE_INIT;
static char s_info_main_bundle_id[256];
static char s_info_orig_min_os_ver[64];

static void pt_init_info_min_os_cache(void) {
    s_info_main_bundle_id[0] = '\0';
    s_info_orig_min_os_ver[0] = '\0';
    (void)pt_read_main_bundle_id_early(s_info_main_bundle_id, sizeof(s_info_main_bundle_id));
    int sfd = pt_open_early_settings_plist_fd();
    if (sfd >= 0) {
        (void)pt_read_plist_top_string_from_fd(
            sfd, "originalMinimumOSVersion", s_info_orig_min_os_ver, sizeof(s_info_orig_min_os_ver));
        close(sfd);
    }
}

static BOOL pt_ios_ver_exceeds_13_7(id verObj) {
    if (![verObj isKindOfClass:[NSString class]]) {
        return NO;
    }
    NSString *verStr = (NSString *)verObj;
    if (verStr.length == 0) {
        return NO;
    }
    int maj = 0, min = 0;
    if (sscanf(verStr.UTF8String, "%d.%d", &maj, &min) < 1) {
        return NO;
    }
    return (maj > 13 || (maj == 13 && min > 7));
}

static id pt_restored_min_os_for_info_dict(NSDictionary *dict) {
    id origVal = dict[@"MinimumOSVersion"];
    if (origVal == nil) {
        return nil;
    }
    pthread_once(&s_info_min_os_once, pt_init_info_min_os_cache);
    id bid = dict[@"CFBundleIdentifier"];
    if (s_info_main_bundle_id[0] != '\0') {
        if (![bid isKindOfClass:[NSString class]]) {
            return origVal;
        }
        const char *bidC = [(NSString *)bid UTF8String];
        if (bidC == NULL || strcmp(bidC, s_info_main_bundle_id) != 0) {
            return origVal;
        }
    }
    BOOL c13 = pt_is_compat13_7_active();
    if (s_info_orig_min_os_ver[0] != '\0') {
        NSString *restored = [NSString stringWithUTF8String:s_info_orig_min_os_ver];
        if (c13 && pt_ios_ver_exceeds_13_7(restored)) {
            return @"13.0";
        }
        return restored;
    }
    if ([origVal isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)origVal;
        if ([s isEqualToString:@"11"] || [s isEqualToString:@"11.0"]) {
            return c13 ? @"13.0" : @"15.0";
        }
        if (c13 && pt_ios_ver_exceeds_13_7(s)) {
            return @"13.0";
        }
    }
    return origVal;
}

__attribute__((visibility("hidden"))) BOOL pt_is_info_plist_dict(NSDictionary *dict) {
    return [dict isKindOfClass:[NSDictionary class]] &&
           (dict[@"CFBundleIdentifier"] != nil || dict[@"CFBundleExecutable"] != nil);
}

static NSString *pt_compat13_framework_bundle_version(NSString *bid) {
    if (![bid isKindOfClass:[NSString class]] || !pt_is_compat13_7_active()) {
        return nil;
    }
    static NSDictionary<NSString *, NSString *> *s_versions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_versions = @{
            @"com.apple.Foundation": @"1677.104",
            @"com.apple.CoreFoundation": @"1677.104",
            @"com.apple.UIKitCore": @"3698.54.4",
            @"com.apple.UIKit": @"3698.54.4",
            @"com.apple.CoreMotion": @"2394.0.33",
            @"com.apple.WebKit": @"609.4.1",
            @"com.apple.JavaScriptCore": @"609.4.1",
            @"com.apple.CFNetwork": @"1128.0.1",
            @"com.apple.Photos": @"3652.30.210",
            @"com.apple.GameController": @"1.0",
            @"com.apple.Metal": @"212.8",
            @"com.apple.Security": @"59306.140.5",
            @"com.apple.CoreGraphics": @"1355.22",
            @"com.apple.QuartzCore": @"841.4",
            @"com.apple.AVFoundation": @"1800.12",
            @"com.apple.audio.CoreAudio": @"5.0",
            @"com.apple.CoreAudio": @"5.0",
            @"com.apple.audio.toolbox.AudioToolbox": @"5.0",
            @"com.apple.SwiftUI": @"42.19.2",
            @"com.apple.corelocation": @"2394.0.22",
            @"com.apple.CoreLocation": @"2394.0.22",
            @"com.apple.CoreBluetooth": @"1",
            @"com.apple.CoreImage": @"940.9",
            @"com.apple.CoreText": @"643.1.5.1",
            @"com.apple.ImageIO.framework": @"1976.11",
            @"com.apple.ImageIO": @"1976.11",
            @"com.apple.Network": @"1880.120.4",
        };
    });
    return s_versions[bid];
}

static NSString *pt_sanitized_dtsdk_name(NSString *sdkStr, NSString *bid) {
    if (![sdkStr isKindOfClass:[NSString class]]) {
        return nil;
    }
    const char *ovVer = pt_get_reported_ios_version_override(NULL);
    const char *verCStr = (ovVer != NULL && ovVer[0] != '\0') ? ovVer : pt_get_spoofed_ios_version_cstr();
    NSString *iosSdk = (verCStr != NULL && verCStr[0] != '\0')
        ? [NSString stringWithFormat:@"iphoneos%s", verCStr]
        : @"iphoneos";
    BOOL isApple = ([bid isKindOfClass:[NSString class]] && [bid hasPrefix:@"com.apple."]);
    if (isApple && pt_is_compat13_7_active() && (ovVer == NULL || ovVer[0] == '\0')) {
        return @"iphoneos13.7";
    }
    if (isApple && (pt_is_compat13_7_active() || (ovVer != NULL && ovVer[0] != '\0'))) {
        return iosSdk;
    }
    NSString *cleaned = sdkStr;
    if ([cleaned rangeOfString:@"macosx" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [cleaned rangeOfString:@"maccatalyst" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        cleaned = iosSdk;
    }
    if ([cleaned hasSuffix:@".internal"]) {
        cleaned = isApple ? iosSdk : [cleaned substringToIndex:(cleaned.length - 9U)];
    }
    return cleaned;
}

static NSMutableDictionary *pt_sanitize_info_dict_core(NSDictionary *dict, BOOL probeOnly, BOOL *outChanged) {
    if (outChanged != NULL) {
        *outChanged = NO;
    }
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSMutableDictionary *m = probeOnly ? nil : [dict mutableCopy];
#define PT_INFO_PROBED_CHANGE() \
    do { \
        if (probeOnly) { \
            if (outChanged != NULL) { *outChanged = YES; } \
            return nil; \
        } \
    } while (0)
#define PT_INFO_SET_STR_IF_MISMATCH(keyObj, expectedStr) \
    do { \
        id _cur = dict[(keyObj)]; \
        NSString *_exp = (expectedStr); \
        if (_exp != nil && [_cur isKindOfClass:[NSString class]] && ![(NSString *)_cur isEqualToString:_exp]) { \
            PT_INFO_PROBED_CHANGE(); \
            m[(keyObj)] = _exp; \
        } \
    } while (0)

    static NSString *const kStrippedKeys[] = {
        @"LSMinimumSystemVersion",
        @"LSMinimumSystemVersionByArchitecture",
        @"LSRequiresNativeExecution",
        @"NSSupportsAutomaticTermination",
        @"NSSupportsSuddenTermination",
        @"LSApplicationCategoryType",
        @"LSEnvironment",
        @"PCInstallGeneration",
    };
    for (size_t i = 0; i < sizeof(kStrippedKeys) / sizeof(kStrippedKeys[0]); i++) {
        if (dict[kStrippedKeys[i]] != nil) {
            PT_INFO_PROBED_CHANGE();
            [m removeObjectForKey:kStrippedKeys[i]];
        }
    }

    id minOS = dict[@"MinimumOSVersion"];
    if (minOS != nil) {
        id restored = pt_restored_min_os_for_info_dict(dict);
        if (restored != minOS && restored != nil && ![restored isEqual:minOS]) {
            PT_INFO_PROBED_CHANGE();
            m[@"MinimumOSVersion"] = restored;
        }
    }
    id prin = dict[@"NSPrincipalClass"];
    if ([prin isKindOfClass:[NSString class]] && [(NSString *)prin isEqualToString:@"NSApplication"]) {
        PT_INFO_PROBED_CHANGE();
        m[@"NSPrincipalClass"] = @"UIApplication";
    }
    id dtPlatform = dict[@"DTPlatformName"];
    if ([dtPlatform isKindOfClass:[NSString class]]) {
        NSString *dp = (NSString *)dtPlatform;
        if ([dp caseInsensitiveCompare:@"macosx"] == NSOrderedSame ||
            [dp caseInsensitiveCompare:@"maccatalyst"] == NSOrderedSame) {
            PT_INFO_PROBED_CHANGE();
            m[@"DTPlatformName"] = @"iphoneos";
        }
    }
    NSString *bidStr = [dict[@"CFBundleIdentifier"] isKindOfClass:[NSString class]] ? (NSString *)dict[@"CFBundleIdentifier"] : nil;
    BOOL isApple = (bidStr != nil && [bidStr hasPrefix:@"com.apple."]);
    id dtSdk = dict[@"DTSDKName"];
    if ([dtSdk isKindOfClass:[NSString class]]) {
        NSString *cleanSdk = pt_sanitized_dtsdk_name((NSString *)dtSdk, bidStr);
        if (cleanSdk != nil && ![cleanSdk isEqualToString:(NSString *)dtSdk]) {
            PT_INFO_PROBED_CHANGE();
            m[@"DTSDKName"] = cleanSdk;
        }
    }
    if (isApple && pt_is_compat13_7_active()) {
        static const struct { __unsafe_unretained NSString *key; __unsafe_unretained NSString *val; } kCompat13Fields[] = {
            { @"DTPlatformVersion", @"13.7" },
            { @"DTSDKBuild", @"17H35" },
            { @"DTPlatformBuild", @"17H35" },
            { @"DTXcode", @"1170" },
            { @"DTXcodeBuild", @"11E801a" },
            { @"BuildMachineOSBuild", @"19G2021" },
        };
        for (size_t i = 0; i < sizeof(kCompat13Fields) / sizeof(kCompat13Fields[0]); i++) {
            PT_INFO_SET_STR_IF_MISMATCH(kCompat13Fields[i].key, kCompat13Fields[i].val);
        }
        if (pt_ios_ver_exceeds_13_7(dict[@"MinimumOSVersion"])) {
            PT_INFO_SET_STR_IF_MISMATCH(@"MinimumOSVersion", @"13.7");
        }
    } else if (isApple) {
        pt_ensure_host_kernel_info();
        const char *ovBuild = NULL;
        const char *ovVer = pt_get_reported_ios_version_override(&ovBuild);
        const char *effVer = (ovVer != NULL && ovVer[0] != '\0') ? ovVer : s_spoofed_ios_version;
        const char *effBuild = (ovBuild != NULL && ovBuild[0] != '\0') ? ovBuild : s_spoofed_osversion;
        if (effVer != NULL && effVer[0] != '\0') {
            PT_INFO_SET_STR_IF_MISMATCH(@"DTPlatformVersion", [NSString stringWithUTF8String:effVer]);
        }
        if (effBuild != NULL && effBuild[0] != '\0') {
            NSString *expBuild = [NSString stringWithUTF8String:effBuild];
            PT_INFO_SET_STR_IF_MISMATCH(@"DTSDKBuild", expBuild);
            PT_INFO_SET_STR_IF_MISMATCH(@"DTPlatformBuild", expBuild);
        }
        if (pt_get_compat_version_clamp() == 0x00120300U) {
            PT_INFO_SET_STR_IF_MISMATCH(@"DTXcode", @"1620");
            PT_INFO_SET_STR_IF_MISMATCH(@"DTXcodeBuild", @"16C5032a");
            PT_INFO_SET_STR_IF_MISMATCH(@"BuildMachineOSBuild", @"24D60");
        }
    }
    NSString *targetVer = pt_compat13_framework_bundle_version(bidStr);
    PT_INFO_SET_STR_IF_MISMATCH(@"CFBundleVersion", targetVer);

    id devFamily = dict[@"UIDeviceFamily"];
    if (isApple && !pt_get_spoofed_device_is_ipad() && [devFamily isKindOfClass:[NSArray class]]) {
        NSArray *famArr = (NSArray *)devFamily;
        if ([famArr containsObject:@2] && ![famArr containsObject:@1]) {
            PT_INFO_PROBED_CHANGE();
            m[@"UIDeviceFamily"] = @[ @1, @2 ];
        }
    }

    id sup = dict[@"CFBundleSupportedPlatforms"];
    if ([sup isKindOfClass:[NSArray class]]) {
        for (id p in (NSArray *)sup) {
            if ([p isKindOfClass:[NSString class]] &&
                ([(NSString *)p isEqualToString:@"MacOSX"] ||
                 [(NSString *)p isEqualToString:@"macOS"] ||
                 [(NSString *)p isEqualToString:@"MacCatalyst"])) {
                PT_INFO_PROBED_CHANGE();
                m[@"CFBundleSupportedPlatforms"] = [NSMutableArray arrayWithObject:@"iPhoneOS"];
                break;
            }
        }
    }
#undef PT_INFO_PROBED_CHANGE
#undef PT_INFO_SET_STR_IF_MISMATCH
    return m;
}

__attribute__((visibility("hidden"))) BOOL pt_info_dict_needs_sanitize(NSDictionary *dict) {
    BOOL changed = NO;
    (void)pt_sanitize_info_dict_core(dict, YES, &changed);
    return changed;
}

__attribute__((visibility("hidden"))) NSMutableDictionary *pt_build_sanitized_mutable_info_dict(NSDictionary *dict) {
    return pt_sanitize_info_dict_core(dict, NO, NULL);
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_macos_pref_key(const char *key) {
    return pt_is_hidden_macos_pref_key_cstr(key) ? YES : NO;
}

static BOOL pt_cfstr_to_cstr(CFStringRef s, char *buf, size_t cap, const char **out_ptr) {
    if (s == NULL || out_ptr == NULL) {
        return NO;
    }
    const char *fast = CFStringGetCStringPtr(s, kCFStringEncodingUTF8);
    if (fast != NULL) {
        *out_ptr = fast;
        return YES;
    }
    if (buf != NULL && cap > 0 && CFStringGetCString(s, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
        *out_ptr = buf;
        return YES;
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_cstr_contains_macos_pref_leak(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return NO;
    }
    return (strstr(s, "/Users/") != NULL ||
            strstr(s, "/System/Volumes/Data") != NULL ||
            strcasestr(s, "PlayCover") != NULL ||
            strcasestr(s, "PlayTools") != NULL ||
            strcasestr(s, "MacOver") != NULL);
}

static os_unfair_lock s_app_pref_override_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *s_app_pref_override_keys = nil;
static _Atomic uint32_t s_app_pref_override_count = 0U;

static BOOL pt_pref_value_leaks_host_user_depth(id val, int depth) {
    if (val == nil || depth > 3) {
        return NO;
    }
    if ([val isKindOfClass:[NSString class]]) {
        return pt_cstr_contains_macos_pref_leak([(NSString *)val UTF8String]);
    }
    if ([val isKindOfClass:[NSURL class]]) {
        NSString *p = [(NSURL *)val path];
        return (p != nil && pt_cstr_contains_macos_pref_leak([p UTF8String]));
    }
    if ([val isKindOfClass:[NSArray class]]) {
        for (id elem in (NSArray *)val) {
            if (pt_pref_value_leaks_host_user_depth(elem, depth + 1)) {
                return YES;
            }
        }
        return NO;
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)val;
        for (id k in d) {
            if (pt_pref_value_leaks_host_user_depth(k, depth + 1) ||
                pt_pref_value_leaks_host_user_depth(d[k], depth + 1)) {
                return YES;
            }
        }
        return NO;
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_pref_value_leaks_host_user(id val) {
    return pt_pref_value_leaks_host_user_depth(val, 0);
}

__attribute__((visibility("hidden")))
void pt_note_app_written_pref_key(NSString *key, id value) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0 ||
        [key isEqualToString:@"playtoolsKeymappingDisabledAt"]) {
        return;
    }
    const char *ckey = [key UTF8String];
    BOOL keyHidden = (ckey != NULL && pt_is_hidden_macos_pref_key(ckey));
    if (!keyHidden && !pt_pref_value_leaks_host_user(value)) {
        return;
    }
    os_unfair_lock_lock(&s_app_pref_override_lock);
    if (s_app_pref_override_keys == nil) {
        s_app_pref_override_keys = [[NSMutableSet alloc] init];
    }
    if (s_app_pref_override_keys.count < 4096U) {
        [s_app_pref_override_keys addObject:[key copy]];
        atomic_store_explicit(&s_app_pref_override_count,
                              (uint32_t)s_app_pref_override_keys.count,
                              memory_order_release);
    }
    os_unfair_lock_unlock(&s_app_pref_override_lock);
}

__attribute__((visibility("hidden")))
void pt_remove_app_written_pref_key(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0 ||
        atomic_load_explicit(&s_app_pref_override_count, memory_order_acquire) == 0U) {
        return;
    }
    os_unfair_lock_lock(&s_app_pref_override_lock);
    if (s_app_pref_override_keys != nil && [s_app_pref_override_keys containsObject:key]) {
        [s_app_pref_override_keys removeObject:key];
        atomic_store_explicit(&s_app_pref_override_count,
                              (uint32_t)s_app_pref_override_keys.count,
                              memory_order_release);
    }
    os_unfair_lock_unlock(&s_app_pref_override_lock);
}

__attribute__((visibility("hidden")))
BOOL pt_is_app_written_pref_key(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0 ||
        atomic_load_explicit(&s_app_pref_override_count, memory_order_acquire) == 0U) {
        return NO;
    }
    os_unfair_lock_lock(&s_app_pref_override_lock);
    BOOL found = (s_app_pref_override_keys != nil && [s_app_pref_override_keys containsObject:key]);
    os_unfair_lock_unlock(&s_app_pref_override_lock);
    return found;
}

static id pt_sanitize_pref_obj_if_changed(id val, int depth, BOOL *outChanged) {
    if (outChanged != NULL) {
        *outChanged = NO;
    }
    if (val == nil || depth > 3) {
        return val;
    }
    if ([val isKindOfClass:[NSString class]]) {
        if (pt_cstr_contains_macos_pref_leak([(NSString *)val UTF8String])) {
            if (outChanged != NULL) {
                *outChanged = YES;
            }
            return nil;
        }
        return val;
    }
    if ([val isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)val;
        NSUInteger n = arr.count;
        NSUInteger limit = (n > 4096U) ? 4096U : n;
        NSMutableArray *out = nil;
        for (NSUInteger i = 0; i < limit; i++) {
            BOOL elemChanged = NO;
            id clean = pt_sanitize_pref_obj_if_changed(arr[i], depth + 1, &elemChanged);
            if (elemChanged && out == nil) {
                out = [NSMutableArray arrayWithCapacity:n];
                for (NSUInteger j = 0; j < i; j++) {
                    [out addObject:arr[j]];
                }
                limit = n;
            }
            if (out != nil && clean != nil) {
                [out addObject:clean];
            }
        }
        if (out != nil) {
            if (outChanged != NULL) {
                *outChanged = YES;
            }
            return [out copy];
        }
        return val;
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)val;
        NSMutableDictionary *out = nil;
        for (id k in d) {
            if ([k isKindOfClass:[NSString class]] && pt_is_app_written_pref_key((NSString *)k)) {
                continue;
            }
            BOOL dropKey = NO;
            if ([k isKindOfClass:[NSString class]]) {
                const char *kc = [(NSString *)k UTF8String];
                if (kc != NULL && pt_is_hidden_macos_pref_key(kc)) {
                    dropKey = YES;
                }
            }
            BOOL valChanged = NO;
            id cleanVal = !dropKey ? pt_sanitize_pref_obj_if_changed(d[k], depth + 1, &valChanged) : nil;
            if (dropKey || valChanged) {
                if (out == nil) {
                    out = [d mutableCopy];
                }
                if (dropKey || cleanVal == nil) {
                    [out removeObjectForKey:k];
                } else {
                    out[k] = cleanVal;
                }
            }
        }
        if (out != nil) {
            if (outChanged != NULL) {
                *outChanged = YES;
            }
            return [out copy];
        }
        return val;
    }
    return val;
}

static CFPropertyListRef pt_sanitize_cfpref_value_retained(CFPropertyListRef CF_CONSUMED val, int depth) CF_RETURNS_RETAINED {
    if (val == NULL) {
        return NULL;
    }
    BOOL changed = NO;
    id clean = pt_sanitize_pref_obj_if_changed((__bridge id)val, depth, &changed);
    if (!changed) {
        return val;
    }
    CFRelease(val);
    return (clean != nil) ? (CFPropertyListRef)CFBridgingRetain(clean) : NULL;
}

typedef struct __SecTask *pt_pref_sec_task_ref_t;
extern pt_pref_sec_task_ref_t pt_pref_raw_SecTaskCreateFromSelf(CFAllocatorRef allocator)
    __asm__("_SecTaskCreateFromSelf") __attribute__((weak_import));
extern CFTypeRef pt_pref_raw_SecTaskCopyValueForEntitlement(pt_pref_sec_task_ref_t task,
                                                            CFStringRef entitlement,
                                                            CFErrorRef *error)
    __asm__("_SecTaskCopyValueForEntitlement") __attribute__((weak_import));

static BOOL pt_is_safe_app_group_or_bundle_token(NSString *str, BOOL allowGroupPrefix) {
    if (![str isKindOfClass:[NSString class]] || str.length == 0 || str.length > 255) {
        return NO;
    }
    if ([str containsString:@".."] || [str containsString:@"/"] || [str containsString:@"\\"]) {
        return NO;
    }
    NSString *lower = [str lowercaseString];
    if ([lower isEqualToString:@"app.makedie"] ||
        [lower isEqualToString:@"io.playcover"] ||
        [lower isEqualToString:@"com.apple"] ||
        [lower isEqualToString:@".globalpreferences"] ||
        [lower hasPrefix:@"app.makedie."] ||
        [lower hasPrefix:@"io.playcover."] ||
        [lower hasPrefix:@"com.apple."]) {
        return NO;
    }
    if (allowGroupPrefix &&
        ([lower hasPrefix:@"group.app.makedie."] ||
         [lower hasPrefix:@"group.io.playcover."] ||
         [lower hasPrefix:@"group.com.apple."])) {
        return NO;
    }
    NSUInteger len = str.length;
    for (NSUInteger i = 0; i < len; i++) {
        unichar ch = [str characterAtIndex:i];
        BOOL ok = ((ch >= '0' && ch <= '9') ||
                   (ch >= 'A' && ch <= 'Z') ||
                   (ch >= 'a' && ch <= 'z') ||
                   ch == '.' || ch == '-' || ch == '_');
        if (!ok) {
            return NO;
        }
    }
    return YES;
}

static NSString *pt_get_app_group_pref_prefix(void) {
    static NSString *s_prefix = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        char bidBuf[256];
        bidBuf[0] = '\0';
        NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
        if (mainBid.length == 0 && pt_read_main_bundle_id_early(bidBuf, sizeof(bidBuf)) && bidBuf[0] != '\0') {
            mainBid = [NSString stringWithUTF8String:bidBuf];
        }
        if (pt_is_safe_app_group_or_bundle_token(mainBid, NO)) {
            s_prefix = [NSString stringWithFormat:@"app.makedie.MacOver.AppGroups.%@.", mainBid];
        }
    });
    return s_prefix;
}

static void pt_collect_app_groups_from_array(id arrObj, NSMutableSet<NSString *> *dst) {
    if (![arrObj isKindOfClass:[NSArray class]]) {
        return;
    }
    for (id item in (NSArray *)arrObj) {
        if ([item isKindOfClass:[NSString class]]) {
            NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (pt_is_safe_app_group_or_bundle_token(trimmed, YES)) {
                [dst addObject:trimmed];
            }
        }
    }
}

static NSDictionary<NSString *, NSString *> *pt_get_declared_app_group_pref_map(void) {
    static NSDictionary<NSString *, NSString *> *s_map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *prefix = pt_get_app_group_pref_prefix();
        if (prefix.length == 0) {
            s_map = @{};
            return;
        }
        NSMutableSet<NSString *> *groups = [NSMutableSet set];
        if (&pt_pref_raw_SecTaskCreateFromSelf != NULL && &pt_pref_raw_SecTaskCopyValueForEntitlement != NULL) {
            pt_pref_sec_task_ref_t task = pt_pref_raw_SecTaskCreateFromSelf(kCFAllocatorDefault);
            if (task != NULL) {
                CFTypeRef entGroups = pt_pref_raw_SecTaskCopyValueForEntitlement(
                    task, CFSTR("com.apple.security.application-groups"), NULL);
                if (entGroups != NULL) {
                    pt_collect_app_groups_from_array((__bridge id)entGroups, groups);
                    CFRelease(entGroups);
                }
                CFTypeRef sbplRules = pt_pref_raw_SecTaskCopyValueForEntitlement(
                    task, CFSTR("com.apple.security.temporary-exception.sbpl"), NULL);
                if (sbplRules != NULL) {
                    id sbplObj = (__bridge id)sbplRules;
                    NSString *marker = [NSString stringWithFormat:@"(preference-domain \"%@", prefix];
                    if ([sbplObj isKindOfClass:[NSArray class]]) {
                        for (id ruleObj in (NSArray *)sbplObj) {
                            if (![ruleObj isKindOfClass:[NSString class]]) {
                                continue;
                            }
                            NSString *rule = (NSString *)ruleObj;
                            NSRange r = [rule rangeOfString:marker];
                            if (r.location != NSNotFound) {
                                NSUInteger start = NSMaxRange(r);
                                NSRange closeQuote = [rule rangeOfString:@"\""
                                                                 options:0
                                                                   range:NSMakeRange(start, rule.length - start)];
                                if (closeQuote.location != NSNotFound && closeQuote.location > start) {
                                    NSString *grp = [rule substringWithRange:NSMakeRange(start, closeQuote.location - start)];
                                    if (pt_is_safe_app_group_or_bundle_token(grp, YES)) {
                                        [groups addObject:grp];
                                    }
                                }
                            }
                        }
                    }
                    CFRelease(sbplRules);
                }
                CFRelease(task);
            }
        }
        const char *user_root = pt_get_host_user_root_cstr();
        char bidBuf[256];
        bidBuf[0] = '\0';
        NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
        if (mainBid.length > 0) {
            strlcpy(bidBuf, [mainBid UTF8String], sizeof(bidBuf));
        } else {
            (void)pt_read_main_bundle_id_early(bidBuf, sizeof(bidBuf));
        }
        if (user_root != NULL && bidBuf[0] != '\0') {
            char ent_path[PATH_MAX];
            int n = snprintf(ent_path, sizeof(ent_path),
                             "%s/Library/Containers/app.makedie.MacOver/Entitlements/%s.plist",
                             user_root, bidBuf);
            if (n > 0 && (size_t)n < sizeof(ent_path)) {
                pt_enter_internal_scope();
                int fd = open(ent_path, O_RDONLY | O_NOFOLLOW);
                if (fd >= 0) {
                    size_t len = 0;
                    size_t map_size = 0;
                    uint8_t *bytes = pt_read_fd_plist_bytes(fd, &len, &map_size);
                    close(fd);
                    pt_leave_internal_scope();
                    if (bytes != NULL && len > 0) {
                        NSData *data = [NSData dataWithBytes:bytes length:len];
                        munmap(bytes, map_size);
                        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                             options:NSPropertyListImmutable
                                                                              format:nil
                                                                               error:nil];
                        if ([plist isKindOfClass:[NSDictionary class]]) {
                            pt_collect_app_groups_from_array(
                                ((NSDictionary *)plist)[@"com.apple.security.application-groups"], groups);
                        }
                    } else if (bytes != NULL) {
                        munmap(bytes, map_size);
                    }
                } else {
                    pt_leave_internal_scope();
                }
            }
        }
        NSMutableDictionary<NSString *, NSString *> *built = [NSMutableDictionary dictionaryWithCapacity:groups.count];
        for (NSString *grp in groups) {
            built[grp] = [prefix stringByAppendingString:grp];
        }
        s_map = [built copy];
    });
    return s_map;
}

__attribute__((visibility("hidden")))
CFStringRef pt_rewrite_declared_app_group_pref_domain(CFStringRef applicationID) CF_RETURNS_RETAINED {
    if (applicationID == NULL ||
        applicationID == kCFPreferencesCurrentApplication ||
        applicationID == kCFPreferencesAnyApplication) {
        return NULL;
    }
    NSString *appID = (__bridge NSString *)applicationID;
    if (![appID isKindOfClass:[NSString class]] || appID.length == 0) {
        return NULL;
    }
    NSString *rewritten = pt_get_declared_app_group_pref_map()[appID];
    if (rewritten != nil) {
        return (CFStringRef)CFBridgingRetain(rewritten);
    }
    return NULL;
}

static NSString *pt_unmap_namespaced_app_group_pref_domain(NSString *domain) {
    NSString *prefix = pt_get_app_group_pref_prefix();
    if (prefix.length == 0 || domain.length <= prefix.length || ![domain hasPrefix:prefix]) {
        return nil;
    }
    NSString *grp = [domain substringFromIndex:prefix.length];
    if (pt_get_declared_app_group_pref_map()[grp] != nil) {
        return grp;
    }
    return nil;
}

__attribute__((visibility("hidden")))
CFStringRef pt_unmap_app_group_pref_domain_cstr(CFStringRef domain) CF_RETURNS_RETAINED {
    if (domain == NULL) {
        return NULL;
    }
    NSString *dom = (__bridge NSString *)domain;
    if (![dom isKindOfClass:[NSString class]] || dom.length == 0) {
        return NULL;
    }
    NSString *unmapped = pt_unmap_namespaced_app_group_pref_domain(dom);
    return (unmapped != nil) ? (CFStringRef)CFBridgingRetain(unmapped) : NULL;
}

typedef BOOL (*pt_cf_item_hide_pred_t)(CFTypeRef item, const void *ctx);

static CFArrayRef pt_filter_cfarray_lazy(CFAllocatorRef allocator,
                                         CFArrayRef CF_CONSUMED arr,
                                         pt_cf_item_hide_pred_t shouldHide,
                                         const void *ctx) CF_RETURNS_RETAINED {
    if (arr == NULL) {
        return NULL;
    }
    CFIndex n = CFArrayGetCount(arr);
    CFMutableArrayRef out = NULL;
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(arr, i);
        BOOL hide = shouldHide(item, ctx);
        if (hide && out == NULL) {
            out = CFArrayCreateMutable(allocator, n, &kCFTypeArrayCallBacks);
            if (out != NULL) {
                for (CFIndex j = 0; j < i; j++) {
                    CFArrayAppendValue(out, CFArrayGetValueAtIndex(arr, j));
                }
            }
        } else if (out != NULL && !hide) {
            CFArrayAppendValue(out, item);
        }
    }
    if (out != NULL) {
        CFRelease(arr);
        return out;
    }
    return arr;
}

static BOOL pt_is_hidden_cfpref_key(CFStringRef key) {
    if (key == NULL || CFGetTypeID(key) != CFStringGetTypeID()) {
        return NO;
    }
    if (pt_is_app_written_pref_key((__bridge NSString *)key)) {
        return NO;
    }
    char kbuf[256];
    const char *kstr = NULL;
    return (pt_cfstr_to_cstr(key, kbuf, sizeof(kbuf), &kstr) &&
            pt_is_hidden_macos_pref_key(kstr));
}

static BOOL pt_hide_cfpref_key_pred(CFTypeRef item, const void *ctx) {
    (void)ctx;
    return (item != NULL && pt_is_hidden_cfpref_key((CFStringRef)item));
}

#define PT_CFPREF_WITH_APP_ID_RET(isApp, appID, resType, resVar, callExpr) \
    CFStringRef _pt_rewritten = (isApp) ? pt_rewrite_declared_app_group_pref_domain(appID) : NULL; \
    CFStringRef effAppID = (_pt_rewritten != NULL) ? _pt_rewritten : (appID); \
    resType resVar = (callExpr); \
    if (_pt_rewritten != NULL) { \
        CFRelease(_pt_rewritten); \
    }

#define PT_CFPREF_WITH_APP_ID_VOID(isApp, appID, callExpr) \
    do { \
        CFStringRef _pt_rewritten = (isApp) ? pt_rewrite_declared_app_group_pref_domain(appID) : NULL; \
        CFStringRef effAppID = (_pt_rewritten != NULL) ? _pt_rewritten : (appID); \
        (callExpr); \
        if (_pt_rewritten != NULL) { \
            CFRelease(_pt_rewritten); \
        } \
    } while (0)

static CFPropertyListRef pt_CFPreferencesCopyAppValue(CFStringRef key, CFStringRef applicationID) CF_RETURNS_RETAINED {
    if (key == NULL) {
        return NULL;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    BOOL should_filter = (pt_is_bypass_enabled() && is_app_caller);
    if (should_filter && pt_is_hidden_cfpref_key(key)) {
        return NULL;
    }
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, CFPropertyListRef, val,
                              CFPreferencesCopyAppValue(key, effAppID));
    if (val != NULL && should_filter &&
        !(CFGetTypeID(key) == CFStringGetTypeID() && pt_is_app_written_pref_key((__bridge NSString *)key))) {
        return pt_sanitize_cfpref_value_retained(val, 0);
    }
    return val;
}

static CFPropertyListRef pt_CFPreferencesCopyValue(CFStringRef key,
                                                   CFStringRef applicationID,
                                                   CFStringRef userName,
                                                   CFStringRef hostName) CF_RETURNS_RETAINED {
    if (key == NULL) {
        return NULL;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    BOOL should_filter = (pt_is_bypass_enabled() && is_app_caller);
    if (should_filter && pt_is_hidden_cfpref_key(key)) {
        return NULL;
    }
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, CFPropertyListRef, val,
                              CFPreferencesCopyValue(key, effAppID, userName, hostName));
    if (val != NULL && should_filter &&
        !(CFGetTypeID(key) == CFStringGetTypeID() && pt_is_app_written_pref_key((__bridge NSString *)key))) {
        return pt_sanitize_cfpref_value_retained(val, 0);
    }
    return val;
}

static CFArrayRef pt_CFPreferencesCopyKeyList(CFStringRef applicationID,
                                              CFStringRef userName,
                                              CFStringRef hostName) CF_RETURNS_RETAINED {
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, CFArrayRef, keys,
                              CFPreferencesCopyKeyList(effAppID, userName, hostName));
    if (keys == NULL || !pt_is_bypass_enabled() || !is_app_caller) {
        return keys;
    }
    return pt_filter_cfarray_lazy(kCFAllocatorDefault, keys, pt_hide_cfpref_key_pred, NULL);
}

#define PT_DEF_CFPREF_SCALAR_GETTER(retType, fn, zeroVal) \
static retType pt_##fn(CFStringRef key, CFStringRef applicationID, Boolean *keyExistsAndHasValidFormat) { \
    if (key == NULL) { \
        if (keyExistsAndHasValidFormat != NULL) { \
            *keyExistsAndHasValidFormat = false; \
        } \
        return (zeroVal); \
    } \
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)); \
    if (pt_is_bypass_enabled() && is_app_caller && pt_is_hidden_cfpref_key(key)) { \
        if (keyExistsAndHasValidFormat != NULL) { \
            *keyExistsAndHasValidFormat = false; \
        } \
        return (zeroVal); \
    } \
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, retType, res, \
                              fn(key, effAppID, keyExistsAndHasValidFormat)); \
    return res; \
}

PT_DEF_CFPREF_SCALAR_GETTER(Boolean, CFPreferencesGetAppBooleanValue, false)
PT_DEF_CFPREF_SCALAR_GETTER(CFIndex, CFPreferencesGetAppIntegerValue, 0)

static CFDictionaryRef pt_CFPreferencesCopyMultiple(CFArrayRef keysToFetch,
                                                    CFStringRef applicationID,
                                                    CFStringRef userName,
                                                    CFStringRef hostName) CF_RETURNS_RETAINED {
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, CFDictionaryRef, dict,
                              CFPreferencesCopyMultiple(keysToFetch, effAppID, userName, hostName));
    if (dict == NULL || !pt_is_bypass_enabled() || !is_app_caller) {
        return dict;
    }
    return (CFDictionaryRef)pt_sanitize_cfpref_value_retained(dict, 0);
}

static Boolean pt_CFPreferencesAppValueIsForced(CFStringRef key, CFStringRef applicationID) {
    if (key == NULL) {
        return false;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (pt_is_bypass_enabled() && is_app_caller && pt_is_hidden_cfpref_key(key)) {
        return false;
    }
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, Boolean, res,
                              CFPreferencesAppValueIsForced(key, effAppID));
    return res;
}

static void pt_CFPreferencesSetValue(CFStringRef key,
                                     CFPropertyListRef value,
                                     CFStringRef applicationID,
                                     CFStringRef userName,
                                     CFStringRef hostName) {
    if (key == NULL || applicationID == NULL) {
        return;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (is_app_caller && pt_is_bypass_enabled() && CFGetTypeID(key) == CFStringGetTypeID()) {
        if (value == NULL) {
            pt_remove_app_written_pref_key((__bridge NSString *)key);
        } else {
            pt_note_app_written_pref_key((__bridge NSString *)key, (__bridge id)value);
        }
    }
    PT_CFPREF_WITH_APP_ID_VOID(is_app_caller, applicationID,
                               CFPreferencesSetValue(key, value, effAppID, userName, hostName));
}

static void pt_CFPreferencesSetAppValue(CFStringRef key,
                                        CFPropertyListRef value,
                                        CFStringRef applicationID) {
    if (key == NULL || applicationID == NULL) {
        return;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (is_app_caller && pt_is_bypass_enabled() && CFGetTypeID(key) == CFStringGetTypeID()) {
        if (value == NULL) {
            pt_remove_app_written_pref_key((__bridge NSString *)key);
        } else {
            pt_note_app_written_pref_key((__bridge NSString *)key, (__bridge id)value);
        }
    }
    PT_CFPREF_WITH_APP_ID_VOID(is_app_caller, applicationID,
                               CFPreferencesSetAppValue(key, value, effAppID));
}

static void pt_CFPreferencesSetMultiple(CFDictionaryRef keysToSet,
                                        CFArrayRef keysToRemove,
                                        CFStringRef applicationID,
                                        CFStringRef userName,
                                        CFStringRef hostName) {
    if (applicationID == NULL) {
        return;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (is_app_caller && pt_is_bypass_enabled()) {
        if (keysToSet != NULL && CFGetTypeID(keysToSet) == CFDictionaryGetTypeID()) {
            NSDictionary *setDict = (__bridge NSDictionary *)keysToSet;
            for (id k in setDict) {
                if ([k isKindOfClass:[NSString class]]) {
                    pt_note_app_written_pref_key((NSString *)k, setDict[k]);
                }
            }
        }
        if (keysToRemove != NULL && CFGetTypeID(keysToRemove) == CFArrayGetTypeID()) {
            NSArray *remArr = (__bridge NSArray *)keysToRemove;
            for (id k in remArr) {
                if ([k isKindOfClass:[NSString class]]) {
                    pt_remove_app_written_pref_key((NSString *)k);
                }
            }
        }
    }
    PT_CFPREF_WITH_APP_ID_VOID(is_app_caller, applicationID,
                               CFPreferencesSetMultiple(keysToSet, keysToRemove, effAppID, userName, hostName));
}

static Boolean pt_CFPreferencesAppSynchronize(CFStringRef applicationID) {
    if (applicationID == NULL) {
        return false;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, Boolean, res,
                              CFPreferencesAppSynchronize(effAppID));
    return res;
}

static Boolean pt_CFPreferencesSynchronize(CFStringRef applicationID,
                                           CFStringRef userName,
                                           CFStringRef hostName) {
    if (applicationID == NULL) {
        return false;
    }
    BOOL is_app_caller = !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    PT_CFPREF_WITH_APP_ID_RET(is_app_caller, applicationID, Boolean, res,
                              CFPreferencesSynchronize(effAppID, userName, hostName));
    return res;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static CFArrayRef pt_CFPreferencesCopyApplicationList(CFStringRef userName,
                                                      CFStringRef hostName) CF_RETURNS_RETAINED {
    CFArrayRef list = CFPreferencesCopyApplicationList(userName, hostName);
    if (list == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return list;
    }
    char mainBidBuf[256];
    mainBidBuf[0] = '\0';
    (void)pt_read_main_bundle_id_early(mainBidBuf, sizeof(mainBidBuf));
    CFIndex n = CFArrayGetCount(list);
    CFMutableArrayRef out = CFArrayCreateMutable(kCFAllocatorDefault, n, &kCFTypeArrayCallBacks);
    if (out == NULL) {
        return list;
    }
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(list, i);
        if (item == NULL || CFGetTypeID(item) != CFStringGetTypeID()) {
            continue;
        }
        NSString *unmappedGroup = pt_unmap_namespaced_app_group_pref_domain((__bridge NSString *)item);
        if (unmappedGroup != nil) {
            CFArrayAppendValue(out, (__bridge CFStringRef)unmappedGroup);
            continue;
        }
        char dbuf[256];
        const char *dstr = NULL;
        if (!pt_cfstr_to_cstr((CFStringRef)item, dbuf, sizeof(dbuf), &dstr) || dstr == NULL) {
            continue;
        }
        BOOL keep = (strcmp(dstr, "Apple Global Domain") == 0 ||
                     strcmp(dstr, "NSGlobalDomain") == 0 ||
                     (mainBidBuf[0] != '\0' && strcmp(dstr, mainBidBuf) == 0));
        if (keep) {
            CFArrayAppendValue(out, item);
        }
    }
    CFRelease(list);
    return out;
}
#pragma clang diagnostic pop

__attribute__((visibility("hidden"))) NSDictionary *pt_build_sanitized_info_dict(NSDictionary *dict) {
    NSMutableDictionary *m = pt_build_sanitized_mutable_info_dict(dict);
    if (m == nil) {
        return nil;
    }
    if ([m[@"CFBundleSupportedPlatforms"] isKindOfClass:[NSMutableArray class]]) {
        m[@"CFBundleSupportedPlatforms"] = [m[@"CFBundleSupportedPlatforms"] copy];
    }
    return [m copy];
}

static CFDictionaryRef pt_sanitize_info_dict_copy(CFDictionaryRef infoDict, const void *caller) {
    if (infoDict == NULL) {
        return NULL;
    }
    if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return infoDict;
    }
    NSDictionary *dict = (__bridge NSDictionary *)infoDict;
    if (!pt_info_dict_needs_sanitize(dict)) {
        return infoDict;
    }
    NSDictionary *clean = [dict isKindOfClass:[NSMutableDictionary class]]
        ? pt_build_sanitized_mutable_info_dict(dict)
        : pt_build_sanitized_info_dict(dict);
    if (clean != nil) {
        CFRelease(infoDict);
        return (__bridge_retained CFDictionaryRef)clean;
    }
    return infoDict;
}

#define PT_BUNDLE_INFO_CACHE_CAP 2048U
#define PT_BUNDLE_INFO_RETIRED_CAP 64U

typedef struct {
    CFDictionaryRef key;
    CFDictionaryRef val;
    int32_t prev;
    int32_t next;
} pt_bundle_info_slot_t;

static os_unfair_lock s_bundle_info_cache_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_bundle_info_cache = NULL;
static pt_bundle_info_slot_t s_bundle_info_slots[PT_BUNDLE_INFO_CACHE_CAP] = {0};
static uint32_t s_bundle_info_count = 0;
static int32_t s_bundle_info_lru_head = -1;
static int32_t s_bundle_info_lru_tail = -1;
static CFDictionaryRef s_bundle_info_retired_vals[PT_BUNDLE_INFO_RETIRED_CAP] = {0};
static uint32_t s_bundle_info_retired_idx = 0;

static void pt_bundle_info_promote_locked(int32_t idx) {
    if (idx < 0 || idx == s_bundle_info_lru_head) {
        return;
    }
    int32_t p = s_bundle_info_slots[idx].prev;
    int32_t n = s_bundle_info_slots[idx].next;
    if (p >= 0) {
        s_bundle_info_slots[p].next = n;
    }
    if (n >= 0) {
        s_bundle_info_slots[n].prev = p;
    } else if (idx == s_bundle_info_lru_tail) {
        s_bundle_info_lru_tail = p;
    }
    s_bundle_info_slots[idx].prev = -1;
    s_bundle_info_slots[idx].next = s_bundle_info_lru_head;
    if (s_bundle_info_lru_head >= 0) {
        s_bundle_info_slots[s_bundle_info_lru_head].prev = idx;
    }
    s_bundle_info_lru_head = idx;
    if (s_bundle_info_lru_tail < 0) {
        s_bundle_info_lru_tail = idx;
    }
}

static CFDictionaryRef pt_sanitize_info_dict_cached_get(CFDictionaryRef rawDict, const void *caller) {
    if (rawDict == NULL || !pt_is_app_bypass_caller(caller)) {
        return rawDict;
    }
    NSDictionary *dict = (__bridge NSDictionary *)rawDict;
    if (!pt_info_dict_needs_sanitize(dict)) {
        return rawDict;
    }
    CFDictionaryRef cached = NULL;
    os_unfair_lock_lock(&s_bundle_info_cache_lock);
    if (s_bundle_info_cache == NULL) {
        static const CFDictionaryKeyCallBacks kPtrKeyCallBacks = { 0, NULL, NULL, NULL, NULL, NULL };
        static const CFDictionaryValueCallBacks kPtrValCallBacks = { 0, NULL, NULL, NULL, NULL };
        s_bundle_info_cache = CFDictionaryCreateMutable(
            kCFAllocatorDefault, (CFIndex)PT_BUNDLE_INFO_CACHE_CAP, &kPtrKeyCallBacks, &kPtrValCallBacks);
    }
    if (s_bundle_info_cache != NULL) {
        uintptr_t slotPlus1 = (uintptr_t)CFDictionaryGetValue(s_bundle_info_cache, rawDict);
        if (slotPlus1 != 0U) {
            int32_t idx = (int32_t)(slotPlus1 - 1U);
            pt_bundle_info_promote_locked(idx);
            cached = s_bundle_info_slots[idx].val;
        }
    }
    os_unfair_lock_unlock(&s_bundle_info_cache_lock);
    if (cached != NULL) {
        return cached;
    }
    NSDictionary *clean = [dict isKindOfClass:[NSMutableDictionary class]]
        ? pt_build_sanitized_mutable_info_dict(dict)
        : pt_build_sanitized_info_dict(dict);
    if (clean == nil) {
        return rawDict;
    }
    CFDictionaryRef evicted_key = NULL;
    CFDictionaryRef retired_to_release = NULL;
    CFDictionaryRef kept = NULL;
    os_unfair_lock_lock(&s_bundle_info_cache_lock);
    if (s_bundle_info_cache != NULL) {
        uintptr_t raceSlotPlus1 = (uintptr_t)CFDictionaryGetValue(s_bundle_info_cache, rawDict);
        if (raceSlotPlus1 != 0U) {
            int32_t idx = (int32_t)(raceSlotPlus1 - 1U);
            pt_bundle_info_promote_locked(idx);
            kept = s_bundle_info_slots[idx].val;
        } else {
            int32_t slot = -1;
            if (s_bundle_info_count < PT_BUNDLE_INFO_CACHE_CAP) {
                slot = (int32_t)(s_bundle_info_count++);
                s_bundle_info_slots[slot].prev = -1;
                s_bundle_info_slots[slot].next = s_bundle_info_lru_head;
                if (s_bundle_info_lru_head >= 0) {
                    s_bundle_info_slots[s_bundle_info_lru_head].prev = slot;
                }
                s_bundle_info_lru_head = slot;
                if (s_bundle_info_lru_tail < 0) {
                    s_bundle_info_lru_tail = slot;
                }
            } else {
                slot = s_bundle_info_lru_tail;
                pt_bundle_info_promote_locked(slot);
                evicted_key = s_bundle_info_slots[slot].key;
                if (evicted_key != NULL) {
                    CFDictionaryRemoveValue(s_bundle_info_cache, evicted_key);
                    retired_to_release = s_bundle_info_retired_vals[s_bundle_info_retired_idx];
                    s_bundle_info_retired_vals[s_bundle_info_retired_idx] = s_bundle_info_slots[slot].val;
                    s_bundle_info_retired_idx = (s_bundle_info_retired_idx + 1U) % PT_BUNDLE_INFO_RETIRED_CAP;
                }
            }
            CFDictionaryRef retained_key = (CFDictionaryRef)CFRetain(rawDict);
            CFDictionaryRef retained_val = (CFDictionaryRef)CFBridgingRetain(clean);
            s_bundle_info_slots[slot].key = retained_key;
            s_bundle_info_slots[slot].val = retained_val;
            CFDictionarySetValue(s_bundle_info_cache, retained_key, (const void *)(uintptr_t)((uint32_t)slot + 1U));
            kept = retained_val;
        }
    }
    os_unfair_lock_unlock(&s_bundle_info_cache_lock);
    if (evicted_key != NULL) {
        CFRelease(evicted_key);
    }
    if (retired_to_release != NULL) {
        CFRelease(retired_to_release);
    }
    if (kept != NULL) {
        return kept;
    }
    // Fallback when cache could not store the entry: retain and autorelease safely under ARC.
    return (CFDictionaryRef)CFAutorelease(CFBridgingRetain(clean));
}

__attribute__((visibility("hidden"))) NSDictionary *pt_sanitize_bundle_info_dict_cached(NSDictionary *rawDict, const void *caller) {
    if (rawDict == nil) {
        return nil;
    }
    CFDictionaryRef sanitized = pt_sanitize_info_dict_cached_get((__bridge CFDictionaryRef)rawDict, caller);
    return (sanitized != NULL) ? (__bridge NSDictionary *)sanitized : rawDict;
}

#define PT_CFBUNDLE_SCOPED_CALL(bundle, retType, varName, callExpr) \
    BOOL _pt_needs_internal_##varName = pt_cfbundle_needs_internal_scope(bundle); \
    if (_pt_needs_internal_##varName) { \
        pt_enter_internal_scope(); \
    } \
    retType varName = (callExpr); \
    if (_pt_needs_internal_##varName) { \
        pt_leave_internal_scope(); \
    }

#define PT_CFBUNDLE_IN_DIR_CALL(inURL, caller, retType, varName, blockedRet, callExpr) \
    BOOL _pt_blocked = NO; \
    CFURLRef resolvedURL = pt_resolve_cfbundle_input_url((inURL), (caller), &_pt_blocked); \
    if (_pt_blocked) { \
        if (resolvedURL != NULL) { \
            CFRelease(resolvedURL); \
        } \
        return (blockedRet); \
    } \
    CFURLRef effectiveURL = (resolvedURL != NULL) ? resolvedURL : (inURL); \
    BOOL _pt_needs_internal = pt_cfurl_is_iossupport_path(effectiveURL); \
    if (_pt_needs_internal) { \
        pt_enter_internal_scope(); \
    } \
    retType varName = (callExpr); \
    if (_pt_needs_internal) { \
        pt_leave_internal_scope(); \
    } \
    if (resolvedURL != NULL) { \
        CFRelease(resolvedURL); \
    }

static CFBundleRef pt_CFBundleCreate(CFAllocatorRef allocator, CFURLRef bundleURL) {
    const void *caller = __builtin_return_address(0);
    BOOL blocked = NO;
    CFURLRef resolvedURL = pt_resolve_cfbundle_input_url(bundleURL, caller, &blocked);
    if (blocked) {
        return NULL;
    }
    CFBundleRef bundle = NULL;
    if (resolvedURL != NULL) {
        pt_enter_internal_scope();
        bundle = CFBundleCreate(allocator, resolvedURL);
        pt_leave_internal_scope();
        CFRelease(resolvedURL);
    } else {
        bundle = CFBundleCreate(allocator, bundleURL);
    }
    if (bundle != NULL &&
        pt_is_app_bypass_caller(caller) &&
        pt_bundle_is_hidden(bundle, caller)) {
        CFRelease(bundle);
        return NULL;
    }
    return bundle;
}

static inline BOOL pt_cfbundle_needs_internal_scope(CFBundleRef bundle) {
    return (bundle != NULL && bundle != CFBundleGetMainBundle());
}

static BOOL pt_cfurl_is_iossupport_path(CFURLRef url);

static CFURLRef pt_CFBundleCopyBundleURL(CFBundleRef bundle) {
    return pt_sanitize_cfbundle_returned_url(CFBundleCopyBundleURL(bundle),
                                             __builtin_return_address(0));
}

#define PT_DEFINE_CFBUNDLE_URL_GETTER(fn) \
static CFURLRef pt_##fn(CFBundleRef bundle) { \
    const void *caller = __builtin_return_address(0); \
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFURLRef, raw, fn(bundle)); \
    return pt_sanitize_cfbundle_returned_url(raw, caller); \
}

PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopyResourcesDirectoryURL)
PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopyExecutableURL)

static CFURLRef pt_copy_virtual_mobileprovision_cfurl_if_applicable(CFBundleRef bundle,
                                                                   CFStringRef resourceName,
                                                                   CFStringRef resourceType,
                                                                   CFStringRef subDirName,
                                                                   const void *caller) CF_RETURNS_RETAINED {
    if (bundle == NULL || bundle != CFBundleGetMainBundle() || resourceName == NULL) {
        return NULL;
    }
    if (subDirName != NULL && CFStringGetLength(subDirName) > 0) {
        return NULL;
    }
    NSString *nameStr = (__bridge NSString *)resourceName;
    NSString *typeStr = (__bridge NSString *)resourceType;
    BOOL matches = NO;
    if ([nameStr isEqualToString:@"embedded"]) {
        matches = (typeStr != nil &&
                   ([typeStr isEqualToString:@"mobileprovision"] ||
                    [typeStr isEqualToString:@".mobileprovision"]));
    } else if ([nameStr isEqualToString:@"embedded.mobileprovision"]) {
        matches = (typeStr == nil || typeStr.length == 0);
    }
    if (!matches || !pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return NULL;
    }
    if (!pt_has_backup_mobileprovision()) {
        return NULL;
    }
    char vbuf[PATH_MAX];
    const char *vpath = pt_copy_virtual_mobileprovision_path(vbuf, sizeof(vbuf));
    if (vpath == NULL || vpath[0] == '\0') {
        return NULL;
    }
    return CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, (const UInt8 *)vpath, (CFIndex)strlen(vpath), false);
}

static CFURLRef pt_CFBundleCopyResourceURL(CFBundleRef bundle,
                                           CFStringRef resourceName,
                                           CFStringRef resourceType,
                                           CFStringRef subDirName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFURLRef, out,
                            CFBundleCopyResourceURL(bundle, resourceName, resourceType, subDirName));
    if (out == NULL) {
        return pt_copy_virtual_mobileprovision_cfurl_if_applicable(
            bundle, resourceName, resourceType, subDirName, caller);
    }
    return pt_sanitize_cfbundle_returned_url(out, caller);
}

static CFArrayRef pt_CFBundleCopyResourceURLsOfType(CFBundleRef bundle,
                                                   CFStringRef resourceType,
                                                   CFStringRef subDirName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFArrayRef, raw,
                            CFBundleCopyResourceURLsOfType(bundle, resourceType, subDirName));
    return pt_sanitize_cfbundle_returned_url_array(raw, caller);
}

static CFURLRef pt_CFBundleCopyResourceURLInDirectory(CFURLRef bundleURL,
                                                      CFStringRef resourceName,
                                                      CFStringRef resourceType,
                                                      CFStringRef subDirName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_IN_DIR_CALL(bundleURL, caller, CFURLRef, out, NULL,
                            CFBundleCopyResourceURLInDirectory(effectiveURL, resourceName, resourceType, subDirName));
    return pt_sanitize_cfbundle_returned_url(out, caller);
}

static CFArrayRef pt_CFBundleCopyResourceURLsOfTypeInDirectory(CFURLRef bundleURL,
                                                              CFStringRef resourceType,
                                                              CFStringRef subDirName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_IN_DIR_CALL(bundleURL, caller, CFArrayRef, out, NULL,
                            CFBundleCopyResourceURLsOfTypeInDirectory(effectiveURL, resourceType, subDirName));
    return pt_sanitize_cfbundle_returned_url_array(out, caller);
}

static CFURLRef pt_CFBundleCopyResourceURLForLocalization(CFBundleRef bundle,
                                                          CFStringRef resourceName,
                                                          CFStringRef resourceType,
                                                          CFStringRef subDirName,
                                                          CFStringRef localizationName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFURLRef, out,
                            CFBundleCopyResourceURLForLocalization(
                                bundle, resourceName, resourceType, subDirName, localizationName));
    if (out == NULL) {
        return pt_copy_virtual_mobileprovision_cfurl_if_applicable(
            bundle, resourceName, resourceType, subDirName, caller);
    }
    return pt_sanitize_cfbundle_returned_url(out, caller);
}

static CFArrayRef pt_CFBundleCopyResourceURLsOfTypeForLocalization(CFBundleRef bundle,
                                                                  CFStringRef resourceType,
                                                                  CFStringRef subDirName,
                                                                  CFStringRef localizationName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFArrayRef, raw,
                            CFBundleCopyResourceURLsOfTypeForLocalization(
                                bundle, resourceType, subDirName, localizationName));
    return pt_sanitize_cfbundle_returned_url_array(raw, caller);
}

static CFURLRef pt_CFBundleCopyAuxiliaryExecutableURL(CFBundleRef bundle, CFStringRef executableName) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFURLRef, raw, CFBundleCopyAuxiliaryExecutableURL(bundle, executableName));
    return pt_sanitize_cfbundle_returned_url(raw, caller);
}

PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopyBuiltInPlugInsURL)
PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopySharedFrameworksURL)
PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopyPrivateFrameworksURL)
PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopySharedSupportURL)
PT_DEFINE_CFBUNDLE_URL_GETTER(CFBundleCopySupportFilesDirectoryURL)

static BOOL pt_cfurl_is_iossupport_path(CFURLRef url) {
    if (url == NULL) {
        return NO;
    }
    UInt8 buf[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, buf, sizeof(buf))) {
        return NO;
    }
    return PT_HAS_PREFIX_LIT((const char *)buf, "/System/iOSSupport/");
}

static CFDictionaryRef pt_CFBundleCopyInfoDictionaryForURL(CFURLRef url) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_IN_DIR_CALL(url, caller, CFDictionaryRef, dict, NULL,
                            CFBundleCopyInfoDictionaryForURL(effectiveURL));
    return pt_sanitize_info_dict_copy(dict, caller);
}

static CFDictionaryRef pt_CFBundleCopyInfoDictionaryInDirectory(CFURLRef bundleURL) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_IN_DIR_CALL(bundleURL, caller, CFDictionaryRef, dict, NULL,
                            CFBundleCopyInfoDictionaryInDirectory(effectiveURL));
    return pt_sanitize_info_dict_copy(dict, caller);
}

static CFDictionaryRef pt_CFBundleGetInfoDictionary(CFBundleRef bundle) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFDictionaryRef, raw, CFBundleGetInfoDictionary(bundle));
    return pt_sanitize_info_dict_cached_get(raw, caller);
}

static CFDictionaryRef pt_CFBundleGetLocalInfoDictionary(CFBundleRef bundle) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFDictionaryRef, raw, CFBundleGetLocalInfoDictionary(bundle));
    return pt_sanitize_info_dict_cached_get(raw, caller);
}

static BOOL pt_lookup_sanitized_cfbundle_info_key(CFDictionaryRef rawDict,
                                                  CFStringRef key,
                                                  const void *caller,
                                                  CFTypeRef *outVal) {
    CFDictionaryRef sanitized = pt_sanitize_info_dict_cached_get(rawDict, caller);
    if (sanitized != NULL && CFDictionaryContainsKey(sanitized, key)) {
        *outVal = CFDictionaryGetValue(sanitized, key);
        return YES;
    }
    if (rawDict != NULL && CFDictionaryContainsKey(rawDict, key)) {
        *outVal = NULL;
        return YES;
    }
    return NO;
}

static CFTypeRef pt_CFBundleGetValueForInfoDictionaryKey(CFBundleRef bundle, CFStringRef key) {
    const void *caller = __builtin_return_address(0);
    if (bundle != NULL && key != NULL && pt_is_app_bypass_caller(caller)) {
        CFTypeRef foundVal = NULL;
        PT_CFBUNDLE_SCOPED_CALL(bundle, CFDictionaryRef, rawLocal, CFBundleGetLocalInfoDictionary(bundle));
        if (pt_lookup_sanitized_cfbundle_info_key(rawLocal, key, caller, &foundVal)) {
            return foundVal;
        }
        PT_CFBUNDLE_SCOPED_CALL(bundle, CFDictionaryRef, rawMain, CFBundleGetInfoDictionary(bundle));
        if (pt_lookup_sanitized_cfbundle_info_key(rawMain, key, caller, &foundVal)) {
            return foundVal;
        }
    }
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFTypeRef, val, CFBundleGetValueForInfoDictionaryKey(bundle, key));
    return val;
}

static CFStringRef pt_CFBundleGetIdentifier(CFBundleRef bundle) {
    const void *caller = __builtin_return_address(0);
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFStringRef, bid, CFBundleGetIdentifier(bundle));
    if (bid != NULL && pt_is_app_bypass_caller(caller) && pt_is_hidden_bundle_identifier(bid)) {
        return NULL;
    }
    return bid;
}

static CFBundleRef pt_CFBundleGetBundleWithIdentifier(CFStringRef bundleID) {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_hidden_bundle_identifier(bundleID)) {
            return NULL;
        }
    }
    pt_enter_internal_scope();
    CFBundleRef b = CFBundleGetBundleWithIdentifier(bundleID);
    pt_leave_internal_scope();
    if (b != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_bundle_is_hidden(b, caller)) {
        return NULL;
    }
    return b;
}

#define PT_RETIRED_ALL_BUNDLES_SLOTS 32
static os_unfair_lock s_all_bundles_lock = OS_UNFAIR_LOCK_INIT;
static CFArrayRef s_cached_all_bundles_raw = NULL;
static CFIndex s_cached_all_bundles_raw_count = -1;
static uint64_t s_cached_all_bundles_gen = 0;
static CFArrayRef s_cached_all_bundles_filtered = NULL;
static CFArrayRef s_retired_all_bundles[PT_RETIRED_ALL_BUNDLES_SLOTS] = {0};
static size_t s_retired_all_bundles_idx = 0;

static CFArrayRef pt_CFBundleGetAllBundles(void) {
    CFArrayRef raw = CFBundleGetAllBundles();
    const void *caller = __builtin_return_address(0);
    if (raw == NULL || !pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return raw;
    }
    CFIndex rawCount = CFArrayGetCount(raw);
    uint64_t gen = pt_hidden_registry_generation();
    os_unfair_lock_lock(&s_all_bundles_lock);
    if (s_cached_all_bundles_filtered != NULL &&
        s_cached_all_bundles_raw == raw &&
        s_cached_all_bundles_raw_count == rawCount &&
        s_cached_all_bundles_gen == gen) {
        CFArrayRef res = s_cached_all_bundles_filtered;
        os_unfair_lock_unlock(&s_all_bundles_lock);
        return res;
    }
    os_unfair_lock_unlock(&s_all_bundles_lock);

    CFMutableArrayRef filtered = CFArrayCreateMutable(kCFAllocatorDefault, rawCount, &kCFTypeArrayCallBacks);
    if (filtered == NULL) {
        return raw;
    }
    for (CFIndex i = 0; i < rawCount; i++) {
        CFBundleRef b = (CFBundleRef)CFArrayGetValueAtIndex(raw, i);
        if (b != NULL && !pt_bundle_is_hidden(b, caller)) {
            CFArrayAppendValue(filtered, b);
        }
    }
    CFArrayRef immutable = CFArrayCreateCopy(kCFAllocatorDefault, filtered);
    CFRelease(filtered);
    if (immutable == NULL) {
        return raw;
    }
    CFArrayRef old_retired = NULL;
    os_unfair_lock_lock(&s_all_bundles_lock);
    if (s_cached_all_bundles_filtered != NULL) {
        old_retired = s_retired_all_bundles[s_retired_all_bundles_idx];
        s_retired_all_bundles[s_retired_all_bundles_idx] = s_cached_all_bundles_filtered;
        s_retired_all_bundles_idx = (s_retired_all_bundles_idx + 1U) % PT_RETIRED_ALL_BUNDLES_SLOTS;
    }
    s_cached_all_bundles_filtered = immutable;
    s_cached_all_bundles_raw = raw;
    s_cached_all_bundles_raw_count = rawCount;
    s_cached_all_bundles_gen = gen;
    os_unfair_lock_unlock(&s_all_bundles_lock);
    if (old_retired != NULL) {
        CFRelease(old_retired);
    }
    return immutable;
}

static void *pt_cfbundle_filter_symbol_ptr(void *orig_ptr, CFStringRef symName) {
    if (orig_ptr == NULL || symName == NULL) {
        return orig_ptr;
    }
    char sbuf[256];
    const char *sstr = NULL;
    if (!pt_cfstr_to_cstr(symName, sbuf, sizeof(sbuf), &sstr) || sstr == NULL) {
        return orig_ptr;
    }
    if (pt_is_hidden_macos_only_dlsym_symbol(sstr)) {
        return NULL;
    }
    void *routed = pt_route_dlsym_symbol_for_app(sstr);
    if (routed == PT_DLSYM_HIDDEN_SENTINEL) {
        return NULL;
    }
    return (routed != NULL) ? routed : orig_ptr;
}

static BOOL pt_cfbundle_is_hidden_dlsym_cfstr(CFStringRef symName) {
    char sbuf[256];
    const char *sstr = NULL;
    return (symName != NULL &&
            pt_cfstr_to_cstr(symName, sbuf, sizeof(sbuf), &sstr) &&
            pt_is_hidden_macos_only_dlsym_symbol(sstr));
}

#define PT_DEFINE_CFBUNDLE_SYM_LOOKUP(fn, argName) \
static void *pt_##fn(CFBundleRef bundle, CFStringRef argName) { \
    const void *caller = __builtin_return_address(0); \
    BOOL app_caller = pt_is_app_bypass_caller(caller); \
    if (app_caller && (pt_bundle_is_hidden(bundle, caller) || pt_cfbundle_is_hidden_dlsym_cfstr(argName))) { \
        return NULL; \
    } \
    void *ptr = fn(bundle, argName); \
    if (app_caller && ptr != NULL) { \
        return pt_cfbundle_filter_symbol_ptr(ptr, argName); \
    } \
    return ptr; \
}

#define PT_DEFINE_CFBUNDLE_SYM_LOOKUP_MULTI(fn, namesArg, tblArg) \
static void pt_##fn(CFBundleRef bundle, CFArrayRef namesArg, void *tblArg[]) { \
    const void *caller = __builtin_return_address(0); \
    BOOL app_caller = pt_is_app_bypass_caller(caller); \
    CFIndex count = ((namesArg) != NULL) ? CFArrayGetCount(namesArg) : 0; \
    if (app_caller && pt_bundle_is_hidden(bundle, caller)) { \
        if ((tblArg) != NULL && count > 0) { \
            memset((tblArg), 0, (size_t)count * sizeof(void *)); \
        } \
        return; \
    } \
    fn(bundle, namesArg, tblArg); \
    if (app_caller && (tblArg) != NULL && (namesArg) != NULL && count > 0) { \
        for (CFIndex i = 0; i < count; i++) { \
            CFTypeRef item = CFArrayGetValueAtIndex((namesArg), i); \
            if (item != NULL && CFGetTypeID(item) == CFStringGetTypeID()) { \
                (tblArg)[i] = pt_cfbundle_filter_symbol_ptr((tblArg)[i], (CFStringRef)item); \
            } \
        } \
    } \
}

PT_DEFINE_CFBUNDLE_SYM_LOOKUP(CFBundleGetFunctionPointerForName, functionName)
PT_DEFINE_CFBUNDLE_SYM_LOOKUP_MULTI(CFBundleGetFunctionPointersForNames, functionNames, ftbl)
PT_DEFINE_CFBUNDLE_SYM_LOOKUP(CFBundleGetDataPointerForName, symbolName)
PT_DEFINE_CFBUNDLE_SYM_LOOKUP_MULTI(CFBundleGetDataPointersForNames, symbolNames, stbl)

static BOOL pt_hide_x86_arch_pred(CFTypeRef item, const void *ctx) {
    (void)ctx;
    if (item != NULL && CFGetTypeID(item) == CFNumberGetTypeID()) {
        SInt32 arch = 0;
        if (CFNumberGetValue((CFNumberRef)item, kCFNumberSInt32Type, &arch) &&
            (arch == 0x01000007 || arch == 0x00000007)) {
            return YES;
        }
    }
    return NO;
}

static CFArrayRef pt_filter_executable_architectures_array(CFArrayRef CF_CONSUMED archs) CF_RETURNS_RETAINED {
    CFIndex origCount = (archs != NULL) ? CFArrayGetCount(archs) : 0;
    CFArrayRef filtered = pt_filter_cfarray_lazy(kCFAllocatorDefault, archs, pt_hide_x86_arch_pred, NULL);
    if (origCount > 0 && filtered != NULL && CFArrayGetCount(filtered) == 0) {
        CFRelease(filtered);
        int32_t arm64 = 0x0100000c;
        CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &arm64);
        if (num != NULL) {
            const void *vals[1] = { num };
            CFArrayRef fallback = CFArrayCreate(kCFAllocatorDefault, vals, 1, &kCFTypeArrayCallBacks);
            CFRelease(num);
            return fallback;
        }
        return NULL;
    }
    return filtered;
}

static CFArrayRef pt_CFBundleCopyExecutableArchitectures(CFBundleRef bundle) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL app_caller = pt_is_app_bypass_caller(caller);
    if (app_caller && pt_bundle_is_hidden(bundle, caller)) {
        return NULL;
    }
    PT_CFBUNDLE_SCOPED_CALL(bundle, CFArrayRef, archs, CFBundleCopyExecutableArchitectures(bundle));
    if (app_caller && archs != NULL) {
        return pt_filter_executable_architectures_array(archs);
    }
    return archs;
}

static CFArrayRef pt_CFBundleCopyExecutableArchitecturesForURL(CFURLRef url) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL app_caller = pt_is_app_bypass_caller(caller);
    PT_CFBUNDLE_IN_DIR_CALL(url, caller, CFArrayRef, archs, NULL,
                            CFBundleCopyExecutableArchitecturesForURL(effectiveURL));
    if (app_caller && archs != NULL) {
        return pt_filter_executable_architectures_array(archs);
    }
    return archs;
}

static BOOL pt_hide_cfbundle_item_pred(CFTypeRef item, const void *ctx) {
    CFBundleRef b = (CFBundleRef)item;
    return (b != NULL && pt_bundle_is_hidden(b, ctx));
}

static CFArrayRef pt_CFBundleCreateBundlesFromDirectory(CFAllocatorRef allocator,
                                                       CFURLRef directoryURL,
                                                       CFStringRef bundleType) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL app_caller = pt_is_app_bypass_caller(caller);
    BOOL blocked = NO;
    CFURLRef resolved = pt_resolve_cfbundle_input_url(directoryURL, caller, &blocked);
    if (blocked) {
        if (resolved != NULL) {
            CFRelease(resolved);
        }
        return CFArrayCreate(allocator, NULL, 0, &kCFTypeArrayCallBacks);
    }
    CFArrayRef arr = CFBundleCreateBundlesFromDirectory(allocator, resolved != NULL ? resolved : directoryURL, bundleType);
    if (resolved != NULL) {
        CFRelease(resolved);
    }
    if (!app_caller || arr == NULL) {
        return arr;
    }
    return pt_filter_cfarray_lazy(allocator, arr, pt_hide_cfbundle_item_pred, caller);
}


static void *pt_dlsym_resolve_environ(void) {
    return (void *)pt_get_app_shadow_environ_ptr();
}

PT_DLSYM_DYNAMIC("environ", pt_dlsym_resolve_environ)
PT_INTERPOSE(pt_getenv, getenv)
PT_INTERPOSE(pt_NSGetEnviron, _NSGetEnviron)
PT_INTERPOSE(pt_NSGetArgv, _NSGetArgv)
PT_INTERPOSE(pt_NSGetArgc, _NSGetArgc)
PT_INTERPOSE(pt_NSGetProgname, _NSGetProgname)
PT_INTERPOSE(pt_getprogname, getprogname)
PT_INTERPOSE(pt_CFCopyHomeDirectoryURL, CFCopyHomeDirectoryURL)
PT_INTERPOSE(pt_CFCopyHomeDirectoryURLForUser, CFCopyHomeDirectoryURLForUser)
PT_INTERPOSE(pt_CFCopyUserName, CFCopyUserName)
PT_INTERPOSE(pt_NSHomeDirectory, NSHomeDirectory)
PT_INTERPOSE(pt_NSHomeDirectoryForUser, NSHomeDirectoryForUser)
PT_INTERPOSE(pt_NSTemporaryDirectory, NSTemporaryDirectory)
PT_INTERPOSE(pt_NSSearchPathForDirectoriesInDomains, NSSearchPathForDirectoriesInDomains)
PT_INTERPOSE(pt_CFBundleCreate, CFBundleCreate)
PT_INTERPOSE(pt_CFBundleCopyBundleURL, CFBundleCopyBundleURL)
PT_INTERPOSE(pt_CFBundleCopyResourcesDirectoryURL, CFBundleCopyResourcesDirectoryURL)
PT_INTERPOSE(pt_CFBundleCopyExecutableURL, CFBundleCopyExecutableURL)
PT_INTERPOSE(pt_CFBundleCopyResourceURL, CFBundleCopyResourceURL)
PT_INTERPOSE(pt_CFBundleCopyResourceURLsOfType, CFBundleCopyResourceURLsOfType)
PT_INTERPOSE(pt_CFBundleCopyResourceURLInDirectory, CFBundleCopyResourceURLInDirectory)
PT_INTERPOSE(pt_CFBundleCopyResourceURLsOfTypeInDirectory, CFBundleCopyResourceURLsOfTypeInDirectory)
PT_INTERPOSE(pt_CFBundleCopyResourceURLForLocalization, CFBundleCopyResourceURLForLocalization)
PT_INTERPOSE(pt_CFBundleCopyResourceURLsOfTypeForLocalization, CFBundleCopyResourceURLsOfTypeForLocalization)
PT_INTERPOSE(pt_CFBundleCopyAuxiliaryExecutableURL, CFBundleCopyAuxiliaryExecutableURL)
PT_INTERPOSE(pt_CFBundleCopyBuiltInPlugInsURL, CFBundleCopyBuiltInPlugInsURL)
PT_INTERPOSE(pt_CFBundleCopySharedFrameworksURL, CFBundleCopySharedFrameworksURL)
PT_INTERPOSE(pt_CFBundleCopyPrivateFrameworksURL, CFBundleCopyPrivateFrameworksURL)
PT_INTERPOSE(pt_CFBundleCopySharedSupportURL, CFBundleCopySharedSupportURL)
PT_INTERPOSE(pt_CFBundleCopySupportFilesDirectoryURL, CFBundleCopySupportFilesDirectoryURL)
PT_INTERPOSE(pt_CFBundleCopyInfoDictionaryForURL, CFBundleCopyInfoDictionaryForURL)
PT_INTERPOSE(pt_CFBundleCopyInfoDictionaryInDirectory, CFBundleCopyInfoDictionaryInDirectory)
PT_INTERPOSE(pt_CFBundleGetInfoDictionary, CFBundleGetInfoDictionary)
PT_INTERPOSE(pt_CFBundleGetLocalInfoDictionary, CFBundleGetLocalInfoDictionary)
PT_INTERPOSE(pt_CFBundleGetValueForInfoDictionaryKey, CFBundleGetValueForInfoDictionaryKey)
PT_INTERPOSE(pt_CFBundleGetIdentifier, CFBundleGetIdentifier)
PT_INTERPOSE(pt_CFBundleGetBundleWithIdentifier, CFBundleGetBundleWithIdentifier)
PT_INTERPOSE(pt_CFBundleGetAllBundles, CFBundleGetAllBundles)
PT_INTERPOSE(pt_CFPreferencesCopyAppValue, CFPreferencesCopyAppValue)
PT_INTERPOSE(pt_CFPreferencesCopyMultiple, CFPreferencesCopyMultiple)
PT_INTERPOSE(pt_CFPreferencesCopyValue, CFPreferencesCopyValue)
PT_INTERPOSE(pt_CFPreferencesCopyKeyList, CFPreferencesCopyKeyList)
PT_INTERPOSE(pt_CFPreferencesGetAppBooleanValue, CFPreferencesGetAppBooleanValue)
PT_INTERPOSE(pt_CFPreferencesGetAppIntegerValue, CFPreferencesGetAppIntegerValue)
PT_INTERPOSE(pt_CFPreferencesAppValueIsForced, CFPreferencesAppValueIsForced)
PT_INTERPOSE(pt_CFPreferencesSetValue, CFPreferencesSetValue)
PT_INTERPOSE(pt_CFPreferencesSetAppValue, CFPreferencesSetAppValue)
PT_INTERPOSE(pt_CFPreferencesSetMultiple, CFPreferencesSetMultiple)
PT_INTERPOSE(pt_CFPreferencesAppSynchronize, CFPreferencesAppSynchronize)
PT_INTERPOSE(pt_CFPreferencesSynchronize, CFPreferencesSynchronize)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_CFPreferencesCopyApplicationList, CFPreferencesCopyApplicationList)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_CFBundleGetFunctionPointerForName, CFBundleGetFunctionPointerForName)
PT_INTERPOSE(pt_CFBundleGetFunctionPointersForNames, CFBundleGetFunctionPointersForNames)
PT_INTERPOSE(pt_CFBundleGetDataPointerForName, CFBundleGetDataPointerForName)
PT_INTERPOSE(pt_CFBundleGetDataPointersForNames, CFBundleGetDataPointersForNames)
PT_INTERPOSE(pt_CFBundleCopyExecutableArchitectures, CFBundleCopyExecutableArchitectures)
PT_INTERPOSE(pt_CFBundleCopyExecutableArchitecturesForURL, CFBundleCopyExecutableArchitecturesForURL)
PT_INTERPOSE(pt_CFBundleCreateBundlesFromDirectory, CFBundleCreateBundlesFromDirectory)
