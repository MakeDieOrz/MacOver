//
//  PTFSOpenStat.m
//  PlayTools
//

#import "PTFSInternal.h"
#import "PTSystemSpooferInternal.h"
#import "PTDyldInternal.h"
#import "PTNetworkInternal.h"
#include <sys/socket.h>
#include <sys/un.h>

typedef uint64_t pt_guardid_t;
extern int guarded_open_np(const char *path, const pt_guardid_t *guard, u_int guardflags, int flags, ...);
extern int guarded_open_dprotected_np(const char *path, const pt_guardid_t *guard, u_int guardflags, int flags, int dpclass, int dpflags, ...);
extern int pt_orig_guarded_close_np(int fd, const void *guard)
    __asm__("_guarded_close_np") __attribute__((weak_import));

typedef enum {
    PT_OPENED_FD_ALLOW = 0,
    PT_OPENED_FD_HIDE = 1,
    PT_OPENED_FD_REPLACE = 2,
} pt_opened_fd_action_t;

static pt_opened_fd_action_t pt_fs_classify_opened_fd_path(int fd,
                                                           int oflag,
                                                           BOOL allow_internal_redirect,
                                                           const void *caller,
                                                           char *out_repl_path,
                                                           size_t out_repl_size) {
    if (fd < 0 || !pt_is_bypass_enabled() || pt_is_in_internal_scope() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return PT_OPENED_FD_ALLOW;
    }
    int saved_errno = errno;
    char opened_path[PATH_MAX];
    opened_path[0] = '\0';
    int gprc = fcntl(fd, F_GETPATH, opened_path);
    errno = saved_errno;
    if (gprc == -1 || opened_path[0] != '/') {
        return PT_OPENED_FD_ALLOW;
    }
    if (pt_is_synth_system_version_path(opened_path) ||
        pt_is_synth_info_plist_path(opened_path) ||
        pt_is_synth_code_resources_path(opened_path) ||
        pt_is_active_app_backup_file_path(opened_path) ||
        strcasecmp(opened_path, "/System/Library/CoreServices/iOSSystemVersion.plist") == 0) {
        return PT_OPENED_FD_ALLOW;
    }
    if (allow_internal_redirect &&
        pt_open_flags_are_readonly(oflag) &&
        pt_is_internal_redirect_path(opened_path)) {
        return PT_OPENED_FD_ALLOW;
    }
    int is_sys = 0;
    if (pt_is_hidden_normalized_path_cached_caller(opened_path, caller, &is_sys)) {
        return PT_OPENED_FD_HIDE;
    }
    const char *stripped = opened_path;
    if (strncasecmp(stripped, "/System/Volumes/Data/", 21) == 0) {
        stripped += 20;
    }
    if (pt_open_flags_are_readonly(oflag) &&
        strcasecmp(stripped, "/System/Library/CoreServices/SystemVersion.plist") == 0) {
        char vbuf[PATH_MAX];
        const char *vpath = NULL;
        (void)pt_prepare_fs_path_mode("/System/Library/CoreServices/SystemVersion.plist",
                                      caller,
                                      vbuf,
                                      sizeof(vbuf),
                                      &vpath,
                                      YES);
        if (vpath != NULL && strcasecmp(vpath, opened_path) != 0 &&
            out_repl_path != NULL && out_repl_size > 0 &&
            strlcpy(out_repl_path, vpath, out_repl_size) < out_repl_size) {
            return PT_OPENED_FD_REPLACE;
        }
    }
    return PT_OPENED_FD_ALLOW;
}

static void pt_close_verified_fd(int fd, const void *guard) {
    if (guard != NULL) {
        if (&pt_orig_guarded_close_np != NULL) {
            (void)pt_orig_guarded_close_np(fd, guard);
        } else {
            (void)pt_orig_syscall(442, (uintptr_t)fd, (uintptr_t)guard, 0, 0, 0, 0, 0, 0);
        }
    } else {
        close(fd);
    }
}

static int pt_fs_verify_opened_fd_path_guarded_ex(int fd,
                                                  int oflag,
                                                  const void *guard,
                                                  u_int guardflags,
                                                  BOOL allow_internal_redirect,
                                                  const void *caller) {
    if (fd < 0) {
        return fd;
    }
    int saved_errno = errno;
    char repl_path[PATH_MAX];
    pt_opened_fd_action_t action = pt_fs_classify_opened_fd_path(
        fd, oflag, allow_internal_redirect, caller, repl_path, sizeof(repl_path));
    if (action == PT_OPENED_FD_HIDE) {
        pt_close_verified_fd(fd, guard);
        errno = ENOENT;
        return -1;
    }
    if (action == PT_OPENED_FD_REPLACE) {
        int ro_flags = O_RDONLY | (oflag & (O_CLOEXEC | O_NONBLOCK));
        pt_enter_internal_scope();
        int repl_fd = (guard != NULL)
            ? guarded_open_np(repl_path, (const pt_guardid_t *)guard, guardflags, ro_flags)
            : open(repl_path, ro_flags);
        pt_leave_internal_scope();
        pt_close_verified_fd(fd, guard);
        if (repl_fd < 0) {
            errno = ENOENT;
            return -1;
        }
        errno = saved_errno;
        return repl_fd;
    }
    return fd;
}

static int pt_fs_verify_opened_fd_path_guarded(int fd,
                                               int oflag,
                                               const void *guard,
                                               u_int guardflags,
                                               const void *caller) {
    return pt_fs_verify_opened_fd_path_guarded_ex(fd, oflag, guard, guardflags, NO, caller);
}

static int pt_fs_verify_opened_fd_path(int fd, int oflag, const void *caller) {
    return pt_fs_verify_opened_fd_path_guarded_ex(fd, oflag, NULL, 0, NO, caller);
}

static int pt_fs_verify_opened_fd_path_ex(int fd, int oflag, BOOL allow_internal_redirect, const void *caller) {
    return pt_fs_verify_opened_fd_path_guarded_ex(fd, oflag, NULL, 0, allow_internal_redirect, caller);
}

extern int pt_orig_open_nocancel(const char *, int, ...) __asm("_open$NOCANCEL");
extern int pt_orig_openat_nocancel(int, const char *, int, ...) __asm("_openat$NOCANCEL");
extern int pt_orig_creat_nocancel(const char *, mode_t) __asm("_creat$NOCANCEL");
static void pt_record_fd_dpclass(int fd, int dpclass);

static inline BOOL pt_fs_open_disp_ok(pt_fs_path_disposition_t disp, const char *resolved, int oflag) {
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return NO;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = (oflag & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC)) ? EACCES : EPERM;
        return NO;
    }
    if (resolved == NULL) {
        errno = EFAULT;
        return NO;
    }
    return YES;
}

static int pt_fs_raw_open(BOOL is_at, int dirfd, const char *path, int oflag, mode_t mode, BOOL nocancel) {
    if (is_at) {
        if (nocancel) {
            return (oflag & O_CREAT)
                ? pt_orig_openat_nocancel(dirfd, path, oflag, (int)mode)
                : pt_orig_openat_nocancel(dirfd, path, oflag);
        }
        return (oflag & O_CREAT)
            ? openat(dirfd, path, oflag, (int)mode)
            : openat(dirfd, path, oflag);
    }
    if (nocancel) {
        return (oflag & O_CREAT)
            ? pt_orig_open_nocancel(path, oflag, (int)mode)
            : pt_orig_open_nocancel(path, oflag);
    }
    return (oflag & O_CREAT)
        ? open(path, oflag, (int)mode)
        : open(path, oflag);
}

static int pt_fs_open_common(BOOL is_at,
                             int dirfd,
                             const char *path,
                             int oflag,
                             mode_t mode,
                             BOOL nocancel,
                             const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    BOOL readonly = pt_open_flags_are_readonly(oflag);
    BOOL allow_fast = ((oflag & O_SYMLINK) == 0 && (oflag & (O_CREAT | O_EXCL)) != (O_CREAT | O_EXCL));
    BOOL parent_safe = NO;
    int target_fd = is_at ? dirfd : AT_FDCWD;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_mode_ex(
        target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, readonly, !allow_fast, allow_fast ? &parent_safe : NULL);
    if (disp == PT_FS_PATH_HIDDEN) {
        if (!is_at && !nocancel) {
            PT_DEBUG_TRACE("fs", "hid open path=%s", path != NULL ? path : "<null>");
        } else {
            pt_shield_hit(PT_SHIELD_FS_JAILBREAK_HOST_BLOCKED);
        }
    } else if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        if (!is_at && !nocancel) {
            PT_DEBUG_TRACE("fs", "virtual-ancestor open path=%s", path != NULL ? path : "<null>");
        } else {
            pt_shield_hit(PT_SHIELD_FS_JAILBREAK_HOST_BLOCKED);
        }
    }
    if (!pt_fs_open_disp_ok(disp, resolved, oflag)) {
        return -1;
    }
    if (parent_safe) {
        int fast_flags = oflag | O_NOFOLLOW;
        int fast_ret = pt_fs_raw_open(is_at, dirfd, resolved, fast_flags, mode, nocancel);
        if (fast_ret >= 0) {
            return fast_ret;
        }
        if (errno != ELOOP && !(errno == ENOTDIR && (oflag & O_DIRECTORY) != 0)) {
            return -1;
        }
        disp = pt_prepare_fs_path_at_mode_ex(
            target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, readonly, YES, NULL);
        if (!pt_fs_open_disp_ok(disp, resolved, oflag)) {
            return -1;
        }
    }
    if (!is_at && path != NULL && resolved != path) {
        if (nocancel) {
            pt_shield_hit(PT_SHIELD_FS_CONTAINER_REDIRECT);
        } else {
            PT_DEBUG_TRACE("fs", "redirected open %s -> %s", path, resolved);
        }
    }
    int ret = pt_fs_raw_open(is_at, dirfd, resolved, oflag, mode, nocancel);
    BOOL is_internal_redirect = (resolved == vbuf && readonly && pt_is_internal_redirect_path(resolved));
    return pt_fs_verify_opened_fd_path_ex(ret, oflag, is_internal_redirect, caller);
}

__attribute__((visibility("hidden")))
int pt_fs_open_with_caller(const char *filename, int oflag, mode_t mode, const void *caller) {
    return pt_fs_open_common(NO, AT_FDCWD, filename, oflag, mode, NO, caller);
}

static int pt_open(char const* restrict filename, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_open_with_caller(filename, oflag, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_openat_with_caller(int fd, const char *path, int oflag, mode_t mode, const void *caller) {
    return pt_fs_open_common(YES, fd, path, oflag, mode, NO, caller);
}

static int pt_openat(int fd, const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_openat_with_caller(fd, path, oflag, mode, __builtin_return_address(0));
}

static int pt_open_nocancel(char const* restrict filename, int oflag, ...) {
    mode_t mod = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mod = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_open_common(NO, AT_FDCWD, filename, oflag, mod, YES, __builtin_return_address(0));
}

static int pt_openat_nocancel(int fd, const char *path, int oflag, ...) {
    mode_t mod = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mod = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_open_common(YES, fd, path, oflag, mod, YES, __builtin_return_address(0));
}

static int pt_fs_creat_common(const char *path, mode_t mode, BOOL nocancel, const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path(path, caller, vbuf, sizeof(vbuf), &resolved);
    if (!pt_fs_open_disp_ok(disp, resolved, O_WRONLY | O_CREAT | O_TRUNC)) {
        return -1;
    }
    int ret = nocancel ? pt_orig_creat_nocancel(resolved, mode) : creat(resolved, mode);
    return pt_fs_verify_opened_fd_path(ret, O_WRONLY | O_CREAT | O_TRUNC, caller);
}

static int pt_creat(const char *path, mode_t mode) {
    return pt_fs_creat_common(path, mode, NO, __builtin_return_address(0));
}

static int pt_creat_nocancel(const char *path, mode_t mode) {
    return pt_fs_creat_common(path, mode, YES, __builtin_return_address(0));
}

static BOOL pt_fs_prepare_open_simple(BOOL is_at,
                                      int dirfd,
                                      const char *path,
                                      int flags,
                                      const void *caller,
                                      char *vbuf,
                                      size_t vbuf_size,
                                      const char **out_resolved) {
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_mode(
        is_at ? dirfd : AT_FDCWD, path, caller, vbuf, vbuf_size, out_resolved, pt_open_flags_are_readonly(flags));
    return pt_fs_open_disp_ok(disp, *out_resolved, flags);
}

static void pt_fs_maybe_record_dpclass(int fd, int dpclass, const void *caller) {
    if (fd >= 0 && dpclass >= 1 && dpclass <= 7 &&
        pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        pt_record_fd_dpclass(fd, dpclass);
    }
}

static int pt_fs_open_dprotected_common(BOOL is_at,
                                        int dirfd,
                                        const char *path,
                                        int flags,
                                        int dpclass,
                                        int dpflags,
                                        mode_t mode,
                                        const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    if (!pt_fs_prepare_open_simple(is_at, dirfd, path, flags, caller, vbuf, sizeof(vbuf), &resolved)) {
        return -1;
    }
    int ret;
    if (is_at) {
        ret = (flags & O_CREAT)
            ? openat_dprotected_np(dirfd, resolved, flags, dpclass, dpflags, (int)mode)
            : openat_dprotected_np(dirfd, resolved, flags, dpclass, dpflags);
    } else {
        ret = (flags & O_CREAT)
            ? open_dprotected_np(resolved, flags, dpclass, dpflags, (int)mode)
            : open_dprotected_np(resolved, flags, dpclass, dpflags);
    }
    if (ret == -1 &&
        (errno == ENOTSUP || errno == EOPNOTSUPP || ((errno == EINVAL || errno == EPERM) && dpclass == 7)) &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        if (is_at) {
            ret = (flags & O_CREAT)
                ? openat(dirfd, resolved, flags, mode)
                : openat(dirfd, resolved, flags);
        } else {
            ret = (flags & O_CREAT)
                ? open(resolved, flags, mode)
                : open(resolved, flags);
        }
    }
    ret = pt_fs_verify_opened_fd_path(ret, flags, caller);
    pt_fs_maybe_record_dpclass(ret, dpclass, caller);
    return ret;
}

__attribute__((visibility("hidden")))
int pt_fs_open_dprotected_np_with_caller(const char *path,
                                         int flags,
                                         int dpclass,
                                         int dpflags,
                                         mode_t mode,
                                         const void *caller) {
    return pt_fs_open_dprotected_common(NO, AT_FDCWD, path, flags, dpclass, dpflags, mode, caller);
}

static int pt_open_dprotected_np(const char *path, int flags, int dpclass, int dpflags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, dpflags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_open_dprotected_np_with_caller(path, flags, dpclass, dpflags, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_openat_dprotected_np_with_caller(int fd,
                                           const char *path,
                                           int flags,
                                           int dpclass,
                                           int dpflags,
                                           mode_t mode,
                                           const void *caller) {
    return pt_fs_open_dprotected_common(YES, fd, path, flags, dpclass, dpflags, mode, caller);
}

static int pt_openat_dprotected_np(int fd, const char *path, int flags, int dpclass, int dpflags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, dpflags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_openat_dprotected_np_with_caller(fd, path, flags, dpclass, dpflags, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_guarded_open_np_with_caller(const char *path,
                                      const void *guard,
                                      u_int guardflags,
                                      int flags,
                                      mode_t mode,
                                      const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    if (!pt_fs_prepare_open_simple(NO, AT_FDCWD, path, flags, caller, vbuf, sizeof(vbuf), &resolved)) {
        return -1;
    }
    int ret = (flags & O_CREAT)
        ? guarded_open_np(resolved, (const pt_guardid_t *)guard, guardflags, flags, mode)
        : guarded_open_np(resolved, (const pt_guardid_t *)guard, guardflags, flags);
    return pt_fs_verify_opened_fd_path_guarded(ret, flags, guard, guardflags, caller);
}

static int pt_guarded_open_np(const char *path, const pt_guardid_t *guard, u_int guardflags, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_guarded_open_np_with_caller(path, guard, guardflags, flags, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_guarded_open_dprotected_np_with_caller(const char *path,
                                                 const void *guard,
                                                 u_int guardflags,
                                                 int flags,
                                                 int dpclass,
                                                 int dpflags,
                                                 mode_t mode,
                                                 const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    if (!pt_fs_prepare_open_simple(NO, AT_FDCWD, path, flags, caller, vbuf, sizeof(vbuf), &resolved)) {
        return -1;
    }
    int ret = (flags & O_CREAT)
        ? guarded_open_dprotected_np(resolved, (const pt_guardid_t *)guard, guardflags, flags, dpclass, dpflags, (int)mode)
        : guarded_open_dprotected_np(resolved, (const pt_guardid_t *)guard, guardflags, flags, dpclass, dpflags);
    if (ret == -1 &&
        (errno == ENOTSUP || errno == EOPNOTSUPP || ((errno == EINVAL || errno == EPERM) && dpclass == 7)) &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        ret = (flags & O_CREAT)
            ? guarded_open_np(resolved, (const pt_guardid_t *)guard, guardflags, flags, mode)
            : guarded_open_np(resolved, (const pt_guardid_t *)guard, guardflags, flags);
    }
    ret = pt_fs_verify_opened_fd_path_guarded(ret, flags, guard, guardflags, caller);
    pt_fs_maybe_record_dpclass(ret, dpclass, caller);
    return ret;
}

static int pt_guarded_open_dprotected_np(const char *path, const pt_guardid_t *guard, u_int guardflags, int flags, int dpclass, int dpflags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, dpflags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return pt_fs_guarded_open_dprotected_np_with_caller(path, guard, guardflags, flags, dpclass, dpflags, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_open_extended_with_caller(const char *path,
                                    int flags,
                                    uid_t uid,
                                    gid_t gid,
                                    mode_t mode,
                                    void *xsecurity,
                                    const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    if (!pt_fs_prepare_open_simple(NO, AT_FDCWD, path, flags, caller, vbuf, sizeof(vbuf), &resolved)) {
        return -1;
    }
    int ret = (int)pt_orig_syscall(277,
                                    (uintptr_t)resolved,
                                    (uintptr_t)flags,
                                    (uintptr_t)uid,
                                    (uintptr_t)gid,
                                    (uintptr_t)mode,
                                    (uintptr_t)xsecurity,
                                    0,
                                    0);
    return pt_fs_verify_opened_fd_path(ret, flags, caller);
}

extern FILE *pt_orig_fopen_darwin_extsn(const char *, const char *) __asm("_fopen$DARWIN_EXTSN");

static FILE *pt_fs_verify_opened_file_stream(FILE *fp,
                                             const char *mode,
                                             BOOL use_darwin_extsn,
                                             BOOL is_freopen,
                                             BOOL allow_internal_redirect,
                                             const void *caller) {
    if (fp == NULL) {
        return NULL;
    }
    int fd = fileno(fp);
    if (fd < 0) {
        return fp;
    }
    int saved_errno = errno;
    int oflag = pt_fopen_mode_is_readonly(mode) ? O_RDONLY : O_RDWR;
    char repl_path[PATH_MAX];
    pt_opened_fd_action_t action = pt_fs_classify_opened_fd_path(
        fd, oflag, allow_internal_redirect, caller, repl_path, sizeof(repl_path));
    if (action == PT_OPENED_FD_HIDE) {
        pt_enter_internal_scope();
        fclose(fp);
        pt_leave_internal_scope();
        errno = ENOENT;
        return NULL;
    }
    if (action == PT_OPENED_FD_REPLACE) {
        pt_enter_internal_scope();
        FILE *repl_fp = NULL;
        if (is_freopen) {
            repl_fp = freopen(repl_path, mode, fp);
        } else {
            fclose(fp);
            repl_fp = use_darwin_extsn
                ? pt_orig_fopen_darwin_extsn(repl_path, mode)
                : fopen(repl_path, mode);
        }
        pt_leave_internal_scope();
        if (repl_fp == NULL) {
            errno = ENOENT;
            return NULL;
        }
        errno = saved_errno;
        return repl_fp;
    }
    return fp;
}

static BOOL pt_fopen_mode_to_oflags(const char *mode, int *out_oflag) {
    if (mode == NULL || out_oflag == NULL) {
        return NO;
    }
    int acc = 0;
    int extra = 0;
    switch (mode[0]) {
        case 'r':
            acc = O_RDONLY;
            break;
        case 'w':
            acc = O_WRONLY;
            extra = O_CREAT | O_TRUNC;
            break;
        case 'a':
            acc = O_WRONLY;
            extra = O_CREAT | O_APPEND;
            break;
        default:
            return NO;
    }
    BOOL saw_b = NO;
    BOOL saw_plus = NO;
    for (size_t i = 1; mode[i] != '\0'; i++) {
        if (mode[i] == 'b' && !saw_b) {
            saw_b = YES;
        } else if (mode[i] == '+' && !saw_plus) {
            saw_plus = YES;
            acc = O_RDWR;
        } else {
            return NO;
        }
    }
    *out_oflag = acc | extra;
    return YES;
}

static FILE *pt_fopen_common(const char *filename, const char *mode, BOOL use_darwin_extsn, const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    BOOL readonly = pt_fopen_mode_is_readonly(mode);
    int fast_oflag = 0;
    BOOL allow_fast = pt_fopen_mode_to_oflags(mode, &fast_oflag) &&
                      ((fast_oflag & (O_CREAT | O_EXCL)) != (O_CREAT | O_EXCL));
    BOOL parent_safe = NO;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_mode_ex(
        filename, caller, vbuf, sizeof(vbuf), &resolved, readonly, !allow_fast, allow_fast ? &parent_safe : NULL);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return NULL;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = EPERM;
        return NULL;
    }
    if (resolved == NULL) {
        errno = EFAULT;
        return NULL;
    }
    if (parent_safe && allow_fast && !(resolved == vbuf && pt_is_internal_redirect_path(resolved))) {
        int ffd = open(resolved, fast_oflag | O_NOFOLLOW, 0666);
        if (ffd >= 0) {
            pt_enter_internal_scope();
            FILE *ffp = fdopen(ffd, mode);
            pt_leave_internal_scope();
            if (ffp == NULL) {
                int saved = errno;
                close(ffd);
                errno = saved;
            }
            return ffp;
        }
        if (errno != ELOOP) {
            return NULL;
        }
        disp = pt_prepare_fs_path_mode_ex(
            filename, caller, vbuf, sizeof(vbuf), &resolved, readonly, YES, NULL);
        if (disp == PT_FS_PATH_HIDDEN) {
            errno = ENOENT;
            return NULL;
        }
        if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            errno = EPERM;
            return NULL;
        }
        if (resolved == NULL) {
            errno = EFAULT;
            return NULL;
        }
    }
    pt_enter_internal_scope();
    FILE *fp = use_darwin_extsn ? pt_orig_fopen_darwin_extsn(resolved, mode) : fopen(resolved, mode);
    pt_leave_internal_scope();
    BOOL is_redirect = (resolved == vbuf && readonly && pt_is_internal_redirect_path(resolved));
    return pt_fs_verify_opened_file_stream(fp, mode, use_darwin_extsn, NO, is_redirect, caller);
}

static FILE *pt_fopen(const char *filename, const char *mode) {
    return pt_fopen_common(filename, mode, NO, __builtin_return_address(0));
}

static FILE *pt_fopen_darwin_extsn(const char *filename, const char *mode) {
    return pt_fopen_common(filename, mode, YES, __builtin_return_address(0));
}

static FILE *pt_freopen(const char *filename, const char *mode, FILE *stream) {
    const void *caller = __builtin_return_address(0);
    char vbuf[PATH_MAX];
    BOOL is_redirect = NO;
    BOOL readonly = pt_fopen_mode_is_readonly(mode);
    if (filename != NULL) {
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_mode(filename,
                                                                caller,
                                                                vbuf,
                                                                sizeof(vbuf),
                                                                &filename,
                                                                readonly);
        if (disp == PT_FS_PATH_HIDDEN || disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            int err = (disp == PT_FS_PATH_HIDDEN) ? ENOENT : EPERM;
            if (stream != NULL) {
                pt_enter_internal_scope();
                (void)fclose(stream);
                pt_leave_internal_scope();
            }
            errno = err;
            return NULL;
        }
        is_redirect = (filename == vbuf && readonly && pt_is_internal_redirect_path(filename));
    }
    FILE *fp = NULL;
    if (is_redirect) {
        pt_enter_internal_scope();
        fp = freopen(filename, mode, stream);
        pt_leave_internal_scope();
    } else {
        fp = freopen(filename, mode, stream);
    }
    return pt_fs_verify_opened_file_stream(fp, mode, NO, YES, is_redirect, caller);
}

static int pt_fs_stat_common(BOOL is_at,
                             int dirfd,
                             const char *path,
                             struct stat *buf,
                             BOOL follow_symlinks,
                             int at_flag,
                             const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    BOOL allow_fast = (buf != NULL && pt_is_valid_user_pointer(buf));
    BOOL parent_safe = NO;
    int is_sys_caller = -1;
    int target_fd = is_at ? dirfd : AT_FDCWD;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_cached_caller_ex(
        target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_caller,
        YES, !allow_fast, allow_fast ? &parent_safe : NULL);
    if (disp == PT_FS_PATH_HIDDEN) {
        if (!is_at) {
            PT_DEBUG_TRACE("fs", "hid %s path=%s", follow_symlinks ? "stat" : "lstat", path != NULL ? path : "<null>");
        }
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        if (!is_at) {
            PT_DEBUG_TRACE("fs", "virtual-ancestor %s path=%s", follow_symlinks ? "stat" : "lstat", path != NULL ? path : "<null>");
        }
        return pt_stat_virtual_ancestor(resolved, buf, caller);
    }
    if (resolved == NULL) {
        errno = EFAULT;
        return -1;
    }
    if (parent_safe && buf != NULL) {
        struct stat tmp_st;
        int lret = is_at
            ? fstatat(dirfd, resolved, &tmp_st, at_flag | AT_SYMLINK_NOFOLLOW)
            : lstat(resolved, &tmp_st);
        if (lret < 0) {
            return -1;
        }
        if (!S_ISLNK(tmp_st.st_mode)) {
            *buf = tmp_st;
            pt_sanitize_stat_buf_cached(buf, caller, is_sys_caller);
            return 0;
        }
        disp = pt_prepare_fs_path_at_cached_caller_ex(
            target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_caller, YES, YES, NULL);
        if (disp == PT_FS_PATH_HIDDEN) {
            errno = ENOENT;
            return -1;
        }
        if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            return pt_stat_virtual_ancestor(resolved, buf, caller);
        }
        if (resolved == NULL) {
            errno = EFAULT;
            return -1;
        }
    }
    if (!is_at && path != NULL && resolved != path) {
        PT_DEBUG_TRACE("fs", "redirected %s %s -> %s", follow_symlinks ? "stat" : "lstat", path, resolved);
    }
    int ret = is_at
        ? fstatat(dirfd, resolved, buf, at_flag)
        : (follow_symlinks ? stat(resolved, buf) : lstat(resolved, buf));
    if (ret == 0) {
        pt_sanitize_stat_buf_cached(buf, caller, is_sys_caller);
    }
    return ret;
}

__attribute__((visibility("hidden")))
int pt_fs_stat_with_caller(const char *path, struct stat *buf, BOOL follow_symlinks, const void *caller) {
    return pt_fs_stat_common(NO, AT_FDCWD, path, buf, follow_symlinks, 0, caller);
}

static int pt_stat(char const* restrict path, struct stat* restrict buf) {
    return pt_fs_stat_with_caller(path, buf, YES, __builtin_return_address(0));
}

static int pt_lstat(char const* restrict path, struct stat* restrict buf) {
    return pt_fs_stat_with_caller(path, buf, NO, __builtin_return_address(0));
}

static int pt_fs_fstat_common(int fd, struct stat *buf, BOOL has_fsec, filesec_t fsec, const void *caller) {
    if (fd < 0) {
        errno = EBADF;
        return -1;
    }
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (buf == NULL || !pt_is_valid_user_pointer(buf)) {
        if (!is_sys && pt_fd_is_sensitive(fd, caller)) {
            errno = EBADF;
            return -1;
        }
        errno = EFAULT;
        return -1;
    }
    if (!is_sys && pt_is_hidden_fd(fd)) {
        errno = EBADF;
        return -1;
    }
    BOOL bypass_on = (!is_sys && pt_is_bypass_enabled());
    BOOL check_fsec_defer = (has_fsec && bypass_on && fsec != NULL);
    uint64_t ino_gen = bypass_on ? pt_fs_path_cache_generation() : 0ULL;
    struct stat tmp_st;
    int ret = (!has_fsec || check_fsec_defer) ? fstat(fd, &tmp_st) : fstatx_np(fd, &tmp_st, fsec);
    if (ret != 0) {
        return -1;
    }
    if (bypass_on &&
        !(tmp_st.st_ino == 0 && (S_ISFIFO(tmp_st.st_mode) || S_ISSOCK(tmp_st.st_mode))) &&
        !pt_fs_is_cached_nonsensitive_ino(tmp_st.st_dev, tmp_st.st_ino)) {
        if (pt_fd_is_sensitive(fd, caller)) {
            errno = EBADF;
            return -1;
        }
        pt_fs_record_nonsensitive_ino(tmp_st.st_dev, tmp_st.st_ino, ino_gen);
    }
    if (check_fsec_defer && fstatx_np(fd, &tmp_st, fsec) != 0) {
        return -1;
    }
    *buf = tmp_st;
    pt_sanitize_stat_buf_cached(buf, caller, is_sys ? 1 : 0);
    return 0;
}

__attribute__((visibility("hidden")))
int pt_fs_fstat_with_caller(int fd, struct stat *buf, const void *caller) {
    return pt_fs_fstat_common(fd, buf, NO, NULL, caller);
}

static int pt_fstat(int fd, struct stat *buf) {
    return pt_fs_fstat_with_caller(fd, buf, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_prepare_legacy_stat_path_with_caller(int dirfd,
                                               BOOL is_at,
                                               const char *path,
                                               const void *caller,
                                               char *vbuf,
                                               size_t vbuf_size,
                                               const char **out_resolved,
                                               BOOL *out_virtual_ancestor) {
    if (out_virtual_ancestor != NULL) {
        *out_virtual_ancestor = NO;
    }
    if (is_at && dirfd != AT_FDCWD && (path == NULL || path[0] != '/') &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_fd_is_sensitive(dirfd, caller)) {
        errno = EBADF;
        return -1;
    }
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = is_at
        ? pt_prepare_fs_path_at_ro(dirfd, path, caller, vbuf, vbuf_size, &resolved)
        : pt_prepare_fs_path_ro(path, caller, vbuf, vbuf_size, &resolved);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        if (out_virtual_ancestor != NULL) {
            *out_virtual_ancestor = YES;
        }
        return 0;
    }
    if (resolved == NULL) {
        errno = EFAULT;
        return -1;
    }
    if (out_resolved != NULL) {
        *out_resolved = resolved;
    }
    return 0;
}

__attribute__((visibility("hidden")))
int pt_fs_fstatat_with_caller(int fd, const char *path, struct stat *buf, int flag, const void *caller) {
    return pt_fs_stat_common(YES, fd, path, buf, YES, flag, caller);
}

static int pt_fstatat(int fd, const char *path, struct stat *buf, int flag) {
    return pt_fs_fstatat_with_caller(fd, path, buf, flag, __builtin_return_address(0));
}

static int pt_statx_common(const char *path, struct stat *buf, filesec_t fsec, BOOL follow_links, const void *caller) {
    char vbuf[PATH_MAX];
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_ro(path, caller, vbuf, sizeof(vbuf), &path);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        return pt_stat_virtual_ancestor(path, buf, caller);
    }
    BOOL enter_scope = (path == vbuf && pt_is_internal_redirect_path(path));
    if (enter_scope) {
        pt_enter_internal_scope();
    }
    int ret = follow_links ? statx_np(path, buf, fsec) : lstatx_np(path, buf, fsec);
    if (enter_scope) {
        pt_leave_internal_scope();
    }
    if (ret == 0) {
        pt_sanitize_stat_buf(buf, caller);
    }
    return ret;
}

static int pt_statx_np(const char *path, struct stat *buf, filesec_t fsec) {
    return pt_statx_common(path, buf, fsec, YES, __builtin_return_address(0));
}

static int pt_lstatx_np(const char *path, struct stat *buf, filesec_t fsec) {
    return pt_statx_common(path, buf, fsec, NO, __builtin_return_address(0));
}

static int pt_fstatx_np(int fd, struct stat *buf, filesec_t fsec) {
    return pt_fs_fstat_common(fd, buf, YES, fsec, __builtin_return_address(0));
}

_Static_assert(sizeof(struct stat) == 144, "arm64 struct stat must be 144 bytes");
#if !__DARWIN_ONLY_64_BIT_INO_T
_Static_assert(sizeof(struct stat) == sizeof(struct stat64), "arm64 struct stat and stat64 must match");
#endif

extern int pt_orig_stat64(const char *, struct stat *) __asm__("_stat64") __attribute__((weak_import));
extern int pt_orig_lstat64(const char *, struct stat *) __asm__("_lstat64") __attribute__((weak_import));
extern int pt_orig_fstat64(int, struct stat *) __asm__("_fstat64") __attribute__((weak_import));
extern int pt_orig_fstatat64(int, const char *, struct stat *, int) __asm__("_fstatat64") __attribute__((weak_import));

static int pt_stat64(const char *path, struct stat *buf) {
    return pt_fs_stat_with_caller(path, buf, YES, __builtin_return_address(0));
}

static int pt_lstat64(const char *path, struct stat *buf) {
    return pt_fs_stat_with_caller(path, buf, NO, __builtin_return_address(0));
}

static int pt_fstat64(int fd, struct stat *buf) {
    return pt_fs_fstat_with_caller(fd, buf, __builtin_return_address(0));
}

static int pt_fstatat64(int fd, const char *path, struct stat *buf, int flag) {
    return pt_fs_fstatat_with_caller(fd, path, buf, flag, __builtin_return_address(0));
}

static int pt_accessx_np(const struct accessx_descriptor *descs, size_t size, int *results, uid_t uid) {
    return pt_fs_access_extended_with_caller((void *)descs, size, results, uid, __builtin_return_address(0));
}

extern int pt_orig_openbyid_np(fsid_t *fsid, fsobj_id_t *objid, int oflags) __asm__("_openbyid_np") __attribute__((weak_import));
extern int pt_orig_openat_authenticated_np(int dirfd, const char *path, int oflags, int authfd) __asm__("_openat_authenticated_np") __attribute__((weak_import));

static int pt_openbyid_np(fsid_t *fsid, fsobj_id_t *objid, int oflags) {
    if (&pt_orig_openbyid_np == NULL) {
        errno = ENOSYS;
        return -1;
    }
    const void *caller = __builtin_return_address(0);
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_is_bypass_enabled() &&
        fsid != NULL && objid != NULL &&
        pt_is_valid_user_pointer(fsid) && pt_is_valid_user_pointer(objid)) {
        char pbuf[PATH_MAX];
        int saved_errno = errno;
        uint64_t oid_u64 = 0;
        memcpy(&oid_u64, objid, sizeof(oid_u64));
        ssize_t r = pt_fs_fsgetpath_with_caller(pbuf, sizeof(pbuf), fsid, oid_u64, caller);
        if (r < 0 && errno == ENOENT) {
            return -1;
        }
        errno = saved_errno;
    }
    int fd = pt_orig_openbyid_np(fsid, objid, oflags);
    if (fd >= 0 && !is_sys && pt_is_bypass_enabled() && pt_fd_is_sensitive(fd, caller)) {
        close(fd);
        errno = ENOENT;
        return -1;
    }
    return fd;
}

static int pt_openat_authenticated_np(int dirfd, const char *path, int oflags, int authfd) {
    if (&pt_orig_openat_authenticated_np == NULL) {
        errno = ENOSYS;
        return -1;
    }
    const void *caller = __builtin_return_address(0);
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    if (!pt_fs_prepare_open_simple(YES, dirfd, path, oflags, caller, vbuf, sizeof(vbuf), &resolved)) {
        return -1;
    }
    int fd = pt_orig_openat_authenticated_np(dirfd, resolved, oflags, authfd);
    BOOL is_redirect = (resolved == vbuf && pt_open_flags_are_readonly(oflags) && pt_is_internal_redirect_path(resolved));
    return pt_fs_verify_opened_fd_path_ex(fd, oflags, is_redirect, caller);
}

static void pt_sanitize_extended_stat_out(void *ub, BOOL is_64, const void *caller) {
    if (ub != NULL && pt_is_valid_user_pointer(ub)) {
        if (is_64) {
            pt_sanitize_stat_buf((struct stat *)ub, caller);
        } else {
            pt_sanitize_legacy_user64_stat_in_place(ub, caller);
        }
    }
}

__attribute__((visibility("hidden")))
int pt_fs_stat_extended_with_caller(const char *path,
                                    void *ub,
                                    void *xsecurity,
                                    size_t *xsecurity_size,
                                    BOOL is_64,
                                    BOOL follow_links,
                                    const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    BOOL virtual_anc = NO;
    if (pt_fs_prepare_legacy_stat_path_with_caller(AT_FDCWD, NO, path, caller, vbuf, sizeof(vbuf), &resolved, &virtual_anc) != 0) {
        return -1;
    }
    if (virtual_anc) {
        if (ub == NULL || !pt_is_valid_user_pointer(ub)) {
            errno = EFAULT;
            return -1;
        }
        struct stat st64;
        memset(&st64, 0, sizeof(st64));
        int sr = pt_fs_stat_with_caller(path, &st64, follow_links, caller);
        if (sr == 0) {
            if (is_64) {
                memcpy(ub, &st64, sizeof(st64));
            } else {
                pt_copy_stat64_to_legacy_user64_stat(&st64, ub);
            }
            if (xsecurity_size != NULL && pt_is_valid_user_pointer(xsecurity_size)) {
                *xsecurity_size = 0;
            }
        }
        return sr;
    }
    int sysno = is_64 ? (follow_links ? 341 : 342) : (follow_links ? 279 : 280);
    int ret = (int)pt_orig_syscall(sysno,
                                   (uintptr_t)resolved,
                                   (uintptr_t)ub,
                                   (uintptr_t)xsecurity,
                                   (uintptr_t)xsecurity_size,
                                   0, 0, 0, 0);
    if (ret == 0) {
        pt_sanitize_extended_stat_out(ub, is_64, caller);
    }
    return ret;
}

__attribute__((visibility("hidden")))
int pt_fs_fstat_extended_with_caller(int fd,
                                     void *ub,
                                     void *xsecurity,
                                     size_t *xsecurity_size,
                                     BOOL is_64,
                                     const void *caller) {
    if (!pt_is_effective_system_or_playtools_caller(caller) && pt_fd_is_sensitive(fd, caller)) {
        errno = EBADF;
        return -1;
    }
    int sysno = is_64 ? 343 : 281;
    int ret = (int)pt_orig_syscall(sysno,
                                   (uintptr_t)fd,
                                   (uintptr_t)ub,
                                   (uintptr_t)xsecurity,
                                   (uintptr_t)xsecurity_size,
                                   0, 0, 0, 0);
    if (ret == 0) {
        pt_sanitize_extended_stat_out(ub, is_64, caller);
    }
    return ret;
}

static int pt_fs_access_check_disp(pt_fs_path_disposition_t disp, const char *resolved, int mode) {
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        if (mode & W_OK) {
            errno = EACCES;
            return -1;
        }
        return 0;
    }
    if (resolved == NULL) {
        errno = EFAULT;
        return -1;
    }
    return 1;
}

static int pt_fs_access_common(BOOL is_at, int dirfd, const char *path, int mode, int flag, const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    BOOL readonly = (mode & W_OK) == 0;
    BOOL allow_fast = (!is_at || flag == 0);
    BOOL parent_safe = NO;
    int target_fd = is_at ? dirfd : AT_FDCWD;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_mode_ex(
        target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, readonly, !allow_fast, allow_fast ? &parent_safe : NULL);
    int chk = pt_fs_access_check_disp(disp, resolved, mode);
    if (chk <= 0) {
        return chk;
    }
    if (parent_safe) {
        struct stat st;
        int lrc = is_at ? fstatat(dirfd, resolved, &st, AT_SYMLINK_NOFOLLOW) : lstat(resolved, &st);
        if (lrc != 0) {
            return -1;
        }
        if (!S_ISLNK(st.st_mode)) {
            if (mode == F_OK) {
                return 0;
            }
            return is_at ? faccessat(dirfd, resolved, mode, flag) : access(resolved, mode);
        }
        disp = pt_prepare_fs_path_at_mode_ex(target_fd, path, caller, vbuf, sizeof(vbuf), &resolved, readonly, YES, NULL);
        chk = pt_fs_access_check_disp(disp, resolved, mode);
        if (chk <= 0) {
            return chk;
        }
    }
    return is_at ? faccessat(dirfd, resolved, mode, flag) : access(resolved, mode);
}

__attribute__((visibility("hidden")))
int pt_fs_access_with_caller(const char *path, int mode, const void *caller) {
    return pt_fs_access_common(NO, AT_FDCWD, path, mode, 0, caller);
}

static int pt_access(char const* path, int mode) {
    return pt_fs_access_with_caller(path, mode, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_faccessat_with_caller(int fd, const char *path, int mode, int flag, const void *caller) {
    return pt_fs_access_common(YES, fd, path, mode, flag, caller);
}

static int pt_faccessat(int fd, const char *path, int mode, int flag) {
    return pt_fs_faccessat_with_caller(fd, path, mode, flag, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_access_extended_with_caller(void *entries,
                                      size_t size,
                                      void *results,
                                      uid_t uid,
                                      const void *caller) {
    if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return (int)pt_orig_syscall(284, (uintptr_t)entries, (uintptr_t)size, (uintptr_t)results, (uintptr_t)uid, 0, 0, 0, 0);
    }
    if (entries == NULL || results == NULL ||
        !pt_is_valid_user_pointer(entries) || !pt_is_valid_user_pointer(results)) {
        errno = EFAULT;
        return -1;
    }
    if (size < sizeof(struct accessx_descriptor) || size > 16384U) {
        errno = EINVAL;
        return -1;
    }
    const struct accessx_descriptor *descs = (const struct accessx_descriptor *)entries;
    unsigned int first_off = descs[0].ad_name_offset;
    if (first_off < sizeof(struct accessx_descriptor) ||
        first_off > size ||
        (first_off % sizeof(struct accessx_descriptor)) != 0) {
        errno = EINVAL;
        return -1;
    }
    size_t count = first_off / sizeof(struct accessx_descriptor);
    if (count == 0 || count > 100U) {
        errno = EINVAL;
        return -1;
    }
    const char *base = (const char *)entries;
    const char *prev_path = NULL;
    int *res_out = (int *)results;
    for (size_t i = 0; i < count; i++) {
        const char *cur_path = NULL;
        unsigned int off = descs[i].ad_name_offset;
        if (off != 0) {
            if (off < first_off || off >= size) {
                errno = EINVAL;
                return -1;
            }
            size_t avail = size - off;
            const char *cand = base + off;
            if (memchr(cand, '\0', avail) == NULL) {
                errno = EINVAL;
                return -1;
            }
            cur_path = cand;
            prev_path = cand;
        } else {
            if (prev_path == NULL) {
                errno = EINVAL;
                return -1;
            }
            cur_path = prev_path;
        }

        char vbuf[PATH_MAX];
        const char *resolved = NULL;
        BOOL readonly_req = ((descs[i].ad_flags & (W_OK | 0xF000)) == 0);
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_mode(cur_path,
                                                                caller,
                                                                vbuf,
                                                                sizeof(vbuf),
                                                                &resolved,
                                                                readonly_req);
        if (disp == PT_FS_PATH_HIDDEN) {
            res_out[i] = ENOENT;
            continue;
        }
        if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            res_out[i] = readonly_req ? 0 : EACCES;
            continue;
        }
        if (resolved == NULL) {
            res_out[i] = EFAULT;
            continue;
        }
        size_t rlen = strlen(resolved) + 1U;
        if (rlen > PATH_MAX) {
            res_out[i] = ENAMETOOLONG;
            continue;
        }
        uint8_t single_buf[sizeof(struct accessx_descriptor) + PATH_MAX];
        struct accessx_descriptor *sdesc = (struct accessx_descriptor *)single_buf;
        sdesc->ad_name_offset = (unsigned int)sizeof(struct accessx_descriptor);
        sdesc->ad_flags = descs[i].ad_flags;
        sdesc->ad_pad[0] = descs[i].ad_pad[0];
        sdesc->ad_pad[1] = descs[i].ad_pad[1];
        memcpy(single_buf + sizeof(struct accessx_descriptor), resolved, rlen);
        int single_res = 0;
        int saved_errno = errno;
        intptr_t rc = pt_orig_syscall(284,
                                      (uintptr_t)single_buf,
                                      (uintptr_t)(sizeof(struct accessx_descriptor) + rlen),
                                      (uintptr_t)&single_res,
                                      (uintptr_t)uid,
                                      0, 0, 0, 0);
        int call_errno = errno;
        errno = saved_errno;
        res_out[i] = (rc == 0) ? single_res : call_errno;
    }
    return 0;
}

static ssize_t pt_finish_readlink(ssize_t len,
                                  char *raw_buf,
                                  char * restrict buf,
                                  size_t bufsize,
                                  const void *caller) {
    if (len < 0) {
        return -1;
    }
    raw_buf[len] = '\0';
    const char *out_path = raw_buf;
    size_t out_len = (size_t)len;
    char vout[PATH_MAX];
    if (!pt_is_effective_system_or_playtools_caller(caller)) {
        if ((raw_buf[0] == '/' && pt_is_sensitive_host_fd_path(raw_buf, caller)) ||
            pt_is_hidden_dyld_image_name(raw_buf)) {
            errno = ENOENT;
            return -1;
        }
        const char *virt = pt_virtualize_path_for_app(raw_buf, vout, sizeof(vout), (strncmp(raw_buf, "/private/", 9) == 0));
        if (virt != NULL && virt != raw_buf) {
            out_path = virt;
            out_len = strlen(virt);
        }
    }
    size_t copy_len = out_len < bufsize ? out_len : bufsize;
    memcpy(buf, out_path, copy_len);
    return (ssize_t)copy_len;
}

extern ssize_t pt_orig_freadlink(int fd, char *buf, size_t bufsize) __asm("_freadlink") __attribute__((weak_import));

__attribute__((visibility("hidden")))
ssize_t pt_fs_freadlink_with_caller(int fd, char *buf, size_t bufsize, const void *caller) {
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_is_hidden_fd(fd)) {
        errno = EBADF;
        return -1;
    }
    if (!is_sys && pt_is_bypass_enabled()) {
        if (pt_is_compat13_7_active()) {
            errno = ENOSYS;
            return -1;
        }
        if (pt_fd_is_sensitive(fd, caller)) {
            errno = EBADF;
            return -1;
        }
    }
    ssize_t r = (&pt_orig_freadlink != NULL)
        ? pt_orig_freadlink(fd, buf, bufsize)
        : (ssize_t)pt_orig_syscall(551, (uintptr_t)fd, (uintptr_t)buf, (uintptr_t)bufsize, 0, 0, 0, 0, 0);
    if (r > 0 && !is_sys && pt_is_bypass_enabled() &&
        buf != NULL && bufsize > 0 && pt_is_valid_user_pointer(buf)) {
        size_t slen = ((size_t)r < PATH_MAX) ? (size_t)r : (PATH_MAX - 1U);
        char raw_buf[PATH_MAX];
        memcpy(raw_buf, buf, slen);
        raw_buf[slen] = '\0';
        if ((raw_buf[0] == '/' && pt_is_sensitive_host_fd_path(raw_buf, caller)) ||
            pt_is_hidden_dyld_image_name(raw_buf)) {
            errno = EBADF;
            return -1;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(raw_buf, vout, sizeof(vout), (strncmp(raw_buf, "/private/", 9) == 0));
        if (virt != NULL && virt != raw_buf) {
            size_t vlen = strlen(virt);
            size_t copy_len = (vlen < bufsize) ? vlen : bufsize;
            memcpy(buf, virt, copy_len);
            return (ssize_t)copy_len;
        }
    }
    return r;
}

static ssize_t pt_freadlink(int fd, char *buf, size_t bufsize) {
    return pt_fs_freadlink_with_caller(fd, buf, bufsize, __builtin_return_address(0));
}

static ssize_t pt_fs_readlink_common(BOOL is_at, int dirfd, const char *path, char *buf, size_t bufsize, const void *caller) {
    if (is_at) {
        if (pt_is_hidden_fd(dirfd) && !pt_is_effective_system_or_playtools_caller(caller)) {
            errno = EBADF;
            return -1;
        }
        if (pt_fd_is_sensitive(dirfd, caller)) {
            errno = ENOENT;
            return -1;
        }
    }
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_ro(is_at ? dirfd : AT_FDCWD, path, caller, vbuf, sizeof(vbuf), &resolved);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = EINVAL;
        return -1;
    }
    if (!is_at && buf == NULL) {
        errno = EFAULT;
        return -1;
    }
    if (buf == NULL || bufsize == 0) {
        return is_at ? readlinkat(dirfd, resolved, buf, bufsize) : readlink(resolved, buf, bufsize);
    }
    char raw_buf[PATH_MAX];
    ssize_t len = is_at
        ? readlinkat(dirfd, resolved, raw_buf, sizeof(raw_buf) - 1)
        : readlink(resolved, raw_buf, sizeof(raw_buf) - 1);
    return pt_finish_readlink(len, raw_buf, buf, bufsize, caller);
}

__attribute__((visibility("hidden")))
ssize_t pt_fs_readlink_with_caller(const char *path, char *buf, size_t bufsize, const void *caller) {
    return pt_fs_readlink_common(NO, AT_FDCWD, path, buf, bufsize, caller);
}

static ssize_t pt_readlink(const char * restrict path, char * restrict buf, size_t bufsize) {
    return pt_fs_readlink_with_caller(path, buf, bufsize, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
ssize_t pt_fs_readlinkat_with_caller(int fd, const char *path, char *buf, size_t bufsize, const void *caller) {
    return pt_fs_readlink_common(YES, fd, path, buf, bufsize, caller);
}

static ssize_t pt_readlinkat(int fd, const char * restrict path, char * restrict buf, size_t bufsize) {
    return pt_fs_readlinkat_with_caller(fd, path, buf, bufsize, __builtin_return_address(0));
}

extern char *pt_orig_realpath_legacy(const char *, char *) __asm("_realpath");

static char *pt_realpath_common(const char * restrict file_name,
                                char * restrict resolved_name,
                                const void *caller,
                                char *(*orig_fn)(const char *, char *)) {
    int is_sys_caller = -1;
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller_ro(file_name, caller, vbuf, sizeof(vbuf), &resolved, &is_sys_caller);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return NULL;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        char canon[PATH_MAX];
        if (strncmp(resolved, "/private/", 9) == 0 || strcmp(resolved, "/private") == 0) {
            strlcpy(canon, resolved, sizeof(canon));
        } else if (strncmp(resolved, "/var/", 5) == 0 || strcmp(resolved, "/var") == 0) {
            snprintf(canon, sizeof(canon), "/private%s", resolved);
        } else {
            char anc_vout[PATH_MAX];
            const char *virt_anc = pt_virtualize_path_for_app(resolved, anc_vout, sizeof(anc_vout), YES);
            if (strncmp(virt_anc, "/var/", 5) == 0 || strcmp(virt_anc, "/var") == 0) {
                snprintf(canon, sizeof(canon), "/private%s", virt_anc);
            } else if (pt_is_sensitive_host_fd_path(virt_anc, caller)) {
                strlcpy(canon, "/private/var/mobile", sizeof(canon));
            } else {
                strlcpy(canon, virt_anc, sizeof(canon));
            }
        }
        size_t clen = strlen(canon);
        while (clen > 1 && canon[clen - 1] == '/') {
            canon[--clen] = '\0';
        }
        if (resolved_name != NULL) {
            strlcpy(resolved_name, canon, PATH_MAX);
            return resolved_name;
        }
        return strdup(canon);
    }
    if (is_sys_caller < 0) {
        is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
    }
    BOOL is_virtual_in = (resolved == vbuf);
    BOOL is_internal_redir = (is_virtual_in && pt_is_internal_redirect_path(resolved));
    if (is_sys_caller == 0 || is_virtual_in) {
        char tmp_resolved[PATH_MAX];
        pt_enter_internal_scope();
        char *res = orig_fn(resolved, tmp_resolved);
        pt_leave_internal_scope();
        if (res == NULL) {
            return NULL;
        }
        if (is_sys_caller == 0 &&
            !(is_internal_redir && pt_is_internal_redirect_path(tmp_resolved)) &&
            pt_is_sensitive_host_fd_path(tmp_resolved, caller)) {
            errno = ENOENT;
            return NULL;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(tmp_resolved, vout, sizeof(vout), YES);
        if (virt == NULL) {
            virt = tmp_resolved;
        }
        if (resolved_name != NULL) {
            strlcpy(resolved_name, virt, PATH_MAX);
            return resolved_name;
        }
        return strdup(virt);
    }
    return orig_fn(resolved, resolved_name);
}

static char *pt_realpath(const char * restrict file_name, char * restrict resolved_name) {
    return pt_realpath_common(file_name, resolved_name, __builtin_return_address(0), realpath);
}

static char *pt_realpath_legacy(const char * restrict file_name, char * restrict resolved_name) {
    return pt_realpath_common(file_name, resolved_name, __builtin_return_address(0), pt_orig_realpath_legacy);
}

static char *pt_getcwd_with_caller(char *buf, size_t size, const void *caller) {
    if (buf != NULL && size == 0) {
        errno = EINVAL;
        return NULL;
    }
    char raw_buf[PATH_MAX];
    if (getcwd(raw_buf, sizeof(raw_buf)) == NULL) {
        return NULL;
    }
    const char *out_path = raw_buf;
    char vout[PATH_MAX];
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        out_path = pt_virtualize_path_for_app(raw_buf, vout, sizeof(vout), YES);
        if (pt_is_hidden_path(out_path, caller)) {
            const char *vh = pt_get_virtual_private_home_cstr();
            out_path = (vh != NULL && vh[0] != '\0') ? vh : "/private/var/mobile";
        }
    }
    size_t need = strlen(out_path) + 1;
    if (buf != NULL) {
        if (need > size) {
            errno = ERANGE;
            return NULL;
        }
        memcpy(buf, out_path, need);
        return buf;
    }
    if (size == 0) {
        return strdup(out_path);
    }
    if (need > size) {
        errno = ERANGE;
        return NULL;
    }
    char *alloc = (char *)malloc(size);
    if (alloc == NULL) {
        return NULL;
    }
    memcpy(alloc, out_path, need);
    return alloc;
}

static char *pt_getcwd(char *buf, size_t size) {
    return pt_getcwd_with_caller(buf, size, __builtin_return_address(0));
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static char *pt_getwd(char *buf) {
    if (buf == NULL) {
        errno = EFAULT;
        return NULL;
    }
    return pt_getcwd_with_caller(buf, PATH_MAX, __builtin_return_address(0));
}
#pragma clang diagnostic pop

__attribute__((visibility("hidden")))
int pt_fs_chdir_with_caller(const char *path, const void *caller) {
    char vbuf[PATH_MAX];
    pt_fs_path_disposition_t disp = pt_prepare_fs_path(path, caller, vbuf, sizeof(vbuf), &path);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = EPERM;
        return -1;
    }
    pt_invalidate_cached_cwd();
    int rc = chdir(path);
    pt_invalidate_cached_cwd();
    return rc;
}

static int pt_chdir(const char *path) {
    return pt_fs_chdir_with_caller(path, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_fchdir_with_caller(int fd, const void *caller) {
    if (pt_is_hidden_fd(fd) && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return -1;
    }
    if (pt_fd_is_sensitive(fd, caller)) {
        errno = EACCES;
        return -1;
    }
    pt_invalidate_cached_cwd();
    int rc = fchdir(fd);
    pt_invalidate_cached_cwd();
    return rc;
}

static int pt_fchdir(int fd) {
    return pt_fs_fchdir_with_caller(fd, __builtin_return_address(0));
}

extern int pt_orig_pthread_chdir(const char *) __asm__("___pthread_chdir") __attribute__((weak_import));
extern int pt_orig_pthread_fchdir(int) __asm__("___pthread_fchdir") __attribute__((weak_import));

static int pt_pthread_chdir(const char *path) {
    if (&pt_orig_pthread_chdir == NULL) {
        errno = ENOSYS;
        return -1;
    }
    const void *caller = __builtin_return_address(0);
    char vbuf[PATH_MAX];
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_ro(path, caller, vbuf, sizeof(vbuf), &path);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        errno = EPERM;
        return -1;
    }
    int rc = pt_orig_pthread_chdir(path);
    if (rc == 0) {
        pt_set_tls_per_thread_cwd(YES);
    }
    return rc;
}

static int pt_pthread_fchdir(int fd) {
    if (&pt_orig_pthread_fchdir == NULL) {
        errno = ENOSYS;
        return -1;
    }
    const void *caller = __builtin_return_address(0);
    if (fd >= 0 && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_hidden_fd(fd)) {
            errno = EBADF;
            return -1;
        }
        if (pt_fd_is_sensitive(fd, caller)) {
            errno = EACCES;
            return -1;
        }
    }
    int rc = pt_orig_pthread_fchdir(fd);
    if (rc == 0) {
        pt_set_tls_per_thread_cwd(fd >= 0);
    }
    return rc;
}

static int pt_handle_fcntl_getpath(int ret, int cmd, void *parg, const void *caller) {
    if (ret != -1 && parg != NULL &&
        (cmd == F_GETPATH
#ifdef F_GETPATH_MTMINFO
         || cmd == F_GETPATH_MTMINFO
#endif
#ifdef F_GETPATH_NOFIRMLINK
         || cmd == F_GETPATH_NOFIRMLINK
#endif
         )) {
        char *pathbuf = (char *)parg;
        if (!pt_is_effective_system_or_playtools_caller(caller)) {
            if (pt_is_sensitive_host_fd_path(pathbuf, caller)) {
                pathbuf[0] = '\0';
                errno = EBADF;
                return -1;
            }
            char vout[PATH_MAX];
            const char *virt = pt_virtualize_path_for_app(pathbuf, vout, sizeof(vout), YES);
            if (virt != pathbuf) {
                strlcpy(pathbuf, virt, MAXPATHLEN);
            }
        }
    }
    return ret;
}

#define PT_DPCLASS_CACHE_CAP 256U

typedef struct {
    dev_t dev;
    ino_t ino;
    int dpclass;
    BOOL valid;
} pt_dpclass_entry_t;

static os_unfair_lock s_dpclass_lock = OS_UNFAIR_LOCK_INIT;
static pt_dpclass_entry_t s_dpclass_cache[PT_DPCLASS_CACHE_CAP];
static size_t s_dpclass_next = 0;

__attribute__((visibility("hidden"))) void pt_record_stat_dpclass(dev_t dev, ino_t ino, int dpclass) {
    if (ino == 0 || dpclass <= 0) {
        return;
    }
    os_unfair_lock_lock(&s_dpclass_lock);
    for (size_t i = 0; i < PT_DPCLASS_CACHE_CAP; i++) {
        if (s_dpclass_cache[i].valid &&
            s_dpclass_cache[i].dev == dev &&
            s_dpclass_cache[i].ino == ino) {
            s_dpclass_cache[i].dpclass = dpclass;
            os_unfair_lock_unlock(&s_dpclass_lock);
            return;
        }
    }
    size_t slot = s_dpclass_next % PT_DPCLASS_CACHE_CAP;
    s_dpclass_next = (s_dpclass_next + 1U) % PT_DPCLASS_CACHE_CAP;
    s_dpclass_cache[slot].dev = dev;
    s_dpclass_cache[slot].ino = ino;
    s_dpclass_cache[slot].dpclass = dpclass;
    s_dpclass_cache[slot].valid = YES;
    os_unfair_lock_unlock(&s_dpclass_lock);
}

__attribute__((visibility("hidden"))) int pt_lookup_stat_dpclass(dev_t dev, ino_t ino) {
    if (ino == 0) {
        return 0;
    }
    int found = 0;
    os_unfair_lock_lock(&s_dpclass_lock);
    for (size_t i = 0; i < PT_DPCLASS_CACHE_CAP; i++) {
        if (s_dpclass_cache[i].valid &&
            s_dpclass_cache[i].dev == dev &&
            s_dpclass_cache[i].ino == ino) {
            found = s_dpclass_cache[i].dpclass;
            break;
        }
    }
    os_unfair_lock_unlock(&s_dpclass_lock);
    return found;
}

static void pt_record_fd_dpclass(int fd, int dpclass) {
    if (fd < 0 || dpclass <= 0) {
        return;
    }
    int saved_errno = errno;
    struct stat st;
    if (fstat(fd, &st) != 0) {
        errno = saved_errno;
        return;
    }
    errno = saved_errno;
    pt_record_stat_dpclass(st.st_dev, st.st_ino, dpclass);
}

__attribute__((visibility("hidden"))) int pt_lookup_fd_dpclass(int fd) {
    if (fd < 0) {
        return 0;
    }
    int saved_errno = errno;
    struct stat st;
    if (fstat(fd, &st) != 0) {
        errno = saved_errno;
        return 0;
    }
    errno = saved_errno;
    return pt_lookup_stat_dpclass(st.st_dev, st.st_ino);
}

static int pt_handle_fcntl_get_dpclass(int fd, int ret, int saved_errno, const void *caller) {
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        BOOL can_spoof = (ret >= 0 || (ret < 0 && (errno == ENOTSUP || errno == EOPNOTSUPP)));
        if (!can_spoof) {
            return ret;
        }
        int recorded = pt_lookup_fd_dpclass(fd);
        if (recorded > 0) {
            errno = saved_errno;
            return recorded;
        }
        if (ret == 0 || (ret < 0 && (errno == ENOTSUP || errno == EOPNOTSUPP))) {
            errno = saved_errno;
            return 3;
        }
    }
    return ret;
}

static int pt_handle_fcntl_set_dpclass(int fd, int dpclass, int ret, int saved_errno, const void *caller) {
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (dpclass >= 1 && dpclass <= 7) {
            if (ret == 0) {
                pt_record_fd_dpclass(fd, dpclass);
                return 0;
            }
            if (ret < 0 && (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL || (errno == EPERM && dpclass == 7))) {
                int call_errno = errno;
                struct stat st;
                if (fstat(fd, &st) == 0 && (S_ISREG(st.st_mode) || S_ISDIR(st.st_mode))) {
                    pt_record_fd_dpclass(fd, dpclass);
                    errno = saved_errno;
                    return 0;
                }
                errno = call_errno;
            }
        }
    }
    return ret;
}

extern int pt_orig_fcntl_nocancel(int, int, ...) __asm("_fcntl$NOCANCEL");

typedef enum {
    PT_FCNTL_ARG_NONE = 0,
    PT_FCNTL_ARG_INT,
    PT_FCNTL_ARG_OFF,
    PT_FCNTL_ARG_PTR
} pt_fcntl_arg_kind_t;

static pt_fcntl_arg_kind_t pt_fs_fcntl_arg_kind(int cmd) {
    switch (cmd) {
        case F_GETPROTECTIONCLASS:
        case F_GETFD:
        case F_GETFL:
        case F_GETOWN:
        case F_FLUSH_DATA:
        case F_CHKCLEAN:
        case F_FULLFSYNC:
        case F_FREEZE_FS:
        case F_THAW_FS:
        case F_GETNOSIGPIPE:
        case F_GETPROTECTIONLEVEL:
        case F_BARRIERFSYNC:
#ifdef F_GETLEASE
        case F_GETLEASE:
#endif
            return PT_FCNTL_ARG_NONE;

        case F_SETPROTECTIONCLASS:
        case F_DUPFD:
        case F_DUPFD_CLOEXEC:
#ifdef F_DUPFD_CLOFORK
        case F_DUPFD_CLOFORK:
#endif
        case F_SETFD:
        case F_SETFL:
        case F_SETOWN:
        case F_RDAHEAD:
        case F_NOCACHE:
        case F_GLOBAL_NOCACHE:
        case F_NODIRECT:
        case F_SETBACKINGSTORE:
        case F_SETNOSIGPIPE:
        case F_SINGLE_WRITER:
#ifdef F_SETLEASE
        case F_SETLEASE:
#endif
#ifdef F_NOCACHE_EXT
        case F_NOCACHE_EXT:
#endif
#ifdef F_TRANSFEREXTENTS
        case F_TRANSFEREXTENTS:
#endif
            return PT_FCNTL_ARG_INT;

        case F_SETSIZE:
            return PT_FCNTL_ARG_OFF;

        default:
            return PT_FCNTL_ARG_PTR;
    }
}

static int pt_fs_fcntl_dispatch(int fd, int cmd, uintptr_t arg, BOOL nocancel, const void *caller) {
    if (pt_is_hidden_fd(fd) && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return -1;
    }
    switch (cmd) {
        case F_GETPROTECTIONCLASS: {
            int saved_errno = errno;
            int ret = nocancel ? pt_orig_fcntl_nocancel(fd, cmd) : fcntl(fd, cmd);
            return pt_handle_fcntl_get_dpclass(fd, ret, saved_errno, caller);
        }
        case F_SETPROTECTIONCLASS: {
            int saved_errno = errno;
            int dpclass = (int)arg;
            int ret = nocancel ? pt_orig_fcntl_nocancel(fd, cmd, dpclass) : fcntl(fd, cmd, dpclass);
            return pt_handle_fcntl_set_dpclass(fd, dpclass, ret, saved_errno, caller);
        }
        case F_DUPFD:
        case F_DUPFD_CLOEXEC:
#ifdef F_DUPFD_CLOFORK
        case F_DUPFD_CLOFORK:
#endif
        {
            if (pt_is_bypass_enabled() &&
                !pt_is_effective_system_or_playtools_caller(caller) &&
                pt_fd_is_sensitive(fd, caller)) {
                errno = EBADF;
                return -1;
            }
            int iarg = (int)arg;
            int ret = nocancel ? pt_orig_fcntl_nocancel(fd, cmd, iarg) : fcntl(fd, cmd, iarg);
            if (ret >= 0) {
                pt_network_notify_fd_dup(fd, ret);
            }
            return ret;
        }
        default:
            break;
    }
    switch (pt_fs_fcntl_arg_kind(cmd)) {
        case PT_FCNTL_ARG_NONE:
            return nocancel ? pt_orig_fcntl_nocancel(fd, cmd) : fcntl(fd, cmd);
        case PT_FCNTL_ARG_INT:
            return nocancel ? pt_orig_fcntl_nocancel(fd, cmd, (int)arg) : fcntl(fd, cmd, (int)arg);
        case PT_FCNTL_ARG_OFF:
            return nocancel ? pt_orig_fcntl_nocancel(fd, cmd, (off_t)arg) : fcntl(fd, cmd, (off_t)arg);
        case PT_FCNTL_ARG_PTR: {
            void *parg = (void *)arg;
            int ret = nocancel ? pt_orig_fcntl_nocancel(fd, cmd, parg) : fcntl(fd, cmd, parg);
            return pt_handle_fcntl_getpath(ret, cmd, parg, caller);
        }
    }
}

static int pt_fs_fcntl_vdispatch(int fd, int cmd, va_list ap, BOOL nocancel, const void *caller) {
    if (pt_is_hidden_fd(fd) && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return -1;
    }
    uintptr_t arg = 0;
    switch (pt_fs_fcntl_arg_kind(cmd)) {
        case PT_FCNTL_ARG_NONE:
            break;
        case PT_FCNTL_ARG_INT:
            arg = (uintptr_t)va_arg(ap, int);
            break;
        case PT_FCNTL_ARG_OFF:
            arg = (uintptr_t)va_arg(ap, off_t);
            break;
        case PT_FCNTL_ARG_PTR:
            arg = (uintptr_t)va_arg(ap, void *);
            break;
    }
    return pt_fs_fcntl_dispatch(fd, cmd, arg, nocancel, caller);
}

__attribute__((visibility("hidden")))
int pt_fs_fcntl_with_caller(int fd, int cmd, uintptr_t arg, const void *caller) {
    return pt_fs_fcntl_dispatch(fd, cmd, arg, NO, caller);
}

static int pt_fcntl(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    int ret = pt_fs_fcntl_vdispatch(fd, cmd, ap, NO, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

static int pt_fcntl_nocancel(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    int ret = pt_fs_fcntl_vdispatch(fd, cmd, ap, YES, __builtin_return_address(0));
    va_end(ap);
    return ret;
}

static int pt_proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    const void *caller = __builtin_return_address(0);
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pid != 0 && pid != getpid()) {
        errno = ESRCH;
        return 0;
    }
    int ret = proc_pidpath(pid, buffer, buffersize);
    if (ret > 0 && buffer != NULL && buffersize > 1 && !is_sys) {
        char *pathbuf = (char *)buffer;
        pathbuf[buffersize - 1U] = '\0';
        if (pt_is_sensitive_host_fd_path(pathbuf, caller)) {
            PT_DEBUG_TRACE("fs", "hid proc_pidpath pid=%d path=%s", pid, pathbuf);
            pathbuf[0] = '\0';
            errno = ESRCH;
            return 0;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(pathbuf, vout, sizeof(vout), YES);
        if (virt != NULL && virt != pathbuf) {
            PT_DEBUG_TRACE("fs", "virtualized proc_pidpath %s -> %s", pathbuf, virt);
            size_t vlen = strlen(virt);
            if (vlen >= (size_t)buffersize) {
                pathbuf[0] = '\0';
                errno = ENOMEM;
                return 0;
            }
            memcpy(pathbuf, virt, vlen + 1U);
            return (int)vlen;
        }
    }
    return ret;
}

PT_INTERPOSE(pt_open, open)
PT_INTERPOSE_NAMED(pt_open_nocancel, pt_orig_open_nocancel, "open$NOCANCEL")
PT_INTERPOSE(pt_openat, openat)
PT_INTERPOSE_NAMED(pt_openat_nocancel, pt_orig_openat_nocancel, "openat$NOCANCEL")
PT_INTERPOSE(pt_creat, creat)
PT_INTERPOSE_NAMED(pt_creat_nocancel, pt_orig_creat_nocancel, "creat$NOCANCEL")
PT_INTERPOSE(pt_open_dprotected_np, open_dprotected_np)
PT_INTERPOSE(pt_openat_dprotected_np, openat_dprotected_np)
PT_INTERPOSE(pt_guarded_open_np, guarded_open_np)
PT_INTERPOSE(pt_guarded_open_dprotected_np, guarded_open_dprotected_np)
PT_INTERPOSE(pt_fopen, fopen)
PT_INTERPOSE_NAMED(pt_fopen_darwin_extsn, pt_orig_fopen_darwin_extsn, "fopen$DARWIN_EXTSN")
PT_INTERPOSE(pt_freopen, freopen)
PT_INTERPOSE(pt_stat, stat)
PT_INTERPOSE(pt_lstat, lstat)
PT_INTERPOSE(pt_fstatat, fstatat)
PT_INTERPOSE(pt_statx_np, statx_np)
PT_INTERPOSE(pt_lstatx_np, lstatx_np)
PT_INTERPOSE(pt_access, access)
PT_INTERPOSE(pt_faccessat, faccessat)
PT_INTERPOSE(pt_readlink, readlink)
PT_INTERPOSE(pt_readlinkat, readlinkat)
PT_INTERPOSE(pt_realpath, realpath)
PT_DLSYM_ONLY("realpath$DARWIN_EXTSN", pt_realpath)
PT_INTERPOSE_ONLY(pt_realpath_legacy, pt_orig_realpath_legacy)
PT_INTERPOSE(pt_getcwd, getcwd)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_getwd, getwd)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_chdir, chdir)
PT_INTERPOSE(pt_fchdir, fchdir)
PT_INTERPOSE(pt_fcntl, fcntl)
PT_INTERPOSE_NAMED(pt_fcntl_nocancel, pt_orig_fcntl_nocancel, "fcntl$NOCANCEL")
PT_INTERPOSE(pt_proc_pidpath, proc_pidpath)
PT_INTERPOSE(pt_fstat, fstat)
PT_INTERPOSE(pt_fstatx_np, fstatx_np)
PT_INTERPOSE(pt_accessx_np, accessx_np)
PT_INTERPOSE_WEAK_NAMED(pt_stat64, pt_orig_stat64, "stat64")
PT_INTERPOSE_WEAK_NAMED(pt_lstat64, pt_orig_lstat64, "lstat64")
PT_INTERPOSE_WEAK_NAMED(pt_fstat64, pt_orig_fstat64, "fstat64")
PT_INTERPOSE_WEAK_NAMED(pt_fstatat64, pt_orig_fstatat64, "fstatat64")
PT_INTERPOSE_WEAK_NAMED(pt_openbyid_np, pt_orig_openbyid_np, "openbyid_np")
PT_INTERPOSE_WEAK_NAMED(pt_openat_authenticated_np, pt_orig_openat_authenticated_np, "openat_authenticated_np")
PT_INTERPOSE_WEAK_NAMED(pt_pthread_chdir, pt_orig_pthread_chdir, "__pthread_chdir")
PT_INTERPOSE_WEAK_NAMED(pt_pthread_fchdir, pt_orig_pthread_fchdir, "__pthread_fchdir")
PT_INTERPOSE_WEAK_NAMED_FLAGS(pt_freadlink, pt_orig_freadlink, "freadlink", PT_DLSYM_FLAG_HIDE_IN_COMPAT13_7)
