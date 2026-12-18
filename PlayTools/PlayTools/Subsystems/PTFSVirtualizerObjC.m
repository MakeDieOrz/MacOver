//
//  PTFSVirtualizerObjC.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTEntitlementsInternal.h"
#include <sys/mman.h>

static inline BOOL ps_cstr_may_need_virtual_resolve(const char *raw) {
    if (raw == NULL || raw[0] != '/') {
        return NO;
    }
    return (strncmp(raw, "/var/", 5) == 0 ||
            strncmp(raw, "/private/var/", 13) == 0 ||
            strncmp(raw, "/System/Library/Frameworks/", 27) == 0 ||
            strncmp(raw, "/System/Library/PrivateFrameworks/", 34) == 0 ||
            strncmp(raw, "/System/Library/Fonts/Core/", 27) == 0 ||
            strstr(raw, "/.") != NULL ||
            strstr(raw, "//") != NULL);
}

static inline BOOL ps_may_need_virtual_resolve(NSString *path) {
    if (path == nil || path.length < 4) {
        return NO;
    }
    unichar c0 = [path characterAtIndex:0];
    if (c0 != '/') {
        return NO;
    }
    return ([path hasPrefix:@"/var/"] ||
            [path hasPrefix:@"/private/var/"] ||
            [path hasPrefix:@"/System/Library/Frameworks/"] ||
            [path hasPrefix:@"/System/Library/PrivateFrameworks/"] ||
            [path hasPrefix:@"/System/Library/Fonts/Core/"] ||
            [path containsString:@"/."] ||
            [path containsString:@"//"]);
}

__attribute__((visibility("hidden"))) NSString *ps_strip_iossupport_nsstring(NSString *p) {
    if (p != nil && [p hasPrefix:@"/System/iOSSupport"] &&
        (p.length == 18 || [p characterAtIndex:18] == '/')) {
        return (p.length == 18) ? @"/" : [p substringFromIndex:18];
    }
    return p;
}

static void ps_prepare_fm_path_mode(NSString *path,
                                    const void *caller,
                                    BOOL allowReadOnlyBackup,
                                    NSString * __autoreleasing *outResolved,
                                    BOOL *outIsHidden,
                                    BOOL *outIsAncestor,
                                    BOOL *outUsedBackup) {
    if (outUsedBackup) *outUsedBackup = NO;
    if (path == nil || path.length == 0) {
        if (outResolved) *outResolved = path;
        if (outIsHidden) *outIsHidden = NO;
        if (outIsAncestor) *outIsAncestor = NO;
        return;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        const char *utf8 = [path UTF8String];
        if (outResolved) *outResolved = path;
        if (outIsHidden) *outIsHidden = (utf8 != NULL && pt_is_hidden_path(utf8, caller));
        if (outIsAncestor) *outIsAncestor = NO;
        return;
    }
    if (raw[0] != '/' || strstr(raw, "/..") != NULL) {
        char prepBuf[PATH_MAX];
        const char *prepOut = NULL;
        int isSys = -1;
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_cached_caller(
            AT_FDCWD, raw, caller, prepBuf, sizeof(prepBuf), &prepOut, &isSys, allowReadOnlyBackup);
        if (disp == PT_FS_PATH_HIDDEN) {
            if (outResolved) *outResolved = path;
            if (outIsHidden) *outIsHidden = YES;
            if (outIsAncestor) *outIsAncestor = NO;
            return;
        }
        if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
            NSString *ancStr = path;
            if (prepOut != NULL && prepOut != raw) {
                CFStringRef cfAnc = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, prepOut);
                if (cfAnc != NULL) {
                    ancStr = (__bridge_transfer NSString *)cfAnc;
                }
            }
            if (outResolved) *outResolved = ancStr;
            if (outIsHidden) *outIsHidden = NO;
            if (outIsAncestor) *outIsAncestor = YES;
            return;
        }
        NSString *resStr = path;
        BOOL usedBk = NO;
        if (prepOut != NULL && prepOut != raw) {
            CFStringRef cfRes = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, prepOut);
            if (cfRes != NULL) {
                resStr = (__bridge_transfer NSString *)cfRes;
            }
            if (allowReadOnlyBackup &&
                (pt_is_active_app_backup_file_path(prepOut) || pt_is_synth_system_version_path(prepOut))) {
                usedBk = YES;
            }
        }
        if (outResolved) *outResolved = resStr;
        if (outIsHidden) *outIsHidden = NO;
        if (outIsAncestor) *outIsAncestor = NO;
        if (outUsedBackup) *outUsedBackup = usedBk;
        return;
    }
    char resolvedBuf[PATH_MAX];
    const char *active = raw;
    NSString *resolvedStr = path;
    if (ps_cstr_may_need_virtual_resolve(raw)) {
        const char *resolved = pt_resolve_virtual_path(raw, resolvedBuf, sizeof(resolvedBuf));
        if (resolved != NULL && resolved != raw) {
            active = resolved;
            CFStringRef cfStr = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, resolved);
            if (cfStr != NULL) {
                resolvedStr = (__bridge_transfer NSString *)cfStr;
            }
        }
    }
    if (allowReadOnlyBackup) {
        char backupBuf[PATH_MAX];
        int isSysCaller = -1;
        const char *backup = pt_lookup_app_backup_redirect_for_caller(
            active, caller, backupBuf, sizeof(backupBuf), &isSysCaller);
        if (backup != NULL) {
            CFStringRef cfBackup = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, backup);
            if (cfBackup != NULL) {
                NSString *backupStr = (__bridge_transfer NSString *)cfBackup;
                if (outResolved) *outResolved = backupStr;
                if (outIsHidden) *outIsHidden = NO;
                if (outIsAncestor) *outIsAncestor = NO;
                if (outUsedBackup) *outUsedBackup = YES;
                return;
            }
        }
    }
    BOOL isAllowedRedirect = (allowReadOnlyBackup && active != raw &&
                              (pt_is_reverse_mapped_iossupport(raw, active) ||
                               pt_is_internal_redirect_path(active)));
    BOOL hidden = isAllowedRedirect ? pt_is_hidden_path(raw, caller) : pt_is_hidden_path(active, caller);
    if (!hidden && active != raw && !isAllowedRedirect) {
        hidden = pt_is_hidden_path(raw, caller);
    }
    BOOL ancestor = NO;
    if (!hidden && ps_cstr_may_need_virtual_resolve(active)) {
        ancestor = pt_is_virtual_container_ancestor_dir(active);
    }
    if (outResolved) *outResolved = resolvedStr;
    if (outIsHidden) *outIsHidden = hidden;
    if (outIsAncestor) *outIsAncestor = ancestor;
}

static void ps_prepare_fm_path(NSString *path,
                               const void *caller,
                               NSString * __autoreleasing *outResolved,
                               BOOL *outIsHidden,
                               BOOL *outIsAncestor) {
    ps_prepare_fm_path_mode(path, caller, NO, outResolved, outIsHidden, outIsAncestor, NULL);
}

__attribute__((visibility("hidden"))) BOOL ps_is_virtual_ancestor_nsstring(NSString *path) {
    if (!ps_may_need_virtual_resolve(path)) {
        return NO;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        return NO;
    }
    return pt_is_virtual_container_ancestor_dir(raw);
}

__attribute__((visibility("hidden"))) NSString *ps_resolve_virtual_nsstring_path(NSString *path) {
    if (!ps_may_need_virtual_resolve(path)) {
        return path;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        return path;
    }
    char buf[PATH_MAX];
    const char *resolved = pt_resolve_virtual_path(raw, buf, sizeof(buf));
    if (resolved != NULL && resolved != raw) {
        CFStringRef cfStr = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, resolved);
        if (cfStr != NULL) {
            return (__bridge_transfer NSString *)cfStr;
        }
    }
    return path;
}

__attribute__((visibility("hidden"))) BOOL ps_is_virtual_container_nsstring(NSString *path) {
    if (!ps_may_need_virtual_resolve(path)) {
        return NO;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        return NO;
    }
    return pt_is_virtual_container_path(raw);
}

__attribute__((visibility("hidden"))) NSURL *ps_rebuild_file_nsurl(NSURL *origURL, NSString *newPath) {
    BOOL isDir = [origURL hasDirectoryPath];
    NSURL *baseFileURL = [NSURL fileURLWithPath:newPath isDirectory:isDir];
    if (baseFileURL == nil) {
        return origURL;
    }
    if (origURL.query == nil && origURL.fragment == nil) {
        return baseFileURL;
    }
    NSURLComponents *origComp = [NSURLComponents componentsWithURL:origURL resolvingAgainstBaseURL:YES];
    NSURLComponents *newComp = [NSURLComponents componentsWithURL:baseFileURL resolvingAgainstBaseURL:NO];
    if (origComp != nil && newComp != nil) {
        newComp.percentEncodedQuery = origComp.percentEncodedQuery;
        newComp.percentEncodedFragment = origComp.percentEncodedFragment;
        NSURL *rebuilt = newComp.URL;
        if (rebuilt != nil) {
            return rebuilt;
        }
    }
    return baseFileURL;
}

__attribute__((visibility("hidden"))) NSURL *ps_resolve_virtual_nsurl(NSURL *url) {
    if (url == nil || ![url isKindOfClass:[NSURL class]] || ![url isFileURL]) {
        return url;
    }
    NSString *origPath = url.path;
    NSString *resolvedPath = ps_resolve_virtual_nsstring_path(origPath);
    if (resolvedPath != nil && resolvedPath != origPath && ![resolvedPath isEqualToString:origPath]) {
        return ps_rebuild_file_nsurl(url, resolvedPath);
    }
    return url;
}

__attribute__((visibility("hidden"))) NSString *ps_virtualize_nsstring_path_for_app(NSString *path, BOOL usePrivatePrefix) {
    if (path == nil || path.length == 0) {
        return path;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        return path;
    }
    char buf[PATH_MAX];
    const char *virt = pt_virtualize_path_for_app(raw, buf, sizeof(buf), usePrivatePrefix);
    if (virt != NULL && virt != raw) {
        CFStringRef cfStr = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, virt);
        if (cfStr != NULL) {
            return (__bridge_transfer NSString *)cfStr;
        }
    }
    return path;
}

__attribute__((visibility("hidden"))) NSURL *ps_virtualize_nsurl_for_app(NSURL *url, BOOL usePrivatePrefix) {
    if (url == nil || ![url isFileURL]) {
        return url;
    }
    NSString *origPath = url.path;
    NSString *virtPath = ps_virtualize_nsstring_path_for_app(origPath, usePrivatePrefix);
    if (virtPath != nil && virtPath != origPath && ![virtPath isEqualToString:origPath]) {
        return ps_rebuild_file_nsurl(url, virtPath);
    }
    return url;
}

__attribute__((visibility("hidden"))) BOOL ps_is_effective_system_or_playtools_caller(const void *ret_addr) {
    return pt_is_effective_system_or_playtools_caller(ret_addr);
}

static void ps_record_replaced_path_strings(NSMutableDictionary<NSString *, NSString *> * __strong *replacedStringsPtr,
                                            NSString *origStr,
                                            NSString *virtStr) {
    if (replacedStringsPtr == NULL || origStr.length == 0 || virtStr.length == 0 || [origStr isEqualToString:virtStr]) {
        return;
    }
    if (*replacedStringsPtr == nil) {
        *replacedStringsPtr = [NSMutableDictionary dictionary];
    }
    (*replacedStringsPtr)[origStr] = virtStr;
}

static NSString *ps_scrub_host_paths_in_text(NSString *s, BOOL usePrivatePrefix) {
    if (s.length < 7 || [s rangeOfString:@"/"].location == NSNotFound) {
        return s;
    }
    static NSString *s_hostRoot = nil;
    static NSRegularExpression *s_hostPathRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *hr = pt_get_host_user_root_cstr();
        if (hr != NULL && hr[0] == '/') {
            s_hostRoot = [NSString stringWithUTF8String:hr];
        }
        s_hostPathRe = [NSRegularExpression regularExpressionWithPattern:@"(?:/System/Volumes/Data)?(?:/Users/[^/\\s\"'”)>\\]]+(?:/[^\\s\"'”)>\\]]*)?|/Applications/(?:MacOver|PlayCover)\\.app(?:/[^\\s\"'”)>\\]]*)?|/Library/Frameworks/PlayTools\\.framework(?:/[^\\s\"'”)>\\]]*)?)"
                                                                 options:0
                                                                   error:nil];
    });
    BOOL maybeHost = ([s rangeOfString:@"/Users/"].location != NSNotFound ||
                      [s rangeOfString:@"/System/Volumes/Data/"].location != NSNotFound ||
                      [s rangeOfString:@"MacOver"].location != NSNotFound ||
                      [s rangeOfString:@"PlayCover"].location != NSNotFound ||
                      [s rangeOfString:@"PlayTools"].location != NSNotFound ||
                      (s_hostRoot.length > 0 && [s rangeOfString:s_hostRoot].location != NSNotFound));
    if (!maybeHost || s_hostPathRe == nil) {
        return s;
    }
    NSArray<NSTextCheckingResult *> *matches = [s_hostPathRe matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    if (matches.count == 0) {
        if (s_hostRoot.length > 0 && [s rangeOfString:s_hostRoot].location != NSNotFound) {
            return [s stringByReplacingOccurrencesOfString:s_hostRoot withString:@"/var/mobile"];
        }
        return s;
    }
    NSMutableString *out = [s mutableCopy];
    for (NSInteger i = (NSInteger)matches.count - 1; i >= 0; i--) {
        NSRange mr = matches[(NSUInteger)i].range;
        NSString *tok = [s substringWithRange:mr];
        NSString *repl = ps_virtualize_nsstring_path_for_app(tok, usePrivatePrefix);
        if (repl == tok || [repl isEqualToString:tok]) {
            if (s_hostRoot.length > 0 && [tok hasPrefix:s_hostRoot]) {
                repl = [@"/var/mobile" stringByAppendingString:[tok substringFromIndex:s_hostRoot.length]];
            } else if ([tok hasPrefix:@"/System/Volumes/Data"]) {
                NSString *stripped = [tok substringFromIndex:20];
                NSString *vStripped = ps_virtualize_nsstring_path_for_app(stripped, usePrivatePrefix);
                if (vStripped != stripped && ![vStripped isEqualToString:stripped]) {
                    repl = vStripped;
                } else {
                    repl = @"/var/mobile";
                }
            } else {
                repl = @"/var/mobile";
            }
        }
        if (repl != nil && ![repl isEqualToString:tok]) {
            [out replaceCharactersInRange:mr withString:repl];
        }
    }
    return [out copy];
}

#define PS_NSERROR_MAX_DEPTH 6

typedef struct {
    const void *ancestors[PS_NSERROR_MAX_DEPTH + 4];
    int count;
} ps_nserror_visit_stack_t;

static inline BOOL ps_nserror_visit_contains(const ps_nserror_visit_stack_t *stack, const void *ptr) {
    if (stack == NULL || ptr == NULL) {
        return NO;
    }
    for (int i = 0; i < stack->count; i++) {
        if (stack->ancestors[i] == ptr) {
            return YES;
        }
    }
    return NO;
}

static inline ps_nserror_visit_stack_t ps_nserror_visit_push(const ps_nserror_visit_stack_t *stack, const void *ptr) {
    ps_nserror_visit_stack_t next = (stack != NULL) ? *stack : (ps_nserror_visit_stack_t){ .ancestors = {0}, .count = 0 };
    if (ptr != NULL && next.count < (int)(sizeof(next.ancestors) / sizeof(next.ancestors[0]))) {
        next.ancestors[next.count++] = ptr;
    }
    return next;
}

static NSError *ps_virtualize_nserror_recursive_inner(NSError *err,
                                                      BOOL usePrivatePrefix,
                                                      int depth,
                                                      const ps_nserror_visit_stack_t *visitStack);

static NSDictionary *ps_virtualize_nserror_dict(NSDictionary *ui,
                                                BOOL usePrivatePrefix,
                                                int depth,
                                                const ps_nserror_visit_stack_t *visitStack,
                                                NSMutableDictionary<NSString *, NSString *> * __strong *parentReplacedStringsPtr);

static id ps_virtualize_nserror_value(id val,
                                      BOOL usePrivatePrefix,
                                      int depth,
                                      const ps_nserror_visit_stack_t *visitStack,
                                      NSMutableDictionary<NSString *, NSString *> * __strong *replacedStringsPtr);

static NSError *ps_virtualize_nserror_recursive(NSError *err, BOOL usePrivatePrefix, int depth) {
    return ps_virtualize_nserror_recursive_inner(err, usePrivatePrefix, depth, NULL);
}

static NSArray *ps_virtualize_nserror_array(NSArray *items,
                                            BOOL usePrivatePrefix,
                                            int depth,
                                            const ps_nserror_visit_stack_t *nextStack,
                                            NSMutableDictionary<NSString *, NSString *> * __strong *replacedStringsPtr) {
    NSMutableArray *mapped = nil;
    for (NSUInteger i = 0; i < items.count; i++) {
        id elem = items[i];
        id newElem = ps_virtualize_nserror_value(elem, usePrivatePrefix, depth + 1, nextStack, replacedStringsPtr);
        if (newElem != elem && newElem != nil) {
            if (mapped == nil) {
                mapped = [items mutableCopy];
            }
            mapped[i] = newElem;
        }
    }
    return mapped;
}

static id ps_virtualize_nserror_value(id val,
                                      BOOL usePrivatePrefix,
                                      int depth,
                                      const ps_nserror_visit_stack_t *visitStack,
                                      NSMutableDictionary<NSString *, NSString *> * __strong *replacedStringsPtr) {
    if (val == nil || depth > PS_NSERROR_MAX_DEPTH) {
        return val;
    }
    if ([val isKindOfClass:[NSURL class]]) {
        NSURL *u = (NSURL *)val;
        if ([u isFileURL]) {
            NSURL *vu = ps_virtualize_nsurl_for_app(u, usePrivatePrefix);
            if (vu != u && vu != nil && ![vu isEqual:u]) {
                ps_record_replaced_path_strings(replacedStringsPtr, u.path, vu.path);
                ps_record_replaced_path_strings(replacedStringsPtr, u.absoluteString, vu.absoluteString);
                return vu;
            }
        }
        return val;
    }
    if ([val isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)val;
        if ([s hasPrefix:@"/"]) {
            NSString *vs = ps_virtualize_nsstring_path_for_app(s, usePrivatePrefix);
            if (vs != s && vs != nil && ![vs isEqualToString:s]) {
                ps_record_replaced_path_strings(replacedStringsPtr, s, vs);
                return vs;
            }
        } else if ([s hasPrefix:@"file:///"]) {
            NSURL *u = [NSURL URLWithString:s];
            if (u != nil && [u isFileURL]) {
                NSURL *vu = ps_virtualize_nsurl_for_app(u, usePrivatePrefix);
                NSString *vAbs = vu.absoluteString;
                if (vu != u && vAbs.length > 0 && ![vAbs isEqualToString:s]) {
                    ps_record_replaced_path_strings(replacedStringsPtr, u.path, vu.path);
                    ps_record_replaced_path_strings(replacedStringsPtr, s, vAbs);
                    return vAbs;
                }
            }
        }
        return val;
    }
    const void *valPtr = (__bridge const void *)val;
    if ([val isKindOfClass:[NSError class]]) {
        if (ps_nserror_visit_contains(visitStack, valPtr)) {
            return val;
        }
        return ps_virtualize_nserror_recursive_inner((NSError *)val, usePrivatePrefix, depth + 1, visitStack);
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        if (depth >= PS_NSERROR_MAX_DEPTH || ps_nserror_visit_contains(visitStack, valPtr)) {
            return val;
        }
        ps_nserror_visit_stack_t nextStack = ps_nserror_visit_push(visitStack, valPtr);
        return ps_virtualize_nserror_dict((NSDictionary *)val, usePrivatePrefix, depth + 1, &nextStack, replacedStringsPtr);
    }
    if ([val isKindOfClass:[NSArray class]]) {
        if (depth >= PS_NSERROR_MAX_DEPTH || ps_nserror_visit_contains(visitStack, valPtr)) {
            return val;
        }
        ps_nserror_visit_stack_t nextStack = ps_nserror_visit_push(visitStack, valPtr);
        NSArray *mapped = ps_virtualize_nserror_array((NSArray *)val, usePrivatePrefix, depth, &nextStack, replacedStringsPtr);
        return (mapped != nil) ? [mapped copy] : val;
    }
    if ([val isKindOfClass:[NSSet class]]) {
        if (depth >= PS_NSERROR_MAX_DEPTH || ps_nserror_visit_contains(visitStack, valPtr)) {
            return val;
        }
        ps_nserror_visit_stack_t nextStack = ps_nserror_visit_push(visitStack, valPtr);
        NSArray *mapped = ps_virtualize_nserror_array([(NSSet *)val allObjects], usePrivatePrefix, depth, &nextStack, replacedStringsPtr);
        return (mapped != nil) ? [NSSet setWithArray:mapped] : val;
    }
    return val;
}

static NSDictionary *ps_virtualize_nserror_dict(NSDictionary *ui,
                                                BOOL usePrivatePrefix,
                                                int depth,
                                                const ps_nserror_visit_stack_t *visitStack,
                                                NSMutableDictionary<NSString *, NSString *> * __strong *parentReplacedStringsPtr) {
    if (ui == nil || ui.count == 0 || depth > PS_NSERROR_MAX_DEPTH) {
        return ui;
    }
    NSMutableDictionary *mappedUI = nil;
    NSMutableDictionary<NSString *, NSString *> *localReplaced = nil;
    for (id key in ui) {
        id val = ui[key];
        id newVal = ps_virtualize_nserror_value(val, usePrivatePrefix, depth, visitStack, &localReplaced);
        if (newVal != val && newVal != nil) {
            if (mappedUI == nil) {
                mappedUI = [ui mutableCopy];
            }
            mappedUI[key] = newVal;
        }
    }
    if (parentReplacedStringsPtr != NULL && localReplaced.count > 0) {
        if (*parentReplacedStringsPtr == nil) {
            *parentReplacedStringsPtr = [NSMutableDictionary dictionary];
        }
        [*parentReplacedStringsPtr addEntriesFromDictionary:localReplaced];
    }
    NSArray<NSString *> *sortedKeys = (localReplaced.count > 0)
        ? [[localReplaced allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            if (a.length > b.length) return NSOrderedAscending;
            if (a.length < b.length) return NSOrderedDescending;
            return NSOrderedSame;
        }]
        : nil;
    for (id key in ui) {
        if (mappedUI != nil && mappedUI[key] != ui[key]) {
            continue;
        }
        id val = ui[key];
        if ([val isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)val;
            if ([s rangeOfString:@"/"].location != NSNotFound) {
                NSString *updated = s;
                if (sortedKeys != nil) {
                    for (NSString *origSub in sortedKeys) {
                        if ([updated rangeOfString:origSub].location != NSNotFound) {
                            updated = [updated stringByReplacingOccurrencesOfString:origSub
                                                                         withString:localReplaced[origSub]];
                        }
                    }
                }
                updated = ps_scrub_host_paths_in_text(updated, usePrivatePrefix);
                if (updated != s && ![updated isEqualToString:s]) {
                    if (mappedUI == nil) {
                        mappedUI = [ui mutableCopy];
                    }
                    mappedUI[key] = updated;
                }
            }
        }
    }
    if (mappedUI == nil) {
        return ui;
    }
    return [mappedUI copy];
}

static NSError *ps_virtualize_nserror_recursive_inner(NSError *err,
                                                      BOOL usePrivatePrefix,
                                                      int depth,
                                                      const ps_nserror_visit_stack_t *visitStack) {
    if (err == nil || depth > PS_NSERROR_MAX_DEPTH || !pt_is_bypass_enabled()) {
        return err;
    }
    const void *errPtr = (__bridge const void *)err;
    if (ps_nserror_visit_contains(visitStack, errPtr)) {
        return err;
    }
    NSDictionary *ui = err.userInfo;
    if (ui == nil || ui.count == 0) {
        return err;
    }
    const void *uiPtr = (__bridge const void *)ui;
    if (ps_nserror_visit_contains(visitStack, uiPtr)) {
        return err;
    }
    ps_nserror_visit_stack_t nextStack = ps_nserror_visit_push(visitStack, errPtr);
    nextStack = ps_nserror_visit_push(&nextStack, uiPtr);
    NSDictionary *newUI = ps_virtualize_nserror_dict(ui, usePrivatePrefix, depth, &nextStack, NULL);
    if (newUI == ui || newUI == nil) {
        return err;
    }
    return [NSError errorWithDomain:err.domain code:err.code userInfo:newUI];
}

static inline void ps_set_cocoa_error(NSError **error, NSInteger code) {
    if (error != NULL) {
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:code userInfo:nil];
    }
}

__attribute__((visibility("hidden")))
void ps_assign_virtualized_nserror(NSError * __autoreleasing *outError,
                                   NSError *rawError,
                                   BOOL usePrivatePrefix,
                                   BOOL forceVirtualize,
                                   const void *caller) {
    if (outError == NULL) {
        return;
    }
    if (rawError != nil && pt_is_bypass_enabled() &&
        (forceVirtualize || !ps_is_effective_system_or_playtools_caller(caller))) {
        *outError = ps_virtualize_nserror_recursive(rawError, usePrivatePrefix, 0);
    } else {
        *outError = rawError;
    }
}

static BOOL ps_assign_virtualized_cferror(CFErrorRef *outError,
                                          CFErrorRef CF_CONSUMED rawError,
                                          BOOL usePrivatePrefix,
                                          BOOL forceVirtualize,
                                          const void *caller);

__attribute__((visibility("hidden"))) BOOL ps_is_hidden_path(NSString *path, const void *caller) {
    if (path == nil || path.length == 0) {
        return NO;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        const char *utf8 = [path UTF8String];
        return (utf8 != NULL && pt_is_hidden_path(utf8, caller));
    }
    if (raw[0] != '/' || strstr(raw, "/..") != NULL) {
        char vbuf[PATH_MAX];
        const char *resolved = NULL;
        int isSys = -1;
        pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_cached_caller(
            AT_FDCWD, raw, caller, vbuf, sizeof(vbuf), &resolved, &isSys, NO);
        return (disp == PT_FS_PATH_HIDDEN);
    }
    return pt_is_hidden_path(raw, caller);
}

static BOOL ps_is_sensitive_or_hidden_nsstring(NSString *path, const void *caller) {
    if (path == nil || path.length == 0) {
        return NO;
    }
    char raw[PATH_MAX];
    if (!CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw))) {
        const char *utf8 = [path UTF8String];
        if (utf8 == NULL) {
            return NO;
        }
        return pt_is_hidden_path(utf8, caller) ||
               (utf8[0] == '/' && pt_is_sensitive_host_fd_path(utf8, caller)) ||
               pt_is_hidden_dyld_image_name(utf8);
    }
    if (raw[0] == '/') {
        if (pt_is_sensitive_host_fd_path(raw, caller) || pt_is_hidden_dyld_image_name(raw)) {
            return YES;
        }
        return pt_is_hidden_path(raw, caller);
    }
    return ps_is_hidden_path(path, caller);
}

static void ps_prepare_fm_url_for_modify(NSURL *url,
                                         const void *caller,
                                         NSURL * __autoreleasing *outResolvedURL,
                                         BOOL *outIsHidden,
                                         BOOL *outIsAncestor) {
    BOOL hidden = NO;
    BOOL ancestor = NO;
    NSURL *resolvedURL = url;
    if (url != nil && [url isFileURL]) {
        NSString *origPath = url.path;
        NSString *resolvedPath = origPath;
        ps_prepare_fm_path(origPath, caller, &resolvedPath, &hidden, &ancestor);
        if (!hidden && !ancestor) {
            if (resolvedPath != nil && resolvedPath != origPath && ![resolvedPath isEqualToString:origPath]) {
                resolvedURL = ps_rebuild_file_nsurl(url, resolvedPath);
            }
            NSString *finalPath = [resolvedURL isFileURL] ? resolvedURL.path : nil;
            if (ps_is_hidden_path(ps_strip_iossupport_nsstring(finalPath), caller)) {
                hidden = YES;
            } else if (ps_is_virtual_ancestor_nsstring(origPath) || ps_is_virtual_ancestor_nsstring(finalPath)) {
                ancestor = YES;
            }
        }
    }
    if (outResolvedURL) *outResolvedURL = resolvedURL;
    if (outIsHidden) *outIsHidden = hidden;
    if (outIsAncestor) *outIsAncestor = ancestor;
}

static NSString *ps_finalize_sanitized_nsstring_path(NSString *orig,
                                                     NSString *result,
                                                     BOOL isSysCaller,
                                                     const void *caller) {
    if (result == nil || isSysCaller || !pt_is_bypass_enabled()) {
        return result;
    }
    NSString *virt = ps_virtualize_nsstring_path_for_app(result, NO);
    if (virt != nil && ps_is_sensitive_or_hidden_nsstring(virt, caller)) {
        NSString *safeOrig = (orig != nil) ? ps_virtualize_nsstring_path_for_app(orig, NO) : nil;
        if (safeOrig != nil && !ps_is_sensitive_or_hidden_nsstring(safeOrig, caller)) {
            return safeOrig;
        }
        return ps_scrub_host_paths_in_text(safeOrig ?: virt, NO);
    }
    return virt;
}

static NSURL *ps_finalize_sanitized_nsurl(NSURL *origURL,
                                          NSURL *resultURL,
                                          BOOL isSysCaller,
                                          const void *caller) {
    if (resultURL == nil || ![resultURL isFileURL] || isSysCaller || !pt_is_bypass_enabled()) {
        return resultURL;
    }
    NSURL *virtURL = ps_virtualize_nsurl_for_app(resultURL, NO);
    NSString *vp = [virtURL isFileURL] ? virtURL.path : nil;
    if (vp.length > 0 && ps_is_sensitive_or_hidden_nsstring(vp, caller)) {
        NSURL *safeOrig = (origURL != nil) ? ps_virtualize_nsurl_for_app(origURL, NO) : nil;
        NSString *sp = [safeOrig isFileURL] ? safeOrig.path : nil;
        if (sp.length > 0 && !ps_is_sensitive_or_hidden_nsstring(sp, caller)) {
            return safeOrig;
        }
        NSString *scrubbed = ps_scrub_host_paths_in_text(sp ?: vp, NO);
        return ps_rebuild_file_nsurl(origURL ?: resultURL, scrubbed);
    }
    return virtURL;
}

__attribute__((visibility("hidden")))
@interface PSResolvedPreviewItem : NSObject
@property (nonatomic, strong) id target;
@property (nonatomic, strong) NSURL *resolvedURL;
@end

@implementation PSResolvedPreviewItem

- (NSURL *)previewItemURL {
    return _resolvedURL;
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(previewItemURL)) {
        return YES;
    }
    return [_target respondsToSelector:aSelector] || [super respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if ([_target respondsToSelector:aSelector]) {
        return _target;
    }
    return [super forwardingTargetForSelector:aSelector];
}

@end

static id ps_resolve_ql_preview_item(id item) {
    if (item == nil) {
        return nil;
    }
    if ([item isKindOfClass:[NSURL class]]) {
        return ps_resolve_virtual_nsurl((NSURL *)item);
    }
    SEL urlSel = @selector(previewItemURL);
    if ([item respondsToSelector:urlSel]) {
        NSURL *origURL = ((NSURL *(*)(id, SEL))objc_msgSend)(item, urlSel);
        if ([origURL isKindOfClass:[NSURL class]] && [origURL isFileURL]) {
            NSURL *resolved = ps_resolve_virtual_nsurl(origURL);
            if (resolved != nil && resolved != origURL && ![resolved isEqual:origURL]) {
                PSResolvedPreviewItem *wrapped = [[PSResolvedPreviewItem alloc] init];
                wrapped.target = item;
                wrapped.resolvedURL = resolved;
                return wrapped;
            }
        }
    }
    return item;
}

__attribute__((visibility("hidden"))) const char kPSQLProxyAssocKey = 0;

__attribute__((visibility("hidden")))
@interface PSQLDataSourceProxy : NSObject
@property (nonatomic, weak) id target;
@end

@implementation PSQLDataSourceProxy

- (NSInteger)numberOfPreviewItemsInPreviewController:(id)controller {
    id ds = self.target;
    SEL sel = @selector(numberOfPreviewItemsInPreviewController:);
    if (ds != nil && [ds respondsToSelector:sel]) {
        return ((NSInteger (*)(id, SEL, id))objc_msgSend)(ds, sel, controller);
    }
    return 0;
}

- (id)previewController:(id)controller previewItemAtIndex:(NSInteger)index {
    id ds = self.target;
    SEL sel = @selector(previewController:previewItemAtIndex:);
    if (ds != nil && [ds respondsToSelector:sel]) {
        id item = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)(ds, sel, controller, index);
        return ps_resolve_ql_preview_item(item);
    }
    return nil;
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(numberOfPreviewItemsInPreviewController:) ||
        aSelector == @selector(previewController:previewItemAtIndex:)) {
        return YES;
    }
    id ds = self.target;
    return (ds != nil && [ds respondsToSelector:aSelector]) || [super respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    id ds = self.target;
    if (ds != nil && [ds respondsToSelector:aSelector]) {
        return ds;
    }
    return [super forwardingTargetForSelector:aSelector];
}

@end


__attribute__((visibility("hidden"))) NSString *ps_normalize_virtual_ancestor_nsstring(NSString *path) {
    NSString *norm = ps_resolve_virtual_nsstring_path(path);
    if ([norm hasPrefix:@"/private/"]) {
        norm = [norm substringFromIndex:8];
    }
    while (norm.length > 1 && [norm hasSuffix:@"/"]) {
        norm = [norm substringToIndex:norm.length - 1];
    }
    return norm;
}

static NSURL *ps_sanitize_file_path_nsurl(NSURL *url,
                                          BOOL usePrivatePrefix,
                                          const void *caller,
                                          BOOL *outHidden) {
    if (outHidden != NULL) {
        *outHidden = NO;
    }
    if (url == nil || ![url isFileURL]) {
        return url;
    }
    NSString *resPath = [url path];
    if (resPath.length > 0) {
        if (ps_is_hidden_path(resPath, caller)) {
            if (outHidden != NULL) {
                *outHidden = YES;
            }
            return nil;
        }
        if (ps_is_virtual_ancestor_nsstring(resPath)) {
            return ps_rebuild_file_nsurl(url, ps_normalize_virtual_ancestor_nsstring(resPath));
        }
    }
    NSURL *virt = ps_virtualize_nsurl_for_app(url, usePrivatePrefix);
    if (virt != nil && virt != url && ![virt isEqual:url]) {
        return virt;
    }
    return url;
}

static CFURLRef ps_CFURLCreateFilePathURL(CFAllocatorRef allocator,
                                          CFURLRef url,
                                          CFErrorRef *error) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    if (url == NULL ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCreateFilePathURL(allocator, url, error);
    }
    CFURLRef outRef = NULL;
    @autoreleasepool {
        NSURL *nsIn = (__bridge NSURL *)url;
        BOOL usePrivatePrefix = NO;
        CFURLRef queryURL = url;
        __attribute__((objc_precise_lifetime)) NSURL *resolved = nil;
        if ([nsIn isFileURL]) {
            NSString *origPath = [nsIn path];
            BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
            usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
            resolved = ps_resolve_virtual_nsurl(nsIn);
            NSString *resolvedPath = [resolved isFileURL] ? [resolved path] : nil;
            NSString *sanResolvedPath = ps_strip_iossupport_nsstring(resolvedPath);
            if ((origPath != nil && ps_is_hidden_path(origPath, caller)) ||
                (sanResolvedPath != nil && ps_is_hidden_path(sanResolvedPath, caller))) {
                if (error != NULL) {
                    *error = CFErrorCreate(allocator,
                                           (__bridge CFStringRef)NSCocoaErrorDomain,
                                           NSFileReadNoSuchFileError,
                                           NULL);
                }
                return NULL;
            }
            if (!wasVirtual &&
                (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
                NSURL *anc = ps_rebuild_file_nsurl(nsIn, ps_normalize_virtual_ancestor_nsstring(origPath ?: resolvedPath));
                return (__bridge_retained CFURLRef)anc;
            }
            if (resolved != nil && resolved != nsIn) {
                queryURL = (__bridge CFURLRef)resolved;
            }
        }
        CFURLRef result = CFURLCreateFilePathURL(allocator, queryURL, error);
        if (result == NULL) {
            return NULL;
        }
        NSURL *nsResult = (__bridge NSURL *)result;
        BOOL isHidden = NO;
        NSURL *sanitized = ps_sanitize_file_path_nsurl(nsResult, usePrivatePrefix, caller, &isHidden);
        if (isHidden) {
            if (error != NULL) {
                *error = CFErrorCreate(allocator,
                                       (__bridge CFStringRef)NSCocoaErrorDomain,
                                       NSFileReadNoSuchFileError,
                                       NULL);
            }
            CFRelease(result);
            return NULL;
        }
        if (sanitized != nil && sanitized != nsResult) {
            CFRelease(result);
            outRef = (__bridge_retained CFURLRef)sanitized;
        } else {
            outRef = result;
        }
    }
    return outRef;
}

PT_INTERPOSE(ps_CFURLCreateFilePathURL, CFURLCreateFilePathURL)

@interface PSSwizzleHooks (PlayShadowNSURLFilePath)
- (NSURL *) pm_filePathURL;
+ (id) pm_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys fromBookmarkData:(NSData *)bookmarkData;
+ (id) pm_URLByResolvingBookmarkData:(NSData *)bookmarkData options:(NSURLBookmarkResolutionOptions)options relativeToURL:(NSURL *)relativeURL bookmarkDataIsStale:(BOOL *)isStale error:(NSError **)error;
- (id) pm_initByResolvingBookmarkData:(NSData *)bookmarkData options:(NSURLBookmarkResolutionOptions)options relativeToURL:(NSURL *)relativeURL bookmarkDataIsStale:(BOOL *)isStale error:(NSError **)error __attribute__((objc_method_family(init)));
- (NSData *) pm_bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)options includingResourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys relativeToURL:(NSURL *)relativeURL error:(NSError **)error;
@end


@implementation PSSwizzleHooks (PlayShadowFS)

static inline BOOL ps_has_hidden_fs_substring(NSString *s) {
    if (s.length == 0) {
        return NO;
    }
    const char *utf8 = [s UTF8String];
    if (__builtin_expect(utf8 != NULL, 1)) {
        size_t len = strlen(utf8);
        size_t end = len;
        while (end > 0U && utf8[end - 1U] == '/') {
            end--;
        }
        if (end > 0U) {
            size_t start = end;
            while (start > 0U && utf8[start - 1U] != '/') {
                start--;
            }
            if (end == len) {
                if (pt_is_hidden_runtime_artifact_name_cstr(utf8 + start)) {
                    return YES;
                }
            } else {
                size_t clen = end - start;
                char comp_buf[NAME_MAX + 1];
                if (clen < sizeof(comp_buf)) {
                    memcpy(comp_buf, utf8 + start, clen);
                    comp_buf[clen] = '\0';
                    if (pt_is_hidden_runtime_artifact_name_cstr(comp_buf)) {
                        return YES;
                    }
                } else {
                    const char *baseC = [[s lastPathComponent] UTF8String];
                    if (baseC != NULL && pt_is_hidden_runtime_artifact_name_cstr(baseC)) {
                        return YES;
                    }
                }
            }
        }
        for (const char *p = utf8; *p != '\0'; p++) {
            unsigned char raw = (unsigned char)*p;
            if (raw == '.') {
                if (strncasecmp(p, ".pt_sysver_", 11) == 0 ||
                    strncasecmp(p, ".pt_coderes_", 12) == 0 ||
                    strncasecmp(p, ".pt_info_", 9) == 0 ||
                    strncasecmp(p, ".pt_metallib_", 13) == 0) {
                    return YES;
                }
                continue;
            }
            unsigned char c = raw | 0x20U;
            if (c == 'p' && strncasecmp(p, "PlayTools", 9) == 0) {
                return YES;
            }
            if (c == 'a' && strncasecmp(p, "AKInterface", 11) == 0) {
                return YES;
            }
            if (c == 'u' && strncasecmp(p, "UserPlugins", 11) == 0) {
                return YES;
            }
        }
        return NO;
    }
    const char *baseC = [[s lastPathComponent] UTF8String];
    if (baseC != NULL && pt_is_hidden_runtime_artifact_name_cstr(baseC)) {
        return YES;
    }
    return ([s rangeOfString:@"PlayTools" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@"Playtools.strings" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@"AKInterface" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@"UserPlugins" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@".pt_sysver_" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@".pt_coderes_" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@".pt_info_" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [s rangeOfString:@".pt_metallib_" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

static NSArray<NSString *> *ps_filter_dir_items(NSArray<NSString *> *items, NSString *baseDir, const void *caller) {
    if (items == nil || items.count == 0 || ps_is_effective_system_or_playtools_caller(caller)) {
        return items;
    }
    NSMutableArray<NSString *> *filtered = nil;
    NSUInteger count = items.count;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *item = items[i];
        BOOL hide = NO;
        if (baseDir.length > 0) {
            NSString *childPath = [baseDir stringByAppendingPathComponent:item];
            hide = ps_is_hidden_path(childPath, caller);
        } else {
            hide = ps_has_hidden_fs_substring(item);
        }
        if (hide) {
            if (filtered == nil) {
                filtered = [NSMutableArray arrayWithCapacity:count];
                for (NSUInteger j = 0; j < i; j++) {
                    [filtered addObject:items[j]];
                }
            }
            continue;
        }
        if (filtered != nil) {
            [filtered addObject:item];
        }
    }
    return (filtered != nil) ? [filtered copy] : items;
}

static inline BOOL ps_is_hidden_url_item(NSString *itemPath, const void *caller) {
    if (itemPath.length == 0) {
        return NO;
    }
    if ([itemPath hasPrefix:@"/"]) {
        return ps_is_hidden_path(itemPath, caller);
    }
    if (ps_has_hidden_fs_substring(itemPath)) {
        return YES;
    }
    return ps_is_hidden_path(itemPath, caller);
}

static NSArray<NSString *> *ps_fm_dir_list_at_path(id fm,
                                                     NSString *path,
                                                     SEL swzSel,
                                                     BOOL hasError,
                                                     NSError **error,
                                                     const void *caller) {
    NSString *origPath = path;
    BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
    BOOL usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
    path = ps_resolve_virtual_nsstring_path(path);
    BOOL hidden = ps_is_hidden_path(path, caller);
    BOOL ancestor = ps_is_virtual_ancestor_nsstring(path);
    if (hidden || ancestor) {
        if (hasError) {
            ps_set_cocoa_error(error, ancestor ? NSFileReadNoPermissionError : NSFileReadNoSuchFileError);
        }
        return nil;
    }
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = (hasError && error != NULL) ? &localErr : NULL;
    NSArray<NSString *> *items = hasError
        ? ((NSArray<NSString *> *(*)(id, SEL, NSString *, NSError * __autoreleasing *))objc_msgSend)(fm, swzSel, path, errPtr)
        : ((NSArray<NSString *> *(*)(id, SEL, NSString *))objc_msgSend)(fm, swzSel, path);
    if (hasError && items == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    NSString *baseDir = (path.length > 0 && ![path hasPrefix:@"/"])
        ? [[fm pm_currentDirectoryPath] stringByAppendingPathComponent:path]
        : path;
    return ps_filter_dir_items(items, baseDir, caller);
}

- (NSArray<NSString *> *) pm_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    return ps_fm_dir_list_at_path(self, path, @selector(pm_contentsOfDirectoryAtPath:error:), YES, error, __builtin_return_address(0));
}

- (NSArray<NSString *> *) pm_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    return ps_fm_dir_list_at_path(self, path, @selector(pm_subpathsOfDirectoryAtPath:error:), YES, error, __builtin_return_address(0));
}

- (NSArray<NSString *> *) pm_subpathsAtPath:(NSString *)path {
    return ps_fm_dir_list_at_path(self, path, @selector(pm_subpathsAtPath:), NO, NULL, __builtin_return_address(0));
}

static const uint8_t kPSEnumVirtualModeKey = 0;
static const uint8_t kPSEnumBasePathKey = 0;

- (NSArray<NSURL *> *) pm_contentsOfDirectoryAtURL:(NSURL *)url includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys options:(NSDirectoryEnumerationOptions)mask error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    NSString *origPath = [url isFileURL] ? url.path : nil;
    BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
    BOOL usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
    NSURL *resolvedURL = ps_resolve_virtual_nsurl(url);
    if ([resolvedURL isFileURL] &&
        (ps_is_hidden_path(resolvedURL.path, caller) || ps_is_virtual_ancestor_nsstring(resolvedURL.path))) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:ps_is_virtual_ancestor_nsstring(resolvedURL.path) ? NSFileReadNoPermissionError : NSFileReadNoSuchFileError
                                     userInfo:nil];
        }
        return nil;
    }
    NSError *localErr = nil;
    NSArray<NSURL *> *items = [self pm_contentsOfDirectoryAtURL:resolvedURL
                                    includingPropertiesForKeys:keys
                                                       options:mask
                                                         error:(error != NULL ? &localErr : NULL)];
    if (items == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (items != nil && (isAppCaller || wasVirtual)) {
        NSMutableArray<NSURL *> *filtered = [NSMutableArray arrayWithCapacity:items.count];
        for (NSURL *item in items) {
            NSString *itemPath = item.path ?: @"";
            if (isAppCaller && ps_is_hidden_url_item(itemPath, caller)) {
                continue;
            }
            [filtered addObject:ps_virtualize_nsurl_for_app(item, usePrivatePrefix)];
        }
        return [filtered copy];
    }
    return items;
}

- (NSDirectoryEnumerator<NSString *> *) pm_enumeratorAtPath:(NSString *)path {
    const void *caller = __builtin_return_address(0);
    path = ps_resolve_virtual_nsstring_path(path);
    if (ps_is_hidden_path(path, caller) || ps_is_virtual_ancestor_nsstring(path)) {
        return nil;
    }
    NSDirectoryEnumerator<NSString *> *enumerator = [self pm_enumeratorAtPath:path];
    if (enumerator != nil && path.length > 0) {
        NSString *baseDir = ![path hasPrefix:@"/"]
            ? [[self pm_currentDirectoryPath] stringByAppendingPathComponent:path]
            : path;
        if (baseDir.length > 0) {
            objc_setAssociatedObject(enumerator, &kPSEnumBasePathKey, baseDir, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
    return enumerator;
}

- (id) pm_ps_allDescendantNextObject {
    const void *caller = __builtin_return_address(0);
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
    NSString *baseDir = isAppCaller ? objc_getAssociatedObject(self, &kPSEnumBasePathKey) : nil;
    while (YES) {
        id obj = [self pm_ps_allDescendantNextObject];
        if (obj == nil || ![obj isKindOfClass:[NSString class]]) {
            return obj;
        }
        if (isAppCaller) {
            NSString *rel = (NSString *)obj;
            if (baseDir.length > 0) {
                NSString *fullPath = [baseDir stringByAppendingPathComponent:rel];
                if (ps_is_hidden_path(fullPath, caller)) {
                    continue;
                }
            } else if (ps_has_hidden_fs_substring(rel)) {
                continue;
            }
        }
        return obj;
    }
}

- (NSDirectoryEnumerator<NSURL *> *) pm_enumeratorAtURL:(NSURL *)url
                             includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys
                                                options:(NSDirectoryEnumerationOptions)mask
                                           errorHandler:(BOOL (^)(NSURL *url, NSError *error))handler {
    const void *caller = __builtin_return_address(0);
    NSString *origPath = [url isFileURL] ? url.path : nil;
    BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
    BOOL usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
    NSURL *resolvedURL = ps_resolve_virtual_nsurl(url);
    if ([resolvedURL isFileURL] &&
        (ps_is_hidden_path(resolvedURL.path, caller) || ps_is_virtual_ancestor_nsstring(resolvedURL.path))) {
        return nil;
    }
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
    BOOL (^wrappedHandler)(NSURL *, NSError *) = handler;
    if (handler != nil && pt_is_bypass_enabled() && (wasVirtual || isAppCaller)) {
        BOOL (^origHandler)(NSURL *, NSError *) = [handler copy];
        wrappedHandler = ^BOOL(NSURL *errURL, NSError *err) {
            if ([errURL isFileURL] && ps_is_hidden_url_item(errURL.path ?: @"", caller)) {
                return YES;
            }
            NSURL *virtURL = [errURL isFileURL] ? ps_virtualize_nsurl_for_app(errURL, usePrivatePrefix) : errURL;
            NSError *virtErr = ps_virtualize_nserror_recursive(err, usePrivatePrefix, 0);
            return origHandler(virtURL, virtErr);
        };
    }
    NSDirectoryEnumerator<NSURL *> *enumerator = [self pm_enumeratorAtURL:resolvedURL
                                               includingPropertiesForKeys:keys
                                                                  options:mask
                                                             errorHandler:wrappedHandler];
    if (enumerator != nil && (isAppCaller || wasVirtual)) {
        objc_setAssociatedObject(enumerator, &kPSEnumVirtualModeKey, @(usePrivatePrefix ? 2 : 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return enumerator;
}

- (id) pm_urlDirEnumeratorNextObject {
    const void *caller = __builtin_return_address(0);
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
    NSNumber *modeNum = objc_getAssociatedObject(self, &kPSEnumVirtualModeKey);
    while (YES) {
        id obj = [self pm_urlDirEnumeratorNextObject];
        if (obj == nil || ![obj isKindOfClass:[NSURL class]]) {
            return obj;
        }
        NSURL *item = (NSURL *)obj;
        if (isAppCaller && [item isFileURL]) {
            NSString *itemPath = item.path ?: @"";
            if (ps_is_hidden_url_item(itemPath, caller)) {
                continue;
            }
        }
        if (modeNum != nil) {
            return ps_virtualize_nsurl_for_app(item, modeNum.intValue == 2);
        }
        return item;
    }
}

static BOOL ps_is_valid_reverse_dns_ident(NSString *ident,
                                            NSUInteger maxLen,
                                            BOOL requireTrimmed,
                                            BOOL blockGroupAndGlobal) {
    if (![ident isKindOfClass:[NSString class]] || ident.length == 0 || ident.length > maxLen) {
        return NO;
    }
    if (requireTrimmed) {
        NSString *trimmed = [ident stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![trimmed isEqualToString:ident]) {
            return NO;
        }
    }
    if ([ident hasPrefix:@"."] || [ident containsString:@".."]) {
        return NO;
    }
    for (NSUInteger i = 0; i < ident.length; i++) {
        unichar ch = [ident characterAtIndex:i];
        BOOL ok = ((ch >= '0' && ch <= '9') ||
                   (ch >= 'A' && ch <= 'Z') ||
                   (ch >= 'a' && ch <= 'z') ||
                   ch == '.' || ch == '-' || ch == '_');
        if (!ok) {
            return NO;
        }
    }
    NSString *lower = [ident lowercaseString];
    if ([lower isEqualToString:@"app.makedie"] ||
        [lower isEqualToString:@"io.playcover"] ||
        [lower isEqualToString:@"com.apple"] ||
        [lower hasPrefix:@"app.makedie."] ||
        [lower hasPrefix:@"io.playcover."] ||
        [lower hasPrefix:@"com.apple."]) {
        return NO;
    }
    if (blockGroupAndGlobal &&
        ([lower isEqualToString:@".globalpreferences"] ||
         [lower hasPrefix:@"group.app.makedie."] ||
         [lower hasPrefix:@"group.io.playcover."] ||
         [lower hasPrefix:@"group.com.apple."])) {
        return NO;
    }
    return YES;
}

static BOOL ps_is_safe_declared_app_group_id(NSString *rawGroupID) {
    return ps_is_valid_reverse_dns_ident(rawGroupID, 128, YES, YES);
}

static BOOL ps_is_valid_guest_bundle_id_for_app_groups(NSString *bid) {
    return ps_is_valid_reverse_dns_ident(bid, 255, NO, NO);
}

static NSString *ps_resolve_guest_bundle_id_for_app_groups(void) {
    char bid[256];
    bid[0] = '\0';
    if (pt_read_main_bundle_id_early(bid, sizeof(bid)) && bid[0] != '\0') {
        NSString *early = [NSString stringWithUTF8String:bid];
        if (ps_is_valid_guest_bundle_id_for_app_groups(early)) {
            return early;
        }
    }
    NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
    if (ps_is_valid_guest_bundle_id_for_app_groups(mainBid)) {
        return mainBid;
    }
    return nil;
}

static void ps_add_declared_groups_from_value(NSMutableSet<NSString *> *dest, id rawValue) {
    if ([rawValue isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rawValue) {
            if ([item isKindOfClass:[NSString class]] && ps_is_safe_declared_app_group_id((NSString *)item)) {
                [dest addObject:(NSString *)item];
            }
        }
    } else if ([rawValue isKindOfClass:[NSString class]] && ps_is_safe_declared_app_group_id((NSString *)rawValue)) {
        [dest addObject:(NSString *)rawValue];
    }
}

static NSSet<NSString *> *ps_declared_application_groups(void) {
    static NSSet<NSString *> *s_declared = nil;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        NSMutableSet<NSString *> *groups = [NSMutableSet set];
        pt_enter_internal_scope();
        const char *userRoot = pt_get_host_user_root_cstr();
        NSString *bid = ps_resolve_guest_bundle_id_for_app_groups();
        const char *bidC = [bid UTF8String];
        if (userRoot != NULL && userRoot[0] == '/' && bidC != NULL && bidC[0] != '\0') {
            char entPath[PATH_MAX];
            int n = snprintf(entPath, sizeof(entPath),
                             "%s/Library/Containers/app.makedie.MacOver/Entitlements/%s.plist",
                             userRoot, bidC);
            if (n > 0 && (size_t)n < sizeof(entPath)) {
                int fd = pt_orig_open_nocancel(entPath, O_RDONLY);
                if (fd >= 0) {
                    size_t len = 0;
                    size_t mapSize = 0;
                    uint8_t *bytes = pt_read_fd_plist_bytes(fd, &len, &mapSize);
                    close(fd);
                    if (bytes != NULL && len > 0) {
                        NSData *data = [NSData dataWithBytes:bytes length:len];
                        munmap(bytes, mapSize);
                        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                             options:NSPropertyListImmutable
                                                                              format:nil
                                                                               error:nil];
                        if ([plist isKindOfClass:[NSDictionary class]]) {
                            ps_add_declared_groups_from_value(
                                groups, ((NSDictionary *)plist)[@"com.apple.security.application-groups"]);
                        }
                    } else if (bytes != NULL) {
                        munmap(bytes, mapSize);
                    }
                }
            }
        }
        SecTaskRef selfTask = SecTaskCreateFromSelf(kCFAllocatorDefault);
        if (selfTask != NULL) {
            CFTypeRef liveGroups = SecTaskCopyValueForEntitlement(
                selfTask, CFSTR("com.apple.security.application-groups"), NULL);
            if (liveGroups != NULL) {
                ps_add_declared_groups_from_value(groups, (__bridge id)liveGroups);
                CFRelease(liveGroups);
            }
            CFRelease(selfTask);
        }
        pt_leave_internal_scope();
        s_declared = [groups copy];
    });
    return s_declared ?: [NSSet set];
}

- (NSURL *) pm_ps_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    const void *caller = __builtin_return_address(0);
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    if (!ps_is_safe_declared_app_group_id(groupIdentifier)) {
        return isSys ? [self pm_ps_containerURLForSecurityApplicationGroupIdentifier:groupIdentifier] : nil;
    }
    NSSet<NSString *> *declared = ps_declared_application_groups();
    if (![declared containsObject:groupIdentifier]) {
        return isSys ? [self pm_ps_containerURLForSecurityApplicationGroupIdentifier:groupIdentifier] : nil;
    }

    pt_ensure_data_container_map();
    char baseRoot[PATH_MAX];
    baseRoot[0] = '\0';
    size_t rootLen = atomic_load_explicit(&s_real_group_containers_root_len, memory_order_acquire);
    if (rootLen > 0 && rootLen < sizeof(baseRoot)) {
        memcpy(baseRoot, s_real_group_containers_root, rootLen + 1U);
    } else {
        const char *userRoot = pt_get_host_user_root_cstr();
        NSString *bid = ps_resolve_guest_bundle_id_for_app_groups();
        const char *bidC = [bid UTF8String];
        if (userRoot == NULL || userRoot[0] != '/' || bidC == NULL || bidC[0] == '\0') {
            return nil;
        }
        int rn = snprintf(baseRoot, sizeof(baseRoot),
                          "%s/Library/Containers/app.makedie.MacOver/AppGroups/%s",
                          userRoot, bidC);
        if (rn <= 0 || (size_t)rn >= sizeof(baseRoot)) {
            return nil;
        }
    }

    const char *groupC = [groupIdentifier UTF8String];
    if (groupC == NULL || groupC[0] == '\0') {
        return nil;
    }
    char raw[PATH_MAX];
    int gn = snprintf(raw, sizeof(raw), "%s/%s", baseRoot, groupC);
    if (gn <= 0 || (size_t)gn >= sizeof(raw)) {
        return nil;
    }

    CFStringRef cfReal = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, raw);
    if (cfReal == NULL) {
        return nil;
    }
    NSString *realStr = (__bridge_transfer NSString *)cfReal;

    BOOL dirReady = NO;
    pt_enter_internal_scope();
    @try {
        struct stat st;
        if (lstat(raw, &st) == 0) {
            dirReady = S_ISDIR(st.st_mode) ? YES : NO;
        } else {
            if (mkdir(raw, 0700) == 0 || errno == EEXIST) {
                if (lstat(raw, &st) == 0 && S_ISDIR(st.st_mode)) {
                    dirReady = YES;
                }
            } else if (errno == ENOENT) {
                (void)[self pm_createDirectoryAtPath:realStr
                         withIntermediateDirectories:YES
                                          attributes:@{ NSFilePosixPermissions: @(0700) }
                                               error:nil];
                if (lstat(raw, &st) == 0 && S_ISDIR(st.st_mode)) {
                    dirReady = YES;
                }
            }
        }
    } @finally {
        pt_leave_internal_scope();
    }
    if (!dirReady) {
        return nil;
    }

    char virtBuf[PATH_MAX];
    const char *virt = pt_register_and_virtualize_group_container(raw, virtBuf, sizeof(virtBuf), YES);
    if (pt_is_bypass_enabled() &&
        !isSys &&
        virt != NULL &&
        virt != raw) {
        CFStringRef cfVirt = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, virt);
        if (cfVirt != NULL) {
            NSString *virtStr = (__bridge_transfer NSString *)cfVirt;
            return [NSURL fileURLWithPath:virtStr isDirectory:YES];
        }
    }
    return [NSURL fileURLWithPath:realStr isDirectory:YES];
}


__attribute__((visibility("hidden"))) NSString *ps_normalize_virtual_ancestor_nsstring(NSString *path);

#define PT_NSFILE_PROTECTION_WHEN_USER_INACTIVE @"NSFileProtectionCompleteWhenUserInactive"
#define PT_DATA_WRITING_FP_WHEN_USER_INACTIVE ((NSDataWritingOptions)0x50000000UL)

static NSString *ps_file_protection_for_dpclass(int dpclass) {
    switch (dpclass) {
        case 1:
            return NSFileProtectionComplete;
        case 2:
            return NSFileProtectionCompleteUnlessOpen;
        case 4:
            return NSFileProtectionNone;
        case 7:
            return pt_is_compat13_7_active()
                ? NSFileProtectionCompleteUntilFirstUserAuthentication
                : PT_NSFILE_PROTECTION_WHEN_USER_INACTIVE;
        case 3:
        default:
            return NSFileProtectionCompleteUntilFirstUserAuthentication;
    }
}

static int ps_dpclass_from_file_protection(id val) {
    if (![val isKindOfClass:[NSString class]]) {
        return 0;
    }
    NSString *s = (NSString *)val;
    if ([s isEqualToString:NSFileProtectionComplete] ||
        [s isEqualToString:NSURLFileProtectionComplete]) {
        return 1;
    }
    if ([s isEqualToString:NSFileProtectionCompleteUnlessOpen] ||
        [s isEqualToString:NSURLFileProtectionCompleteUnlessOpen]) {
        return 2;
    }
    if ([s isEqualToString:NSFileProtectionCompleteUntilFirstUserAuthentication] ||
        [s isEqualToString:NSURLFileProtectionCompleteUntilFirstUserAuthentication]) {
        return 3;
    }
    if ([s isEqualToString:NSFileProtectionNone] ||
        [s isEqualToString:NSURLFileProtectionNone]) {
        return 4;
    }
    if ([s isEqualToString:PT_NSFILE_PROTECTION_WHEN_USER_INACTIVE]) {
        return pt_is_compat13_7_active() ? 3 : 7;
    }
    return 0;
}

static int ps_dpclass_from_data_writing_options(NSDataWritingOptions opts, NSDataWritingOptions *outStripped) {
    NSDataWritingOptions protMask = opts & NSDataWritingFileProtectionMask;
    if (outStripped != NULL) {
        *outStripped = opts & ~NSDataWritingFileProtectionMask;
    }
    if (protMask == NSDataWritingFileProtectionNone) {
        return 4;
    }
    if (protMask == NSDataWritingFileProtectionComplete) {
        return 1;
    }
    if (protMask == NSDataWritingFileProtectionCompleteUnlessOpen) {
        return 2;
    }
    if (protMask == NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication) {
        return 3;
    }
    if (protMask == PT_DATA_WRITING_FP_WHEN_USER_INACTIVE) {
        return pt_is_compat13_7_active() ? 3 : 7;
    }
    return 0;
}

static NSString *ps_synthesized_file_protection_for_path(NSString *path, BOOL isDirectory) {
    (void)isDirectory;
    if (path.length > 0) {
        char raw[PATH_MAX];
        struct stat st;
        if (CFStringGetFileSystemRepresentation((__bridge CFStringRef)path, raw, sizeof(raw)) &&
            stat(raw, &st) == 0) {
            int dp = pt_lookup_stat_dpclass(st.st_dev, st.st_ino);
            if (dp > 0) {
                return ps_file_protection_for_dpclass(dp);
            }
        }
    }
    return NSURLFileProtectionCompleteUntilFirstUserAuthentication;
}

static NSURL *ps_resolve_readonly_nsurl_and_backup(NSURL *origURL,
                                                   const void *caller,
                                                   BOOL *outWasVirtual,
                                                   BOOL *outUsePrivatePrefix,
                                                   BOOL *outUsedBackup) {
    if (outWasVirtual) *outWasVirtual = NO;
    if (outUsePrivatePrefix) *outUsePrivatePrefix = NO;
    if (outUsedBackup) *outUsedBackup = NO;
    if (origURL == nil || ![origURL isFileURL]) {
        return origURL;
    }
    NSString *origPath = [origURL path];
    if (origPath.length > 0) {
        if (outWasVirtual) *outWasVirtual = ps_is_virtual_container_nsstring(origPath);
        if (outUsePrivatePrefix) *outUsePrivatePrefix = [origPath hasPrefix:@"/private/"];
    }
    NSURL *resolvedURL = ps_resolve_virtual_nsurl(origURL);
    NSString *resolvedPath = [resolvedURL isFileURL] ? [resolvedURL path] : nil;
    if (resolvedPath.length > 0 &&
        !ps_is_hidden_path(resolvedPath, caller) &&
        !ps_is_virtual_ancestor_nsstring(resolvedPath)) {
        char raw[PATH_MAX];
        if (CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw))) {
            char backupBuf[PATH_MAX];
            int isSysCaller = -1;
            const char *backup = pt_lookup_app_backup_redirect_for_caller(
                raw, caller, backupBuf, sizeof(backupBuf), &isSysCaller);
            if (backup != NULL) {
                CFStringRef cfBackup = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, backup);
                if (cfBackup != NULL) {
                    NSString *backupStr = (__bridge_transfer NSString *)cfBackup;
                    if (outUsedBackup) *outUsedBackup = YES;
                    return ps_rebuild_file_nsurl(resolvedURL, backupStr);
                }
            }
        }
    }
    return resolvedURL;
}

static id ps_virtual_ancestor_resource_value_for_key(NSString *origPath, NSURLResourceKey key, BOOL *outHandled) {
    *outHandled = YES;
    if ([key isEqualToString:NSURLIsDirectoryKey] ||
        [key isEqualToString:NSURLIsReadableKey] ||
        [key isEqualToString:NSURLIsExecutableKey]) {
        return @YES;
    }
    if ([key isEqualToString:NSURLIsRegularFileKey] ||
        [key isEqualToString:NSURLIsSymbolicLinkKey] ||
        [key isEqualToString:NSURLIsPackageKey] ||
        [key isEqualToString:NSURLIsApplicationKey] ||
        [key isEqualToString:NSURLIsAliasFileKey] ||
        [key isEqualToString:NSURLIsHiddenKey] ||
        [key isEqualToString:NSURLIsWritableKey] ||
        [key isEqualToString:NSURLIsVolumeKey] ||
        [key isEqualToString:NSURLVolumeIsRootFileSystemKey]) {
        return @NO;
    }
    if ([key isEqualToString:NSURLFileResourceTypeKey]) {
        return NSURLFileResourceTypeDirectory;
    }
    if ([key isEqualToString:NSURLFileProtectionKey]) {
        return NSURLFileProtectionCompleteUntilFirstUserAuthentication;
    }
    NSString *norm = ps_normalize_virtual_ancestor_nsstring(origPath);
    BOOL usePrivatePrefix = [origPath hasPrefix:@"/private/"];
    if ([key isEqualToString:NSURLNameKey] || [key isEqualToString:NSURLLocalizedNameKey]) {
        return [norm lastPathComponent];
    }
    if ([key isEqualToString:NSURLPathKey]) {
        return usePrivatePrefix ? [@"/private" stringByAppendingString:norm] : norm;
    }
    if ([key isEqualToString:NSURLCanonicalPathKey]) {
        return [@"/private" stringByAppendingString:norm];
    }
    if ([key isEqualToString:NSURLParentDirectoryURLKey]) {
        NSString *parent = [norm stringByDeletingLastPathComponent];
        if (parent.length == 0) parent = @"/";
        if (usePrivatePrefix && ![parent isEqualToString:@"/"]) {
            parent = [@"/private" stringByAppendingString:parent];
        }
        return [NSURL fileURLWithPath:parent isDirectory:YES];
    }
    if ([key isEqualToString:NSURLVolumeSupportsCaseSensitiveNamesKey]) {
        return @YES;
    }
    if ([key isEqualToString:NSURLVolumeNameKey] ||
        [key isEqualToString:NSURLVolumeLocalizedNameKey]) {
        return @"Data";
    }
    if ([key isEqualToString:NSURLVolumeURLKey]) {
        return [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
    }
    if ([key isEqualToString:@"NSURLVolumeMountFromLocationKey"]) {
        return @"disk0s1s2";
    }
    *outHandled = NO;
    return nil;
}

static BOOL ps_url_path_is_system_root_volume(NSString *path) {
    if (path.length == 0) {
        return NO;
    }
    if ([path hasPrefix:@"/System/Volumes/"]) {
        return NO;
    }
    if ([path isEqualToString:@"/"] ||
        [path isEqualToString:@"/System"] ||
        [path hasPrefix:@"/System/Library/"] ||
        [path isEqualToString:@"/System/Library"] ||
        [path hasPrefix:@"/System/Applications/"] ||
        [path hasPrefix:@"/System/Cryptexes/"] ||
        [path hasPrefix:@"/usr/"] ||
        [path isEqualToString:@"/usr"] ||
        [path hasPrefix:@"/bin/"] ||
        [path isEqualToString:@"/bin"] ||
        [path hasPrefix:@"/sbin/"] ||
        [path isEqualToString:@"/sbin"]) {
        return YES;
    }
    return NO;
}

static id ps_sanitize_url_resource_value(NSURL *origURL,
                                         NSURLResourceKey key,
                                         id val,
                                         BOOL usePrivatePrefix,
                                         const void *caller) {
    if (val == nil || key == nil ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return val;
    }
    if ([key isEqualToString:NSURLVolumeSupportsCaseSensitiveNamesKey]) {
        return @YES;
    }
    if ([key isEqualToString:NSURLVolumeIsRootFileSystemKey]) {
        NSString *origPath = [origURL isFileURL] ? origURL.path : nil;
        return @(ps_url_path_is_system_root_volume(origPath));
    }
    if ([key isEqualToString:@"NSURLVolumeMountFromLocationKey"] &&
        [val isKindOfClass:[NSString class]]) {
        NSString *origPath = [origURL isFileURL] ? origURL.path : nil;
        BOOL isRootVol = ps_url_path_is_system_root_volume(origPath);
        if ([(NSString *)val hasPrefix:@"/dev/"]) {
            return isRootVol ? @"/dev/disk0s1s1" : @"/dev/disk0s1s2";
        }
        return isRootVol ? @"disk0s1s1" : @"disk0s1s2";
    }
    if ([key isEqualToString:NSURLVolumeNameKey] ||
        [key isEqualToString:NSURLVolumeLocalizedNameKey]) {
        if ([val isKindOfClass:[NSString class]]) {
            NSString *origPath = [origURL isFileURL] ? origURL.path : nil;
            return ps_url_path_is_system_root_volume(origPath) ? @"System" : @"Data";
        }
        return val;
    }
    if ([key isEqualToString:NSURLVolumeURLKey]) {
        if ([val isKindOfClass:[NSURL class]] && [(NSURL *)val isFileURL]) {
            NSString *vp = [(NSURL *)val path];
            if ([vp isEqualToString:@"/System/Volumes/Data"] ||
                [vp isEqualToString:@"/System/Volumes/Data/"] ||
                [vp hasPrefix:@"/Volumes/"] ||
                [vp hasPrefix:@"/Users/"]) {
                return [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
            }
            if ([vp isEqualToString:@"/"]) {
                NSString *origPath = [origURL isFileURL] ? origURL.path : nil;
                if (origPath.length > 0 && !ps_url_path_is_system_root_volume(origPath)) {
                    return [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
                }
            }
            return ps_virtualize_nsurl_for_app((NSURL *)val, YES);
        }
        return val;
    }
    if ([key isEqualToString:NSURLFileProtectionKey]) {
        NSString *resolvedPath = [ps_resolve_virtual_nsurl(origURL) path];
        return ps_synthesized_file_protection_for_path(resolvedPath, [origURL hasDirectoryPath]);
    }
    if ([val isKindOfClass:[NSString class]]) {
        if ([key isEqualToString:NSURLCanonicalPathKey]) {
            return ps_virtualize_nsstring_path_for_app((NSString *)val, YES);
        }
        if ([key isEqualToString:NSURLPathKey]) {
            return ps_virtualize_nsstring_path_for_app((NSString *)val, usePrivatePrefix);
        }
    } else if ([val isKindOfClass:[NSURL class]]) {
        return ps_virtualize_nsurl_for_app((NSURL *)val, usePrivatePrefix);
    }
    return val;
}

static int ps_snapshot_dpclass_at_path(NSString *resolvedPath) {
    if (resolvedPath.length == 0) {
        return 0;
    }
    char raw[PATH_MAX];
    struct stat st;
    if (CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
        lstat(raw, &st) == 0) {
        return pt_lookup_stat_dpclass(st.st_dev, st.st_ino);
    }
    return 0;
}

static void ps_record_dpclass_int_for_path(NSString *resolvedPath, int dp, const void *caller) {
    if (dp <= 0 || resolvedPath.length == 0) {
        return;
    }
    char raw[PATH_MAX];
    struct stat st;
    if (CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
        !pt_is_sensitive_host_fd_path(raw, caller) &&
        stat(raw, &st) == 0) {
        pt_record_stat_dpclass(st.st_dev, st.st_ino, dp);
    }
}

static NSDictionary *ps_strip_protection_attr_key(NSDictionary *dict, NSString *key, int *outDp) {
    if (outDp != NULL) {
        *outDp = 0;
    }
    if (dict == nil || key == nil) {
        return dict;
    }
    id val = dict[key];
    if (val == nil) {
        return dict;
    }
    if (outDp != NULL) {
        *outDp = ps_dpclass_from_file_protection(val);
    }
    NSMutableDictionary *stripped = [dict mutableCopy];
    [stripped removeObjectForKey:key];
    return [stripped copy];
}

static NSDictionary<NSURLResourceKey, id> *ps_synthesize_virtual_ancestor_resource_values(
    NSURL *origURL,
    NSString *ancPath,
    NSArray<NSURLResourceKey> *keys,
    BOOL usePrivatePrefix,
    BOOL useCFBacking,
    const void *caller) {
    NSMutableDictionary<NSURLResourceKey, id> *synth = [NSMutableDictionary dictionaryWithCapacity:keys.count];
    NSMutableArray<NSURLResourceKey> *fallbackKeys = nil;
    for (NSURLResourceKey k in keys) {
        BOOL handled = NO;
        id v = ps_virtual_ancestor_resource_value_for_key(ancPath, k, &handled);
        if (handled) {
            if (v != nil) {
                synth[k] = v;
            }
        } else {
            if (fallbackKeys == nil) {
                fallbackKeys = [NSMutableArray array];
            }
            [fallbackKeys addObject:k];
        }
    }
    if (fallbackKeys.count > 0) {
        NSURL *backingURL = [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
        NSDictionary<NSURLResourceKey, id> *backingVals = nil;
        if (useCFBacking) {
            CFDictionaryRef backingRef = CFURLCopyResourcePropertiesForKeys(
                (__bridge CFURLRef)backingURL, (__bridge CFArrayRef)fallbackKeys, NULL);
            if (backingRef != NULL) {
                backingVals = (__bridge_transfer NSDictionary<NSURLResourceKey, id> *)backingRef;
            }
        } else {
            backingVals = [(id)backingURL pm_resourceValuesForKeys:fallbackKeys error:nil];
        }
        if (backingVals != nil) {
            for (NSURLResourceKey bk in backingVals) {
                id bval = ps_sanitize_url_resource_value(origURL, bk, backingVals[bk], usePrivatePrefix, caller);
                if (bval != nil) {
                    synth[bk] = bval;
                }
            }
        }
    }
    return [synth copy];
}

static NSDictionary *ps_sanitize_url_resource_dict(NSURL *origURL,
                                                   NSURL *resolvedURL,
                                                   NSDictionary *dict,
                                                   NSArray<NSURLResourceKey> *requestedKeys,
                                                   BOOL usePrivatePrefix,
                                                   BOOL synthesizeProtectionIfMissing,
                                                   const void *caller) {
    NSMutableDictionary *mapped = nil;
    for (NSURLResourceKey k in dict) {
        id val = dict[k];
        id cleanVal = ps_sanitize_url_resource_value(origURL, k, val, usePrivatePrefix, caller);
        if (cleanVal != val && ![cleanVal isEqual:val]) {
            if (mapped == nil) {
                mapped = [dict mutableCopy];
            }
            mapped[k] = cleanVal;
        }
    }
    if (synthesizeProtectionIfMissing &&
        [requestedKeys containsObject:NSURLFileProtectionKey] &&
        (mapped ?: dict)[NSURLFileProtectionKey] == nil) {
        if (mapped == nil) {
            mapped = [dict mutableCopy];
        }
        mapped[NSURLFileProtectionKey] = ps_synthesized_file_protection_for_path(
            [resolvedURL isFileURL] ? [resolvedURL path] : nil,
            [resolvedURL hasDirectoryPath]);
    }
    return (mapped != nil) ? [mapped copy] : nil;
}

typedef enum {
    PS_URL_SET_OK = 0,
    PS_URL_SET_HIDDEN = 1,
    PS_URL_SET_ANCESTOR = 2,
} ps_url_set_prep_t;

static ps_url_set_prep_t ps_prepare_url_for_set_resource(NSURL *origURL,
                                                         const void *caller,
                                                         NSURL * __autoreleasing *outResolved,
                                                         NSString * __autoreleasing *outResolvedPath,
                                                         BOOL *outWasVirtual,
                                                         BOOL *outUsePrivatePrefix) {
    NSString *origPath = [origURL path];
    BOOL wasVirt = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
    BOOL usePriv = (origPath != nil && [origPath hasPrefix:@"/private/"]);
    NSURL *url = ps_resolve_virtual_nsurl(origURL);
    NSString *resolvedPath = [url path];
    *outWasVirtual = wasVirt;
    *outUsePrivatePrefix = usePriv;
    *outResolved = url;
    *outResolvedPath = resolvedPath;
    if (ps_is_hidden_path(resolvedPath, caller)) {
        return PS_URL_SET_HIDDEN;
    }
    if (!wasVirt && (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
        return PS_URL_SET_ANCESTOR;
    }
    return PS_URL_SET_OK;
}

static BOOL ps_nsurl_set_resource_common(NSURL *selfURL,
                                         id valueOrDict,
                                         NSURLResourceKey keyOrNil,
                                         BOOL isMulti,
                                         NSError **error,
                                         const void *caller) {
    if (![selfURL isFileURL] ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return isMulti
            ? [(id)selfURL pm_setResourceValues:(NSDictionary *)valueOrDict error:error]
            : [(id)selfURL pm_setResourceValue:valueOrDict forKey:keyOrNil error:error];
    }
    NSURL *url = nil;
    NSString *resolvedPath = nil;
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_url_set_prep_t prep = ps_prepare_url_for_set_resource(
        selfURL, caller, &url, &resolvedPath, &wasVirtual, &usePrivatePrefix);
    if (prep != PS_URL_SET_OK) {
        ps_set_cocoa_error(error, prep == PS_URL_SET_HIDDEN ? NSFileNoSuchFileError : NSFileWriteNoPermissionError);
        return NO;
    }
    id protVal = isMulti
        ? ((NSDictionary *)valueOrDict)[NSURLFileProtectionKey]
        : ([keyOrNil isEqualToString:NSURLFileProtectionKey] ? valueOrDict : nil);
    int dp = (protVal != nil) ? ps_dpclass_from_file_protection(protVal) : 0;
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = (error != NULL) ? &localErr : NULL;
    NSURL *target = (url != selfURL) ? url : selfURL;
    BOOL ok = NO;
    if (isMulti && ((NSDictionary *)valueOrDict)[NSURLFileProtectionKey] != nil) {
        int unusedDp = 0;
        NSDictionary *filtered = ps_strip_protection_attr_key((NSDictionary *)valueOrDict, NSURLFileProtectionKey, &unusedDp);
        if (filtered.count > 0) {
            ok = [(id)target pm_setResourceValues:filtered error:errPtr];
        } else {
            char raw[PATH_MAX];
            struct stat st;
            if (resolvedPath.length > 0 &&
                CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
                stat(raw, &st) == 0) {
                ok = YES;
            } else {
                ps_set_cocoa_error(error, NSFileNoSuchFileError);
                return NO;
            }
        }
    } else if (!isMulti && [keyOrNil isEqualToString:NSURLFileProtectionKey]) {
        ok = [(id)target pm_setResourceValue:valueOrDict forKey:keyOrNil error:errPtr];
        if (!ok && dp > 0) {
            char raw[PATH_MAX];
            struct stat st;
            if (resolvedPath.length > 0 &&
                CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
                stat(raw, &st) == 0) {
                ok = YES;
                localErr = nil;
            }
        }
    } else {
        ok = isMulti
            ? [(id)target pm_setResourceValues:(NSDictionary *)valueOrDict error:errPtr]
            : [(id)target pm_setResourceValue:valueOrDict forKey:keyOrNil error:errPtr];
    }
    if (ok && dp > 0) {
        ps_record_dpclass_int_for_path(resolvedPath, dp, caller);
    } else if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_checkResourceIsReachableAndReturnError:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    NSURL *selfURL = (NSURL *)self;
    BOOL wasVirtual = NO;
    BOOL usePrivatePrefix = NO;
    BOOL usedBackup = NO;
    NSURL *targetURL = selfURL;
    if ([selfURL isFileURL]) {
        NSString *origPath = [selfURL path];
        targetURL = ps_resolve_readonly_nsurl_and_backup(
            selfURL, caller, &wasVirtual, &usePrivatePrefix, &usedBackup);
        NSString *resolvedPath = [targetURL path];
        if (!usedBackup && ps_is_hidden_path(resolvedPath, caller)) {
            ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
            return NO;
        }
        if (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath)) {
            return YES;
        }
    }
    NSError *localErr = nil;
    BOOL ok = NO;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            ok = [(id)targetURL pm_checkResourceIsReachableAndReturnError:(error != NULL ? &localErr : NULL)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        ok = [(id)targetURL pm_checkResourceIsReachableAndReturnError:(error != NULL ? &localErr : NULL)];
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (NSDictionary<NSURLResourceKey, id> *) pm_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    NSURL *selfURL = (NSURL *)self;
    NSString *origPath = [selfURL isFileURL] ? [selfURL path] : nil;
    BOOL wasVirtual = NO, usePrivatePrefix = NO, usedBackup = NO;
    NSURL *url = ps_resolve_readonly_nsurl_and_backup(
        selfURL, caller, &wasVirtual, &usePrivatePrefix, &usedBackup);
    if ([url isFileURL]) {
        NSString *resolvedPath = [url path];
        if (!usedBackup && ps_is_hidden_path(resolvedPath, caller)) {
            ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
            return nil;
        }
        if (!wasVirtual && (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            return ps_synthesize_virtual_ancestor_resource_values(
                selfURL, origPath ?: resolvedPath, keys, usePrivatePrefix, NO, caller);
        }
    }
    NSError *localErr = nil;
    NSDictionary<NSURLResourceKey, id> *res = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            res = [(id)url pm_resourceValuesForKeys:keys error:(error != NULL ? &localErr : NULL)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        res = [(id)url pm_resourceValuesForKeys:keys error:(error != NULL ? &localErr : NULL)];
    }
    if (res == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        return nil;
    }
    BOOL synthProt = (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller));
    NSDictionary *mapped = ps_sanitize_url_resource_dict(
        selfURL, url, res, keys, usePrivatePrefix, synthProt, caller);
    return mapped ?: res;
}

- (BOOL) pm_getResourceValue:(out id  _Nullable *)value forKey:(NSURLResourceKey)key error:(out NSError **)error {
    const void *caller = __builtin_return_address(0);
    NSURL *selfURL = (NSURL *)self;
    NSString *origPath = [selfURL isFileURL] ? [selfURL path] : nil;
    BOOL wasVirtual = NO, usePrivatePrefix = NO, usedBackup = NO;
    NSURL *url = ps_resolve_readonly_nsurl_and_backup(
        selfURL, caller, &wasVirtual, &usePrivatePrefix, &usedBackup);
    if ([url isFileURL]) {
        NSString *resolvedPath = [url path];
        if (!usedBackup && ps_is_hidden_path(resolvedPath, caller)) {
            if (value != NULL) *value = nil;
            ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
            return NO;
        }
        if (!wasVirtual && (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            BOOL handled = NO;
            id v = ps_virtual_ancestor_resource_value_for_key(origPath ?: resolvedPath, key, &handled);
            if (handled) {
                if (value != NULL) {
                    *value = v;
                }
                return YES;
            }
            NSURL *backingURL = [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
            BOOL okAnc = [(id)backingURL pm_getResourceValue:value forKey:key error:error];
            if (okAnc && value != NULL && *value != nil) {
                *value = ps_sanitize_url_resource_value(selfURL, key, *value, usePrivatePrefix, caller);
            }
            return okAnc;
        }
    }
    NSError *localErr = nil;
    BOOL ok = NO;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            ok = [(id)url pm_getResourceValue:value forKey:key error:(error != NULL ? &localErr : NULL)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        ok = [(id)url pm_getResourceValue:value forKey:key error:(error != NULL ? &localErr : NULL)];
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    if (ok && value != NULL) {
        if (*value != nil) {
            *value = ps_sanitize_url_resource_value(selfURL, key, *value, usePrivatePrefix, caller);
        } else if (pt_is_bypass_enabled() &&
                   !ps_is_effective_system_or_playtools_caller(caller) &&
                   [key isEqualToString:NSURLFileProtectionKey]) {
            *value = ps_synthesized_file_protection_for_path(
                [url isFileURL] ? [url path] : nil, [url hasDirectoryPath]);
        }
    }
    return ok;
}

- (BOOL) pm_setResourceValue:(id)value forKey:(NSURLResourceKey)key error:(NSError **)error {
    return ps_nsurl_set_resource_common((NSURL *)self, value, key, NO, error, __builtin_return_address(0));
}

- (BOOL) pm_setResourceValues:(NSDictionary<NSURLResourceKey, id> *)keyedValues error:(NSError **)error {
    return ps_nsurl_set_resource_common((NSURL *)self, keyedValues, nil, YES, error, __builtin_return_address(0));
}

- (NSArray<NSURL *> *) pm_mountedVolumeURLsIncludingResourceValuesForKeys:(NSArray<NSURLResourceKey> *)propertyKeys
                                                                  options:(NSVolumeEnumerationOptions)options {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        // Per Apple Foundation docs, mountedVolumeURLsIncludingResourceValuesForKeys:options:
        // always returns nil on non-macOS platforms (including iOS).
        return nil;
    }
    return [self pm_mountedVolumeURLsIncludingResourceValuesForKeys:propertyKeys options:options];
}

- (NSDictionary<NSFileAttributeKey, id> *) pm_attributesOfFileSystemForPath:(NSString *)path
                                                                      error:(NSError * _Nullable __autoreleasing *)error {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_attributesOfFileSystemForPath:path error:error];
    }
    BOOL hidden = NO, ancestor = NO, usedBackup = NO;
    BOOL usePrivatePrefix = [path isKindOfClass:[NSString class]] && [path hasPrefix:@"/private/"];
    BOOL wasVirtual = [path isKindOfClass:[NSString class]] && ps_is_virtual_container_nsstring(path);
    NSString *resolved = path;
    ps_prepare_fm_path_mode(path, caller, YES, &resolved, &hidden, &ancestor, &usedBackup);
    if (hidden) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:NSFileReadNoSuchFileError
                                     userInfo:(path != nil ? @{NSFilePathErrorKey: path} : nil)];
        }
        return nil;
    }
    if (ancestor) {
        pt_ensure_data_container_map();
        resolved = (s_real_data_container_len > 0)
            ? [NSString stringWithUTF8String:s_real_data_container_dir]
            : @"/private/var";
    }
    NSError *localErr = nil;
    NSDictionary<NSFileAttributeKey, id> *attrs = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            attrs = [self pm_attributesOfFileSystemForPath:resolved error:(error != NULL ? &localErr : NULL)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        attrs = [self pm_attributesOfFileSystemForPath:resolved error:(error != NULL ? &localErr : NULL)];
    }
    if (attrs == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return attrs;
}

static BOOL ps_fm_bool_path_query(id fm,
                                  NSString *path,
                                  SEL swzSel,
                                  BOOL allowReadOnlyBackup,
                                  BOOL ancestorResult,
                                  const void *caller) {
    BOOL hidden = NO, ancestor = NO, usedBackup = NO;
    if (allowReadOnlyBackup) {
        ps_prepare_fm_path_mode(path, caller, YES, &path, &hidden, &ancestor, &usedBackup);
    } else {
        ps_prepare_fm_path(path, caller, &path, &hidden, &ancestor);
    }
    if (hidden) {
        return NO;
    }
    if (ancestor) {
        return ancestorResult;
    }
    BOOL res = NO;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            res = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(fm, swzSel, path);
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        res = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(fm, swzSel, path);
    }
    return res;
}

- (BOOL) pm_fileExistsAtPath:(NSString *)path {
    return ps_fm_bool_path_query(self, path, @selector(pm_fileExistsAtPath:), YES, YES, __builtin_return_address(0));
}

- (BOOL) pm_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    BOOL hidden = NO, ancestor = NO, usedBackup = NO;
    ps_prepare_fm_path_mode(path, __builtin_return_address(0), YES, &path, &hidden, &ancestor, &usedBackup);
    if (hidden) {
        return NO;
    }
    if (ancestor) {
        if (isDirectory != NULL) {
            *isDirectory = YES;
        }
        return YES;
    }
    BOOL exists = NO;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            exists = [self pm_fileExistsAtPath:path isDirectory:isDirectory];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        exists = [self pm_fileExistsAtPath:path isDirectory:isDirectory];
    }
    return exists;
}

- (BOOL) pm_isReadableFileAtPath:(NSString *)path {
    return ps_fm_bool_path_query(self, path, @selector(pm_isReadableFileAtPath:), YES, YES, __builtin_return_address(0));
}

- (BOOL) pm_isWritableFileAtPath:(NSString *)path {
    return ps_fm_bool_path_query(self, path, @selector(pm_isWritableFileAtPath:), NO, NO, __builtin_return_address(0));
}

- (BOOL) pm_isExecutableFileAtPath:(NSString *)path {
    return ps_fm_bool_path_query(self, path, @selector(pm_isExecutableFileAtPath:), YES, YES, __builtin_return_address(0));
}

- (BOOL) pm_isDeletableFileAtPath:(NSString *)path {
    return ps_fm_bool_path_query(self, path, @selector(pm_isDeletableFileAtPath:), NO, NO, __builtin_return_address(0));
}

static inline void ps_detect_path_virtual_flags(NSString *p1, NSString *p2, BOOL *outWasVirtual, BOOL *outUsePrivate) {
    BOOL v1 = (p1 != nil && ps_is_virtual_container_nsstring(p1));
    BOOL v2 = (p2 != nil && ps_is_virtual_container_nsstring(p2));
    *outWasVirtual = (v1 || v2);
    *outUsePrivate = ((v1 && [p1 hasPrefix:@"/private/"]) || (v2 && [p2 hasPrefix:@"/private/"]));
}

- (NSDictionary<NSFileAttributeKey, id> *) pm_attributesOfItemAtPath:(NSString *)path error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags(path, nil, &wasVirtual, &usePrivatePrefix);
    BOOL hidden = NO, ancestor = NO, usedBackup = NO;
    ps_prepare_fm_path_mode(path, caller, YES, &path, &hidden, &ancestor, &usedBackup);
    if (hidden) {
        ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
        return nil;
    }
    if (ancestor) {
        struct stat st;
        memset(&st, 0, sizeof(st));
        const char *ancCStr = [path UTF8String];
        if (pt_stat_virtual_ancestor(ancCStr, &st, caller) == 0) {
            NSDate *mtime = [NSDate dateWithTimeIntervalSince1970:
                (NSTimeInterval)st.st_mtimespec.tv_sec + (NSTimeInterval)st.st_mtimespec.tv_nsec * 1e-9];
            NSDate *ctime = [NSDate dateWithTimeIntervalSince1970:
                (NSTimeInterval)st.st_birthtimespec.tv_sec + (NSTimeInterval)st.st_birthtimespec.tv_nsec * 1e-9];
            BOOL isRoot = (st.st_uid == 0U);
            return @{
                NSFileType: NSFileTypeDirectory,
                NSFilePosixPermissions: @(0555),
                NSFileOwnerAccountID: @(st.st_uid),
                NSFileOwnerAccountName: isRoot ? @"root" : @"mobile",
                NSFileGroupOwnerAccountID: @(st.st_gid),
                NSFileGroupOwnerAccountName: isRoot ? @"wheel" : @"mobile",
                NSFileSystemFileNumber: @(st.st_ino),
                NSFileSystemNumber: @(st.st_dev),
                NSFileSize: @(st.st_size),
                NSFileReferenceCount: @(st.st_nlink),
                NSFileCreationDate: ctime,
                NSFileModificationDate: mtime,
                NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication,
                NSFileExtensionHidden: @NO,
            };
        }
        return @{
            NSFileType: NSFileTypeDirectory,
            NSFilePosixPermissions: @(0555)
        };
    }
    NSError *localErr = nil;
    NSDictionary<NSFileAttributeKey, id> *attrs = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        @try {
            attrs = [self pm_attributesOfItemAtPath:path error:(error != NULL ? &localErr : NULL)];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        attrs = [self pm_attributesOfItemAtPath:path error:(error != NULL ? &localErr : NULL)];
    }
    if (attrs == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        return nil;
    }
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        NSMutableDictionary<NSFileAttributeKey, id> *san = nil;
        id ownerId = attrs[NSFileOwnerAccountID];
        if ([ownerId isKindOfClass:[NSNumber class]]) {
            uid_t rawUid = (uid_t)[(NSNumber *)ownerId unsignedIntValue];
            uid_t mappedUid = pt_map_spoofed_uid(rawUid);
            if (mappedUid != rawUid) {
                san = [attrs mutableCopy];
                san[NSFileOwnerAccountID] = @(mappedUid);
            }
        }
        id grpId = attrs[NSFileGroupOwnerAccountID];
        if ([grpId isKindOfClass:[NSNumber class]] && [(NSNumber *)grpId unsignedIntValue] == 20U) {
            if (san == nil) {
                san = [attrs mutableCopy];
            }
            san[NSFileGroupOwnerAccountID] = @(501);
        }
        id grpName = attrs[NSFileGroupOwnerAccountName];
        if ([grpName isKindOfClass:[NSString class]] && [(NSString *)grpName isEqualToString:@"staff"]) {
            if (san == nil) {
                san = [attrs mutableCopy];
            }
            san[NSFileGroupOwnerAccountName] = @"mobile";
        }
        id ownerName = attrs[NSFileOwnerAccountName];
        if ([ownerName isKindOfClass:[NSString class]]) {
            const char *hr = pt_get_host_user_root_cstr();
            const char *hostUser = (hr != NULL && strncmp(hr, "/Users/", 7) == 0) ? (hr + 7) : NULL;
            if (hostUser != NULL && hostUser[0] != '\0' &&
                strcmp([(NSString *)ownerName UTF8String] ?: "", hostUser) == 0) {
                if (san == nil) {
                    san = [attrs mutableCopy];
                }
                san[NSFileOwnerAccountName] = @"mobile";
            }
        }
        NSString *resolvedItemPath = ps_resolve_virtual_nsstring_path(path);
        NSString *synthProtection = ps_synthesized_file_protection_for_path(
            resolvedItemPath,
            [attrs[NSFileType] isEqualToString:NSFileTypeDirectory]);
        if (![synthProtection isEqual:attrs[NSFileProtectionKey]]) {
            if (san == nil) {
                san = [attrs mutableCopy];
            }
            san[NSFileProtectionKey] = synthProtection;
        }
        if (san != nil) {
            return [san copy];
        }
    }
    return attrs;
}

#define PS_IO_READ_NOERR_PATH_BODY(pathParam, callExpr) \
    BOOL hidden = NO, usedBackup = NO; \
    ps_prepare_fm_path_mode((pathParam), __builtin_return_address(0), YES, &(pathParam), &hidden, NULL, &usedBackup); \
    if (hidden) { return nil; } \
    id ps_io_res = nil; \
    if (usedBackup) { \
        pt_enter_internal_scope(); \
        @try { ps_io_res = (callExpr); } @finally { pt_leave_internal_scope(); } \
    } else { \
        ps_io_res = (callExpr); \
    } \
    return ps_io_res;

#define PS_IO_READ_NOERR_URL_BODY(urlParam, callExpr) \
    BOOL hidden = NO, usedBackup = NO; \
    NSURL *resolvedURL = nil; \
    ps_prepare_file_url_for_io((urlParam), __builtin_return_address(0), YES, &resolvedURL, &hidden, NULL, NULL, &usedBackup); \
    if (hidden) { return nil; } \
    id ps_io_res = nil; \
    if (usedBackup) { \
        pt_enter_internal_scope(); \
        @try { ps_io_res = (callExpr); } @finally { pt_leave_internal_scope(); } \
    } else { \
        ps_io_res = (callExpr); \
    } \
    return ps_io_res;

#define PS_IO_READ_ERR_PATH_BODY(pathParam, errParam, callWithErrExpr) \
    const void *caller = __builtin_return_address(0); \
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO, usedBackup = NO; \
    ps_detect_path_virtual_flags((pathParam), nil, &wasVirtual, &usePrivatePrefix); \
    ps_prepare_fm_path_mode((pathParam), caller, YES, &(pathParam), &hidden, NULL, &usedBackup); \
    if (hidden) { \
        ps_set_cocoa_error((errParam), NSFileReadNoSuchFileError); \
        return nil; \
    } \
    NSError *localErr = nil; \
    id ps_io_res = nil; \
    if (usedBackup) { \
        pt_enter_internal_scope(); \
        @try { ps_io_res = (callWithErrExpr); } @finally { pt_leave_internal_scope(); } \
    } else { \
        ps_io_res = (callWithErrExpr); \
    } \
    if (ps_io_res == nil) { \
        ps_assign_virtualized_nserror((errParam), localErr, usePrivatePrefix, wasVirtual, caller); \
    } \
    return ps_io_res;

#define PS_IO_READ_ERR_URL_BODY(urlParam, errParam, clearErrOnHidden, callWithErrExpr) \
    const void *caller = __builtin_return_address(0); \
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO, usedBackup = NO; \
    NSURL *resolvedURL = nil; \
    ps_prepare_file_url_for_io((urlParam), caller, YES, &resolvedURL, &hidden, &wasVirtual, &usePrivatePrefix, &usedBackup); \
    if (hidden) { \
        if ((clearErrOnHidden)) { \
            if ((errParam) != NULL) { *(errParam) = nil; } \
        } else { \
            ps_set_cocoa_error((errParam), NSFileReadNoSuchFileError); \
        } \
        return nil; \
    } \
    NSError *localErr = nil; \
    id ps_io_res = nil; \
    if (usedBackup) { \
        pt_enter_internal_scope(); \
        @try { ps_io_res = (callWithErrExpr); } @finally { pt_leave_internal_scope(); } \
    } else { \
        ps_io_res = (callWithErrExpr); \
    } \
    if (ps_io_res == nil) { \
        ps_assign_virtualized_nserror((errParam), localErr, usePrivatePrefix, wasVirtual, caller); \
    } \
    return ps_io_res;

#define PS_IO_WRITE_ERR_PATH_BODY(pathParam, errParam, callWithErrExpr) \
    const void *caller = __builtin_return_address(0); \
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO; \
    ps_detect_path_virtual_flags((pathParam), nil, &wasVirtual, &usePrivatePrefix); \
    ps_prepare_fm_path((pathParam), caller, &(pathParam), &hidden, NULL); \
    if (hidden) { \
        ps_set_cocoa_error((errParam), NSFileWriteNoPermissionError); \
        return NO; \
    } \
    NSError *localErr = nil; \
    BOOL ok = (callWithErrExpr); \
    if (!ok) { \
        ps_assign_virtualized_nserror((errParam), localErr, usePrivatePrefix, wasVirtual, caller); \
    } \
    return ok;

#define PS_IO_WRITE_ERR_URL_BODY(urlParam, errParam, callWithErrExpr) \
    const void *caller = __builtin_return_address(0); \
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO; \
    NSURL *resolvedURL = nil; \
    ps_prepare_file_url_for_io((urlParam), caller, NO, &resolvedURL, &hidden, &wasVirtual, &usePrivatePrefix, NULL); \
    if (hidden) { \
        ps_set_cocoa_error((errParam), NSFileWriteNoPermissionError); \
        return NO; \
    } \
    NSError *localErr = nil; \
    BOOL ok = (callWithErrExpr); \
    if (!ok) { \
        ps_assign_virtualized_nserror((errParam), localErr, usePrivatePrefix, wasVirtual, caller); \
    } \
    return ok;

- (NSData *) pm_contentsAtPath:(NSString *)path {
    PS_IO_READ_NOERR_PATH_BODY(path, [self pm_contentsAtPath:path])
}

- (NSString *) pm_destinationOfSymbolicLinkAtPath:(NSString *)path error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags(path, nil, &wasVirtual, &usePrivatePrefix);
    BOOL hidden = NO, ancestor = NO;
    ps_prepare_fm_path(path, caller, &path, &hidden, &ancestor);
    if (hidden || ancestor) {
        ps_set_cocoa_error(error, ancestor ? NSFileReadUnknownError : NSFileReadNoSuchFileError);
        return nil;
    }
    NSError *localErr = nil;
    NSString *dest = [self pm_destinationOfSymbolicLinkAtPath:path error:(error != NULL ? &localErr : NULL)];
    if (dest == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        return nil;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        if (ps_is_sensitive_or_hidden_nsstring(dest, caller)) {
            ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
            return nil;
        }
        if (pt_is_bypass_enabled() && dest.length > 0 && ![dest hasPrefix:@"/"] && path.length > 0) {
            NSString *parent = [path stringByDeletingLastPathComponent];
            NSString *joined = [parent stringByAppendingPathComponent:dest];
            char joinedC[PATH_MAX];
            char normC[PATH_MAX];
            if (CFStringGetFileSystemRepresentation((__bridge CFStringRef)joined, joinedC, sizeof(joinedC)) &&
                joinedC[0] == '/') {
                const char *norm = pt_normalize_lexical_path(joinedC, normC, sizeof(normC)) ?: joinedC;
                if (pt_is_sensitive_host_fd_path(norm, caller) || pt_is_hidden_path(norm, caller)) {
                    ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
                    return nil;
                }
            }
        }
        NSString *virt = ps_virtualize_nsstring_path_for_app(dest, [dest hasPrefix:@"/private/"]);
        if (virt != nil && ps_is_sensitive_or_hidden_nsstring(virt, caller)) {
            ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
            return nil;
        }
        if (virt != dest) {
            return virt;
        }
    }
    return dest;
}

static void ps_prepare_file_url_for_io(NSURL *url,
                                       const void *caller,
                                       BOOL allowReadOnlyBackup,
                                       NSURL * __autoreleasing *outResolvedURL,
                                       BOOL *outIsHidden,
                                       BOOL *outWasVirtual,
                                       BOOL *outUsePrivate,
                                       BOOL *outUsedBackup) {
    BOOL wasVirt = NO, usePriv = NO, hidden = NO, usedBackup = NO;
    NSURL *resolved = url;
    if (url != nil && [url isKindOfClass:[NSString class]]) {
        NSString *rawPath = (NSString *)url;
        wasVirt = ps_is_virtual_container_nsstring(rawPath);
        usePriv = [rawPath hasPrefix:@"/private/"];
        NSString *resolvedStr = rawPath;
        ps_prepare_fm_path_mode(rawPath, caller, allowReadOnlyBackup, &resolvedStr, &hidden, NULL, &usedBackup);
        resolved = (NSURL *)resolvedStr;
    } else if (url != nil && [url isKindOfClass:[NSURL class]] && [url isFileURL]) {
        NSString *rawPath = url.path;
        wasVirt = (rawPath != nil && ps_is_virtual_container_nsstring(rawPath));
        usePriv = (rawPath != nil && [rawPath hasPrefix:@"/private/"]);
        if (ps_is_hidden_path(rawPath, caller)) {
            hidden = YES;
        } else {
            resolved = ps_resolve_virtual_nsurl(url);
            if (resolved != url && resolved != nil && [resolved isKindOfClass:[NSURL class]] &&
                [resolved isFileURL]) {
                NSString *resPath = resolved.path;
                const char *resC = [resPath fileSystemRepresentation];
                BOOL isAllowedRedirect = (allowReadOnlyBackup &&
                                          ((resC != NULL && pt_is_reverse_mapped_iossupport([rawPath fileSystemRepresentation] ?: "", resC)) ||
                                           (resC != NULL && pt_is_internal_redirect_path(resC))));
                if (!isAllowedRedirect && ps_is_hidden_path(ps_strip_iossupport_nsstring(resPath), caller)) {
                    hidden = YES;
                }
            }
            if (!hidden && allowReadOnlyBackup && resolved != nil && [resolved isKindOfClass:[NSURL class]] &&
                       [resolved isFileURL]) {
                char resolvedC[PATH_MAX];
                if (CFURLGetFileSystemRepresentation((__bridge CFURLRef)resolved, true, (UInt8 *)resolvedC, sizeof(resolvedC))) {
                    char backupBuf[PATH_MAX];
                    int isSysCaller = -1;
                    const char *backup = pt_lookup_app_backup_redirect_for_caller(
                        resolvedC, caller, backupBuf, sizeof(backupBuf), &isSysCaller);
                    if (backup != NULL) {
                        CFURLRef cfBackupURL = CFURLCreateFromFileSystemRepresentation(
                            kCFAllocatorDefault, (const UInt8 *)backup, (CFIndex)strlen(backup), false);
                        if (cfBackupURL != NULL) {
                            resolved = (__bridge_transfer NSURL *)cfBackupURL;
                            usedBackup = YES;
                        }
                    }
                }
            }
        }
    }
    if (outResolvedURL) *outResolvedURL = resolved;
    if (outIsHidden) *outIsHidden = hidden;
    if (outWasVirtual) *outWasVirtual = wasVirt;
    if (outUsePrivate) *outUsePrivate = usePriv;
    if (outUsedBackup) *outUsedBackup = usedBackup;
}

+ (NSData *) pm_dataWithContentsOfFile:(NSString *)path {
    PS_IO_READ_NOERR_PATH_BODY(path, [self pm_dataWithContentsOfFile:path])
}

+ (NSData *) pm_dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    PS_IO_READ_ERR_PATH_BODY(path, errorPtr, [self pm_dataWithContentsOfFile:path options:readOptionsMask error:(errorPtr != NULL ? &localErr : NULL)])
}

+ (NSData *) pm_dataWithContentsOfURL:(NSURL *)url options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    PS_IO_READ_ERR_URL_BODY(url, errorPtr, NO, [self pm_dataWithContentsOfURL:resolvedURL options:readOptionsMask error:(errorPtr != NULL ? &localErr : NULL)])
}

- (BOOL) pm_data_writeToFile:(NSString *)path options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO;
    ps_detect_path_virtual_flags(path, nil, &wasVirtual, &usePrivatePrefix);
    ps_prepare_fm_path(path, caller, &path, &hidden, NULL);
    if (hidden) {
        ps_set_cocoa_error(errorPtr, NSFileWriteNoPermissionError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    NSDataWritingOptions effMask = writeOptionsMask;
    int dp = isSys ? 0 : ps_dpclass_from_data_writing_options(writeOptionsMask, &effMask);
    int prevDp = (!isSys && dp == 0 && (writeOptionsMask & NSDataWritingAtomic) != 0) ? ps_snapshot_dpclass_at_path(path) : 0;
    NSError *localErr = nil;
    BOOL ok = [self pm_data_writeToFile:path options:effMask error:(errorPtr != NULL ? &localErr : NULL)];
    if (ok && !isSys) {
        int recDp = (dp > 0) ? dp : prevDp;
        if (recDp > 0) {
            ps_record_dpclass_int_for_path(path, recDp, caller);
        }
    }
    if (!ok) {
        ps_assign_virtualized_nserror(errorPtr, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_data_writeToURL:(NSURL *)url options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO;
    NSURL *resolvedURL = nil;
    ps_prepare_file_url_for_io(url, caller, NO, &resolvedURL, &hidden, &wasVirtual, &usePrivatePrefix, NULL);
    if (hidden) {
        ps_set_cocoa_error(errorPtr, NSFileWriteNoPermissionError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    NSDataWritingOptions effMask = writeOptionsMask;
    int dp = isSys ? 0 : ps_dpclass_from_data_writing_options(writeOptionsMask, &effMask);
    NSString *resolvedPath = [resolvedURL isFileURL] ? resolvedURL.path : nil;
    int prevDp = (!isSys && dp == 0 && (writeOptionsMask & NSDataWritingAtomic) != 0) ? ps_snapshot_dpclass_at_path(resolvedPath) : 0;
    NSError *localErr = nil;
    BOOL ok = [self pm_data_writeToURL:resolvedURL options:effMask error:(errorPtr != NULL ? &localErr : NULL)];
    if (ok && !isSys) {
        int recDp = (dp > 0) ? dp : prevDp;
        if (recDp > 0) {
            ps_record_dpclass_int_for_path(resolvedPath, recDp, caller);
        }
    }
    if (!ok) {
        ps_assign_virtualized_nserror(errorPtr, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

+ (NSString *) pm_stringWithContentsOfFile:(NSString *)path encoding:(NSStringEncoding)enc error:(NSError **)error {
    PS_IO_READ_ERR_PATH_BODY(path, error, [self pm_stringWithContentsOfFile:path encoding:enc error:(error != NULL ? &localErr : NULL)])
}

+ (NSString *) pm_stringWithContentsOfURL:(NSURL *)url encoding:(NSStringEncoding)enc error:(NSError **)error {
    PS_IO_READ_ERR_URL_BODY(url, error, NO, [self pm_stringWithContentsOfURL:resolvedURL encoding:enc error:(error != NULL ? &localErr : NULL)])
}

+ (NSArray *) pm_arrayWithContentsOfFile:(NSString *)path {
    PS_IO_READ_NOERR_PATH_BODY(path, [self pm_arrayWithContentsOfFile:path])
}

+ (NSArray *) pm_arrayWithContentsOfURL:(NSURL *)url {
    PS_IO_READ_NOERR_URL_BODY(url, [self pm_arrayWithContentsOfURL:resolvedURL])
}

+ (NSArray *) pm_arrayWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error {
    // Clear *error instead of populating an autoreleased NSError for hidden host paths so
    // manual/non-ARC callers that pass &strongVar directly do not over-release on exit.
    PS_IO_READ_ERR_URL_BODY(url, error, YES, [self pm_arrayWithContentsOfURL:resolvedURL error:(error != NULL ? &localErr : NULL)])
}

- (instancetype) pm_arr_initWithContentsOfFile:(NSString *)path __attribute__((objc_method_family(init))) {
    PS_IO_READ_NOERR_PATH_BODY(path, [self pm_arr_initWithContentsOfFile:path])
}

- (instancetype) pm_arr_initWithContentsOfURL:(NSURL *)url __attribute__((objc_method_family(init))) {
    PS_IO_READ_NOERR_URL_BODY(url, [self pm_arr_initWithContentsOfURL:resolvedURL])
}

- (instancetype) pm_arr_initWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error __attribute__((objc_method_family(init))) {
    // Clear *error instead of populating an autoreleased NSError for hidden host paths so
    // manual/non-ARC callers that pass &strongVar directly do not over-release on exit.
    PS_IO_READ_ERR_URL_BODY(url, error, YES, [self pm_arr_initWithContentsOfURL:resolvedURL error:(error != NULL ? &localErr : NULL)])
}

- (BOOL) pm_str_writeToFile:(NSString *)path atomically:(BOOL)useAuxiliaryFile encoding:(NSStringEncoding)enc error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO;
    ps_detect_path_virtual_flags(path, nil, &wasVirtual, &usePrivatePrefix);
    ps_prepare_fm_path(path, caller, &path, &hidden, NULL);
    if (hidden) {
        ps_set_cocoa_error(error, NSFileWriteNoPermissionError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    int prevDp = (!isSys && useAuxiliaryFile) ? ps_snapshot_dpclass_at_path(path) : 0;
    NSError *localErr = nil;
    BOOL ok = [self pm_str_writeToFile:path atomically:useAuxiliaryFile encoding:enc error:(error != NULL ? &localErr : NULL)];
    if (ok && prevDp > 0) {
        ps_record_dpclass_int_for_path(path, prevDp, caller);
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_str_writeToURL:(NSURL *)url atomically:(BOOL)useAuxiliaryFile encoding:(NSStringEncoding)enc error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO, hidden = NO;
    NSURL *resolvedURL = nil;
    ps_prepare_file_url_for_io(url, caller, NO, &resolvedURL, &hidden, &wasVirtual, &usePrivatePrefix, NULL);
    if (hidden) {
        ps_set_cocoa_error(error, NSFileWriteNoPermissionError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    NSString *resolvedPath = [resolvedURL isFileURL] ? resolvedURL.path : nil;
    int prevDp = (!isSys && useAuxiliaryFile) ? ps_snapshot_dpclass_at_path(resolvedPath) : 0;
    NSError *localErr = nil;
    BOOL ok = [self pm_str_writeToURL:resolvedURL atomically:useAuxiliaryFile encoding:enc error:(error != NULL ? &localErr : NULL)];
    if (ok && prevDp > 0) {
        ps_record_dpclass_int_for_path(resolvedPath, prevDp, caller);
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (NSArray<NSURL *> *) pm_URLsForDirectory:(NSSearchPathDirectory)directory inDomains:(NSSearchPathDomainMask)domainMask {
    const void *caller = __builtin_return_address(0);
    NSArray<NSURL *> *orig = [self pm_URLsForDirectory:directory inDomains:domainMask];
    if (orig.count > 0) {
        BOOL bypass = pt_is_bypass_enabled();
        NSMutableArray<NSURL *> *filtered = nil;
        int isSysCaller = -1;
        for (NSUInteger i = 0; i < orig.count; i++) {
            NSURL *u = orig[i];
            BOOL hide = NO;
            if (bypass && [u isFileURL]) {
                if (isSysCaller < 0) {
                    isSysCaller = ps_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
                }
                if (isSysCaller != 0) {
                    return orig;
                }
                NSString *rawPath = u.path;
                if (rawPath.length > 0 && ps_is_hidden_path(rawPath, caller)) {
                    hide = YES;
                }
            }
            NSURL *vu = hide ? u : ps_virtualize_nsurl_for_app(u, NO);
            BOOL changed = (!hide && vu != u);
            if (changed) {
                if (isSysCaller < 0) {
                    isSysCaller = ps_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
                }
                if (isSysCaller != 0) {
                    return orig;
                }
            }
            if ((changed || hide) && filtered == nil) {
                filtered = [NSMutableArray arrayWithCapacity:orig.count];
                for (NSUInteger j = 0; j < i; j++) {
                    [filtered addObject:orig[j]];
                }
            }
            if (filtered != nil && !hide) {
                [filtered addObject:vu];
            }
        }
        if (filtered != nil) {
            return [filtered copy];
        }
    }
    return orig;
}

- (NSURL *) pm_URLForDirectory:(NSSearchPathDirectory)directory
                      inDomain:(NSSearchPathDomainMask)domain
             appropriateForURL:(NSURL *)url
                        create:(BOOL)shouldCreate
                         error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags([url isFileURL] ? url.path : nil, nil, &wasVirtual, &usePrivatePrefix);
    NSURL *resolvedAppropriate = ps_resolve_virtual_nsurl(url);
    NSError *localErr = nil;
    NSURL *res = [self pm_URLForDirectory:directory
                                 inDomain:domain
                        appropriateForURL:resolvedAppropriate
                                   create:shouldCreate
                                    error:(error != NULL ? &localErr : NULL)];
    if (res == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    if (res != nil) {
        BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
        if (isAppCaller && pt_is_bypass_enabled() && [res isFileURL]) {
            NSString *rawPath = res.path;
            if (rawPath.length > 0 && ps_is_hidden_path(rawPath, caller)) {
                if (error != NULL) {
                    *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                                 code:NSFileReadNoSuchFileError
                                             userInfo:nil];
                }
                return nil;
            }
        }
        NSURL *virt = ps_virtualize_nsurl_for_app(res, NO);
        if (virt != res && isAppCaller) {
            return virt;
        }
    }
    return res;
}

- (NSURL *) pm_temporaryDirectory {
    const char *vt = pt_get_virtual_tmpdir_cstr();
    if (vt != NULL && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSString *vtStr = [NSString stringWithUTF8String:vt];
        if (vtStr != nil) {
            return [NSURL fileURLWithPath:vtStr isDirectory:YES];
        }
    }
    return [self pm_temporaryDirectory];
}

static NSURL *ps_virtual_home_dir_url(void) {
    const char *vh = pt_get_virtual_home_cstr();
    if (vh != NULL && vh[0] == '/') {
        NSString *vhStr = [NSString stringWithUTF8String:vh];
        if (vhStr.length > 0) {
            return [NSURL fileURLWithPath:vhStr isDirectory:YES];
        }
    }
    NSString *virtHome = ps_virtualize_nsstring_path_for_app(NSHomeDirectory(), NO);
    if (virtHome.length > 0) {
        return [NSURL fileURLWithPath:virtHome isDirectory:YES];
    }
    return nil;
}

- (NSURL *) pm_ps_homeDirectoryForCurrentUser {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSURL *vh = ps_virtual_home_dir_url();
        if (vh != nil) {
            return vh;
        }
    }
    return [self pm_ps_homeDirectoryForCurrentUser];
}

- (NSURL *) pm_ps_homeDirectoryForUser:(NSString *)userName {
    const void *caller = __builtin_return_address(0);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        if (userName.length == 0 ||
            [userName isEqualToString:NSUserName()] ||
            [userName isEqualToString:@"mobile"]) {
            NSURL *vh = ps_virtual_home_dir_url();
            if (vh != nil) {
                return vh;
            }
        }
        NSURL *orig = [self pm_ps_homeDirectoryForUser:userName];
        if (orig != nil) {
            NSString *origPath = [orig isFileURL] ? orig.path : nil;
            if (pt_is_bypass_enabled() && origPath.length > 0 &&
                ([origPath hasPrefix:@"/Users/"] ||
                 [origPath hasPrefix:@"/System/Volumes/Data/Users/"] ||
                 ps_is_hidden_path(origPath, caller))) {
                return nil;
            }
            return ps_virtualize_nsurl_for_app(orig, NO);
        }
        return nil;
    }
    return [self pm_ps_homeDirectoryForUser:userName];
}

- (NSString *) pm_currentDirectoryPath {
    const void *caller = __builtin_return_address(0);
    NSString *orig = [self pm_currentDirectoryPath];
    if (orig != nil && !ps_is_effective_system_or_playtools_caller(caller)) {
        NSString *virt = ps_virtualize_nsstring_path_for_app(orig, YES);
        if (virt != orig && ![virt isEqualToString:orig]) {
            return virt;
        }
        if (ps_is_hidden_path(orig, caller)) {
            const char *vh = pt_get_virtual_private_home_cstr();
            return (vh != NULL && vh[0] != '\0')
                ? [NSString stringWithUTF8String:vh]
                : @"/private/var/mobile";
        }
    }
    return orig;
}

- (BOOL) pm_changeCurrentDirectoryPath:(NSString *)path {
    const void *caller = __builtin_return_address(0);
    BOOL hidden = NO, ancestor = NO;
    ps_prepare_fm_path(path, caller, &path, &hidden, &ancestor);
    if (hidden || ancestor || ps_is_hidden_path(path, caller) || ps_is_virtual_ancestor_nsstring(path)) {
        return NO;
    }
    return [self pm_changeCurrentDirectoryPath:path];
}

static void ps_fm_prepare_single_modify(id item,
                                        BOOL isURL,
                                        const void *caller,
                                        id __autoreleasing *outResolved,
                                        BOOL *outHidden,
                                        BOOL *outAncestor,
                                        BOOL *outWasVirtual,
                                        BOOL *outUsePrivate) {
    NSString *flagPath = isURL
        ? ([(NSURL *)item isFileURL] ? ((NSURL *)item).path : nil)
        : (NSString *)item;
    ps_detect_path_virtual_flags(flagPath, nil, outWasVirtual, outUsePrivate);
    BOOL hidden = NO, ancestor = NO;
    if (isURL) {
        NSURL *resolvedURL = nil;
        ps_prepare_fm_url_for_modify((NSURL *)item, caller, &resolvedURL, &hidden, &ancestor);
        *outResolved = resolvedURL;
    } else {
        NSString *resolvedPath = nil;
        ps_prepare_fm_path((NSString *)item, caller, &resolvedPath, &hidden, &ancestor);
        hidden = hidden || ps_is_hidden_path(resolvedPath, caller);
        ancestor = ancestor || ps_is_virtual_ancestor_nsstring(resolvedPath);
        *outResolved = resolvedPath;
    }
    *outHidden = hidden;
    *outAncestor = ancestor;
}

static BOOL ps_fm_create_dir_common(id fm,
                                    id target,
                                    BOOL isURL,
                                    BOOL createIntermediates,
                                    NSDictionary<NSFileAttributeKey, id> *attributes,
                                    SEL swzSel,
                                    NSError **error,
                                    const void *caller) {
    id resolved = nil;
    BOOL hidden = NO, ancestor = NO, wasVirtual = NO, usePrivatePrefix = NO;
    ps_fm_prepare_single_modify(target, isURL, caller, &resolved, &hidden, &ancestor, &wasVirtual, &usePrivatePrefix);
    if (hidden) {
        ps_set_cocoa_error(error, NSFileWriteNoPermissionError);
        return NO;
    }
    if (ancestor) {
        if (createIntermediates) {
            return YES;
        }
        ps_set_cocoa_error(error, NSFileWriteFileExistsError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    int dp = 0;
    NSDictionary<NSFileAttributeKey, id> *effAttrs = isSys
        ? attributes
        : ps_strip_protection_attr_key(attributes, NSFileProtectionKey, &dp);
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = (error != NULL) ? &localErr : NULL;
    BOOL ok = ((BOOL (*)(id, SEL, id, BOOL, NSDictionary *, NSError * __autoreleasing *))objc_msgSend)(
        fm, swzSel, resolved, createIntermediates, effAttrs, errPtr);
    if (ok && dp > 0) {
        NSString *rPath = isURL
            ? ([(NSURL *)resolved isFileURL] ? ((NSURL *)resolved).path : nil)
            : (NSString *)resolved;
        ps_record_dpclass_int_for_path(rPath, dp, caller);
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

static BOOL ps_fm_remove_item_common(id fm,
                                     id target,
                                     BOOL isURL,
                                     SEL swzSel,
                                     NSError **error,
                                     const void *caller) {
    id resolved = nil;
    BOOL hidden = NO, ancestor = NO, wasVirtual = NO, usePrivatePrefix = NO;
    ps_fm_prepare_single_modify(target, isURL, caller, &resolved, &hidden, &ancestor, &wasVirtual, &usePrivatePrefix);
    if (hidden || ancestor) {
        ps_set_cocoa_error(error, hidden ? NSFileNoSuchFileError : NSFileWriteNoPermissionError);
        return NO;
    }
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = (error != NULL) ? &localErr : NULL;
    BOOL ok = ((BOOL (*)(id, SEL, id, NSError * __autoreleasing *))objc_msgSend)(fm, swzSel, resolved, errPtr);
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

static BOOL ps_fm_two_item_op(id fm,
                              id src,
                              id dst,
                              BOOL isURL,
                              SEL swzSel,
                              NSInteger srcHiddenErrCode,
                              NSError **error,
                              const void *caller) {
    NSString *srcFlag = isURL ? ([(NSURL *)src isFileURL] ? ((NSURL *)src).path : nil) : (NSString *)src;
    NSString *dstFlag = isURL ? ([(NSURL *)dst isFileURL] ? ((NSURL *)dst).path : nil) : (NSString *)dst;
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags(srcFlag, dstFlag, &wasVirtual, &usePrivatePrefix);
    id resolvedSrc = nil, resolvedDst = nil;
    BOOL srcHidden = NO, srcAncestor = NO, dstHidden = NO, dstAncestor = NO;
    BOOL dummy1 = NO, dummy2 = NO;
    ps_fm_prepare_single_modify(src, isURL, caller, &resolvedSrc, &srcHidden, &srcAncestor, &dummy1, &dummy2);
    ps_fm_prepare_single_modify(dst, isURL, caller, &resolvedDst, &dstHidden, &dstAncestor, &dummy1, &dummy2);
    if (srcHidden) {
        ps_set_cocoa_error(error, srcHiddenErrCode);
        return NO;
    }
    if (dstHidden || srcAncestor || dstAncestor) {
        ps_set_cocoa_error(error, NSFileWriteNoPermissionError);
        return NO;
    }
    NSError * __autoreleasing localErr = nil;
    NSError * __autoreleasing *errPtr = (error != NULL) ? &localErr : NULL;
    BOOL ok = ((BOOL (*)(id, SEL, id, id, NSError * __autoreleasing *))objc_msgSend)(
        fm, swzSel, resolvedSrc, resolvedDst, errPtr);
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_createDirectoryAtPath:(NSString *)path
      withIntermediateDirectories:(BOOL)createIntermediates
                       attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
                            error:(NSError **)error {
    return ps_fm_create_dir_common(
        self, path, NO, createIntermediates, attributes,
        @selector(pm_createDirectoryAtPath:withIntermediateDirectories:attributes:error:),
        error, __builtin_return_address(0));
}

- (BOOL) pm_createDirectoryAtURL:(NSURL *)url
     withIntermediateDirectories:(BOOL)createIntermediates
                      attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
                           error:(NSError **)error {
    return ps_fm_create_dir_common(
        self, url, YES, createIntermediates, attributes,
        @selector(pm_createDirectoryAtURL:withIntermediateDirectories:attributes:error:),
        error, __builtin_return_address(0));
}

- (BOOL) pm_createFileAtPath:(NSString *)path
                    contents:(NSData *)data
                  attributes:(NSDictionary<NSFileAttributeKey, id> *)attr {
    const void *caller = __builtin_return_address(0);
    BOOL hidden = NO, ancestor = NO;
    ps_prepare_fm_path(path, caller, &path, &hidden, &ancestor);
    if (hidden || ancestor || ps_is_hidden_path(path, caller) || ps_is_virtual_ancestor_nsstring(path)) {
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    int dp = 0;
    NSDictionary<NSFileAttributeKey, id> *effAttr = isSys
        ? attr
        : ps_strip_protection_attr_key(attr, NSFileProtectionKey, &dp);
    int prevDp = (!isSys && dp == 0) ? ps_snapshot_dpclass_at_path(path) : 0;
    BOOL ok = [self pm_createFileAtPath:path contents:data attributes:effAttr];
    if (ok && !isSys) {
        int recDp = (dp > 0) ? dp : prevDp;
        if (recDp > 0) {
            ps_record_dpclass_int_for_path(path, recDp, caller);
        }
    }
    return ok;
}

- (BOOL) pm_removeItemAtPath:(NSString *)path error:(NSError **)error {
    return ps_fm_remove_item_common(self, path, NO, @selector(pm_removeItemAtPath:error:), error, __builtin_return_address(0));
}

- (BOOL) pm_removeItemAtURL:(NSURL *)URL error:(NSError **)error {
    return ps_fm_remove_item_common(self, URL, YES, @selector(pm_removeItemAtURL:error:), error, __builtin_return_address(0));
}

- (BOOL) pm_copyItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    return ps_fm_two_item_op(self, srcPath, dstPath, NO, @selector(pm_copyItemAtPath:toPath:error:),
                             NSFileReadNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_copyItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    return ps_fm_two_item_op(self, srcURL, dstURL, YES, @selector(pm_copyItemAtURL:toURL:error:),
                             NSFileReadNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_moveItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    return ps_fm_two_item_op(self, srcPath, dstPath, NO, @selector(pm_moveItemAtPath:toPath:error:),
                             NSFileNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_moveItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    return ps_fm_two_item_op(self, srcURL, dstURL, YES, @selector(pm_moveItemAtURL:toURL:error:),
                             NSFileNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_linkItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    return ps_fm_two_item_op(self, srcPath, dstPath, NO, @selector(pm_linkItemAtPath:toPath:error:),
                             NSFileNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_linkItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    return ps_fm_two_item_op(self, srcURL, dstURL, YES, @selector(pm_linkItemAtURL:toURL:error:),
                             NSFileNoSuchFileError, error, __builtin_return_address(0));
}

- (BOOL) pm_createSymbolicLinkAtPath:(NSString *)path
                 withDestinationPath:(NSString *)destPath
                               error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags(path, destPath, &wasVirtual, &usePrivatePrefix);
    BOOL pathHidden = NO, pathAncestor = NO, destHidden = NO, destAncestor = NO;
    ps_prepare_fm_path(path, caller, &path, &pathHidden, &pathAncestor);
    if (destPath.length > 0 && ![destPath hasPrefix:@"/"]) {
        // Symlink targets are resolved relative to the link's parent directory, not CWD.
        NSString *parentDir = [path stringByDeletingLastPathComponent];
        NSString *joinedDest = (parentDir.length > 0)
            ? [parentDir stringByAppendingPathComponent:destPath]
            : destPath;
        NSString *checkedDest = joinedDest;
        ps_prepare_fm_path(joinedDest, caller, &checkedDest, &destHidden, &destAncestor);
        if (!destHidden && ps_is_hidden_path(checkedDest, caller)) {
            destHidden = YES;
        }
        if (!destAncestor && ps_is_virtual_ancestor_nsstring(checkedDest)) {
            destAncestor = YES;
        }
    } else {
        ps_prepare_fm_path(destPath, caller, &destPath, &destHidden, &destAncestor);
        if (!destHidden && ps_is_hidden_path(destPath, caller)) {
            destHidden = YES;
        }
        if (!destAncestor && ps_is_virtual_ancestor_nsstring(destPath)) {
            destAncestor = YES;
        }
    }
    if (pathHidden || destHidden ||
        ps_is_hidden_path(path, caller) ||
        pathAncestor || destAncestor ||
        ps_is_virtual_ancestor_nsstring(path) ||
        !pt_fs_symlink_target_is_allowed(AT_FDCWD, path.fileSystemRepresentation, destPath.fileSystemRepresentation, caller)) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteNoPermissionError userInfo:nil];
        }
        return NO;
    }
    NSError *localErr = nil;
    BOOL ok = [self pm_createSymbolicLinkAtPath:path
                            withDestinationPath:destPath
                                          error:(error != NULL ? &localErr : NULL)];
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_createSymbolicLinkAtURL:(NSURL *)url
                 withDestinationURL:(NSURL *)destURL
                              error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags([url isFileURL] ? url.path : nil,
                                 [destURL isFileURL] ? destURL.path : nil,
                                 &wasVirtual,
                                 &usePrivatePrefix);
    BOOL urlHidden = NO, urlAncestor = NO, destHidden = NO, destAncestor = NO;
    ps_prepare_fm_url_for_modify(url, caller, &url, &urlHidden, &urlAncestor);
    ps_prepare_fm_url_for_modify(destURL, caller, &destURL, &destHidden, &destAncestor);
    if (urlHidden || destHidden || urlAncestor || destAncestor ||
        ([url isFileURL] && [destURL isFileURL] &&
         !pt_fs_symlink_target_is_allowed(AT_FDCWD, url.path.fileSystemRepresentation, destURL.path.fileSystemRepresentation, caller))) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteNoPermissionError userInfo:nil];
        }
        return NO;
    }
    NSError *localErr = nil;
    BOOL ok = [self pm_createSymbolicLinkAtURL:url
                            withDestinationURL:destURL
                                         error:(error != NULL ? &localErr : NULL)];
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

- (BOOL) pm_replaceItemAtURL:(NSURL *)originalItemURL
               withItemAtURL:(NSURL *)newItemURL
              backupItemName:(NSString *)backupItemName
                     options:(NSFileManagerItemReplacementOptions)options
            resultingItemURL:(NSURL * _Nullable *)resultingURL
                       error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL wasVirtual = NO, usePrivatePrefix = NO;
    ps_detect_path_virtual_flags([originalItemURL isFileURL] ? originalItemURL.path : nil,
                                 [newItemURL isFileURL] ? newItemURL.path : nil,
                                 &wasVirtual,
                                 &usePrivatePrefix);
    BOOL origHidden = NO, origAncestor = NO, newHidden = NO, newAncestor = NO;
    ps_prepare_fm_url_for_modify(originalItemURL, caller, &originalItemURL, &origHidden, &origAncestor);
    ps_prepare_fm_url_for_modify(newItemURL, caller, &newItemURL, &newHidden, &newAncestor);
    if (origHidden || newHidden) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
        }
        return NO;
    }
    if (origAncestor || newAncestor) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteNoPermissionError userInfo:nil];
        }
        return NO;
    }
    NSError *localErr = nil;
    BOOL ok = [self pm_replaceItemAtURL:originalItemURL
                          withItemAtURL:newItemURL
                         backupItemName:backupItemName
                                options:options
                       resultingItemURL:resultingURL
                                  error:(error != NULL ? &localErr : NULL)];
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (ok && resultingURL != NULL && *resultingURL != nil && (isAppCaller || wasVirtual)) {
        *resultingURL = ps_virtualize_nsurl_for_app(*resultingURL, usePrivatePrefix);
    }
    return ok;
}

static BOOL ps_is_unallowed_other_user_tilde(NSString *path, const void *caller) {
    if (path == nil || ![path hasPrefix:@"~"] ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return NO;
    }
    if (path.length == 1 || [path characterAtIndex:1] == '/') {
        return NO;
    }
    NSRange slash = [path rangeOfString:@"/"];
    NSString *user = (slash.location == NSNotFound)
        ? [path substringFromIndex:1]
        : [path substringWithRange:NSMakeRange(1, slash.location - 1)];
    return ![user isEqualToString:@"mobile"];
}

- (BOOL) pm_setAttributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
             ofItemAtPath:(NSString *)path
                    error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    id resolvedObj = nil;
    BOOL hidden = NO, ancestor = NO, wasVirtual = NO, usePrivatePrefix = NO;
    ps_fm_prepare_single_modify(path, NO, caller, &resolvedObj, &hidden, &ancestor, &wasVirtual, &usePrivatePrefix);
    NSString *resolvedPath = (NSString *)resolvedObj;
    if (hidden || ancestor) {
        ps_set_cocoa_error(error, hidden ? NSFileNoSuchFileError : NSFileWriteNoPermissionError);
        return NO;
    }
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    int dp = 0;
    NSDictionary<NSFileAttributeKey, id> *effAttrs = isSys
        ? attributes
        : ps_strip_protection_attr_key(attributes, NSFileProtectionKey, &dp);
    NSError *localErr = nil;
    BOOL ok = NO;
    if (!isSys && dp > 0 && effAttrs.count == 0) {
        char raw[PATH_MAX];
        struct stat st;
        if (resolvedPath.length > 0 &&
            CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
            !pt_is_sensitive_host_fd_path(raw, caller) &&
            stat(raw, &st) == 0) {
            pt_record_stat_dpclass(st.st_dev, st.st_ino, dp);
            return YES;
        }
        ps_set_cocoa_error(error, NSFileNoSuchFileError);
        return NO;
    }
    ok = [self pm_setAttributes:effAttrs
                   ofItemAtPath:resolvedPath
                          error:(error != NULL ? &localErr : NULL)];
    if (ok && dp > 0) {
        ps_record_dpclass_int_for_path(resolvedPath, dp, caller);
    }
    if (!ok) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
    }
    return ok;
}

static NSString *ps_nsstring_expand_tilde(NSString *orig, SEL swzSel, const void *caller) {
    if (ps_is_unallowed_other_user_tilde(orig, caller)) {
        return orig;
    }
    NSString *expanded = ((NSString *(*)(id, SEL))objc_msgSend)(orig, swzSel);
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    return ps_finalize_sanitized_nsstring_path(orig, expanded, isSys, caller);
}

static NSString *ps_nsstring_resolve_or_standardize(NSString *orig,
                                                    SEL swzSel,
                                                    SEL pubSel,
                                                    BOOL handleTilde,
                                                    const void *caller) {
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    if (handleTilde && [orig hasPrefix:@"~"]) {
        if (ps_is_unallowed_other_user_tilde(orig, caller)) {
            return orig;
        }
        NSString *res = ((NSString *(*)(id, SEL))objc_msgSend)(orig, swzSel);
        return ps_finalize_sanitized_nsstring_path(orig, res, isSys, caller);
    }
    if (ps_is_virtual_container_nsstring(orig)) {
        NSString *resolvedIn = ps_resolve_virtual_nsstring_path(orig);
        if (!isSys && ps_is_hidden_path(resolvedIn, caller)) {
            return orig;
        }
        NSString *resolvedOut = nil;
        pt_enter_internal_scope();
        @try {
            resolvedOut = ((NSString *(*)(id, SEL))objc_msgSend)(resolvedIn, pubSel);
        } @finally {
            pt_leave_internal_scope();
        }
        return ps_finalize_sanitized_nsstring_path(orig, resolvedOut, isSys, caller);
    }
    if (ps_is_virtual_ancestor_nsstring(orig)) {
        return ps_normalize_virtual_ancestor_nsstring(orig);
    }
    if (!isSys && ps_is_hidden_path(orig, caller)) {
        return ps_finalize_sanitized_nsstring_path(orig, orig, isSys, caller);
    }
    NSString *res = ((NSString *(*)(id, SEL))objc_msgSend)(orig, swzSel);
    return ps_finalize_sanitized_nsstring_path(orig, res, isSys, caller);
}

static NSURL *ps_nsurl_resolve_or_standardize(NSURL *selfURL, SEL swzSel, const void *caller) {
    BOOL isSys = ps_is_effective_system_or_playtools_caller(caller);
    if ([selfURL isFileURL]) {
        NSString *origPath = [selfURL path];
        if (ps_is_virtual_container_nsstring(origPath)) {
            NSURL *resolvedIn = ps_resolve_virtual_nsurl(selfURL);
            if (!isSys && ps_is_hidden_path([resolvedIn path], caller)) {
                return selfURL;
            }
            NSURL *resolvedOut = nil;
            pt_enter_internal_scope();
            @try {
                resolvedOut = ((NSURL *(*)(id, SEL))objc_msgSend)(resolvedIn, swzSel);
            } @finally {
                pt_leave_internal_scope();
            }
            return ps_finalize_sanitized_nsurl(selfURL, resolvedOut, isSys, caller);
        }
        if (ps_is_virtual_ancestor_nsstring(origPath)) {
            return ps_rebuild_file_nsurl(selfURL, ps_normalize_virtual_ancestor_nsstring(origPath));
        }
        if (!isSys && ps_is_hidden_path(origPath, caller)) {
            return ps_finalize_sanitized_nsurl(selfURL, selfURL, isSys, caller);
        }
    }
    NSURL *res = ((NSURL *(*)(id, SEL))objc_msgSend)(selfURL, swzSel);
    return ps_finalize_sanitized_nsurl(selfURL, res, isSys, caller);
}

- (NSString *) pm_stringByExpandingTildeInPath {
    return ps_nsstring_expand_tilde((NSString *)self, @selector(pm_stringByExpandingTildeInPath), __builtin_return_address(0));
}

- (NSString *) pm_ps2_stringByExpandingTildeInPath {
    return ps_nsstring_expand_tilde((NSString *)self, @selector(pm_ps2_stringByExpandingTildeInPath), __builtin_return_address(0));
}

- (NSString *) pm_stringByResolvingSymlinksInPath {
    return ps_nsstring_resolve_or_standardize((NSString *)self, @selector(pm_stringByResolvingSymlinksInPath),
                                              @selector(stringByResolvingSymlinksInPath), NO, __builtin_return_address(0));
}

- (NSString *) pm_ps2_stringByResolvingSymlinksInPath {
    return ps_nsstring_resolve_or_standardize((NSString *)self, @selector(pm_ps2_stringByResolvingSymlinksInPath),
                                              @selector(stringByResolvingSymlinksInPath), NO, __builtin_return_address(0));
}

- (NSString *) pm_stringByStandardizingPath {
    return ps_nsstring_resolve_or_standardize((NSString *)self, @selector(pm_stringByStandardizingPath),
                                              @selector(stringByStandardizingPath), YES, __builtin_return_address(0));
}

- (NSString *) pm_ps2_stringByStandardizingPath {
    return ps_nsstring_resolve_or_standardize((NSString *)self, @selector(pm_ps2_stringByStandardizingPath),
                                              @selector(stringByStandardizingPath), YES, __builtin_return_address(0));
}

- (NSURL *) pm_URLByResolvingSymlinksInPath {
    return ps_nsurl_resolve_or_standardize((NSURL *)self, @selector(pm_URLByResolvingSymlinksInPath), __builtin_return_address(0));
}

- (NSURL *) pm_URLByStandardizingPath {
    return ps_nsurl_resolve_or_standardize((NSURL *)self, @selector(pm_URLByStandardizingPath), __builtin_return_address(0));
}

- (NSURL *) pm_fileReferenceURL {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_fileReferenceURL];
    }
    NSURL *selfURL = (NSURL *)self;
    if ([selfURL isFileURL]) {
        NSString *origPath = [selfURL path];
        BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
        NSURL *resolved = ps_resolve_virtual_nsurl(selfURL);
        NSString *resolvedPath = [resolved isFileURL] ? [resolved path] : nil;
        if (resolvedPath != nil && ps_is_hidden_path(resolvedPath, caller)) {
            return nil;
        }
        if (!wasVirtual &&
            (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            return ps_rebuild_file_nsurl(selfURL, ps_normalize_virtual_ancestor_nsstring(origPath ?: resolvedPath));
        }
        if (resolved != selfURL) {
            return [(id)resolved pm_fileReferenceURL];
        }
    }
    return [self pm_fileReferenceURL];
}

- (NSURL *) pm_filePathURL {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_filePathURL];
    }
    NSURL *selfURL = (NSURL *)self;
    NSURL *queryTarget = selfURL;
    BOOL usePrivatePrefix = NO;
    if ([selfURL isFileURL]) {
        NSString *origPath = [selfURL path];
        BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
        usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
        NSURL *resolved = ps_resolve_virtual_nsurl(selfURL);
        NSString *resolvedPath = [resolved isFileURL] ? [resolved path] : nil;
        NSString *sanResolvedPath = ps_strip_iossupport_nsstring(resolvedPath);
        if ((origPath.length > 0 && ps_is_hidden_path(origPath, caller)) ||
            (sanResolvedPath.length > 0 && ps_is_hidden_path(sanResolvedPath, caller))) {
            return nil;
        }
        if (!wasVirtual &&
            (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            return ps_rebuild_file_nsurl(selfURL, ps_normalize_virtual_ancestor_nsstring(origPath ?: resolvedPath));
        }
        if (resolved != nil && resolved != selfURL) {
            queryTarget = resolved;
        }
    }
    NSURL *res = (queryTarget != selfURL) ? [(id)queryTarget pm_filePathURL] : [self pm_filePathURL];
    BOOL isHidden = NO;
    NSURL *sanitized = ps_sanitize_file_path_nsurl(res, usePrivatePrefix, caller, &isHidden);
    return isHidden ? nil : sanitized;
}

static id ps_sanitize_bookmark_value(NSURL *synthOrigURL,
                                     NSURLResourceKey key,
                                     id val,
                                     BOOL usePrivatePrefix,
                                     const void *caller,
                                     BOOL *outShouldDrop) {
    if (outShouldDrop != NULL) {
        *outShouldDrop = NO;
    }
    if (val == nil || key == nil) {
        return nil;
    }
    if ([key isEqualToString:NSURLPathKey] || [key isEqualToString:NSURLCanonicalPathKey]) {
        if ([val isKindOfClass:[NSString class]]) {
            if (ps_is_hidden_path((NSString *)val, caller)) {
                if (outShouldDrop != NULL) *outShouldDrop = YES;
                return nil;
            }
            BOOL priv = [key isEqualToString:NSURLCanonicalPathKey] ? YES : (usePrivatePrefix || [(NSString *)val hasPrefix:@"/private/"]);
            return ps_virtualize_nsstring_path_for_app((NSString *)val, priv);
        }
        return val;
    }
    if ([key isEqualToString:NSURLParentDirectoryURLKey]) {
        if ([val isKindOfClass:[NSURL class]] && [(NSURL *)val isFileURL]) {
            NSString *pp = [(NSURL *)val path];
            if (pp.length > 0 && ps_is_hidden_path(pp, caller)) {
                if (outShouldDrop != NULL) *outShouldDrop = YES;
                return nil;
            }
            return ps_virtualize_nsurl_for_app((NSURL *)val, usePrivatePrefix || [pp hasPrefix:@"/private/"]);
        }
        return val;
    }
    if ([key isEqualToString:NSURLFileProtectionKey]) {
        NSString *rpath = [synthOrigURL isFileURL] ? synthOrigURL.path : nil;
        return ps_synthesized_file_protection_for_path(rpath, [synthOrigURL hasDirectoryPath]);
    }
    return ps_sanitize_url_resource_value(synthOrigURL, key, val, usePrivatePrefix, caller);
}

static NSURL *ps_infer_bookmark_synth_url(NSDictionary *dict,
                                            NSData *bookmarkData,
                                            const void *caller,
                                            BOOL *outIsHiddenTarget) {
    if (outIsHiddenTarget != NULL) {
        *outIsHiddenTarget = NO;
    }
    NSString *p = nil;
    if (dict != nil) {
        id pathObj = dict[NSURLPathKey] ?: dict[NSURLCanonicalPathKey];
        if ([pathObj isKindOfClass:[NSString class]]) {
            p = (NSString *)pathObj;
        } else {
            id volObj = dict[NSURLVolumeURLKey];
            if ([volObj isKindOfClass:[NSURL class]] && [(NSURL *)volObj isFileURL]) {
                p = [(NSURL *)volObj path];
            }
        }
    }
    if (p.length == 0 && bookmarkData != nil) {
        CFTypeRef cfPath = NULL;
        pt_enter_internal_scope();
        @try {
            cfPath = CFURLCreateResourcePropertyForKeyFromBookmarkData(
                kCFAllocatorDefault, (__bridge CFStringRef)NSURLPathKey, (__bridge CFDataRef)bookmarkData);
            if (cfPath == NULL) {
                cfPath = CFURLCreateResourcePropertyForKeyFromBookmarkData(
                    kCFAllocatorDefault, (__bridge CFStringRef)NSURLVolumeURLKey, (__bridge CFDataRef)bookmarkData);
            }
        } @finally {
            pt_leave_internal_scope();
        }
        if (cfPath != NULL) {
            id obj = (__bridge_transfer id)cfPath;
            if ([obj isKindOfClass:[NSString class]]) {
                p = (NSString *)obj;
            } else if ([obj isKindOfClass:[NSURL class]] && [(NSURL *)obj isFileURL]) {
                p = [(NSURL *)obj path];
            }
        }
    }
    if (outIsHiddenTarget != NULL && caller != NULL && p.length > 0 &&
        ps_is_sensitive_or_hidden_nsstring(p, caller)) {
        *outIsHiddenTarget = YES;
    }
    if ([p isEqualToString:@"/System/Volumes/Data"] || [p isEqualToString:@"/System/Volumes/Data/"]) {
        p = @"/private/var";
    }
    return (p.length > 0) ? [NSURL fileURLWithPath:p] : nil;
}

static NSDictionary<NSURLResourceKey, id> *ps_sanitize_bookmark_resource_dict(
    NSDictionary *dict,
    NSArray<NSURLResourceKey> *keys,
    NSData *bookmarkData,
    const void *caller,
    BOOL *outHiddenTarget) {
    if (outHiddenTarget != NULL) {
        *outHiddenTarget = NO;
    }
    if (dict == nil || dict.count == 0) {
        return dict;
    }
    BOOL hiddenTarget = NO;
    NSURL *synthURL = ps_infer_bookmark_synth_url(dict, bookmarkData, caller, &hiddenTarget);
    if (hiddenTarget) {
        if (outHiddenTarget != NULL) {
            *outHiddenTarget = YES;
        }
        return nil;
    }
    NSString *sp = synthURL.path;
    BOOL usePriv = (sp != nil && [sp hasPrefix:@"/private/"]);
    NSMutableDictionary *mapped = nil;
    for (NSURLResourceKey k in [dict allKeys]) {
        id val = dict[k];
        BOOL drop = NO;
        id cleanVal = ps_sanitize_bookmark_value(synthURL, k, val, usePriv, caller, &drop);
        if (drop) {
            if (mapped == nil) mapped = [dict mutableCopy];
            [mapped removeObjectForKey:k];
        } else if (cleanVal != val && ![cleanVal isEqual:val]) {
            if (mapped == nil) mapped = [dict mutableCopy];
            mapped[k] = cleanVal;
        }
    }
    if ([keys containsObject:NSURLFileProtectionKey] && (mapped ?: dict)[NSURLFileProtectionKey] == nil) {
        if (mapped == nil) mapped = [dict mutableCopy];
        mapped[NSURLFileProtectionKey] = ps_synthesized_file_protection_for_path(sp, NO);
    }
    return (mapped != nil) ? [mapped copy] : dict;
}

+ (NSDictionary<NSURLResourceKey, id> *) pm_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys
                                                 fromBookmarkData:(NSData *)bookmarkData {
    const void *caller = __builtin_return_address(0);
    NSDictionary *orig = [self pm_resourceValuesForKeys:keys fromBookmarkData:bookmarkData];
    if (orig == nil || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return orig;
    }
    BOOL hiddenTarget = NO;
    NSDictionary *san = ps_sanitize_bookmark_resource_dict(orig, keys, bookmarkData, caller, &hiddenTarget);
    return hiddenTarget ? nil : san;
}

+ (id) pm_URLByResolvingBookmarkData:(NSData *)bookmarkData
                               options:(NSURLBookmarkResolutionOptions)options
                         relativeToURL:(NSURL *)relativeURL
                   bookmarkDataIsStale:(BOOL *)isStale
                                 error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_URLByResolvingBookmarkData:bookmarkData
                                           options:options
                                     relativeToURL:relativeURL
                               bookmarkDataIsStale:isStale
                                             error:error];
    }
    NSURL *effRel = (relativeURL != nil) ? ps_resolve_virtual_nsurl(relativeURL) : nil;
    BOOL usePrivRel = ([relativeURL isFileURL] && [relativeURL.path hasPrefix:@"/private/"]);
    NSError *localErr = nil;
    id rawRes = [self pm_URLByResolvingBookmarkData:bookmarkData
                                            options:options
                                      relativeToURL:effRel
                                bookmarkDataIsStale:isStale
                                              error:(error != NULL ? &localErr : NULL)];
    if (rawRes == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivRel, NO, caller);
        return nil;
    }
    NSURL *res = (NSURL *)rawRes;
    BOOL isHidden = NO;
    NSURL *san = ps_sanitize_file_path_nsurl(res, ([res.path hasPrefix:@"/private/"]), caller, &isHidden);
    if (isHidden) {
        ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
        return nil;
    }
    return san;
}

- (id) pm_initByResolvingBookmarkData:(NSData *)bookmarkData
                                options:(NSURLBookmarkResolutionOptions)options
                          relativeToURL:(NSURL *)relativeURL
                    bookmarkDataIsStale:(BOOL *)isStale
                                  error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_initByResolvingBookmarkData:bookmarkData
                                            options:options
                                      relativeToURL:relativeURL
                                bookmarkDataIsStale:isStale
                                              error:error];
    }
    NSURL *effRel = (relativeURL != nil) ? ps_resolve_virtual_nsurl(relativeURL) : nil;
    BOOL usePrivRel = ([relativeURL isFileURL] && [relativeURL.path hasPrefix:@"/private/"]);
    NSError *localErr = nil;
    id rawRes = [self pm_initByResolvingBookmarkData:bookmarkData
                                             options:options
                                       relativeToURL:effRel
                                 bookmarkDataIsStale:isStale
                                               error:(error != NULL ? &localErr : NULL)];
    if (rawRes == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivRel, NO, caller);
        return nil;
    }
    NSURL *res = (NSURL *)rawRes;
    BOOL isHidden = NO;
    NSURL *san = ps_sanitize_file_path_nsurl(res, ([res.path hasPrefix:@"/private/"]), caller, &isHidden);
    if (isHidden) {
        ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
        return nil;
    }
    return san;
}

- (NSData *) pm_bookmarkDataWithOptions:(NSURLBookmarkCreationOptions)options
         includingResourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys
                          relativeToURL:(NSURL *)relativeURL
                                  error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    NSURL *selfURL = (NSURL *)self;
    if (![selfURL isFileURL] || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return [self pm_bookmarkDataWithOptions:options
                 includingResourceValuesForKeys:keys
                                  relativeToURL:relativeURL
                                          error:error];
    }
    NSString *origPath = [selfURL path];
    BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
    BOOL usePriv = (origPath != nil && [origPath hasPrefix:@"/private/"]);
    NSURL *resolvedSelf = ps_resolve_virtual_nsurl(selfURL);
    NSString *resolvedPath = [resolvedSelf isFileURL] ? [resolvedSelf path] : nil;
    if (ps_is_hidden_path(origPath, caller) ||
        ps_is_hidden_path(ps_strip_iossupport_nsstring(resolvedPath), caller) ||
        ps_is_virtual_ancestor_nsstring(origPath) ||
        ps_is_virtual_ancestor_nsstring(resolvedPath)) {
        ps_set_cocoa_error(error, NSFileReadNoSuchFileError);
        return nil;
    }
    NSURL *effRel = (relativeURL != nil) ? ps_resolve_virtual_nsurl(relativeURL) : nil;
    NSError *localErr = nil;
    NSData *data = [(id)(resolvedSelf ?: selfURL) pm_bookmarkDataWithOptions:options
                                             includingResourceValuesForKeys:keys
                                                              relativeToURL:effRel
                                                                      error:(error != NULL ? &localErr : NULL)];
    if (data == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePriv, wasVirtual, caller);
    }
    return data;
}

static CFDictionaryRef ps_CFURLCreateResourcePropertiesForKeysFromBookmarkData(
    CFAllocatorRef allocator,
    CFArrayRef resourcePropertiesToReturn,
    CFDataRef bookmark) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    CFDictionaryRef res = CFURLCreateResourcePropertiesForKeysFromBookmarkData(allocator, resourcePropertiesToReturn, bookmark);
    if (res == NULL || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return res;
    }
    NSDictionary *sanitized = nil;
    BOOL hiddenTarget = NO;
    @autoreleasepool {
        NSDictionary *nsRes = (__bridge NSDictionary *)res;
        NSArray<NSURLResourceKey> *nsKeys = (__bridge NSArray<NSURLResourceKey> *)resourcePropertiesToReturn;
        sanitized = ps_sanitize_bookmark_resource_dict(nsRes, nsKeys, (__bridge NSData *)bookmark, caller, &hiddenTarget);
    }
    if (hiddenTarget) {
        CFRelease(res);
        return NULL;
    }
    if (sanitized != nil && sanitized != (__bridge NSDictionary *)res) {
        CFRelease(res);
        return (__bridge_retained CFDictionaryRef)sanitized;
    }
    return res;
}

static CFTypeRef ps_CFURLCreateResourcePropertyForKeyFromBookmarkData(
    CFAllocatorRef allocator,
    CFStringRef resourcePropertyKey,
    CFDataRef bookmark) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    CFTypeRef res = CFURLCreateResourcePropertyForKeyFromBookmarkData(allocator, resourcePropertyKey, bookmark);
    if (res == NULL || resourcePropertyKey == NULL ||
        !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return res;
    }
    NSURLResourceKey nsKey = (__bridge NSURLResourceKey)resourcePropertyKey;
    id cleanVal = nil;
    BOOL shouldDrop = NO;
    BOOL hiddenTarget = NO;
    @autoreleasepool {
        NSURL *synthURL = ps_infer_bookmark_synth_url(nil, (__bridge NSData *)bookmark, caller, &hiddenTarget);
        if (!hiddenTarget) {
            id nsVal = (__bridge id)res;
            BOOL usePriv = ([synthURL.path hasPrefix:@"/private/"]);
            cleanVal = ps_sanitize_bookmark_value(synthURL, nsKey, nsVal, usePriv, caller, &shouldDrop);
        }
    }
    if (hiddenTarget || shouldDrop || cleanVal == nil) {
        CFRelease(res);
        return NULL;
    }
    if (cleanVal != (__bridge id)res) {
        CFRelease(res);
        return (__bridge_retained CFTypeRef)cleanVal;
    }
    return res;
}

static CFURLRef ps_CFURLCreateByResolvingBookmarkData(
    CFAllocatorRef allocator,
    CFDataRef bookmark,
    CFURLBookmarkResolutionOptions options,
    CFURLRef relativeToURL,
    CFArrayRef resourcePropertiesToInclude,
    Boolean *isStale,
    CFErrorRef *error) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCreateByResolvingBookmarkData(
            allocator, bookmark, options, relativeToURL, resourcePropertiesToInclude, isStale, error);
    }
    @autoreleasepool {
        CFURLRef effRel = relativeToURL;
        __attribute__((objc_precise_lifetime)) NSURL *nsRelResolved = nil;
        BOOL usePrivRel = NO;
        if (relativeToURL != NULL) {
            NSURL *nsRelIn = (__bridge NSURL *)relativeToURL;
            usePrivRel = ([nsRelIn isFileURL] && [nsRelIn.path hasPrefix:@"/private/"]);
            nsRelResolved = ps_resolve_virtual_nsurl(nsRelIn);
            if (nsRelResolved != nil) {
                effRel = (__bridge CFURLRef)nsRelResolved;
            }
        }
        CFErrorRef localErr = NULL;
        CFURLRef res = CFURLCreateByResolvingBookmarkData(
            allocator, bookmark, options, effRel, resourcePropertiesToInclude, isStale, error != NULL ? &localErr : NULL);
        if (res == NULL) {
            ps_assign_virtualized_cferror(error, localErr, usePrivRel, NO, caller);
            return NULL;
        }
        NSURL *nsRes = (__bridge NSURL *)res;
        BOOL isHidden = NO;
        NSURL *sanitized = ps_sanitize_file_path_nsurl(nsRes, [nsRes.path hasPrefix:@"/private/"], caller, &isHidden);
        if (isHidden) {
            if (error != NULL) {
                *error = CFErrorCreate(allocator,
                                       (__bridge CFStringRef)NSCocoaErrorDomain,
                                       NSFileReadNoSuchFileError,
                                       NULL);
            }
            CFRelease(res);
            return NULL;
        }
        if (sanitized != nil && sanitized != nsRes) {
            CFRelease(res);
            return (__bridge_retained CFURLRef)sanitized;
        }
        return res;
    }
}

static CFDataRef ps_CFURLCreateBookmarkData(
    CFAllocatorRef allocator,
    CFURLRef url,
    CFURLBookmarkCreationOptions options,
    CFArrayRef resourcePropertiesToInclude,
    CFURLRef relativeToURL,
    CFErrorRef *error) CF_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    if (url == NULL || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCreateBookmarkData(allocator, url, options, resourcePropertiesToInclude, relativeToURL, error);
    }
    @autoreleasepool {
        NSURL *nsIn = (__bridge NSURL *)url;
        if (![nsIn isFileURL]) {
            return CFURLCreateBookmarkData(allocator, url, options, resourcePropertiesToInclude, relativeToURL, error);
        }
        NSString *origPath = [nsIn path];
        BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
        BOOL usePriv = (origPath != nil && [origPath hasPrefix:@"/private/"]);
        __attribute__((objc_precise_lifetime)) NSURL *resolvedSelf = ps_resolve_virtual_nsurl(nsIn);
        NSString *resolvedPath = [resolvedSelf isFileURL] ? [resolvedSelf path] : nil;
        if (ps_is_hidden_path(origPath, caller) ||
            ps_is_hidden_path(ps_strip_iossupport_nsstring(resolvedPath), caller) ||
            ps_is_virtual_ancestor_nsstring(origPath) ||
            ps_is_virtual_ancestor_nsstring(resolvedPath)) {
            if (error != NULL) {
                *error = CFErrorCreate(allocator,
                                       (__bridge CFStringRef)NSCocoaErrorDomain,
                                       NSFileReadNoSuchFileError,
                                       NULL);
            }
            return NULL;
        }
        __attribute__((objc_precise_lifetime)) NSURL *resolvedRel = nil;
        CFURLRef effRel = relativeToURL;
        if (relativeToURL != NULL) {
            resolvedRel = ps_resolve_virtual_nsurl((__bridge NSURL *)relativeToURL);
            if (resolvedRel != nil) {
                effRel = (__bridge CFURLRef)resolvedRel;
            }
        }
        CFURLRef targetURL = (resolvedSelf != nil) ? (__bridge CFURLRef)resolvedSelf : url;
        CFErrorRef localErr = NULL;
        CFDataRef data = CFURLCreateBookmarkData(
            allocator, targetURL, options, resourcePropertiesToInclude, effRel, error != NULL ? &localErr : NULL);
        if (data == NULL) {
            ps_assign_virtualized_cferror(error, localErr, usePriv, wasVirtual, caller);
        }
        return data;
    }
}

PT_INTERPOSE(ps_CFURLCreateResourcePropertiesForKeysFromBookmarkData, CFURLCreateResourcePropertiesForKeysFromBookmarkData)
PT_INTERPOSE(ps_CFURLCreateResourcePropertyForKeyFromBookmarkData, CFURLCreateResourcePropertyForKeyFromBookmarkData)
PT_INTERPOSE(ps_CFURLCreateByResolvingBookmarkData, CFURLCreateByResolvingBookmarkData)
PT_INTERPOSE(ps_CFURLCreateBookmarkData, CFURLCreateBookmarkData)


- (void) pm_ql_setDataSource:(id)dataSource {
    if (dataSource == nil || [dataSource isKindOfClass:[PSQLDataSourceProxy class]]) {
        objc_setAssociatedObject(self, &kPSQLProxyAssocKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self pm_ql_setDataSource:dataSource];
        return;
    }
    PSQLDataSourceProxy *proxy = [[PSQLDataSourceProxy alloc] init];
    proxy.target = dataSource;
    objc_setAssociatedObject(self, &kPSQLProxyAssocKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_ql_setDataSource:proxy];
}

- (id) pm_ql_dataSource {
    const void *caller = __builtin_return_address(0);
    id raw = [self pm_ql_dataSource];
    if ([raw isKindOfClass:[PSQLDataSourceProxy class]] &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        return ((PSQLDataSourceProxy *)raw).target;
    }
    return raw;
}

- (instancetype) pm_dic_initWithURL:(NSURL *)url {
    return [self pm_dic_initWithURL:ps_resolve_virtual_nsurl(url)];
}

- (void) pm_dic_setURL:(NSURL *)url {
    [self pm_dic_setURL:ps_resolve_virtual_nsurl(url)];
}

- (NSURL *) pm_dic_URL {
    return ps_virtualize_bundle_url_for_caller([self pm_dic_URL], __builtin_return_address(0));
}

- (instancetype) pm_initWithActivityItems:(NSArray *)activityItems
                    applicationActivities:(NSArray *)applicationActivities {
    if (activityItems.count > 0) {
        NSMutableArray *resolvedItems = nil;
        for (NSUInteger i = 0; i < activityItems.count; i++) {
            id item = activityItems[i];
            if ([item isKindOfClass:[NSURL class]] && [(NSURL *)item isFileURL]) {
                NSURL *resolved = ps_resolve_virtual_nsurl((NSURL *)item);
                if (resolved != nil && resolved != item && ![resolved isEqual:item]) {
                    if (resolvedItems == nil) {
                        resolvedItems = [activityItems mutableCopy];
                    }
                    resolvedItems[i] = resolved;
                }
            }
        }
        if (resolvedItems != nil) {
            return [self pm_initWithActivityItems:resolvedItems applicationActivities:applicationActivities];
        }
    }
    return [self pm_initWithActivityItems:activityItems applicationActivities:applicationActivities];
}


@end


__attribute__((visibility("hidden"))) void ps_install_quicklook_hooks_if_loaded(void) {
    static const ps_dynamic_hook_spec_t kQLSpecs[] = {
        PS_HOOK_SPEC_INST("setDataSource:", "pm_ql_setDataSource:"),
        PS_HOOK_SPEC_INST("dataSource",     "pm_ql_dataSource"),
    };
    static const ps_dynamic_hook_spec_t kDICSpecs[] = {
        PS_HOOK_SPEC_INST("initWithURL:", "pm_dic_initWithURL:"),
        PS_HOOK_SPEC_INST("setURL:",      "pm_dic_setURL:"),
        PS_HOOK_SPEC_INST("URL",          "pm_dic_URL"),
    };
    static const ps_dynamic_hook_spec_t kActSpecs[] = {
        PS_HOOK_SPEC_INST("initWithActivityItems:applicationActivities:", "pm_initWithActivityItems:applicationActivities:"),
    };
    static ps_dynamic_hook_group_t s_groups[] = {
        PS_HOOK_GROUP("QLPreviewController",            kQLSpecs),
        PS_HOOK_GROUP("UIDocumentInteractionController", kDICSpecs),
        PS_HOOK_GROUP("UIActivityViewController",        kActSpecs),
    };
    ps_install_dynamic_hook_groups(s_groups, PS_ARRAY_COUNT(s_groups));
}

__attribute__((constructor))
static void pt_fs_objc_install_volume_hooks(void) {
    static dispatch_once_t volOnce;
    dispatch_once(&volOnce, ^{
        Class fmCls = objc_getClass("NSFileManager");
        if (fmCls != Nil &&
            class_getInstanceMethod(fmCls, @selector(mountedVolumeURLsIncludingResourceValuesForKeys:options:)) != NULL) {
            ps_swizzle_instance_method(fmCls,
                                       @selector(mountedVolumeURLsIncludingResourceValuesForKeys:options:),
                                       @selector(pm_mountedVolumeURLsIncludingResourceValuesForKeys:options:));
        }
        if (fmCls != Nil &&
            class_getInstanceMethod(fmCls, @selector(attributesOfFileSystemForPath:error:)) != NULL) {
            ps_swizzle_instance_method(fmCls,
                                       @selector(attributesOfFileSystemForPath:error:),
                                       @selector(pm_attributesOfFileSystemForPath:error:));
        }
    });
}

static BOOL ps_assign_virtualized_cferror(CFErrorRef *outError,
                                          CFErrorRef CF_CONSUMED rawError,
                                          BOOL usePrivatePrefix,
                                          BOOL forceVirtualize,
                                          const void *caller) {
    if (rawError == NULL) {
        return NO;
    }
    if (outError == NULL) {
        CFRelease(rawError);
        return YES;
    }
    NSError *nsErr = (__bridge_transfer NSError *)rawError;
    NSError *virtErr = nil;
    ps_assign_virtualized_nserror(&virtErr, nsErr, usePrivatePrefix, forceVirtualize, caller);
    *outError = (virtErr != nil) ? (__bridge_retained CFErrorRef)virtErr : NULL;
    return (*outError != NULL);
}

static void ps_sanitize_cfurl_single_property_out(NSURL *origURL,
                                                  NSURL *resolvedURL,
                                                  CFStringRef key,
                                                  void *propertyValueTypeRefPtr,
                                                  BOOL usePrivatePrefix,
                                                  BOOL synthProtectionIfNull,
                                                  const void *caller) {
    if (propertyValueTypeRefPtr == NULL) {
        return;
    }
    CFTypeRef rawVal = *(CFTypeRef *)propertyValueTypeRefPtr;
    if (rawVal != NULL) {
        id objVal = (__bridge id)rawVal;
        id cleanVal = ps_sanitize_url_resource_value(origURL, (__bridge NSURLResourceKey)key, objVal, usePrivatePrefix, caller);
        if (cleanVal != objVal && ![cleanVal isEqual:objVal]) {
            CFRelease(rawVal);
            *(CFTypeRef *)propertyValueTypeRefPtr = (cleanVal != nil) ? CFBridgingRetain(cleanVal) : NULL;
        }
    } else if (synthProtectionIfNull && CFEqual(key, (__bridge CFStringRef)NSURLFileProtectionKey)) {
        NSString *prot = ps_synthesized_file_protection_for_path(
            [resolvedURL isFileURL] ? [resolvedURL path] : nil,
            [resolvedURL hasDirectoryPath]);
        *(CFTypeRef *)propertyValueTypeRefPtr = CFBridgingRetain(prot);
    }
}

__attribute__((visibility("hidden")))
Boolean pt_CFURLCopyResourcePropertyForKey(CFURLRef url,
                                           CFStringRef key,
                                           void *propertyValueTypeRefPtr,
                                           CFErrorRef *error) {
    const void *caller = __builtin_return_address(0);
    if (url == NULL || key == NULL ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCopyResourcePropertyForKey(url, key, propertyValueTypeRefPtr, error);
    }
    @autoreleasepool {
        NSURL *origURL = (__bridge NSURL *)url;
        NSString *origPath = [origURL isFileURL] ? [origURL path] : nil;
        BOOL wasVirtual = NO, usePrivatePrefix = NO, usedBackup = NO;
        __attribute__((objc_precise_lifetime)) NSURL *resolvedURL = ps_resolve_readonly_nsurl_and_backup(
            origURL, caller, &wasVirtual, &usePrivatePrefix, &usedBackup);
        NSString *resolvedPath = [resolvedURL isFileURL] ? [resolvedURL path] : nil;
        if (!usedBackup && resolvedPath != nil && ps_is_hidden_path(resolvedPath, caller)) {
            if (propertyValueTypeRefPtr != NULL) {
                *(CFTypeRef *)propertyValueTypeRefPtr = NULL;
            }
            if (error != NULL) {
                *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainCocoa, NSFileReadNoSuchFileError, NULL);
            }
            return false;
        }
        if (!wasVirtual && [origURL isFileURL] &&
            (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            BOOL handled = NO;
            id v = ps_virtual_ancestor_resource_value_for_key(origPath ?: resolvedPath,
                                                              (__bridge NSURLResourceKey)key,
                                                              &handled);
            if (handled) {
                if (propertyValueTypeRefPtr != NULL) {
                    *(CFTypeRef *)propertyValueTypeRefPtr = (v != nil) ? CFBridgingRetain(v) : NULL;
                }
                return true;
            }
            NSURL *backingURL = [NSURL fileURLWithPath:@"/private/var" isDirectory:YES];
            CFErrorRef localErr = NULL;
            Boolean okAnc = CFURLCopyResourcePropertyForKey((__bridge CFURLRef)backingURL,
                                                            key,
                                                            propertyValueTypeRefPtr,
                                                            (error != NULL) ? &localErr : NULL);
            if (!okAnc) {
                ps_assign_virtualized_cferror(error, localErr, usePrivatePrefix, YES, caller);
                return false;
            }
            ps_sanitize_cfurl_single_property_out(origURL, resolvedURL, key, propertyValueTypeRefPtr, usePrivatePrefix, NO, caller);
            return true;
        }
        CFURLRef queryURL = (resolvedURL != nil) ? (__bridge CFURLRef)resolvedURL : url;
        CFErrorRef localErr = NULL;
        Boolean ok = false;
        if (usedBackup) {
            pt_enter_internal_scope();
            @try {
                ok = CFURLCopyResourcePropertyForKey(queryURL,
                                                     key,
                                                     propertyValueTypeRefPtr,
                                                     (error != NULL) ? &localErr : NULL);
            } @finally {
                pt_leave_internal_scope();
            }
        } else {
            ok = CFURLCopyResourcePropertyForKey(queryURL,
                                                 key,
                                                 propertyValueTypeRefPtr,
                                                 (error != NULL) ? &localErr : NULL);
        }
        if (!ok) {
            ps_assign_virtualized_cferror(error, localErr, usePrivatePrefix, wasVirtual, caller);
            return false;
        }
        ps_sanitize_cfurl_single_property_out(origURL, resolvedURL, key, propertyValueTypeRefPtr, usePrivatePrefix, YES, caller);
        return ok;
    }
}

__attribute__((visibility("hidden")))
CFDictionaryRef pt_CFURLCopyResourcePropertiesForKeys(CFURLRef url,
                                                      CFArrayRef keys,
                                                      CFErrorRef *error) {
    const void *caller = __builtin_return_address(0);
    if (url == NULL ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCopyResourcePropertiesForKeys(url, keys, error);
    }
    @autoreleasepool {
        NSURL *origURL = (__bridge NSURL *)url;
        NSString *origPath = [origURL isFileURL] ? [origURL path] : nil;
        BOOL wasVirtual = NO, usePrivatePrefix = NO, usedBackup = NO;
        __attribute__((objc_precise_lifetime)) NSURL *resolvedURL = ps_resolve_readonly_nsurl_and_backup(
            origURL, caller, &wasVirtual, &usePrivatePrefix, &usedBackup);
        NSString *resolvedPath = [resolvedURL isFileURL] ? [resolvedURL path] : nil;
        if (!usedBackup && resolvedPath != nil && ps_is_hidden_path(resolvedPath, caller)) {
            if (error != NULL) {
                *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainCocoa, NSFileReadNoSuchFileError, NULL);
            }
            return NULL;
        }
        NSArray<NSURLResourceKey> *nsKeys = (__bridge NSArray<NSURLResourceKey> *)keys;
        if (!wasVirtual && [origURL isFileURL] &&
            (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            NSDictionary *synth = ps_synthesize_virtual_ancestor_resource_values(
                origURL, origPath ?: resolvedPath, nsKeys, usePrivatePrefix, YES, caller);
            return (__bridge_retained CFDictionaryRef)synth;
        }
        CFURLRef queryURL = (resolvedURL != nil) ? (__bridge CFURLRef)resolvedURL : url;
        CFErrorRef localErr = NULL;
        CFDictionaryRef dictRef = NULL;
        if (usedBackup) {
            pt_enter_internal_scope();
            @try {
                dictRef = CFURLCopyResourcePropertiesForKeys(queryURL,
                                                             keys,
                                                             (error != NULL) ? &localErr : NULL);
            } @finally {
                pt_leave_internal_scope();
            }
        } else {
            dictRef = CFURLCopyResourcePropertiesForKeys(queryURL,
                                                         keys,
                                                         (error != NULL) ? &localErr : NULL);
        }
        if (dictRef == NULL) {
            ps_assign_virtualized_cferror(error, localErr, usePrivatePrefix, wasVirtual, caller);
            return NULL;
        }
        NSDictionary *dict = (__bridge NSDictionary *)dictRef;
        NSDictionary *mapped = ps_sanitize_url_resource_dict(
            origURL, resolvedURL, dict, nsKeys, usePrivatePrefix, keys != NULL, caller);
        if (mapped != nil) {
            CFRelease(dictRef);
            return (__bridge_retained CFDictionaryRef)mapped;
        }
        return dictRef;
    }
}

static Boolean ps_cfurl_set_resource_common(CFURLRef url,
                                            CFStringRef keyOrNull,
                                            CFTypeRef valueOrDict,
                                            BOOL isMulti,
                                            CFErrorRef *error,
                                            const void *caller) {
    if (url == NULL || (!isMulti && keyOrNull == NULL) ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return isMulti
            ? CFURLSetResourcePropertiesForKeys(url, (CFDictionaryRef)valueOrDict, error)
            : CFURLSetResourcePropertyForKey(url, keyOrNull, valueOrDict, error);
    }
    @autoreleasepool {
        NSURL *origURL = (__bridge NSURL *)url;
        if (![origURL isFileURL]) {
            return isMulti
                ? CFURLSetResourcePropertiesForKeys(url, (CFDictionaryRef)valueOrDict, error)
                : CFURLSetResourcePropertyForKey(url, keyOrNull, valueOrDict, error);
        }
        __attribute__((objc_precise_lifetime)) NSURL *resolvedURL = nil;
        NSString *resolvedPath = nil;
        BOOL wasVirtual = NO, usePrivatePrefix = NO;
        ps_url_set_prep_t prep = ps_prepare_url_for_set_resource(
            origURL, caller, &resolvedURL, &resolvedPath, &wasVirtual, &usePrivatePrefix);
        if (prep != PS_URL_SET_OK) {
            if (error != NULL) {
                *error = CFErrorCreate(kCFAllocatorDefault,
                                       kCFErrorDomainCocoa,
                                       prep == PS_URL_SET_HIDDEN ? NSFileNoSuchFileError : NSFileWriteNoPermissionError,
                                       NULL);
            }
            return false;
        }
        id protVal = nil;
        if (isMulti) {
            if (valueOrDict != NULL) {
                protVal = ((__bridge NSDictionary *)valueOrDict)[NSURLFileProtectionKey];
            }
        } else if (CFEqual(keyOrNull, (__bridge CFStringRef)NSURLFileProtectionKey)) {
            protVal = (__bridge id)valueOrDict;
        }
        int dp = (protVal != nil) ? ps_dpclass_from_file_protection(protVal) : 0;
        CFURLRef targetURL = (resolvedURL != nil) ? (__bridge CFURLRef)resolvedURL : url;
        CFErrorRef localErr = NULL;
        CFErrorRef *errPtr = (error != NULL) ? &localErr : NULL;
        Boolean ok = false;
        if (isMulti && protVal != nil) {
            int unusedDp = 0;
            NSDictionary *filtered = ps_strip_protection_attr_key((__bridge NSDictionary *)valueOrDict, NSURLFileProtectionKey, &unusedDp);
            if (filtered.count > 0) {
                ok = CFURLSetResourcePropertiesForKeys(targetURL, (__bridge CFDictionaryRef)filtered, errPtr);
            } else {
                char raw[PATH_MAX];
                struct stat st;
                if (resolvedPath.length > 0 &&
                    CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
                    stat(raw, &st) == 0) {
                    ok = true;
                } else if (error != NULL) {
                    *error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainCocoa, NSFileNoSuchFileError, NULL);
                }
            }
        } else if (!isMulti && CFEqual(keyOrNull, (__bridge CFStringRef)NSURLFileProtectionKey)) {
            ok = CFURLSetResourcePropertyForKey(targetURL, keyOrNull, valueOrDict, errPtr);
            if (!ok && dp > 0) {
                char raw[PATH_MAX];
                struct stat st;
                if (resolvedPath.length > 0 &&
                    CFStringGetFileSystemRepresentation((__bridge CFStringRef)resolvedPath, raw, sizeof(raw)) &&
                    stat(raw, &st) == 0) {
                    ok = true;
                    if (localErr != NULL) {
                        CFRelease(localErr);
                        localErr = NULL;
                    }
                }
            }
        } else {
            ok = isMulti
                ? CFURLSetResourcePropertiesForKeys(targetURL, (CFDictionaryRef)valueOrDict, errPtr)
                : CFURLSetResourcePropertyForKey(targetURL, keyOrNull, valueOrDict, errPtr);
        }
        if (ok && dp > 0) {
            ps_record_dpclass_int_for_path(resolvedPath, dp, caller);
        } else if (!ok) {
            ps_assign_virtualized_cferror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        }
        return ok;
    }
}

__attribute__((visibility("hidden")))
Boolean pt_CFURLSetResourcePropertyForKey(CFURLRef url,
                                          CFStringRef key,
                                          CFTypeRef propertyValue,
                                          CFErrorRef *error) {
    return ps_cfurl_set_resource_common(url, key, propertyValue, NO, error, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
Boolean pt_CFURLSetResourcePropertiesForKeys(CFURLRef url,
                                             CFDictionaryRef keyedPropertyValues,
                                             CFErrorRef *error) {
    return ps_cfurl_set_resource_common(url, NULL, keyedPropertyValues, YES, error, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
CFURLRef pt_CFURLCreateFileReferenceURL(CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    const void *caller = __builtin_return_address(0);
    if (url == NULL ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return CFURLCreateFileReferenceURL(allocator, url, error);
    }
    @autoreleasepool {
        NSURL *origURL = (__bridge NSURL *)url;
        if (![origURL isFileURL]) {
            return CFURLCreateFileReferenceURL(allocator, url, error);
        }
        NSString *origPath = [origURL path];
        BOOL wasVirtual = (origPath != nil && ps_is_virtual_container_nsstring(origPath));
        BOOL usePrivatePrefix = (origPath != nil && [origPath hasPrefix:@"/private/"]);
        __attribute__((objc_precise_lifetime)) NSURL *resolvedURL = ps_resolve_virtual_nsurl(origURL);
        NSString *resolvedPath = [resolvedURL path];
        if (ps_is_hidden_path(resolvedPath, caller)) {
            if (error != NULL) {
                *error = CFErrorCreate(allocator, kCFErrorDomainCocoa, NSFileReadNoSuchFileError, NULL);
            }
            return NULL;
        }
        if (!wasVirtual && (ps_is_virtual_ancestor_nsstring(resolvedPath) || ps_is_virtual_ancestor_nsstring(origPath))) {
            NSURL *anc = ps_rebuild_file_nsurl(origURL, ps_normalize_virtual_ancestor_nsstring(origPath ?: resolvedPath));
            return (__bridge_retained CFURLRef)anc;
        }
        CFURLRef targetURL = (resolvedURL != nil) ? (__bridge CFURLRef)resolvedURL : url;
        CFErrorRef localErr = NULL;
        CFURLRef refURL = CFURLCreateFileReferenceURL(allocator, targetURL, error != NULL ? &localErr : NULL);
        if (refURL == NULL) {
            ps_assign_virtualized_cferror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        }
        return refURL;
    }
}

PT_INTERPOSE(pt_CFURLCopyResourcePropertyForKey, CFURLCopyResourcePropertyForKey)
PT_INTERPOSE(pt_CFURLCopyResourcePropertiesForKeys, CFURLCopyResourcePropertiesForKeys)
PT_INTERPOSE(pt_CFURLSetResourcePropertyForKey, CFURLSetResourcePropertyForKey)
PT_INTERPOSE(pt_CFURLSetResourcePropertiesForKeys, CFURLSetResourcePropertiesForKeys)
PT_INTERPOSE(pt_CFURLCreateFileReferenceURL, CFURLCreateFileReferenceURL)
