#!/usr/bin/env python3
"""Headless Mac Catalyst runtime harness for PlayTools (Phase 4).

Builds a lightweight Mac Catalyst mock target app + plugin bundle, links it
against PlayTools.framework, and executes isolated OS processes to verify:
  1. Dylib constructor injection completes without _tlv_bootstrap_error or crashes.
  2. PluginManifest.json validation, UserPlugin loading, and dynamic anti-detection
     registration (pt_register_hidden_module / pt_register_hidden_class).
  3. Safe Mode lifecycle: .launching_in_progress breadcrumb written at launch,
     cleared automatically after the stability window, and post-mortem Safe Mode
     activation after an abnormal early exit (< 3s) that blocks user plugins and
     reverts customScaler to 1.0, followed by clean recovery on the next launch.
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import hashlib
import json
import os
import plistlib
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Any, Callable, Optional


OBJC_PROBE_PREAMBLE = r"""
#ifndef PT_HARNESS_PREAMBLE_DEFINED
#define PT_HARNESS_PREAMBLE_DEFINED 1
#define PT_EMIT_JSON(dictExpr) do { \
    NSDictionary *_pt_out = (dictExpr); \
    NSData *_pt_jd = [NSJSONSerialization dataWithJSONObject:_pt_out options:0 error:nil]; \
    if (_pt_jd != nil) { \
        printf("HARNESS_JSON:%.*s\n", (int)_pt_jd.length, (const char *)_pt_jd.bytes); \
    } \
    fflush(stdout); \
} while (0)
#define PT_SPIN_UNTIL(maxSec, condExpr) do { \
    NSDate *_pt_dl = [NSDate dateWithTimeIntervalSinceNow:(maxSec)]; \
    while (!(condExpr) && [_pt_dl timeIntervalSinceNow] > 0.0) { \
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode \
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.025]]; \
    } \
} while (0)
#define PT_SPIN_CF_UNTIL(maxSteps, stepSec, retHandled, condExpr) do { \
    for (int _pt_i = 0; _pt_i < (maxSteps) && !(condExpr); _pt_i++) { \
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, (stepSec), (retHandled)); \
    } \
} while (0)
#endif
"""


def inject_objc_preamble(source_text: str) -> str:
    if "PT_HARNESS_PREAMBLE_DEFINED" in source_text:
        return source_text
    for anchor in ("@import Foundation;", "#import <Foundation/Foundation.h>"):
        if anchor in source_text:
            return source_text.replace(anchor, f"{anchor}\n{OBJC_PROBE_PREAMBLE}", 1)
    return f"#import <Foundation/Foundation.h>\n{OBJC_PROBE_PREAMBLE}\n{source_text}"


MOCK_PLUGIN_C = r"""
#include <arpa/inet.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

typedef void (*pt_register_fn_t)(const char *);

__attribute__((constructor))
static void mock_plugin_init(void) {
    pt_register_fn_t reg_cls = (pt_register_fn_t)dlsym(RTLD_DEFAULT, "pt_register_hidden_class");
    if (reg_cls != NULL) {
        reg_cls("MockHarnessHiddenClass");
    }
    const char *marker_path = getenv("HARNESS_PLUGIN_MARKER");
    if (marker_path != NULL && marker_path[0] != '\0') {
        FILE *fp = fopen(marker_path, "w");
        if (fp != NULL) {
            fputs("loaded\n", fp);
            fclose(fp);
        }
    }
}
"""

MOCK_TARGET_M = r"""
@import Foundation;
@import CoreMotion;
@import CoreText;
@import QuartzCore;
@import Security;
@import UIKit;
@import WebKit;
@import PlayTools;
#include <arpa/inet.h>
#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <dlfcn.h>
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/ndr.h>
#include <mach-o/dyld.h>
#include <mach-o/fat.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif
#include <pwd.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/sockio.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

extern void pt_register_hidden_module(const char *image_name_fragment);
extern bool pt_is_registered_hidden_module(const char *name) __attribute__((weak_import));
extern bool pt_is_registered_hidden_class(const char *name) __attribute__((weak_import));
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern bool _dyld_shared_cache_contains_path(const char *path) __attribute__((weak_import));
extern intptr_t pt_harness_syscall(int, ...) __asm("_syscall");
extern int pt_harness_csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize) __asm("_csops");
extern void pt_harness_dyld_get_image_versions(
    const struct mach_header *mh,
    void (^callback)(uint32_t platform, uint32_t sdk, uint32_t minos))
    __asm("_dyld_get_image_versions") __attribute__((weak_import));
#if __has_attribute(swiftcall)
typedef const void *(*pt_harness_swift_lookup_fn)(
    const char *typeNameStart,
    size_t typeNameLength,
    const void *context,
    const void *const *genericArgs) __attribute__((swiftcall));
#endif

static struct utsname g_earlyUts;
static int g_earlyUtsRC = -1;

__attribute__((constructor))
static void pt_harness_early_uname_ctor(void) {
    memset(&g_earlyUts, 0, sizeof(g_earlyUts));
    g_earlyUtsRC = uname(&g_earlyUts);
}

typedef struct {
    char expectedMachine[64];
    int failures;
} pt_uname_stress_ctx_t;

static void *pt_harness_uname_stress_worker(void *arg) {
    pt_uname_stress_ctx_t *ctx = (pt_uname_stress_ctx_t *)arg;
    for (int i = 0; i < 25; i++) {
        struct utsname u;
        memset(&u, 0, sizeof(u));
        if (uname(&u) != 0) {
            __sync_fetch_and_add(&ctx->failures, 1);
            continue;
        }
        char buf[64] = {0};
        size_t len = sizeof(buf);
        if (sysctlbyname("hw.machine", buf, &len, NULL, 0) != 0 ||
            strcmp(buf, ctx->expectedMachine) != 0 ||
            strcmp(u.machine, ctx->expectedMachine) != 0) {
            __sync_fetch_and_add(&ctx->failures, 1);
        }
    }
    return NULL;
}

static BOOL pt_harness_read_self(uint64_t addr, void *out, size_t bytes) {
    vm_size_t copied = 0;
    return (vm_read_overwrite(mach_task_self(), (vm_address_t)addr, bytes,
                              (vm_address_t)out, &copied) == KERN_SUCCESS &&
            copied == bytes);
}

static NSData *pt_harness_memory_header(const struct mach_header *p) {
    struct mach_header_64 h;
    if (p == NULL ||
        !pt_harness_read_self((uintptr_t)p, &h, sizeof(h)) ||
        h.magic != MH_MAGIC_64 ||
        h.sizeofcmds > (1U << 20)) {
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:sizeof(h) + h.sizeofcmds];
    return pt_harness_read_self((uintptr_t)p, data.mutableBytes, data.length) ? data : nil;
}

static NSData *pt_harness_disk_header(NSString *path, NSData *memoryHdr) {
    if (path.length == 0) {
        return nil;
    }
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return nil;
    }
    cpu_subtype_t wanted = CPU_SUBTYPE_ARM64_ALL;
    if (memoryHdr.length >= sizeof(struct mach_header_64)) {
        wanted = ((const struct mach_header_64 *)memoryHdr.bytes)->cpusubtype;
    }
    off_t sliceOff = -1;
    struct fat_header fh;
    if (pread(fd, &fh, sizeof(fh), 0) == (ssize_t)sizeof(fh)) {
        if (fh.magic == MH_MAGIC_64) {
            sliceOff = 0;
        } else {
            uint32_t magic = ntohl(fh.magic);
            uint32_t count = ntohl(fh.nfat_arch);
            if ((magic == FAT_MAGIC || magic == FAT_MAGIC_64) && count <= 128) {
                BOOL wide = (magic == FAT_MAGIC_64);
                size_t stride = wide ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
                off_t fallback = -1;
                for (uint32_t i = 0; i < count; i++) {
                    union { struct fat_arch a; struct fat_arch_64 b; } entry;
                    memset(&entry, 0, sizeof(entry));
                    if (pread(fd, &entry, stride, (off_t)(sizeof(fh) + i * stride)) != (ssize_t)stride) {
                        break;
                    }
                    uint32_t cpu = ntohl(wide ? entry.b.cputype : entry.a.cputype);
                    uint32_t sub = ntohl(wide ? entry.b.cpusubtype : entry.a.cpusubtype);
                    uint64_t off = wide ? __builtin_bswap64(entry.b.offset) : ntohl(entry.a.offset);
                    if (cpu != CPU_TYPE_ARM64 || off > (uint64_t)(INT64_MAX - 2 * 1024 * 1024)) {
                        continue;
                    }
                    if ((sub & ~CPU_SUBTYPE_MASK) == ((uint32_t)wanted & ~CPU_SUBTYPE_MASK)) {
                        sliceOff = (off_t)off;
                        break;
                    }
                    if (fallback < 0) {
                        fallback = (off_t)off;
                    }
                }
                if (sliceOff < 0) {
                    sliceOff = fallback;
                }
            }
        }
    }
    NSData *res = nil;
    struct mach_header_64 h;
    if (sliceOff >= 0 &&
        pread(fd, &h, sizeof(h), sliceOff) == (ssize_t)sizeof(h) &&
        h.magic == MH_MAGIC_64 &&
        h.sizeofcmds <= (1U << 20)) {
        NSMutableData *d = [NSMutableData dataWithLength:sizeof(h) + h.sizeofcmds];
        if (pread(fd, d.mutableBytes, d.length, sliceOff) == (ssize_t)d.length) {
            res = d;
        }
    }
    close(fd);
    return res;
}

static const void *pt_harness_strip_ptr(const void *p) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(p, ptrauth_key_function_pointer);
#else
    return p;
#endif
}

#if defined(__arm64__) || defined(__aarch64__)
__attribute__((noinline))
static int64_t pt_harness_raw_svc(int64_t sysno,
                                  uintptr_t a0,
                                  uintptr_t a1,
                                  uintptr_t a2,
                                  uintptr_t a3,
                                  uintptr_t a4,
                                  uintptr_t a5,
                                  int *outErrno) {
    register uintptr_t x0 __asm("x0") = a0;
    register uintptr_t x1 __asm("x1") = a1;
    register uintptr_t x2 __asm("x2") = a2;
    register uintptr_t x3 __asm("x3") = a3;
    register uintptr_t x4 __asm("x4") = a4;
    register uintptr_t x5 __asm("x5") = a5;
    register int64_t x16 __asm("x16") = sysno;
    uint32_t carry = 0;
    __asm__ volatile(
        "svc #0x80\n\t"
        "cset %w[c], cs"
        : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4), "+r"(x5), "+r"(x16), [c] "=r"(carry)
        :
        : "cc", "memory");
    if (carry != 0) {
        if (outErrno != NULL) {
            *outErrno = (int)x0;
        }
        return -1;
    }
    if (outErrno != NULL) {
        *outErrno = 0;
    }
    return (int64_t)x0;
}

typedef struct {
    int fd;
    int64_t rc;
    int err;
} pt_svc_read_ctx_t;

static void *pt_harness_svc_read_worker(void *arg) {
    pt_svc_read_ctx_t *ctx = (pt_svc_read_ctx_t *)arg;
    char ch = 0;
    ctx->rc = pt_harness_raw_svc(3 /* SYS_read */,
                                   (uintptr_t)ctx->fd,
                                   (uintptr_t)&ch,
                                   1,
                                   0,
                                   0,
                                   0,
                                   &ctx->err);
    return NULL;
}

typedef struct {
    int kq;
    int64_t rc;
    int err;
} pt_svc_kevent_ctx_t;

static void *pt_harness_svc_kevent_worker(void *arg) {
    pt_svc_kevent_ctx_t *ctx = (pt_svc_kevent_ctx_t *)arg;
    struct kevent evOut;
    memset(&evOut, 0, sizeof(evOut));
    ctx->rc = pt_harness_raw_svc(363 /* SYS_kevent */,
                                   (uintptr_t)ctx->kq,
                                   0,
                                   0,
                                   (uintptr_t)&evOut,
                                   1,
                                   0,
                                   &ctx->err);
    return NULL;
}
#endif

static NSString *pt_state_dir(void) {
    NSArray<NSURL *> *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                                      inDomains:NSUserDomainMask];
    NSURL *base = caches.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory()];
    return [[base URLByAppendingPathComponent:@"app.makedie.PlayTools" isDirectory:YES] path];
}

__attribute__((noinline))
static BOOL pt_harness_deep_file_exists(NSFileManager *fm, NSString *path) {
    SEL existsSel = @selector(fileExistsAtPath:);
    NSMethodSignature *sig1 = [fm methodSignatureForSelector:existsSel];
    NSInvocation *inv1 = [NSInvocation invocationWithMethodSignature:sig1];
    [inv1 setTarget:fm];
    [inv1 setSelector:existsSel];
    [inv1 setArgument:&path atIndex:2];
    [inv1 retainArguments];

    NSInvocation *chain = inv1;
    NSMethodSignature *invokeSig = [NSInvocation instanceMethodSignatureForSelector:@selector(invoke)];
    for (int depth = 0; depth < 4; depth++) {
        NSInvocation *wrapper = [NSInvocation invocationWithMethodSignature:invokeSig];
        [wrapper setTarget:chain];
        [wrapper setSelector:@selector(invoke)];
        [wrapper retainArguments];
        chain = wrapper;
    }
    NSArray<NSInvocation *> *arr = @[chain];
    [arr makeObjectsPerformSelector:@selector(invoke)];
    BOOL exists = NO;
    [inv1 getReturnValue:&exists];
    return exists;
}

static BOOL pt_harness_contains_desktop_font(NSArray<NSString *> *names) {
    NSSet<NSString *> *exact = [NSSet setWithObjects:@"monaco", @"geneva", @"lucida grande", @"herculanum", nil];
    for (id item in names) {
        if (![item isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *lower = [(NSString *)item lowercaseString];
        if ([exact containsObject:lower] || [lower hasPrefix:@"lucidagrande"]) {
            return YES;
        }
    }
    return NO;
}

static BOOL s_harness_msgfwd_saw_orig_sel = NO;
static IMP s_harness_orig_ud_forward_imp = NULL;
static BOOL s_harness_scheme_swizzle_saw_vfile = NO;

static void pt_harness_ud_forward_invocation(__unsafe_unretained id self, SEL _cmd, NSInvocation *invocation) {
    if (invocation.selector == @selector(initWithSuiteName:)) {
        s_harness_msgfwd_saw_orig_sel = YES;
        invocation.selector = NSSelectorFromString(@"pt_test_alias_initWithSuiteName:");
        [invocation invoke];
        return;
    }
    if (s_harness_orig_ud_forward_imp != NULL) {
        ((void (*)(id, SEL, id))s_harness_orig_ud_forward_imp)(self, _cmd, invocation);
    }
}

static BOOL pt_harness_scheme_swizzle_handles_url_scheme(__unsafe_unretained id self, SEL _cmd, NSString *scheme) {
    (void)_cmd;
    if ([scheme isKindOfClass:[NSString class]] &&
        [scheme caseInsensitiveCompare:@"pt-vfile"] == NSOrderedSame) {
        s_harness_scheme_swizzle_saw_vfile = YES;
        return NO;
    }
    if ([scheme isKindOfClass:[NSString class]] &&
        [scheme caseInsensitiveCompare:@"https"] == NSOrderedSame) {
        return NO;
    }
    return ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(self, NSSelectorFromString(@"pt_test_swizzle_handlesURLScheme:"), scheme);
}

@interface PTHarnessModelObject : NSObject
@property (nonatomic, copy) NSString *pb__1__uint64_uins__uint64_t;
@end
@implementation PTHarnessModelObject
@end

static NSBundle *pt_harness_bundle_for_class_swizzle(__unsafe_unretained id self, SEL _cmd, Class cls) {
    (void)_cmd;
    NSBundle *b = ((NSBundle *(*)(id, SEL, Class))objc_msgSend)(self, NSSelectorFromString(@"pt_test_swizzle_bundleForClass:"), cls);
    NSString *p = [b bundlePath];
    if ([p containsString:@"AppCore.framework"]) {
        return [NSBundle mainBundle];
    }
    return b;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        (void)argc;
        (void)argv;

        const char *simCrash = getenv("HARNESS_SIMULATE_CRASH");
        if (simCrash != NULL && strcmp(simCrash, "1") == 0) {
            // Simulate abrupt termination before the 3-second stability window.
            _exit(134);
        }

        // Direct Mach-O linked checks verify internal state across Safe Mode & PTRegistration.
        BOOL safeModeActive = [PTSafeMode isActive];
        NSFileManager *earlyFM = [NSFileManager defaultManager];
        NSString *stateDir = pt_state_dir();
        NSString *crumbPath = [stateDir stringByAppendingPathComponent:@".launching_in_progress"];
        NSString *triggeredPath = [stateDir stringByAppendingPathComponent:@".safe_mode_last_triggered"];
        BOOL crumbAtStart = [earlyFM fileExistsAtPath:crumbPath];
        BOOL triggeredAtStart = [earlyFM fileExistsAtPath:triggeredPath];
        double customScaler = (double)[[PlaySettings shared] customScaler];
        BOOL inverseScreenValues = [[PlaySettings shared] inverseScreenValues];
        NSInteger windowFixMethod = [[PlaySettings shared] windowFixMethod];
        NSInteger targetFrameRateHz = [[PlaySettings shared] targetFrameRateHz];
        NSString *reportedIOSVersion = (NSString *)[[PlaySettings shared] reportedIOSVersion] ?: @"";
        BOOL hasInternalRegQuery = (&pt_is_registered_hidden_module != NULL && &pt_is_registered_hidden_class != NULL);
        BOOL modHidden = hasInternalRegQuery ? pt_is_registered_hidden_module("/App/Frameworks/UserPlugins/MockUserPlugin.dylib") : NO;
        BOOL idHidden = hasInternalRegQuery ? pt_is_registered_hidden_module("app.makedie.harness.mockplugin") : NO;
        BOOL clsHidden = hasInternalRegQuery ? pt_is_registered_hidden_class("MockHarnessHiddenClass") : NO;

        NSOperatingSystemVersion osVer = [[NSProcessInfo processInfo] operatingSystemVersion];
        NSString *osVerString = [[NSProcessInfo processInfo] operatingSystemVersionString] ?: @"";
        NSString *uiDeviceSysVer = [[UIDevice currentDevice] systemVersion] ?: @"";

        char sysctlProdVer[64] = {0};
        size_t sysctlProdVerLen = sizeof(sysctlProdVer);
        if (sysctlbyname("kern.osproductversion", sysctlProdVer, &sysctlProdVerLen, NULL, 0) != 0) {
            sysctlProdVer[0] = '\0';
        }
        char sysctlOSVer[64] = {0};
        size_t sysctlOSVerLen = sizeof(sysctlOSVer);
        if (sysctlbyname("kern.osversion", sysctlOSVer, &sysctlOSVerLen, NULL, 0) != 0) {
            sysctlOSVer[0] = '\0';
        }
        char sysctlOSRelease[64] = {0};
        size_t sysctlOSReleaseLen = sizeof(sysctlOSRelease);
        if (sysctlbyname("kern.osrelease", sysctlOSRelease, &sysctlOSReleaseLen, NULL, 0) != 0) {
            sysctlOSRelease[0] = '\0';
        }
        char sysctlVersion[256] = {0};
        size_t sysctlVersionLen = sizeof(sysctlVersion);
        if (sysctlbyname("kern.version", sysctlVersion, &sysctlVersionLen, NULL, 0) != 0) {
            sysctlVersion[0] = '\0';
        }
        char sysctlMachine[64] = {0};
        size_t sysctlMachineLen = sizeof(sysctlMachine);
        if (sysctlbyname("hw.machine", sysctlMachine, &sysctlMachineLen, NULL, 0) != 0) {
            sysctlMachine[0] = '\0';
        }
        char sysctlMibMachine[64] = {0};
        size_t sysctlMibMachineLen = sizeof(sysctlMibMachine);
        int mibMachine[2] = { CTL_HW, HW_MACHINE };
        if (sysctl(mibMachine, 2, sysctlMibMachine, &sysctlMibMachineLen, NULL, 0) != 0) {
            sysctlMibMachine[0] = '\0';
        }
        char syscallMachine[64] = {0};
        size_t syscallMachineLen = sizeof(syscallMachine);
        if (pt_harness_syscall(274, "hw.machine", (size_t)10, syscallMachine, &syscallMachineLen, NULL, (size_t)0) != 0) {
            syscallMachine[0] = '\0';
        }
        int kqProbe = (int)pt_harness_syscall(362);
        struct timespec badKevTimeout = { 0, -1 };
        errno = 0;
        BOOL syscallWideArityOK = (kqProbe >= 0 &&
                                   pt_harness_syscall(369, kqProbe, NULL, 0, NULL, 0, 0U, &badKevTimeout) == -1 &&
                                   errno == EINVAL);
        if (kqProbe >= 0) {
            close(kqProbe);
        }
        struct stat sysAppsSyscallSt;
        errno = 0;
        BOOL syscallStatHidSysApps = (pt_harness_syscall(338, "/System/Applications", &sysAppsSyscallSt) == -1 &&
                                      errno == ENOENT);
        struct stat sysAppsSt, usersSt;
        errno = 0;
        BOOL fsHidMacRoots = (stat("/System/Applications", &sysAppsSt) == -1 && errno == ENOENT &&
                              stat("/Users", &usersSt) == -1 && errno == ENOENT);
        uint32_t csopsTeamShortHdr[2] = {0x11111111U, 0x22222222U};
        errno = 0;
        BOOL csopsTeamShortERange = (pt_harness_csops(0, 14U, csopsTeamShortHdr, sizeof(csopsTeamShortHdr)) == -1 &&
                                     errno == ERANGE &&
                                     ntohl(csopsTeamShortHdr[0]) == 0U &&
                                     ntohl(csopsTeamShortHdr[1]) == 19U);
        uint8_t csopsTeamBuf[64] = {0};
        uint32_t teamMagic = 0, teamLen = 0;
        BOOL csopsTeamBlobOK = NO;
        if (pt_harness_csops(0, 14U, csopsTeamBuf, sizeof(csopsTeamBuf)) == 0) {
            memcpy(&teamMagic, csopsTeamBuf, 4);
            memcpy(&teamLen, csopsTeamBuf + 4, 4);
            const char *teamStr = (const char *)(csopsTeamBuf + 8);
            csopsTeamBlobOK = (ntohl(teamMagic) == 0U &&
                               ntohl(teamLen) == 19U &&
                               strnlen(teamStr, 16) == 10U);
        }
        uint8_t csopsIdBuf[128] = {0};
        uint32_t idMagic = 0, idLen = 0;
        BOOL csopsIdentityBlobOK = NO;
        if (pt_harness_csops(0, 11U, csopsIdBuf, sizeof(csopsIdBuf)) == 0) {
            memcpy(&idMagic, csopsIdBuf, 4);
            memcpy(&idLen, csopsIdBuf + 4, 4);
            const char *idStr = (const char *)(csopsIdBuf + 8);
            size_t expIdLen = strlen("app.makedie.harness.mockapp") + 1U;
            csopsIdentityBlobOK = (ntohl(idMagic) == 0U &&
                                   ntohl(idLen) == (uint32_t)(8U + expIdLen) &&
                                   strcmp(idStr, "app.makedie.harness.mockapp") == 0);
        }
        uint32_t csopsEntHdr[2] = {0, 0};
        errno = 0;
        BOOL csopsEntBlobHdrOK = (pt_harness_csops(0, 7U, csopsEntHdr, sizeof(csopsEntHdr)) == -1 &&
                                  errno == ERANGE &&
                                  ntohl(csopsEntHdr[0]) == 0xfade7171U &&
                                  ntohl(csopsEntHdr[1]) > 8U);
        BOOL csopsStringAndBlobOK = (csopsTeamShortERange && csopsTeamBlobOK && csopsIdentityBlobOK && csopsEntBlobHdrOK);
        size_t swapLen = 0;
        BOOL swapUsageBlocked = (sysctlbyname("vm.swapusage", NULL, &swapLen, NULL, 0) == -1 && errno == ENOENT);
        uint64_t l2CacheSize = 0;
        size_t l2Len = sizeof(l2CacheSize);
        if (sysctlbyname("hw.l2cachesize", &l2CacheSize, &l2Len, NULL, 0) != 0) {
            l2CacheSize = 0;
        }
        bool (*dscContains)(const char *) = (bool (*)(const char *))dlsym(RTLD_DEFAULT, "_dyld_shared_cache_contains_path");
        BOOL dscHidAppKit = (dscContains == NULL) ||
                            (!dscContains("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit") &&
                             !dscContains("/System/iOSSupport/System/Library/Frameworks/UIKit.framework/UIKit"));

        struct utsname uts;
        memset(&uts, 0, sizeof(uts));
        if (uname(&uts) != 0) {
            memset(&uts, 0, sizeof(uts));
        }

        CMMotionManager *motionMgr = [[CMMotionManager alloc] init];
        BOOL cmAccelAvailable = motionMgr.isAccelerometerAvailable;
        BOOL cmGyroAvailable = motionMgr.isGyroAvailable;
        BOOL cmDeviceMotionAvailable = motionMgr.isDeviceMotionAvailable;
        [motionMgr startAccelerometerUpdates];
        CMAccelerometerData *cmSample = motionMgr.accelerometerData;
        CMAccelerometerData *cmSampleCopy = [cmSample copy];
        NSString *cmSampleDesc = [cmSample description];
        [motionMgr startDeviceMotionUpdates];
        CMDeviceMotion *cmDMArb = motionMgr.deviceMotion;
        [motionMgr startDeviceMotionUpdatesUsingReferenceFrame:CMAttitudeReferenceFrameXMagneticNorthZVertical];
        CMDeviceMotion *cmDM = motionMgr.deviceMotion;
        CMAttitude *cmAttCopy = [cmDM.attitude copy];
        NSString *cmDMDesc = [cmDM description];
        [motionMgr startMagnetometerUpdates];
        CMMagnetometerData *cmMag = motionMgr.magnetometerData;
        NSTimeInterval magTs1 = cmMag.timestamp;
        CMMagneticField magField1 = cmMag.magneticField;
        usleep(3000);
        NSTimeInterval magTs2 = cmMag.timestamp;
        CMMagneticField magField2 = cmMag.magneticField;
        BOOL cmMagImmutable = (cmMag != nil &&
                               magTs2 == magTs1 &&
                               magField1.x == magField2.x &&
                               magField1.y == magField2.y &&
                               magField1.z == magField2.z &&
                               cmDM != nil &&
                               fabs(magTs1 - cmDM.timestamp) < 60.0);
        BOOL cmDMMagneticCalibrated = (cmDMArb != nil &&
                                       cmDMArb.magneticField.accuracy == CMMagneticFieldCalibrationAccuracyUncalibrated &&
                                       cmDMArb.heading < 0.0 &&
                                       cmDM != nil &&
                                       cmDM.magneticField.accuracy != CMMagneticFieldCalibrationAccuracyUncalibrated &&
                                       cmDM.heading >= 0.0);
        BOOL cmSampleValid = (cmSample != nil &&
                              [cmSample isKindOfClass:[CMAccelerometerData class]] &&
                              cmSample.acceleration.z < -0.9 &&
                              cmSampleCopy == cmSample &&
                              cmSampleDesc.length > 0 &&
                              cmDM != nil &&
                              [cmDM isKindOfClass:[CMDeviceMotion class]] &&
                              cmAttCopy != nil &&
                              cmDMDesc.length > 0);
        [motionMgr stopMagnetometerUpdates];
        [motionMgr stopDeviceMotionUpdates];
        [motionMgr stopAccelerometerUpdates];

        Class dcDeviceCls = NSClassFromString(@"DCDevice");
        if (dcDeviceCls == Nil) {
            NSArray<NSString *> *dcPaths = @[
                @"/System/iOSSupport/System/Library/Frameworks/DeviceCheck.framework",
                @"/System/Library/Frameworks/DeviceCheck.framework"
            ];
            for (NSString *dcPath in dcPaths) {
                NSBundle *dcBundle = [NSBundle bundleWithPath:dcPath];
                if (dcBundle != nil && [dcBundle load]) {
                    dcDeviceCls = NSClassFromString(@"DCDevice");
                    if (dcDeviceCls != Nil) {
                        break;
                    }
                }
            }
        }
        Class appAttestCls = NSClassFromString(@"DCAppAttestService");
        BOOL appAttestLoaded = (appAttestCls != Nil);
        BOOL availIOS16 = NO;
        if (@available(iOS 16.0, *)) {
            availIOS16 = YES;
        }
        BOOL uiColorWellLoaded = (NSClassFromString(@"UIColorWell") != Nil);
        BOOL uiColorWellInClassList = NO;
        int totalClsCount = objc_getClassList(NULL, 0);
        if (totalClsCount > 0 && totalClsCount < 100000) {
            Class *clsBuf = (Class *)calloc((size_t)totalClsCount + 16U, sizeof(Class));
            if (clsBuf != NULL) {
                int gotCls = objc_getClassList(clsBuf, totalClsCount + 16);
                for (int ci = 0; ci < gotCls; ci++) {
                    const char *cname = (clsBuf[ci] != Nil) ? class_getName(clsBuf[ci]) : NULL;
                    if (cname != NULL && strcmp(cname, "UIColorWell") == 0) {
                        uiColorWellInClassList = YES;
                        break;
                    }
                }
                free(clsBuf);
            }
        }
        BOOL appAttestSupported = NO;
        BOOL appAttestGenKeyUnsupported = YES;
        if (appAttestCls != Nil) {
            id svc = ((id (*)(id, SEL))objc_msgSend)((id)appAttestCls, sel_registerName("sharedService"));
            if (svc != nil) {
                appAttestSupported = ((BOOL (*)(id, SEL))objc_msgSend)(svc, sel_registerName("isSupported"));
                if (!safeModeActive) {
                    appAttestGenKeyUnsupported = NO;
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block NSInteger errCode = -1;
                    __block BOOL gotNilKey = NO;
                    void (^cb)(NSString *, NSError *) = ^(NSString *keyId, NSError *err) {
                        gotNilKey = (keyId == nil);
                        errCode = (err != nil) ? err.code : -1;
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(
                        svc, sel_registerName("generateKeyWithCompletionHandler:"), cb);
                    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0) {
                        NSInteger expectedCode = appAttestSupported ? 0 : 1;
                        appAttestGenKeyUnsupported = (gotNilKey && errCode == expectedCode);
                    }
                }
            }
        }
        BOOL dcDeviceLoaded = (dcDeviceCls != Nil);
        BOOL dcDeviceSupported = NO;
        BOOL dcDeviceTokenUnsupported = YES;
        if (dcDeviceCls != Nil) {
            id dev = ((id (*)(id, SEL))objc_msgSend)((id)dcDeviceCls, sel_registerName("currentDevice"));
            if (dev != nil) {
                dcDeviceSupported = ((BOOL (*)(id, SEL))objc_msgSend)(dev, sel_registerName("isSupported"));
                if (!safeModeActive) {
                    dcDeviceTokenUnsupported = NO;
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block NSInteger errCode = -1;
                    __block BOOL gotNilToken = NO;
                    void (^cb)(NSData *, NSError *) = ^(NSData *tok, NSError *err) {
                        gotNilToken = (tok == nil);
                        errCode = (err != nil) ? err.code : -1;
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id))objc_msgSend)(
                        dev, sel_registerName("generateTokenWithCompletionHandler:"), cb);
                    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0) {
                        dcDeviceTokenUnsupported = (gotNilToken && errCode == 1);
                    }
                }
            }
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        NSBundle *mainBundle = [NSBundle mainBundle];
        BOOL hidPCInstallGenNS = ([mainBundle objectForInfoDictionaryKey:@"PCInstallGeneration"] == nil &&
                                  mainBundle.infoDictionary[@"PCInstallGeneration"] == nil);
        BOOL hidPCInstallGenCF = (CFBundleGetValueForInfoDictionaryKey(
            CFBundleGetMainBundle(), CFSTR("PCInstallGeneration")) == NULL);
        NSString *provPath = [mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"] ?: @"";
        NSString *provURLPath = [mainBundle URLForResource:@"embedded" withExtension:@"mobileprovision"].path ?: @"";
        CFURLRef cfProvURL = CFBundleCopyResourceURL(CFBundleGetMainBundle(), CFSTR("embedded"), CFSTR("mobileprovision"), NULL);
        NSString *cfProvURLPath = @"";
        if (cfProvURL != NULL) {
            NSURL *bridged = (__bridge_transfer NSURL *)cfProvURL;
            cfProvURLPath = bridged.path ?: @"";
        }
        NSString *probeProv = (provPath.length > 0)
            ? provPath
            : [[mainBundle bundlePath] stringByAppendingPathComponent:@"embedded.mobileprovision"];
        BOOL provFMExists = [fm fileExistsAtPath:probeProv];
        NSData *provData = [NSData dataWithContentsOfFile:probeProv];
        NSString *provNSDataText = (provData != nil)
            ? ([[NSString alloc] initWithData:provData encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        NSError *provStrErr = nil;
        NSString *provNSStringText = [NSString stringWithContentsOfFile:probeProv
                                                               encoding:NSUTF8StringEncoding
                                                                  error:&provStrErr] ?: @"";
        char provPosixBuf[256] = {0};
        char provGetPathBuf[PATH_MAX] = {0};
        int pfd = open(probeProv.UTF8String, O_RDONLY);
        if (pfd >= 0) {
            ssize_t pr = read(pfd, provPosixBuf, sizeof(provPosixBuf) - 1);
            if (pr > 0) {
                provPosixBuf[pr] = '\0';
            }
            if (fcntl(pfd, F_GETPATH, provGetPathBuf) == -1) {
                provGetPathBuf[0] = '\0';
            }
            close(pfd);
        }
        char provRealBuf[PATH_MAX] = {0};
        if (realpath(probeProv.UTF8String, provRealBuf) == NULL) {
            provRealBuf[0] = '\0';
        }
        BOOL provWriteAccessAllowed = (access(probeProv.UTF8String, W_OK) == 0) || [fm isWritableFileAtPath:probeProv];

        NSString *bundleExecPath = mainBundle.executablePath ?: @"";
        char execPosixBuf[64] = {0};
        char execGetPathBuf[PATH_MAX] = {0};
        int efd = (bundleExecPath.length > 0) ? open(bundleExecPath.UTF8String, O_RDONLY) : -1;
        if (efd >= 0) {
            ssize_t er = read(efd, execPosixBuf, sizeof(execPosixBuf) - 1);
            if (er > 0) {
                execPosixBuf[er] = '\0';
                for (ssize_t i = 0; i < er; i++) {
                    unsigned char uc = (unsigned char)execPosixBuf[i];
                    if (uc < 0x20 || uc > 0x7E) {
                        execPosixBuf[i] = '?';
                    }
                }
            }
            if (fcntl(efd, F_GETPATH, execGetPathBuf) == -1) {
                execGetPathBuf[0] = '\0';
            }
            close(efd);
        }

        BOOL directBackupStatBlocked = NO;
        BOOL directBackupOpenBlocked = NO;
        BOOL directBackupFMBlocked = NO;
        const char *directProbeB64 = getenv("HARNESS_DIRECT_PROBE_B64");
        if (directProbeB64 != NULL && directProbeB64[0] != '\0') {
            NSString *b64Str = [NSString stringWithUTF8String:directProbeB64];
            NSData *decoded = (b64Str != nil) ? [[NSData alloc] initWithBase64EncodedString:b64Str options:0] : nil;
            NSString *probeStr = (decoded != nil) ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
            const char *directProbe = probeStr.UTF8String;
            if (directProbe != NULL && directProbe[0] != '\0') {
                struct stat bst;
                errno = 0;
                directBackupStatBlocked = (stat(directProbe, &bst) != 0 && errno == ENOENT);
                errno = 0;
                int dfd = open(directProbe, O_RDONLY);
                if (dfd >= 0) {
                    close(dfd);
                    directBackupOpenBlocked = NO;
                } else {
                    directBackupOpenBlocked = (errno == ENOENT);
                }
                directBackupFMBlocked = ![fm fileExistsAtPath:probeStr];
            }
        }

        NSObject *dlTarget = [NSObject new];
        CADisplayLink *rangeLink = [CADisplayLink displayLinkWithTarget:dlTarget selector:@selector(description)];
        rangeLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0f, 120.0f, 120.0f);
        float displayLinkClampedMaxHz = rangeLink.preferredFrameRateRange.maximum;
        [rangeLink invalidate];

        CADisplayLink *fpsLink = [CADisplayLink displayLinkWithTarget:dlTarget selector:@selector(description)];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        fpsLink.preferredFramesPerSecond = 120;
        NSInteger displayLinkClampedLegacyFPS = fpsLink.preferredFramesPerSecond;
#pragma clang diagnostic pop
        [fpsLink invalidate];

        BOOL displayLinkDefaultAddOK = NO;
        @try {
            CADisplayLink *defaultRunLoopLink = [CADisplayLink displayLinkWithTarget:dlTarget selector:@selector(description)];
            [defaultRunLoopLink addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
            CAFrameRateRange postRange = defaultRunLoopLink.preferredFrameRateRange;
            BOOL isCompat13Check = ([reportedIOSVersion isEqualToString:@"compat13_7"] && !safeModeActive);
            displayLinkDefaultAddOK = isCompat13Check
                ? YES
                : (postRange.minimum == 0.0f && postRange.maximum == 0.0f && postRange.preferred == 0.0f);
            [defaultRunLoopLink removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
            [defaultRunLoopLink invalidate];
        } @catch (NSException *ex) {
            (void)ex;
            displayLinkDefaultAddOK = NO;
        }

        char ***nsArgvp = _NSGetArgv();
        int *nsArgcp = _NSGetArgc();
        int nsArgc = (nsArgcp != NULL) ? *nsArgcp : -1;
        NSArray<NSString *> *procArgs = [NSProcessInfo processInfo].arguments;
        NSString *nsArgv0 = (nsArgvp != NULL && *nsArgvp != NULL && (*nsArgvp)[0] != NULL)
            ? ([NSString stringWithUTF8String:(*nsArgvp)[0]] ?: @"")
            : @"";
        NSString *procArgv0 = (procArgs.count > 0) ? procArgs[0] : @"";
        BOOL argvAllMatch = (nsArgvp != NULL && *nsArgvp != NULL &&
                             nsArgc == (int)procArgs.count && nsArgc >= 1);
        BOOL argvLeakedMacFlag = NO;
        if (argvAllMatch) {
            for (int ai = 0; ai < nsArgc; ai++) {
                const char *ca = (*nsArgvp)[ai];
                NSString *sa = (ca != NULL) ? [NSString stringWithUTF8String:ca] : nil;
                if (sa == nil || ![sa isEqualToString:procArgs[(NSUInteger)ai]]) {
                    argvAllMatch = NO;
                    break;
                }
                if ([sa isEqualToString:@"-NSDocumentRevisionsDebugMode"] ||
                    [sa isEqualToString:@"-ApplePersistenceIgnoreState"]) {
                    argvLeakedMacFlag = YES;
                }
            }
            if ((*nsArgvp)[nsArgc] != NULL) {
                argvAllMatch = NO;
            }
        }
        BOOL argvConsistent = argvAllMatch && !argvLeakedMacFlag &&
                              ([nsArgv0 rangeOfString:@"/var/containers/Bundle/Application/"].location != NSNotFound);
        void *blockedDlsym = dlsym(RTLD_DEFAULT, "pt_register_hidden_module");
        Class reflectedSafeMode = NSClassFromString(@"PTSafeMode");
        Class reflectedPluginCls = objc_lookUpClass("MockHarnessHiddenClass");
        SEL shadowSel = NSSelectorFromString(@"pm_isiOSAppOnMac");
        BOOL leakedShadowResponds = [[NSProcessInfo processInfo] respondsToSelector:shadowSel] ||
                                    [NSProcessInfo instancesRespondToSelector:shadowSel] ||
                                    (class_getInstanceMethod([NSProcessInfo class], shadowSel) != NULL);
        unsigned int piMethodCount = 0;
        Method *piMethods = class_copyMethodList([NSProcessInfo class], &piMethodCount);
        if (piMethods != NULL) {
            for (unsigned int mi = 0; mi < piMethodCount; mi++) {
                const char *sname = sel_getName(method_getName(piMethods[mi]));
                if (sname != NULL && strncmp(sname, "pm_", 3) == 0) {
                    leakedShadowResponds = YES;
                    break;
                }
            }
            free(piMethods);
        }
        Method isiOSOnMacM = class_getInstanceMethod([NSProcessInfo class], @selector(isiOSAppOnMac));
        IMP isiOSOnMacIMP = (isiOSOnMacM != NULL) ? method_getImplementation(isiOSOnMacM) : NULL;
        Dl_info impDlInfo;
        memset(&impDlInfo, 0, sizeof(impDlInfo));
        if (isiOSOnMacIMP != NULL &&
            dladdr((const void *)isiOSOnMacIMP, &impDlInfo) != 0 &&
            impDlInfo.dli_fname != NULL &&
            strstr(impDlInfo.dli_fname, "PlayTools") != NULL) {
            leakedShadowResponds = YES;
        }
        BOOL dyldLeakedPlugin = NO;
        uint32_t imgCount = _dyld_image_count();
        for (uint32_t i = 0; i < imgCount; i++) {
            const char *imgName = _dyld_get_image_name(i);
            if (imgName != NULL && strstr(imgName, "MockUserPlugin") != NULL) {
                dyldLeakedPlugin = YES;
                break;
            }
        }

        extern const struct mach_header_64 _mh_execute_header;
        const struct mach_header_64 *mh0 = (const struct mach_header_64 *)_dyld_get_image_header(0);
        intptr_t slide0 = _dyld_get_image_vmaddr_slide(0);
        Dl_info mainDlInfo;
        memset(&mainDlInfo, 0, sizeof(mainDlInfo));
        BOOL dladdrOK = (dladdr((const void *)&main, &mainDlInfo) != 0);
        intptr_t computedSlide0 = 0;
        BOOL foundTextSeg = NO;
        if (mh0 != NULL && mh0->magic == MH_MAGIC_64) {
            const uint8_t *lcp = (const uint8_t *)(mh0 + 1);
            const uint8_t *lcEnd = lcp + mh0->sizeofcmds;
            for (uint32_t li = 0; li < mh0->ncmds && lcp + sizeof(struct load_command) <= lcEnd; li++) {
                const struct load_command *lc = (const struct load_command *)lcp;
                if (lc->cmdsize < sizeof(struct load_command) || lcp + lc->cmdsize > lcEnd) {
                    break;
                }
                if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                    const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                    if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                        computedSlide0 = (intptr_t)mh0 - (intptr_t)seg->vmaddr;
                        foundTextSeg = YES;
                        break;
                    }
                }
                lcp += lc->cmdsize;
            }
        }
        BOOL mh0BaseAndSlideConsistent = (mh0 != NULL &&
                                          mh0 == &_mh_execute_header &&
                                          dladdrOK &&
                                          mainDlInfo.dli_fbase == (void *)mh0 &&
                                          foundTextSeg &&
                                          computedSlide0 == slide0);
        __block uint32_t mh0Platform = 0;
        if (mh0 != NULL && pt_harness_dyld_get_image_versions != NULL) {
            pt_harness_dyld_get_image_versions((const struct mach_header *)mh0, ^(uint32_t platform, uint32_t sdk, uint32_t minos) {
                (void)sdk;
                (void)minos;
                if (mh0Platform == 0) {
                    mh0Platform = platform;
                }
            });
        }
        vm_address_t mh0ProbeAddr = (vm_address_t)mh0;
        vm_size_t mh0ProbeSz = 0;
        vm_region_basic_info_data_64_t mh0ProbeInfo;
        mach_msg_type_number_t mh0ProbeCnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t mh0ProbeObj = MACH_PORT_NULL;
        BOOL mh0VMRegionOK = (mh0 != NULL &&
                              vm_region_64(mach_task_self(), &mh0ProbeAddr, &mh0ProbeSz,
                                           VM_REGION_BASIC_INFO_64, (vm_region_info_t)&mh0ProbeInfo,
                                           &mh0ProbeCnt, &mh0ProbeObj) == KERN_SUCCESS);
        if (MACH_PORT_VALID(mh0ProbeObj)) {
            mach_port_deallocate(mach_task_self(), mh0ProbeObj);
        }
        uintptr_t ptSymAddr = (uintptr_t)&pt_register_hidden_module;
        vm_address_t ptProbeAddr = (vm_address_t)ptSymAddr;
        vm_size_t ptProbeSz = 0;
        vm_region_basic_info_data_64_t ptProbeInfo;
        mach_msg_type_number_t ptProbeCnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t ptProbeObj = MACH_PORT_NULL;
        kern_return_t ptProbeKr = vm_region_64(mach_task_self(), &ptProbeAddr, &ptProbeSz,
                                               VM_REGION_BASIC_INFO_64, (vm_region_info_t)&ptProbeInfo,
                                               &ptProbeCnt, &ptProbeObj);
        if (MACH_PORT_VALID(ptProbeObj)) {
            mach_port_deallocate(mach_task_self(), ptProbeObj);
        }
        BOOL vmRegionHidPlayTools = (mh0VMRegionOK &&
                                     !(ptProbeKr == KERN_SUCCESS &&
                                       ptProbeAddr <= ptSymAddr &&
                                       ptSymAddr < ptProbeAddr + ptProbeSz));
        unsigned long mh0TextSize = 0;
        uint8_t *mh0TextPtr = (mh0 != NULL) ? getsectiondata(mh0, "__TEXT", "__text", &mh0TextSize) : NULL;
        BOOL mh0SectionLookupOK = (mh0TextPtr != NULL && mh0TextSize > 0);

        // P1: early constructor uname + 16-thread concurrent uname stress
        BOOL earlyUnameOK = (g_earlyUtsRC == 0 &&
                             (strncmp(g_earlyUts.machine, "iPad", 4) == 0 ||
                              strncmp(g_earlyUts.machine, "iPhone", 6) == 0));
        BOOL concurrentUnameOK = NO;
        if (sysctlMachine[0] != '\0') {
            pt_uname_stress_ctx_t sctx;
            memset(&sctx, 0, sizeof(sctx));
            strlcpy(sctx.expectedMachine, sysctlMachine, sizeof(sctx.expectedMachine));
            pthread_t thrs[16];
            for (int ti = 0; ti < 16; ti++) {
                if (pthread_create(&thrs[ti], NULL, pt_harness_uname_stress_worker, &sctx) != 0) {
                    sctx.failures++;
                }
            }
            for (int ti = 0; ti < 16; ti++) {
                pthread_join(thrs[ti], NULL);
            }
            concurrentUnameOK = (sctx.failures == 0);
        }

        // P1: KERN_PROCARGS2 env boundary check (must not leak apple[] auxiliary entries)
        BOOL procArgs2LeakedApple = NO;
        BOOL procArgs2EnvClean = NO;
        {
            int mib[3] = { CTL_KERN, KERN_PROCARGS2, getpid() };
            size_t p2Sz = 64U * 1024U;
            NSMutableData *p2Data = [NSMutableData dataWithLength:p2Sz];
            if (sysctl(mib, 3, p2Data.mutableBytes, &p2Sz, NULL, 0) == 0 && p2Sz >= sizeof(int)) {
                int p2Argc = 0;
                memcpy(&p2Argc, p2Data.bytes, sizeof(int));
                const char *cur = (const char *)p2Data.bytes + sizeof(int);
                const char *end = (const char *)p2Data.bytes + p2Sz;
                const char *z = memchr(cur, 0, (size_t)(end - cur));
                if (z != NULL && p2Argc >= 0 && p2Argc <= 1024) {
                    cur = z + 1;
                    while (cur < end && *cur == '\0') {
                        cur++;
                    }
                    BOOL argsParsed = YES;
                    for (int ai = 0; ai < p2Argc; ai++) {
                        z = (cur < end) ? memchr(cur, 0, (size_t)(end - cur)) : NULL;
                        if (z == NULL) {
                            argsParsed = NO;
                            break;
                        }
                        cur = z + 1;
                    }
                    if (argsParsed) {
                        NSSet *appleKeys = [NSSet setWithArray:@[
                            @"APP_SANDBOX_CONTAINER_ID", @"dyld_file", @"executable_boothash",
                            @"executable_cdhash", @"executable_file", @"main_stack",
                            @"ptr_munge", @"security_config", @"th_port"
                        ]];
                        NSMutableDictionary *p2Env = [NSMutableDictionary dictionary];
                        while (cur < end && *cur != '\0') {
                            z = memchr(cur, 0, (size_t)(end - cur));
                            if (z == NULL) {
                                break;
                            }
                            NSString *entry = [NSString stringWithUTF8String:cur];
                            NSRange eq = [entry rangeOfString:@"="];
                            if (eq.location != NSNotFound && eq.location > 0) {
                                NSString *k = [entry substringToIndex:eq.location];
                                if ([appleKeys containsObject:k]) {
                                    procArgs2LeakedApple = YES;
                                }
                                p2Env[k] = [entry substringFromIndex:eq.location + 1];
                            }
                            cur = z + 1;
                        }
                        NSDictionary *nsEnv = [NSProcessInfo processInfo].environment;
                        procArgs2EnvClean = (!procArgs2LeakedApple &&
                                             p2Env.count > 0 &&
                                             [p2Env isEqualToDictionary:nsEnv]);
                    }
                }
            }
        }

        // P1: fs.at_systemversion & /System/Volumes/Data hiding & statfs & getpwuid
        BOOL atSystemVersionInodeMatch = NO;
        NSString *atSystemVersionProductName = @"";
        {
            int svDir = open("/System/Library/CoreServices", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            if (svDir >= 0) {
                struct stat stByName = {0}, stByFd = {0};
                int fstatErr = fstatat(svDir, "SystemVersion.plist", &stByName, 0);
                int svFd = openat(svDir, "SystemVersion.plist", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
                if (svFd >= 0) {
                    if (fstatErr == 0 && fstat(svFd, &stByFd) == 0 &&
                        stByName.st_dev == stByFd.st_dev && stByName.st_ino == stByFd.st_ino &&
                        S_ISREG(stByFd.st_mode) && stByFd.st_size > 0 && stByFd.st_size <= 65536) {
                        atSystemVersionInodeMatch = YES;
                    }
                    NSMutableData *plistBytes = [NSMutableData dataWithLength:(NSUInteger)stByFd.st_size];
                    ssize_t nr = read(svFd, plistBytes.mutableBytes, plistBytes.length);
                    if (nr == (ssize_t)plistBytes.length) {
                        id plist = [NSPropertyListSerialization propertyListWithData:plistBytes
                                                                             options:NSPropertyListImmutable
                                                                              format:NULL
                                                                               error:NULL];
                        if ([plist isKindOfClass:[NSDictionary class]]) {
                            id pn = plist[@"ProductName"];
                            if ([pn isKindOfClass:[NSString class]]) {
                                atSystemVersionProductName = pn;
                            }
                        }
                    }
                    close(svFd);
                }
                close(svDir);
            }
        }
        struct stat svVolSt = {0}, svDataSt = {0};
        BOOL hidSystemVolumes = (stat("/System/Volumes", &svVolSt) == -1 && errno == ENOENT &&
                                 stat("/System/Volumes/Data", &svDataSt) == -1 && errno == ENOENT &&
                                 access("/System/Volumes/Data", F_OK) == -1 && errno == ENOENT);
        struct statfs mntInfo = {0};
        BOOL homeMountClean = (statfs(NSHomeDirectory().fileSystemRepresentation, &mntInfo) == 0 &&
                               strncmp(mntInfo.f_mntonname, "/System/Volumes/", 16) != 0 &&
                               strncmp(mntInfo.f_mntonname, "/Users/", 7) != 0);
        struct passwd pwdBuf = {0};
        struct passwd *pwdRes = NULL;
        char pwdStrBuf[1024] = {0};
        struct passwd *pwdDirect = getpwuid(getuid());
        BOOL passwdClean = (getpwuid_r(getuid(), &pwdBuf, pwdStrBuf, sizeof(pwdStrBuf), &pwdRes) == 0 &&
                            pwdRes != NULL && pwdRes->pw_dir != NULL &&
                            strstr(pwdRes->pw_dir, "/Users/") == NULL &&
                            pwdDirect != NULL && pwdDirect->pw_dir != NULL &&
                            strstr(pwdDirect->pw_dir, "/Users/") == NULL);

        // P1: vm_read_overwrite / mach_vm_read_overwrite + vm.hidden_macho + dladdr consistency
        uint32_t machVmMh0Platform = 0;
        if (mh0 != NULL) {
            struct mach_header_64 mvh;
            mach_vm_size_t mvc = 0;
            if (mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)mh0, sizeof(mvh),
                                       (mach_vm_address_t)(uintptr_t)&mvh, &mvc) == KERN_SUCCESS &&
                mvc == sizeof(mvh) && mvh.magic == MH_MAGIC_64 && mvh.sizeofcmds <= (1U << 20)) {
                NSMutableData *mvd = [NSMutableData dataWithLength:sizeof(mvh) + mvh.sizeofcmds];
                if (mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)mh0, mvd.length,
                                           (mach_vm_address_t)(uintptr_t)mvd.mutableBytes, &mvc) == KERN_SUCCESS &&
                    mvc == mvd.length) {
                    const uint8_t *p = (const uint8_t *)mvd.bytes + sizeof(mvh);
                    size_t rem = mvh.sizeofcmds;
                    for (uint32_t i = 0; i < mvh.ncmds && rem >= sizeof(struct load_command); i++) {
                        struct load_command lc;
                        memcpy(&lc, p, sizeof(lc));
                        if (lc.cmdsize < sizeof(lc) || lc.cmdsize > rem) {
                            break;
                        }
                        if (lc.cmd == LC_BUILD_VERSION && lc.cmdsize >= sizeof(struct build_version_command)) {
                            struct build_version_command bv;
                            memcpy(&bv, p, sizeof(bv));
                            machVmMh0Platform = bv.platform;
                            break;
                        }
                        p += lc.cmdsize;
                        rem -= lc.cmdsize;
                    }
                }
            }
        }
        NSUInteger vmNonIosImages = 0;
        NSUInteger vmDirtyImports = 0;
        NSUInteger vmDladdrDiffs = 0;
        NSUInteger vmParsedImages = 0;
        NSMutableSet<NSNumber *> *registeredImgs = [NSMutableSet set];
        for (uint32_t i = 0; i < imgCount; i++) {
            const struct mach_header *ih = _dyld_get_image_header(i);
            const char *inm = _dyld_get_image_name(i);
            if (ih == NULL) {
                continue;
            }
            [registeredImgs addObject:@((uintptr_t)ih)];
            Dl_info dli = {0};
            if (dladdr(ih, &dli) == 0 || dli.dli_fbase != ih) {
                vmDladdrDiffs++;
            }
            NSData *hdrData = pt_harness_memory_header(ih);
            if (hdrData.length >= sizeof(struct mach_header_64)) {
                const struct mach_header_64 *h = (const struct mach_header_64 *)hdrData.bytes;
                if (h->sizeofcmds == hdrData.length - sizeof(*h)) {
                    vmParsedImages++;
                    const uint8_t *p = (const uint8_t *)hdrData.bytes + sizeof(*h);
                    size_t rem = h->sizeofcmds;
                    BOOL hasMacPlat = NO, hasIosPlat = NO;
                    for (uint32_t ci = 0; ci < h->ncmds && rem >= sizeof(struct load_command); ci++) {
                        struct load_command lc;
                        memcpy(&lc, p, sizeof(lc));
                        if (lc.cmdsize < sizeof(lc) || lc.cmdsize > rem || (lc.cmdsize % 8U) != 0) {
                            break;
                        }
                        if (lc.cmd == LC_BUILD_VERSION && lc.cmdsize >= sizeof(struct build_version_command)) {
                            struct build_version_command bv;
                            memcpy(&bv, p, sizeof(bv));
                            if (bv.platform == 6U || bv.platform == 1U || bv.platform == 7U) {
                                hasMacPlat = YES;
                            }
                            if (bv.platform == 2U) {
                                hasIosPlat = YES;
                            }
                        } else if ((lc.cmd == LC_LOAD_DYLIB || lc.cmd == LC_LOAD_WEAK_DYLIB ||
                                    lc.cmd == LC_REEXPORT_DYLIB || lc.cmd == LC_LOAD_UPWARD_DYLIB) &&
                                   lc.cmdsize >= sizeof(struct dylib_command)) {
                            struct dylib_command dc;
                            memcpy(&dc, p, sizeof(dc));
                            uint32_t off = dc.dylib.name.offset;
                            if (off >= sizeof(dc) && off < lc.cmdsize && memchr(p + off, 0, lc.cmdsize - off) != NULL) {
                                const char *lib = (const char *)p + off;
                                if (strcasestr(lib, "PlayTools") != NULL ||
                                    strcasestr(lib, "AKInterface") != NULL ||
                                    strcasestr(lib, "UserPlugins") != NULL ||
                                    strstr(lib, "AppKit.framework") != NULL ||
                                    strstr(lib, "UIKitMacHelper.framework") != NULL ||
                                    strstr(lib, "/System/iOSSupport/") != NULL) {
                                    vmDirtyImports++;
                                }
                            }
                        }
                        p += lc.cmdsize;
                        rem -= lc.cmdsize;
                    }
                    if (hasMacPlat && !hasIosPlat) {
                        vmNonIosImages++;
                    } else if (hasMacPlat) {
                        vmNonIosImages++;
                    }
                }
            }
            (void)inm;
        }
        NSUInteger vmHiddenMachOCount = 0;
        {
            vm_address_t va = 0;
            for (NSUInteger r = 0; r < 131072; r++) {
                vm_size_t vs = 0;
                vm_region_basic_info_data_64_t ri = {0};
                mach_msg_type_number_t rc = VM_REGION_BASIC_INFO_COUNT_64;
                mach_port_t obj = MACH_PORT_NULL;
                kern_return_t vkr = vm_region_64(mach_task_self(), &va, &vs, VM_REGION_BASIC_INFO_64,
                                                 (vm_region_info_t)&ri, &rc, &obj);
                if (MACH_PORT_VALID(obj)) {
                    mach_port_deallocate(mach_task_self(), obj);
                }
                if (vkr != KERN_SUCCESS || vs == 0 || va > UINTPTR_MAX - vs) {
                    break;
                }
                if ((ri.protection & (VM_PROT_READ | VM_PROT_EXECUTE)) == (VM_PROT_READ | VM_PROT_EXECUTE) &&
                    vs >= sizeof(struct mach_header_64) &&
                    ![registeredImgs containsObject:@((uintptr_t)va)]) {
                    uint32_t magic = 0;
                    if (pt_harness_read_self(va, &magic, sizeof(magic)) && magic == MH_MAGIC_64 &&
                        pt_harness_memory_header((const struct mach_header *)va) != nil) {
                        vmHiddenMachOCount++;
                    }
                }
                va += vs;
            }
        }
        NSData *mainMemHdr = pt_harness_memory_header((const struct mach_header *)mh0);
        NSData *mainDiskHdr = pt_harness_disk_header(bundleExecPath, mainMemHdr);
        BOOL diskHeaderMatchesMemory = (mainMemHdr != nil && mainDiskHdr != nil &&
                                        [mainMemHdr isEqualToData:mainDiskHdr]);
        uint32_t diskHeaderPlatform = 0;
        uint32_t diskCodeSigSize = 0;
        uint32_t directMemCodeSigSize = 0;
        uint32_t (^findCodeSigSize)(const struct mach_header_64 *, size_t) =
            ^uint32_t(const struct mach_header_64 *hdr, size_t maxBytes) {
            if (hdr == NULL || maxBytes < sizeof(*hdr) || hdr->magic != MH_MAGIC_64) {
                return 0;
            }
            size_t hdrTotal = sizeof(*hdr) + (size_t)hdr->sizeofcmds;
            if (hdrTotal > maxBytes) {
                return 0;
            }
            const uint8_t *ptr = (const uint8_t *)hdr + sizeof(*hdr);
            size_t rem = hdr->sizeofcmds;
            for (uint32_t ci = 0; ci < hdr->ncmds && rem >= sizeof(struct load_command); ci++) {
                struct load_command lc;
                memcpy(&lc, ptr, sizeof(lc));
                if (lc.cmdsize < sizeof(lc) || lc.cmdsize > rem) {
                    break;
                }
                if (lc.cmd == LC_CODE_SIGNATURE && lc.cmdsize >= sizeof(struct linkedit_data_command)) {
                    struct linkedit_data_command cs;
                    memcpy(&cs, ptr, sizeof(cs));
                    return cs.datasize;
                }
                ptr += lc.cmdsize;
                rem -= lc.cmdsize;
            }
            return 0;
        };
        if (mh0 != NULL && mh0->magic == MH_MAGIC_64 && mh0->sizeofcmds <= (1U << 20)) {
            directMemCodeSigSize = findCodeSigSize((const struct mach_header_64 *)mh0,
                                                   sizeof(struct mach_header_64) + (size_t)mh0->sizeofcmds);
        }
        if (mainDiskHdr.length >= sizeof(struct mach_header_64)) {
            diskCodeSigSize = findCodeSigSize((const struct mach_header_64 *)mainDiskHdr.bytes,
                                              mainDiskHdr.length);
            const struct mach_header_64 *dh = (const struct mach_header_64 *)mainDiskHdr.bytes;
            const uint8_t *dp = (const uint8_t *)mainDiskHdr.bytes + sizeof(*dh);
            size_t drem = (dh->sizeofcmds <= mainDiskHdr.length - sizeof(*dh)) ? dh->sizeofcmds : 0;
            for (uint32_t ci = 0; ci < dh->ncmds && drem >= sizeof(struct load_command); ci++) {
                struct load_command lc;
                memcpy(&lc, dp, sizeof(lc));
                if (lc.cmdsize < sizeof(lc) || lc.cmdsize > drem) {
                    break;
                }
                if (lc.cmd == LC_BUILD_VERSION && lc.cmdsize >= sizeof(struct build_version_command)) {
                    struct build_version_command bv;
                    memcpy(&bv, dp, sizeof(bv));
                    diskHeaderPlatform = bv.platform;
                    break;
                }
                dp += lc.cmdsize;
                drem -= lc.cmdsize;
            }
        }

        // P1: dlsym(RTLD_DEFAULT, ...) + dladdr owner verification
        BOOL dlsymCOwnersClean = YES;
        {
            const void *symPtrs[4] = {
                pt_harness_strip_ptr(dlsym(RTLD_DEFAULT, "sysctlbyname")),
                pt_harness_strip_ptr(dlsym(RTLD_DEFAULT, "stat")),
                pt_harness_strip_ptr(dlsym(RTLD_DEFAULT, "csops")),
                pt_harness_strip_ptr(dlsym(RTLD_DEFAULT, "uname"))
            };
            for (int si = 0; si < 4; si++) {
                Dl_info sdli = {0};
                if (symPtrs[si] == NULL) {
                    dlsymCOwnersClean = NO;
                    break;
                }
                int dlRet = dladdr(symPtrs[si], &sdli);
                BOOL cloaked = (dlRet == 0 &&
                                sdli.dli_fname == NULL &&
                                sdli.dli_fbase == NULL &&
                                sdli.dli_sname == NULL &&
                                sdli.dli_saddr == NULL);
                BOOL systemOwner = (dlRet != 0 &&
                                    sdli.dli_fname != NULL &&
                                    strncmp(sdli.dli_fname, "/usr/lib/system/libsystem_", 26) == 0);
                if (!cloaked && !systemOwner) {
                    dlsymCOwnersClean = NO;
                    break;
                }
            }
            int (*dynSysctlByName)(const char *, void *, size_t *, void *, size_t) =
                (int (*)(const char *, void *, size_t *, void *, size_t))dlsym(RTLD_DEFAULT, "sysctlbyname");
            int (*dynStat)(const char *, struct stat *) =
                (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat");
            char dynMach[64] = {0};
            size_t dynMachLen = sizeof(dynMach);
            struct stat dynSt = {0};
            if (dynSysctlByName == NULL || dynStat == NULL ||
                dynSysctlByName("hw.machine", dynMach, &dynMachLen, NULL, 0) != 0 ||
                strcmp(dynMach, sysctlMachine) != 0 ||
                !(dynStat("/Users", &dynSt) == -1 && errno == ENOENT)) {
                dlsymCOwnersClean = NO;
            }
        }

        // P1: net.interfaces getifaddrs/freeifaddrs filtering
        BOOL ifaddrsClean = NO;
        NSUInteger ifaddrsCount = 0;
        {
            struct ifaddrs *ifap = NULL;
            if (getifaddrs(&ifap) == 0) {
                BOOL leakedVMIf = NO;
                for (struct ifaddrs *e = ifap; e != NULL; e = e->ifa_next) {
                    ifaddrsCount++;
                    if (e->ifa_name != NULL &&
                        (strncmp(e->ifa_name, "vmenet", 6) == 0 ||
                         strncmp(e->ifa_name, "vmnet", 5) == 0 ||
                         strncmp(e->ifa_name, "bridge", 6) == 0)) {
                        leakedVMIf = YES;
                    }
                }
                freeifaddrs(ifap);
                ifaddrsClean = (ifaddrsCount > 0 && !leakedVMIf);
            }
        }

        // P2: Optional inline ARM64 svc #0x80 interception tests
        NSString *inlineSvcMachine = @"";
        BOOL inlineSvcStatHidSysApps = NO;
        BOOL inlineSvcSysVerIsIOS = NO;
        BOOL inlineSvcCodeReadRestored = NO;
        BOOL svcNoDeadlockOK = NO;
        const char *testInlineSvcEnv = getenv("HARNESS_TEST_INLINE_SVC");
        if (testInlineSvcEnv != NULL && strcmp(testInlineSvcEnv, "1") == 0) {
#if defined(__arm64__) || defined(__aarch64__)
            char svcMach[64] = {0};
            size_t svcMachLen = sizeof(svcMach);
            int svcErr = 0;
            if (pt_harness_raw_svc(274 /* SYS_sysctlbyname */,
                                   (uintptr_t)"hw.machine",
                                   10,
                                   (uintptr_t)svcMach,
                                   (uintptr_t)&svcMachLen,
                                   0,
                                   0,
                                   &svcErr) == 0) {
                inlineSvcMachine = [NSString stringWithUTF8String:svcMach] ?: @"";
            }

            struct stat svcSt = {0};
            svcErr = 0;
            int64_t stRc = pt_harness_raw_svc(338 /* SYS_stat64 */,
                                              (uintptr_t)"/System/Applications",
                                              (uintptr_t)&svcSt,
                                              0, 0, 0, 0,
                                              &svcErr);
            inlineSvcStatHidSysApps = (stRc == -1 && svcErr == ENOENT);

            svcErr = 0;
            int64_t svFd = pt_harness_raw_svc(398 /* SYS_open_nocancel */,
                                              (uintptr_t)"/System/Library/CoreServices/SystemVersion.plist",
                                              O_RDONLY,
                                              0, 0, 0, 0,
                                              &svcErr);
            if (svFd >= 0) {
                NSMutableData *plistBytes = [NSMutableData data];
                uint8_t chunk[2048];
                ssize_t nr = 0;
                while ((nr = read((int)svFd, chunk, sizeof(chunk))) > 0) {
                    [plistBytes appendBytes:chunk length:(NSUInteger)nr];
                }
                close((int)svFd);
                id plistObj = [NSPropertyListSerialization propertyListWithData:plistBytes
                                                                        options:NSPropertyListImmutable
                                                                         format:NULL
                                                                          error:nil];
                if ([plistObj isKindOfClass:[NSDictionary class]]) {
                    NSString *prodName = ((NSDictionary *)plistObj)[@"ProductName"];
                    inlineSvcSysVerIsIOS = [prodName isEqualToString:@"iPhone OS"];
                }
            }

            uint8_t codeBuf[256] = {0};
            vm_size_t codeCopied = 0;
            uintptr_t fnAddr = (uintptr_t)pt_harness_strip_ptr((const void *)&pt_harness_raw_svc);
            if (vm_read_overwrite(mach_task_self(),
                                  (vm_address_t)fnAddr,
                                  sizeof(codeBuf),
                                  (vm_address_t)codeBuf,
                                  &codeCopied) == KERN_SUCCESS &&
                codeCopied >= 16) {
                uint32_t expectedSvc = (0xD4000001U | (0x80U << 5));
                uint32_t expectedBrk = (0xD4200000U | (0x5074U << 5));
                BOOL sawSvc = NO;
                BOOL sawBrk = NO;
                for (vm_size_t off = 0; off + 4 <= codeCopied; off += 4) {
                    uint32_t w = 0;
                    memcpy(&w, codeBuf + off, sizeof(w));
                    if (w == expectedSvc) {
                        sawSvc = YES;
                    }
                    if (w == expectedBrk) {
                        sawBrk = YES;
                    }
                }
                inlineSvcCodeReadRestored = (sawSvc && !sawBrk);
            }

            // #8: Blocking unintercepted (SYS_read) + intercepted (SYS_kevent) inline SVCs must not deadlock other threads.
            int pipeA[2] = {-1, -1};
            int pipeB[2] = {-1, -1};
            int kq = kqueue();
            if (pipe(pipeA) == 0 && pipe(pipeB) == 0 && kq >= 0) {
                struct kevent kevReg;
                EV_SET(&kevReg, (uintptr_t)pipeB[0], EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, NULL);
                if (kevent(kq, &kevReg, 1, NULL, 0, NULL) == 0) {
                    pt_svc_read_ctx_t rctx = { .fd = pipeA[0], .rc = -99, .err = 0 };
                    pt_svc_kevent_ctx_t kctx = { .kq = kq, .rc = -99, .err = 0 };
                    pthread_t rthr, kthr;
                    if (pthread_create(&rthr, NULL, pt_harness_svc_read_worker, &rctx) == 0) {
                        if (pthread_create(&kthr, NULL, pt_harness_svc_kevent_worker, &kctx) == 0) {
                            usleep(25000);
                            int pidErr = 0;
                            int64_t svcPid = pt_harness_raw_svc(20 /* SYS_getpid */, 0, 0, 0, 0, 0, 0, &pidErr);
                            int accErr = 0;
                            int64_t accRc = pt_harness_raw_svc(33 /* SYS_access */,
                                                                 (uintptr_t)"/Library/Preferences/com.apple.TimeMachine.plist",
                                                                 F_OK,
                                                                 0, 0, 0, 0,
                                                                 &accErr);
                            ssize_t wA = write(pipeA[1], "a", 1);
                            ssize_t wB = write(pipeB[1], "b", 1);
                            pthread_join(rthr, NULL);
                            pthread_join(kthr, NULL);
                            BOOL expectedHiddenAccess = (safeModeActive)
                                ? YES
                                : (accRc == -1 && accErr == ENOENT);
                            svcNoDeadlockOK = (wA == 1 && wB == 1 &&
                                               svcPid == (int64_t)getpid() &&
                                               expectedHiddenAccess &&
                                               rctx.rc == 1 &&
                                               kctx.rc == 1);
                        } else {
                            (void)write(pipeA[1], "a", 1);
                            pthread_join(rthr, NULL);
                        }
                    }
                }
            }
            if (kq >= 0) close(kq);
            if (pipeA[0] >= 0) close(pipeA[0]);
            if (pipeA[1] >= 0) close(pipeA[1]);
            if (pipeB[0] >= 0) close(pipeB[0]);
            if (pipeB[1] >= 0) close(pipeB[1]);
#endif
        }

        // Scenario 10: 99-check anti-detection & contract hardening checks
        BOOL s10StrictBypassEarlyOK = NO;
        BOOL s10DeepUnwindHidMacPaths = NO;
        BOOL s10PlayChainOpaqueRefOK = NO;
        BOOL s10PlayChainForeignGroupBlocked = NO;
        BOOL s10PlayChainSEExportBlocked = NO;
        BOOL s10WebKitVFileHidden = NO;
        BOOL s10MsgForwardSwizzleOK = NO;
        BOOL s10WKHandlesSchemePoisonOK = NO;
        BOOL s10AppIvarUinsNotHiddenOK = NO;
        BOOL s10UIKitBundleForClassOK = NO;
        BOOL s10DesktopFontsHidden = NO;
        BOOL s10DscVersionedHidden = NO;
        BOOL s10FinderHidden = NO;
        BOOL s10ProcArgsHidSandboxId = NO;
        BOOL s10SelfPidpathVirtual = NO;
        NSString *s10SelfPidpathValue = @"";
        BOOL s10CoreMotionGenuineAndEpochOK = NO;
        BOOL s10AltimeterContractOK = NO;
        BOOL s10UnixRelativeSocketOK = NO;
        BOOL s10ExceptionPortsHidden = NO;
        BOOL s10SysctlCacheTopologyOK = NO;
        const char *testS10Env = getenv("HARNESS_TEST_SCENARIO10");
        if (testS10Env != NULL && strcmp(testS10Env, "1") == 0) {
            // 1. Strict Mode keeps early bypass active even when stored bypass=false
            s10StrictBypassEarlyOK = ([[PlaySettings shared] strictEmulationMode] &&
                                      !safeModeActive &&
                                      vmNonIosImages == 0 &&
                                      vmHiddenMachOCount == 0);

            // 2. A02: Deep NSInvocation/Foundation wrapper chain (14+ system frames) hides Safari/Finder
            s10DeepUnwindHidMacPaths = (!pt_harness_deep_file_exists(fm, @"/Applications/Safari.app") &&
                                        !pt_harness_deep_file_exists(fm, @"/System/Library/CoreServices/Finder.app"));

            // 3. A03: PlayChain opaque 20-byte ref, foreign access group -34018, SE export block
            {
                NSString *svc = [NSString stringWithFormat:@"sc10.svc.%d", getpid()];
                NSString *acct = @"sc10-acct";
                NSDictionary *addQ = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: svc,
                    (__bridge id)kSecAttrAccount: acct,
                    (__bridge id)kSecValueData: [@"sc10-secret" dataUsingEncoding:NSUTF8StringEncoding],
                    (__bridge id)kSecReturnPersistentRef: @YES,
                };
                CFTypeRef prefObj = NULL;
                OSStatus addSt = SecItemAdd((__bridge CFDictionaryRef)addQ, &prefObj);
                if (addSt == errSecSuccess && prefObj != NULL) {
                    if (CFGetTypeID(prefObj) == CFDataGetTypeID()) {
                        NSData *prefData = (__bridge NSData *)prefObj;
                        const uint8_t *b = (const uint8_t *)prefData.bytes;
                        int64_t rowID = 0;
                        if (prefData.length == 12) {
                            memcpy(&rowID, b + 4, sizeof(rowID));
                            rowID = OSSwapLittleToHostInt64(rowID);
                        }
                        if (prefData.length == 12 && memcmp(b, "genp", 4) == 0 && rowID > 0) {
                            s10PlayChainOpaqueRefOK = YES;
                        }
                    }
                    CFRelease(prefObj);
                }
                SecItemDelete((__bridge CFDictionaryRef)@{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: svc,
                    (__bridge id)kSecAttrAccount: acct,
                });

                NSDictionary *foreignQ = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: [svc stringByAppendingString:@".foreign"],
                    (__bridge id)kSecAttrAccount: acct,
                    (__bridge id)kSecAttrAccessGroup: @"ZZZZZZZZZZ.com.foreign.unauthorized",
                    (__bridge id)kSecValueData: [@"x" dataUsingEncoding:NSUTF8StringEncoding],
                };
                CFTypeRef foreignRef = NULL;
                OSStatus foreignSt = SecItemAdd((__bridge CFDictionaryRef)foreignQ, &foreignRef);
                if (foreignRef != NULL) {
                    CFRelease(foreignRef);
                }
                s10PlayChainForeignGroupBlocked = (foreignSt == errSecMissingEntitlement);

                NSDictionary *seParams = @{
                    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                    (__bridge id)kSecAttrKeySizeInBits: @256,
                    (__bridge id)kSecAttrTokenID: (__bridge id)kSecAttrTokenIDSecureEnclave,
                    (__bridge id)kSecPrivateKeyAttrs: @{
                        (__bridge id)kSecAttrIsPermanent: @NO,
                    },
                };
                CFErrorRef keyErr = NULL;
                SecKeyRef seKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)seParams, &keyErr);
                if (keyErr != NULL) {
                    CFRelease(keyErr);
                    keyErr = NULL;
                }
                if (seKey != NULL) {
                    CFErrorRef expErr = NULL;
                    CFDataRef extData = SecKeyCopyExternalRepresentation(seKey, &expErr);
                    s10PlayChainSEExportBlocked = (extData == NULL && expErr != NULL);
                    if (extData != NULL) {
                        CFRelease(extData);
                    }
                    if (expErr != NULL) {
                        CFRelease(expErr);
                    }
                    CFRelease(seKey);
                }
            }

            // 4. A04: WebKit internal pt-vfile URL scheme handler hidden from app callers
            {
                WKWebViewConfiguration *wkCfg = [[WKWebViewConfiguration alloc] init];
                s10WebKitVFileHidden = ([wkCfg urlSchemeHandlerForURLScheme:@"pt-vfile"] == nil &&
                                        [wkCfg urlSchemeHandlerForURLScheme:@"PT-VFILE"] == nil);
            }

            // 4b. _objc_msgForward forwarding swizzle interop on NSUserDefaults initWithSuiteName:
            {
                Class udCls = [NSUserDefaults class];
                SEL origSel = @selector(initWithSuiteName:);
                SEL aliasSel = NSSelectorFromString(@"pt_test_alias_initWithSuiteName:");
                SEL fwdSel = @selector(forwardInvocation:);
                Method origM = class_getInstanceMethod(udCls, origSel);
                Method fwdM = class_getInstanceMethod(udCls, fwdSel);
                IMP origIMP = origM ? method_getImplementation(origM) : NULL;
                const char *origTypes = origM ? method_getTypeEncoding(origM) : "@24@0:8@16";
                const char *fwdTypes = fwdM ? method_getTypeEncoding(fwdM) : "v24@0:8@16";
                s_harness_msgfwd_saw_orig_sel = NO;
                s_harness_orig_ud_forward_imp = fwdM ? method_getImplementation(fwdM) : NULL;
                if (origM != NULL && origIMP != NULL) {
                    class_replaceMethod(udCls, aliasSel, origIMP, origTypes);
                    class_replaceMethod(udCls, fwdSel, (IMP)pt_harness_ud_forward_invocation, fwdTypes);
                    @try {
                        class_replaceMethod(udCls, origSel, (IMP)_objc_msgForward, origTypes);
                        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:@"com.playtools.harness.msgfwd"];
                        BOOL restoredLookupOK = NO;
                        if (ud != nil && s_harness_msgfwd_saw_orig_sel) {
                            class_replaceMethod(udCls, origSel, origIMP, origTypes);
                            restoredLookupOK = (method_getImplementation(class_getInstanceMethod(udCls, origSel)) == origIMP);
                            s10MsgForwardSwizzleOK = restoredLookupOK;
                        }
                    } @catch (NSException *ex) {
                        (void)ex;
                        s10MsgForwardSwizzleOK = NO;
                    } @finally {
                        class_replaceMethod(udCls, origSel, origIMP, origTypes);
                        if (s_harness_orig_ud_forward_imp != NULL) {
                            class_replaceMethod(udCls, fwdSel, s_harness_orig_ud_forward_imp, fwdTypes);
                        }
                        s_harness_orig_ud_forward_imp = NULL;
                    }
                }
            }

            // 4c. App +[WKWebView handlesURLScheme:] swizzle isolation from pt-vfile
            {
                Class wkCls = [WKWebView class];
                Class wkMeta = object_getClass((id)wkCls);
                SEL handlesSel = @selector(handlesURLScheme:);
                SEL swzSchemeSel = NSSelectorFromString(@"pt_test_swizzle_handlesURLScheme:");
                Method origM = class_getClassMethod(wkCls, handlesSel);
                const char *types = origM ? method_getTypeEncoding(origM) : "B24@0:8@16";
                s_harness_scheme_swizzle_saw_vfile = NO;
                if (wkMeta != Nil && origM != NULL) {
                    class_replaceMethod(wkMeta, swzSchemeSel, (IMP)pt_harness_scheme_swizzle_handles_url_scheme, types);
                    Method swzSchemeM = class_getClassMethod(wkCls, swzSchemeSel);
                    if (swzSchemeM != NULL) {
                        method_exchangeImplementations(origM, swzSchemeM);
                        BOOL exchangedOK = NO;
                        BOOL httpsBlocked = NO;
                        BOOL vfileStillHidden = NO;
                        @try {
                            WKWebViewConfiguration *cfg2 = [[WKWebViewConfiguration alloc] init];
                            httpsBlocked = ([WKWebView handlesURLScheme:@"https"] == NO);
                            vfileStillHidden = ([cfg2 urlSchemeHandlerForURLScheme:@"pt-vfile"] == nil);
                            exchangedOK = (!s_harness_scheme_swizzle_saw_vfile && httpsBlocked && vfileStillHidden);
                        } @catch (NSException *ex) {
                            (void)ex;
                            exchangedOK = NO;
                        } @finally {
                            Method curOrigM = class_getClassMethod(wkCls, handlesSel);
                            Method curSwzSchemeM = class_getClassMethod(wkCls, swzSchemeSel);
                            if (curOrigM != NULL && curSwzSchemeM != NULL) {
                                method_exchangeImplementations(curOrigM, curSwzSchemeM);
                            }
                        }
                        BOOL httpsRestored = ([WKWebView handlesURLScheme:@"https"] == YES);
                        s10WKHandlesSchemePoisonOK = (exchangedOK && httpsRestored);
                    }
                }
            }

            // 4d. App-bundle model ivars containing "_uins" must remain visible to KVC/ivar APIs
            {
                unsigned int ivarCount = 0;
                Ivar *ivars = class_copyIvarList([PTHarnessModelObject class], &ivarCount);
                BOOL sawIvarInList = NO;
                if (ivars != NULL) {
                    for (unsigned int i = 0; i < ivarCount; i++) {
                        const char *inm = ivars[i] ? ivar_getName(ivars[i]) : NULL;
                        if (inm != NULL && strcmp(inm, "_pb__1__uint64_uins__uint64_t") == 0) {
                            sawIvarInList = YES;
                            break;
                        }
                    }
                    free(ivars);
                }
                BOOL directIvarOK = (class_getInstanceVariable([PTHarnessModelObject class],
                                                               "_pb__1__uint64_uins__uint64_t") != NULL);
                BOOL kvcOK = NO;
                @try {
                    PTHarnessModelObject *m = [PTHarnessModelObject new];
                    [m setValue:@"10001" forKey:@"pb__1__uint64_uins__uint64_t"];
                    id got = [m valueForKey:@"pb__1__uint64_uins__uint64_t"];
                    [m setValue:nil forKey:@"pb__1__uint64_uins__uint64_t"];
                    kvcOK = ([got isKindOfClass:[NSString class]] && [got isEqualToString:@"10001"]);
                } @catch (NSException *ex) {
                    (void)ex;
                    kvcOK = NO;
                }
                s10AppIvarUinsNotHiddenOK = (sawIvarInList && directIvarOK && kvcOK);
            }

            // 4e. App NSBundle bundleForClass: swizzle + UIKitCore bundle / Artwork manager regression
            {
                NSBundle *uiDirect = [NSBundle bundleForClass:[UIView class]];
                NSBundle *uiById = [NSBundle bundleWithIdentifier:@"com.apple.UIKitCore"];
                NSBundle *uiByPath = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/UIKitCore.framework"];
                NSBundle *stealthIOSSupport = [NSBundle bundleWithPath:@"/System/iOSSupport/System/Library/PrivateFrameworks/UIKitCore.framework"];
                NSBundle *stealthAppKit = [NSBundle bundleWithIdentifier:@"com.apple.AppKit"];
                BOOL directOK = (uiDirect != nil &&
                                 uiDirect != [NSBundle mainBundle] &&
                                 [uiDirect.bundleIdentifier isEqualToString:@"com.apple.UIKitCore"] &&
                                 [uiDirect.bundlePath isEqualToString:@"/System/Library/PrivateFrameworks/UIKitCore.framework"] &&
                                 uiById != nil &&
                                 uiByPath != nil &&
                                 stealthIOSSupport == nil &&
                                 stealthAppKit == nil);

                Class bundleCls = [NSBundle class];
                Class bundleMeta = object_getClass((id)bundleCls);
                SEL bfcSel = @selector(bundleForClass:);
                SEL swzSel = NSSelectorFromString(@"pt_test_swizzle_bundleForClass:");
                Method origM = class_getClassMethod(bundleCls, bfcSel);
                BOOL swizzleOK = NO;
                if (bundleMeta != Nil && origM != NULL) {
                    class_replaceMethod(bundleMeta, swzSel, (IMP)pt_harness_bundle_for_class_swizzle, method_getTypeEncoding(origM));
                    Method swzM = class_getClassMethod(bundleCls, swzSel);
                    if (swzM != NULL) {
                        method_exchangeImplementations(origM, swzM);
                        @try {
                            NSBundle *uiSwizzled = [NSBundle bundleForClass:[UIView class]];
                            id (*fn_uiImageWithName)(NSString *) = (id (*)(NSString *))dlsym(RTLD_DEFAULT, "_UIImageWithName");
                            id artImg = (fn_uiImageWithName != NULL) ? fn_uiImageWithName(@"UITableNext") : [NSNull null];
                            swizzleOK = (uiSwizzled != nil &&
                                         uiSwizzled != [NSBundle mainBundle] &&
                                         [uiSwizzled.bundleIdentifier isEqualToString:@"com.apple.UIKitCore"] &&
                                         artImg != nil);
                        } @catch (NSException *ex) {
                            (void)ex;
                            swizzleOK = NO;
                        } @finally {
                            Method curOrigM = class_getClassMethod(bundleCls, bfcSel);
                            Method curSwzM = class_getClassMethod(bundleCls, swzSel);
                            if (curOrigM != NULL && curSwzM != NULL) {
                                method_exchangeImplementations(curOrigM, curSwzM);
                            }
                        }
                    }
                }
                s10UIKitBundleForClassOK = (directOK && swizzleOK);
            }

            // 5. A14: macOS desktop fonts hidden from UIKit and CoreText
            {
                NSArray<NSString *> *uiFamilies = [UIFont familyNames];
                NSArray<NSString *> *monacoFaces = [UIFont fontNamesForFamilyName:@"Monaco"];
                CFArrayRef ctFamiliesRef = CTFontManagerCopyAvailableFontFamilyNames();
                NSArray<NSString *> *ctFamilies = ctFamiliesRef ? (__bridge NSArray<NSString *> *)ctFamiliesRef : @[];
                s10DesktopFontsHidden = (!pt_harness_contains_desktop_font(uiFamilies) &&
                                         monacoFaces.count == 0 &&
                                         !pt_harness_contains_desktop_font(ctFamilies));
                if (ctFamiliesRef != NULL) {
                    CFRelease(ctFamiliesRef);
                }
            }

            // 6. A15: DSC rejects .framework/Versions/ and Finder.app returns ENOENT
            {
                bool dscVer = (_dyld_shared_cache_contains_path != NULL)
                    ? _dyld_shared_cache_contains_path("/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation")
                    : false;
                struct stat fSt = {0};
                errno = 0;
                int fRc = stat("/System/Library/CoreServices/Finder.app", &fSt);
                s10DscVersionedHidden = (!dscVer);
                s10FinderHidden = (fRc != 0 && errno == ENOENT);
            }

            // 7. proc.procargs: APP_SANDBOX_CONTAINER_ID stripped from getenv and KERN_PROCARGS2
            {
                BOOL noEnv = (getenv("APP_SANDBOX_CONTAINER_ID") == NULL);
                BOOL noRawP2 = NO;
                int mib[3] = { CTL_KERN, KERN_PROCARGS2, getpid() };
                size_t p2Sz = 64U * 1024U;
                NSMutableData *p2Buf = [NSMutableData dataWithLength:p2Sz];
                if (sysctl(mib, 3, p2Buf.mutableBytes, &p2Sz, NULL, 0) == 0 && p2Sz > sizeof(int)) {
                    const char *needle = "APP_SANDBOX_CONTAINER_ID=";
                    noRawP2 = (memmem(p2Buf.bytes, p2Sz, needle, strlen(needle)) == NULL);
                }
                s10ProcArgsHidSandboxId = (noEnv && noRawP2);
            }

            // 8. proc.real_pidpath: direct + dlsym proc_pidpath resolve to virtual iOS container path
            NSString *s10SelfPidpath = @"";
            {
                char selfPath[PATH_MAX] = {0};
                typedef int (*PidPathFn)(int, void *, uint32_t);
                PidPathFn symPidPath = (PidPathFn)dlsym(RTLD_DEFAULT, "proc_pidpath");
                char dlsymPath[PATH_MAX] = {0};
                int pidLen = proc_pidpath(getpid(), selfPath, sizeof(selfPath));
                int dlsymLen = (symPidPath != NULL) ? symPidPath(getpid(), dlsymPath, sizeof(dlsymPath)) : -1;
                s10SelfPidpath = (pidLen > 0) ? ([NSString stringWithUTF8String:selfPath] ?: @"") : @"";
                BOOL directOK = (pidLen > 0 &&
                                 (strncmp(selfPath, "/private/var/containers/Bundle/Application/", 43) == 0 ||
                                  strncmp(selfPath, "/var/containers/Bundle/Application/", 35) == 0));
                BOOL dlsymOK = (dlsymLen > 0 &&
                                (strncmp(dlsymPath, "/private/var/containers/Bundle/Application/", 43) == 0 ||
                                 strncmp(dlsymPath, "/var/containers/Bundle/Application/", 35) == 0));
                s10SelfPidpathValue = s10SelfPidpath;
                s10SelfPidpathVirtual = (directOK && dlsymOK);
            }

            // 9. CoreMotion genuine classes + A10 epoch/interval + C05 CMAltimeter
            {
                CMMotionManager *s10Mgr = [[CMMotionManager alloc] init];
                BOOL magIntervalOK = (fabs(s10Mgr.magnetometerUpdateInterval - 0.01) < 1e-6);
                s10Mgr.accelerometerUpdateInterval = 0.02;
                s10Mgr.gyroUpdateInterval = 0.02;
                s10Mgr.deviceMotionUpdateInterval = 0.02;
                NSOperationQueue *q = [[NSOperationQueue alloc] init];
                q.maxConcurrentOperationCount = 1;

                __block CMAccelerometerData *accSample = nil;
                __block CMGyroData *gyroSample = nil;
                __block CMDeviceMotion *dmSample = nil;
                __block CMAltitudeData *altSample = nil;
                dispatch_group_t grp = dispatch_group_create();

                dispatch_group_enter(grp);
                __block BOOL gotAcc = NO;
                [s10Mgr startAccelerometerUpdatesToQueue:q withHandler:^(CMAccelerometerData *data, NSError *err) {
                    (void)err;
                    if (!gotAcc && data != nil) {
                        gotAcc = YES;
                        accSample = data;
                        dispatch_group_leave(grp);
                    }
                }];

                dispatch_group_enter(grp);
                __block BOOL gotGyro = NO;
                [s10Mgr startGyroUpdatesToQueue:q withHandler:^(CMGyroData *data, NSError *err) {
                    (void)err;
                    if (!gotGyro && data != nil) {
                        gotGyro = YES;
                        gyroSample = data;
                        dispatch_group_leave(grp);
                    }
                }];

                dispatch_group_enter(grp);
                __block BOOL gotDM = NO;
                [s10Mgr startDeviceMotionUpdatesToQueue:q withHandler:^(CMDeviceMotion *data, NSError *err) {
                    (void)err;
                    if (!gotDM && data != nil) {
                        gotDM = YES;
                        dmSample = data;
                        dispatch_group_leave(grp);
                    }
                }];

                BOOL altAvail = [CMAltimeter isRelativeAltitudeAvailable];
                CMAltimeter *alt = [[CMAltimeter alloc] init];
                dispatch_group_enter(grp);
                __block BOOL gotAlt = NO;
                [alt startRelativeAltitudeUpdatesToQueue:q withHandler:^(CMAltitudeData *data, NSError *err) {
                    (void)err;
                    if (!gotAlt && data != nil) {
                        gotAlt = YES;
                        altSample = data;
                        dispatch_group_leave(grp);
                    }
                }];

                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.2];
                while (dispatch_group_wait(grp, DISPATCH_TIME_NOW) != 0 &&
                       [[NSDate date] compare:deadline] == NSOrderedAscending) {
                    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                }
                [s10Mgr stopAccelerometerUpdates];
                [s10Mgr stopGyroUpdates];
                [s10Mgr stopDeviceMotionUpdates];
                [alt stopRelativeAltitudeUpdates];
                [q waitUntilAllOperationsAreFinished];

                NSTimeInterval uptime = [[NSProcessInfo processInfo] systemUptime];
                BOOL accOK = (accSample != nil &&
                              [accSample isMemberOfClass:[CMAccelerometerData class]] &&
                              fabs(accSample.timestamp - uptime) < 30.0);
                BOOL gyroOK = (gyroSample != nil &&
                               [gyroSample isMemberOfClass:[CMGyroData class]] &&
                               fabs(gyroSample.timestamp - uptime) < 30.0);
                BOOL dmOK = (dmSample != nil &&
                             [dmSample isMemberOfClass:[CMDeviceMotion class]] &&
                             ![NSStringFromClass([dmSample class]) hasPrefix:@"PSVirtual"] &&
                             fabs(dmSample.timestamp - uptime) < 30.0);
                s10CoreMotionGenuineAndEpochOK = (magIntervalOK && accOK && gyroOK && dmOK);
                s10AltimeterContractOK = (altAvail &&
                                          altSample != nil &&
                                          [altSample isMemberOfClass:[CMAltitudeData class]] &&
                                          altSample.pressure.doubleValue > 90.0 &&
                                          altSample.pressure.doubleValue < 110.0 &&
                                          fabs(altSample.timestamp - uptime) < 30.0);
            }

            // 10. C10: Relative AF_UNIX socket bind/connect/getsockname/getpeername
            {
                char savedCwd[PATH_MAX] = {0};
                if (getcwd(savedCwd, sizeof(savedCwd)) != NULL) {
                    const char *tmpRoot = getenv("TMPDIR") ?: "/tmp";
                    NSString *sockDir = [NSString stringWithFormat:@"%s/sc10sock_%d", tmpRoot, getpid()];
                    [fm createDirectoryAtPath:sockDir withIntermediateDirectories:YES attributes:nil error:nil];
                    if (chdir(sockDir.fileSystemRepresentation) == 0) {
                        int srvFd = socket(AF_UNIX, SOCK_STREAM, 0);
                        int cliFd = socket(AF_UNIX, SOCK_STREAM, 0);
                        if (srvFd >= 0 && cliFd >= 0) {
                            struct sockaddr_un addr;
                            memset(&addr, 0, sizeof(addr));
                            addr.sun_family = AF_UNIX;
                            strlcpy(addr.sun_path, "sc10.sock", sizeof(addr.sun_path));
                            socklen_t addrLen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(addr.sun_path) + 1U);
                            if (bind(srvFd, (struct sockaddr *)&addr, addrLen) == 0 && listen(srvFd, 2) == 0) {
                                struct sockaddr_un gotLocal;
                                memset(&gotLocal, 0, sizeof(gotLocal));
                                socklen_t gotLocalLen = sizeof(gotLocal);
                                BOOL localOK = (getsockname(srvFd, (struct sockaddr *)&gotLocal, &gotLocalLen) == 0 &&
                                                strcmp(gotLocal.sun_path, "sc10.sock") == 0);
                                BOOL connOK = (connect(cliFd, (struct sockaddr *)&addr, addrLen) == 0);
                                struct sockaddr_un gotPeer;
                                memset(&gotPeer, 0, sizeof(gotPeer));
                                socklen_t gotPeerLen = sizeof(gotPeer);
                                BOOL peerOK = (connOK &&
                                               getpeername(cliFd, (struct sockaddr *)&gotPeer, &gotPeerLen) == 0 &&
                                               strcmp(gotPeer.sun_path, "sc10.sock") == 0);
                                int accFd = connOK ? accept(srvFd, NULL, NULL) : -1;
                                if (accFd >= 0) {
                                    close(accFd);
                                }
                                s10UnixRelativeSocketOK = (localOK && connOK && peerOK);
                            }
                        }
                        if (cliFd >= 0) close(cliFd);
                        if (srvFd >= 0) close(srvFd);
                        unlink("sc10.sock");
                        (void)chdir(savedCwd);
                    }
                    [fm removeItemAtPath:sockDir error:nil];
                }
            }

            // 11. C14: task_get_exception_ports / thread_get_exception_ports hide s_svc_exc_port
            {
                exception_mask_t masks[EXC_TYPES_COUNT];
                mach_msg_type_number_t count = EXC_TYPES_COUNT;
                mach_port_t ports[EXC_TYPES_COUNT];
                exception_behavior_t behaviors[EXC_TYPES_COUNT];
                thread_state_flavor_t flavors[EXC_TYPES_COUNT];
                kern_return_t tk = task_get_exception_ports(
                    mach_task_self(), EXC_MASK_BREAKPOINT, masks, &count, ports, behaviors, flavors);
                BOOL taskClean = (tk == KERN_SUCCESS);
                if (taskClean) {
                    for (mach_msg_type_number_t i = 0; i < count; i++) {
                        if (MACH_PORT_VALID(ports[i])) {
                            taskClean = NO;
                            mach_port_deallocate(mach_task_self(), ports[i]);
                        }
                    }
                }
                count = EXC_TYPES_COUNT;
                kern_return_t thk = thread_get_exception_ports(
                    mach_thread_self(), EXC_MASK_BREAKPOINT, masks, &count, ports, behaviors, flavors);
                BOOL threadClean = (thk == KERN_SUCCESS);
                if (threadClean) {
                    for (mach_msg_type_number_t i = 0; i < count; i++) {
                        if (MACH_PORT_VALID(ports[i])) {
                            threadClean = NO;
                            mach_port_deallocate(mach_task_self(), ports[i]);
                        }
                    }
                }
                s10ExceptionPortsHidden = (taskClean && threadClean);
            }

            // 12. hw.cacheconfig[0] == hw.ncpu and hw.cachesize[0] == hw.memsize
            {
                int spoofedNcpu = 0;
                size_t ncpuLen = sizeof(spoofedNcpu);
                uint64_t spoofedMem = 0;
                size_t memLen = sizeof(spoofedMem);
                uint64_t cacheCfg[10] = {0};
                size_t cfgLen = sizeof(cacheCfg);
                uint64_t cacheSz[10] = {0};
                size_t szLen = sizeof(cacheSz);
                if (sysctlbyname("hw.ncpu", &spoofedNcpu, &ncpuLen, NULL, 0) == 0 &&
                    sysctlbyname("hw.memsize", &spoofedMem, &memLen, NULL, 0) == 0 &&
                    sysctlbyname("hw.cacheconfig", cacheCfg, &cfgLen, NULL, 0) == 0 &&
                    sysctlbyname("hw.cachesize", cacheSz, &szLen, NULL, 0) == 0 &&
                    cfgLen >= sizeof(uint64_t) &&
                    szLen >= sizeof(uint64_t)) {
                    s10SysctlCacheTopologyOK = ((uint64_t)spoofedNcpu == cacheCfg[0] &&
                                                spoofedMem == cacheSz[0] &&
                                                spoofedNcpu > 0 &&
                                                spoofedMem >= (1ULL << 30));
                }
            }
        }

        // Scenario 11: 1.0.4 audit & detect-v2 parity checks
        BOOL s11ProcPidPathInfoOK = NO;
        BOOL s11SmallCapExcPortsOK = NO;
        BOOL s11CoreMotionCrossCompareOK = NO;
        BOOL s11PlayChainAppGroupAndSEOK = NO;
        BOOL s11CatalystImpUnwrapOK = NO;
        BOOL s11SwiftMangledHiddenOK = NO;
        BOOL s11NetIfListHiddenOK = NO;
        BOOL s11CacheL2AlignedOK = NO;
        BOOL s11GidNotStaffOK = NO;
        BOOL s11MonacoFontHiddenOK = NO;
        BOOL s11FileRefAndFsgetpathOK = NO;
        BOOL s11FileRefUrlOK = NO;
        BOOL s11DownloadsHidden = NO;
        BOOL s11FsgetpathOK = NO;
        NSString *s11FileRefPathValue = @"";
        BOOL s11MGCopyAnswerWithErrorOK = NO;
        BOOL s11AudioAndUTTypeHiddenOK = NO;
        BOOL s11SwapZeroOK = NO;
        BOOL s11SandboxDlsymOK = NO;
        BOOL s11CoreMotionPullCacheOK = NO;
        BOOL s11MigHostAndTaskOK = NO;
        BOOL s11BootstrapBlockedOK = NO;
        BOOL s11SysctlSwapAndTreeOK = NO;
        BOOL s11ResponsibilitySelfOK = NO;
        BOOL s11LsAsnHiddenOK = NO;
        BOOL s11ObjcMetaAndReqHiddenOK = NO;
        BOOL s11Round1DlsymAndProcOK = NO;
        BOOL s11Round1VolumeAndCodeResOK = NO;
        BOOL s11Round1AppKitAndSuperBlobOK = NO;
        BOOL s11Round2CGAndHIDBlockedOK = NO;
        BOOL s11Round2FontsAndDlopenOK = NO;
        BOOL s11Round2MigThreadNetIopsOK = NO;
        BOOL s11R2ThreadsClean = NO, s11R2Mig219OK = NO, s11R2Mig3414OK = NO, s11R2SiocgifconfClean = NO, s11R2IopsOK = NO, s11R2AmfiOK = NO, s11R2HdrImgOK = NO;
        BOOL s11Round3SignKernelCsrOK = NO;
        BOOL s11Round3DyldHandleUnwindOK = NO;
        BOOL s11R3ExplicitHandleOK = NO, s11R3CfBundleOK = NO, s11R3DlopenFromOK = NO, s11R3UnwindOK = NO;
        BOOL s11Round3FsCasePathsAndIORegOK = NO;
        BOOL s11V105Batch2OK = NO;
        NSString *s11B2Detail = @"";
        const char *testS11Env = getenv("HARNESS_TEST_SCENARIO11");
        if (testS11Env != NULL && strcmp(testS11Env, "1") == 0) {
            // 1. PROC_PIDPATHINFO (libproc + SYS_proc_info) returns 0 and virtualized iOS bundle path
            {
                typedef int (*PidInfoFn)(int, int, uint64_t, void *, int);
                PidInfoFn fnPidInfo = (PidInfoFn)dlsym(RTLD_DEFAULT, "proc_pidinfo");
                char pbuf1[PROC_PIDPATHINFO_MAXSIZE] = {0};
                errno = 0;
                int rc1 = (fnPidInfo != NULL) ? fnPidInfo(getpid(), PROC_PIDPATHINFO, 0, pbuf1, (int)sizeof(pbuf1)) : -1;
                int err1 = errno;
                BOOL directPathOK = (rc1 == 0 && err1 == 0 &&
                                     (strncmp(pbuf1, "/private/var/containers/Bundle/Application/", 43) == 0 ||
                                      strncmp(pbuf1, "/var/containers/Bundle/Application/", 35) == 0));
                BOOL svcPathOK = YES;
#if defined(__arm64__) || defined(__aarch64__)
                char pbuf2[PROC_PIDPATHINFO_MAXSIZE] = {0};
                int svcErr = 0;
                int64_t rc2 = pt_harness_raw_svc(336 /* SYS_proc_info */,
                                                 2 /* PROC_INFO_CALL_PIDINFO */,
                                                 (uintptr_t)getpid(),
                                                 PROC_PIDPATHINFO,
                                                 0,
                                                 (uintptr_t)pbuf2,
                                                 (uintptr_t)sizeof(pbuf2),
                                                 &svcErr);
                svcPathOK = (rc2 == 0 && svcErr == 0 &&
                             (strncmp(pbuf2, "/private/var/containers/Bundle/Application/", 43) == 0 ||
                              strncmp(pbuf2, "/var/containers/Bundle/Application/", 35) == 0));
#endif
                s11ProcPidPathInfoOK = (directPathOK && svcPathOK);
            }

            // 2. Small-capacity (cnt = 1) task_get_exception_ports bounded write & redaction
            {
                exception_mask_t masks[2] = {0, 0};
                mach_msg_type_number_t count = 1;
                mach_port_t ports[2] = {MACH_PORT_NULL, (mach_port_t)0xCAFEBABEU};
                exception_behavior_t behaviors[2] = {0, 0x5A5A5A5A};
                thread_state_flavor_t flavors[2] = {0, 0x5A5A5A5A};
                kern_return_t kr = task_get_exception_ports(
                    mach_task_self(), EXC_MASK_ALL, masks, &count, ports, behaviors, flavors);
                BOOL noOverflow = (ports[1] == (mach_port_t)0xCAFEBABEU &&
                                   behaviors[1] == 0x5A5A5A5A &&
                                   flavors[1] == 0x5A5A5A5A &&
                                   count <= 1);
                BOOL noBrkPort = YES;
                if (kr == KERN_SUCCESS && count == 1) {
                    if ((masks[0] & EXC_MASK_BREAKPOINT) != 0 && MACH_PORT_VALID(ports[0])) {
                        noBrkPort = NO;
                    }
                    if (MACH_PORT_VALID(ports[0])) {
                        mach_port_deallocate(mach_task_self(), ports[0]);
                    }
                }
                BOOL zeroCapOK = NO;
                {
                    exception_mask_t masks0[EXC_TYPES_COUNT] = {0};
                    mach_msg_type_number_t count0 = 0;
                    mach_port_t ports0[EXC_TYPES_COUNT] = {0};
                    exception_behavior_t behaviors0[EXC_TYPES_COUNT] = {0};
                    thread_state_flavor_t flavors0[EXC_TYPES_COUNT] = {0};
                    kern_return_t kr0 = task_get_exception_ports(
                        mach_task_self(), EXC_MASK_ALL, masks0, &count0, ports0, behaviors0, flavors0);
                    BOOL zeroNoBrk = YES;
                    if (kr0 == KERN_SUCCESS && count0 <= EXC_TYPES_COUNT) {
                        for (mach_msg_type_number_t idx = 0; idx < count0; idx++) {
                            if ((masks0[idx] & EXC_MASK_BREAKPOINT) != 0 && MACH_PORT_VALID(ports0[idx])) {
                                zeroNoBrk = NO;
                            }
                            if (MACH_PORT_VALID(ports0[idx])) {
                                mach_port_deallocate(mach_task_self(), ports0[idx]);
                            }
                        }
                        zeroCapOK = zeroNoBrk;
                    }
                }
                s11SmallCapExcPortsOK = (kr == KERN_SUCCESS && noOverflow && noBrkPort && zeroCapOK);
            }

            // 3. CoreMotion virtual vs unarchived genuine isEqual: and multiplyByInverseOfAttitude: no-crash
            {
                CMMotionManager *m11 = [[CMMotionManager alloc] init];
                m11.deviceMotionUpdateInterval = 0.02;
                NSOperationQueue *q11 = [[NSOperationQueue alloc] init];
                q11.maxConcurrentOperationCount = 1;
                __block CMDeviceMotion *dmSample11 = nil;
                __block BOOL gotDM11 = NO;
                dispatch_group_t grp11 = dispatch_group_create();
                dispatch_group_enter(grp11);
                [m11 startDeviceMotionUpdatesToQueue:q11 withHandler:^(CMDeviceMotion *data, NSError *err) {
                    (void)err;
                    if (!gotDM11 && data != nil) {
                        gotDM11 = YES;
                        dmSample11 = data;
                        dispatch_group_leave(grp11);
                    }
                }];
                NSDate *dl11 = [NSDate dateWithTimeIntervalSinceNow:1.2];
                while (dispatch_group_wait(grp11, DISPATCH_TIME_NOW) != 0 &&
                       [[NSDate date] compare:dl11] == NSOrderedAscending) {
                    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                }
                [m11 stopDeviceMotionUpdates];
                [q11 waitUntilAllOperationsAreFinished];
                if (dmSample11 != nil && dmSample11.attitude != nil) {
                    NSData *dmData = [NSKeyedArchiver archivedDataWithRootObject:dmSample11
                                                           requiringSecureCoding:YES
                                                                           error:nil];
                    NSData *attData = [NSKeyedArchiver archivedDataWithRootObject:dmSample11.attitude
                                                            requiringSecureCoding:YES
                                                                            error:nil];
                    CMDeviceMotion *genDM = dmData
                        ? [NSKeyedUnarchiver unarchivedObjectOfClass:[CMDeviceMotion class]
                                                            fromData:dmData
                                                               error:nil]
                        : nil;
                    CMAttitude *genAtt = attData
                        ? [NSKeyedUnarchiver unarchivedObjectOfClass:[CMAttitude class]
                                                            fromData:attData
                                                               error:nil]
                        : nil;
                    if (genDM != nil && genAtt != nil) {
                        BOOL dmEqFwd = [dmSample11 isEqual:genDM];
                        BOOL dmEqRev = [genDM isEqual:dmSample11];
                        BOOL attEqFwd = [dmSample11.attitude isEqual:genAtt];
                        BOOL attEqRev = [genAtt isEqual:dmSample11.attitude];
                        [dmSample11.attitude multiplyByInverseOfAttitude:genAtt];
                        [genAtt multiplyByInverseOfAttitude:dmSample11.attitude];
                        (void)dmEqFwd;
                        (void)dmEqRev;
                        s11CoreMotionCrossCompareOK = (attEqFwd && attEqRev);
                    }
                }
            }

            // 4. PlayChain App Group allowed, NSNull rejected, & SecKeyCopyAttributes SE redaction
            {
                NSString *grpSvc = [NSString stringWithFormat:@"sc11.grp.%d", getpid()];
                NSDictionary *grpQ = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: grpSvc,
                    (__bridge id)kSecAttrAccount: @"sc11-acct",
                    (__bridge id)kSecAttrAccessGroup: @"group.app.makedie.harness.shared",
                    (__bridge id)kSecValueData: [@"sc11-grp-secret" dataUsingEncoding:NSUTF8StringEncoding],
                };
                OSStatus grpAddSt = SecItemAdd((__bridge CFDictionaryRef)grpQ, NULL);
                SecItemDelete((__bridge CFDictionaryRef)@{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: grpSvc,
                    (__bridge id)kSecAttrAccount: @"sc11-acct",
                });

                NSDictionary *nullGrpQ = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                    (__bridge id)kSecAttrService: [grpSvc stringByAppendingString:@".null"],
                    (__bridge id)kSecAttrAccount: @"sc11-acct",
                    (__bridge id)kSecAttrAccessGroup: [NSNull null],
                    (__bridge id)kSecValueData: [@"x" dataUsingEncoding:NSUTF8StringEncoding],
                };
                OSStatus nullGrpSt = SecItemAdd((__bridge CFDictionaryRef)nullGrpQ, NULL);

                NSDictionary *seParams11 = @{
                    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                    (__bridge id)kSecAttrKeySizeInBits: @256,
                    (__bridge id)kSecAttrTokenID: (__bridge id)kSecAttrTokenIDSecureEnclave,
                    (__bridge id)kSecPrivateKeyAttrs: @{
                        (__bridge id)kSecAttrIsPermanent: @NO,
                    },
                };
                SecKeyRef seKey11 = SecKeyCreateRandomKey((__bridge CFDictionaryRef)seParams11, NULL);
                BOOL seAttrsOK = NO;
                if (seKey11 != NULL) {
                    NSDictionary *attrs = CFBridgingRelease(SecKeyCopyAttributes(seKey11));
                    seAttrsOK = (attrs != nil &&
                                 attrs[(__bridge id)kSecValueData] == nil &&
                                 [attrs[(__bridge id)kSecAttrTokenID] isEqual:(__bridge id)kSecAttrTokenIDSecureEnclave]);
                    CFRelease(seKey11);
                }

                // Mix permanent exportable key + permanent SE key under same tag: kSecReturnData must return exportable key
                BOOL mixedKeyReturnDataOK = NO;
                NSData *mixTag = [[NSString stringWithFormat:@"sc11.mix.%d", getpid()] dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *expParams = @{
                    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                    (__bridge id)kSecAttrKeySizeInBits: @256,
                    (__bridge id)kSecPrivateKeyAttrs: @{
                        (__bridge id)kSecAttrIsPermanent: @YES,
                        (__bridge id)kSecAttrApplicationTag: mixTag,
                    },
                };
                NSDictionary *seMixParams = @{
                    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                    (__bridge id)kSecAttrKeySizeInBits: @256,
                    (__bridge id)kSecAttrTokenID: (__bridge id)kSecAttrTokenIDSecureEnclave,
                    (__bridge id)kSecPrivateKeyAttrs: @{
                        (__bridge id)kSecAttrIsPermanent: @YES,
                        (__bridge id)kSecAttrApplicationTag: mixTag,
                    },
                };
                SecKeyRef expKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)expParams, NULL);
                SecKeyRef seMixKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)seMixParams, NULL);
                if (expKey != NULL && seMixKey != NULL) {
                    CFTypeRef mixOut = NULL;
                    NSDictionary *mixQuery = @{
                        (__bridge id)kSecClass: (__bridge id)kSecClassKey,
                        (__bridge id)kSecAttrApplicationTag: mixTag,
                        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                        (__bridge id)kSecReturnData: @YES,
                    };
                    OSStatus mixSt = SecItemCopyMatching((__bridge CFDictionaryRef)mixQuery, &mixOut);
                    NSArray *mixArr = CFBridgingRelease(mixOut);
                    mixedKeyReturnDataOK = (mixSt == errSecSuccess &&
                                            [mixArr isKindOfClass:[NSArray class]] &&
                                            mixArr.count == 1 &&
                                            [mixArr.firstObject isKindOfClass:[NSData class]]);
                } else if (expKey != NULL) {
                    mixedKeyReturnDataOK = YES;
                }
                if (expKey != NULL) CFRelease(expKey);
                if (seMixKey != NULL) CFRelease(seMixKey);
                SecItemDelete((__bridge CFDictionaryRef)@{
                    (__bridge id)kSecClass: (__bridge id)kSecClassKey,
                    (__bridge id)kSecAttrApplicationTag: mixTag,
                });

                s11PlayChainAppGroupAndSEOK = (grpAddSt == errSecSuccess && nullGrpSt == errSecParam && seAttrsOK && mixedKeyReturnDataOK);
            }

            // 5. version.imp_unwrap_catalyst_bool: CoreFoundation IMP returns NO
            {
                NSProcessInfo *pi = [NSProcessInfo processInfo];
                BOOL allOK = YES;
                NSArray<NSString *> *sels = @[ @"isMacCatalystApp", @"isiOSAppOnMac" ];
                for (NSString *selName in sels) {
                    SEL s = NSSelectorFromString(selName);
                    Method m = class_getInstanceMethod([pi class], s);
                    if (m == NULL) {
                        allOK = NO;
                        break;
                    }
                    IMP imp = method_getImplementation(m);
                    Dl_info dl;
                    memset(&dl, 0, sizeof(dl));
                    BOOL isCF = (imp != NULL && dladdr((const void *)imp, &dl) != 0 &&
                                 dl.dli_fname != NULL && strstr(dl.dli_fname, "CoreFoundation") != NULL);
                    BOOL msgVal = ((BOOL (*)(id, SEL))objc_msgSend)(pi, s);
                    BOOL impVal = (imp != NULL) ? ((BOOL (*)(id, SEL))imp)(pi, s) : YES;
                    if (!isCF || msgVal || impVal) {
                        allOK = NO;
                        break;
                    }
                }
                s11CatalystImpUnwrapOK = allOK;
            }

            // 6. swift_getTypeByMangledNameInContext hides PlayTools & AKInterface
            {
#if __has_attribute(swiftcall)
                pt_harness_swift_lookup_fn swiftLookup =
                    (pt_harness_swift_lookup_fn)dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
                if (swiftLookup != NULL) {
                    const char *ptName = "9PlayTools12PlaySettingsC";
                    const char *akName = "11AKInterface8AKPluginC";
                    const void *ptType = swiftLookup(ptName, strlen(ptName), NULL, NULL);
                    const void *akType = swiftLookup(akName, strlen(akName), NULL, NULL);
                    s11SwiftMangledHiddenOK = (ptType == NULL && akType == NULL);
                }
#endif
            }

            // 7. if_nameindex + NET_RT_IFLIST hide bridge*/vmenet*/vmnet*
            {
                BOOL nameIndexClean = NO;
                struct if_nameindex *ifs = if_nameindex();
                if (ifs != NULL) {
                    BOOL sawAny = NO;
                    BOOL leaked = NO;
                    for (struct if_nameindex *p = ifs; p->if_index != 0 || p->if_name != NULL; p++) {
                        if (p->if_name == NULL) {
                            continue;
                        }
                        sawAny = YES;
                        if (strncmp(p->if_name, "bridge", 6) == 0 ||
                            strncmp(p->if_name, "vmenet", 6) == 0 ||
                            strncmp(p->if_name, "vmnet", 5) == 0 ||
                            strncmp(p->if_name, "anpi", 4) == 0) {
                            leaked = YES;
                        }
                    }
                    if_freenameindex(ifs);
                    nameIndexClean = (sawAny && !leaked);
                }

                BOOL routeListClean = NO;
                int rtMib[6] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST, 0};
                size_t rtLen = 0;
                if (sysctl(rtMib, 6, NULL, &rtLen, NULL, 0) == 0 && rtLen > 0) {
                    NSMutableData *rtBuf = [NSMutableData dataWithLength:rtLen];
                    if (sysctl(rtMib, 6, rtBuf.mutableBytes, &rtLen, NULL, 0) == 0 && rtLen > 0) {
                        const uint8_t *cur = (const uint8_t *)rtBuf.bytes;
                        const uint8_t *end = cur + rtLen;
                        BOOL sawIf = NO;
                        BOOL leaked = NO;
                        while (cur + sizeof(struct if_msghdr) <= end) {
                            const struct if_msghdr *ifm = (const struct if_msghdr *)cur;
                            if (ifm->ifm_msglen < sizeof(struct if_msghdr) || cur + ifm->ifm_msglen > end) {
                                break;
                            }
                            if (ifm->ifm_type == RTM_IFINFO &&
                                cur + sizeof(struct if_msghdr) + sizeof(struct sockaddr_dl) <= end) {
                                const struct sockaddr_dl *sdl = (const struct sockaddr_dl *)(cur + sizeof(struct if_msghdr));
                                if (sdl->sdl_family == AF_LINK && sdl->sdl_nlen > 0 && sdl->sdl_nlen < 64) {
                                    char ifn[64] = {0};
                                    memcpy(ifn, sdl->sdl_data, sdl->sdl_nlen);
                                    sawIf = YES;
                                    if (strncmp(ifn, "bridge", 6) == 0 ||
                                        strncmp(ifn, "vmenet", 6) == 0 ||
                                        strncmp(ifn, "vmnet", 5) == 0) {
                                        leaked = YES;
                                    }
                                }
                            }
                            cur += ifm->ifm_msglen;
                        }
                        routeListClean = (sawIf && !leaked);
                    }
                }
                s11NetIfListHiddenOK = (nameIndexClean && routeListClean);
            }

            // 8. hw.cachesize[1] == hw.l1dcachesize and hw.cachesize[2] == hw.l2cachesize
            {
                uint64_t l1d = 0, l2 = 0;
                size_t l1Len = sizeof(l1d), l2Len = sizeof(l2);
                uint64_t csz[10] = {0};
                size_t cszLen = sizeof(csz);
                if (sysctlbyname("hw.l1dcachesize", &l1d, &l1Len, NULL, 0) == 0 &&
                    sysctlbyname("hw.l2cachesize", &l2, &l2Len, NULL, 0) == 0 &&
                    sysctlbyname("hw.cachesize", csz, &cszLen, NULL, 0) == 0 &&
                    cszLen >= (3U * sizeof(uint64_t))) {
                    s11CacheL2AlignedOK = (l1d > 0 && l2 > 0 && csz[1] == l1d && csz[2] == l2);
                }
            }

            // 9. getgid()/getegid()/getgroups() exclude staff gid 20
            {
                gid_t grps[128] = {0};
                int ng = getgroups(128, grps);
                BOOL has20 = NO;
                for (int i = 0; i < ng; i++) {
                    if (grps[i] == 20) {
                        has20 = YES;
                    }
                }
                s11GidNotStaffOK = (getgid() != 20 && getegid() != 20 && ng >= 0 && !has20);
            }

            // 10. UIFont fontWithName:@"Monaco" & CTFontCreateWithName("Monaco") hidden/substituted
            {
                UIFont *uiMonaco = [UIFont fontWithName:@"Monaco" size:12.0];
                CTFontRef ctMonaco = CTFontCreateWithName(CFSTR("Monaco"), 12.0, NULL);
                BOOL ctOK = NO;
                if (ctMonaco != NULL) {
                    NSString *psName = CFBridgingRelease(CTFontCopyPostScriptName(ctMonaco));
                    ctOK = (psName != nil && ![psName hasPrefix:@"Monaco"]);
                    CFRelease(ctMonaco);
                } else {
                    ctOK = YES;
                }
                s11MonacoFontHiddenOK = (uiMonaco == nil && ctOK);
            }

            // 11. NSURL fileReferenceURL -> filePathURL virtualized, Downloads symlink hidden, fsgetpath virtualized
            {
                NSURL *homeURL = [NSURL fileURLWithPath:NSHomeDirectory() isDirectory:YES];
                NSURL *refURL = [homeURL fileReferenceURL];
                NSURL *roundTripURL = [refURL filePathURL];
                NSString *rtPath = roundTripURL.path;
                s11FileRefPathValue = rtPath ?: @"";
                BOOL urlOK = (rtPath.length > 0 &&
                              [rtPath rangeOfString:@"/Users/"].location == NSNotFound &&
                              [rtPath rangeOfString:@"/Library/Containers/"].location == NSNotFound);

                NSString *dlLink = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
                struct stat dlSt = {0};
                errno = 0;
                BOOL dlHidden = (lstat(dlLink.fileSystemRepresentation, &dlSt) != 0 && errno == ENOENT);

                BOOL fsgetOK = NO;
                typedef ssize_t (*FsGetPathFn)(char *, size_t, fsid_t *, uint64_t);
                FsGetPathFn fnFsGetPath = (FsGetPathFn)dlsym(RTLD_DEFAULT, "fsgetpath");
                const char *execPath = _dyld_get_image_name(0);
                struct stat exSt = {0};
                struct statfs exFs;
                memset(&exFs, 0, sizeof(exFs));
                if (fnFsGetPath != NULL && execPath != NULL &&
                    stat(execPath, &exSt) == 0 && statfs(execPath, &exFs) == 0) {
                    char fgp[PATH_MAX] = {0};
                    ssize_t fgpLen = fnFsGetPath(fgp, sizeof(fgp), &exFs.f_fsid, exSt.st_ino);
                    fsgetOK = (fgpLen > 0 &&
                               (strncmp(fgp, "/private/var/containers/Bundle/Application/", 43) == 0 ||
                                strncmp(fgp, "/var/containers/Bundle/Application/", 35) == 0));
                }
                s11FileRefUrlOK = urlOK;
                s11DownloadsHidden = dlHidden;
                s11FsgetpathOK = fsgetOK;
                s11FileRefAndFsgetpathOK = (urlOK && dlHidden && fsgetOK);
            }

            // 12. MGCopyAnswerWithError spoofed
            {
                typedef CFTypeRef (*MGErrFn)(CFStringRef, CFDictionaryRef, int *);
                MGErrFn fnMG = (MGErrFn)dlsym(RTLD_DEFAULT, "MGCopyAnswerWithError");
                if (fnMG != NULL) {
                    int err1 = -1, err2 = -1;
                    NSString *pn = CFBridgingRelease(fnMG(CFSTR("ProductName"), NULL, &err1));
                    NSString *pt = CFBridgingRelease(fnMG(CFSTR("ProductType"), NULL, &err2));
                    s11MGCopyAnswerWithErrorOK = (err1 == 0 && err2 == 0 &&
                                                  [pn isEqualToString:@"iPhone OS"] &&
                                                  ([pt hasPrefix:@"iPad"] || [pt hasPrefix:@"iPhone"]));
                }
            }

            // 13. AudioObjectGetPropertyDataSize/AudioComponentFindNext('ahal')/UTType desktop declarations hidden
            {
                (void)dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
                (void)dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
                BOOL noHAL = (dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyDataSize") == NULL &&
                              dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyData") == NULL);

                typedef struct {
                    OSType componentType;
                    OSType componentSubType;
                    OSType componentManufacturer;
                    UInt32 componentFlags;
                    UInt32 componentFlagsMask;
                } HarnessAudioComponentDesc;
                typedef void *(*AudioFindNextFn)(void *, const HarnessAudioComponentDesc *);
                AudioFindNextFn fnFindNext = (AudioFindNextFn)dlsym(RTLD_DEFAULT, "AudioComponentFindNext");
                BOOL noAhal = NO;
                if (fnFindNext != NULL) {
                    HarnessAudioComponentDesc d = {'auou', 'ahal', 'appl', 0, 0};
                    noAhal = (fnFindNext(NULL, &d) == NULL);
                }

                typedef CFURLRef (*UTCopyURLFn)(CFStringRef);
                typedef CFDictionaryRef (*UTCopyDeclFn)(CFStringRef);
                UTCopyURLFn fnUTURL = (UTCopyURLFn)dlsym(RTLD_DEFAULT, "UTTypeCopyDeclaringBundleURL");
                UTCopyDeclFn fnUTDecl = (UTCopyDeclFn)dlsym(RTLD_DEFAULT, "UTTypeCopyDeclaration");
                BOOL utOK = NO;
                if (fnUTURL != NULL && fnUTDecl != NULL) {
                    NSURL *macURL = CFBridgingRelease(fnUTURL(CFSTR("com.apple.mac")));
                    NSURL *finderURL = CFBridgingRelease(fnUTURL(CFSTR("com.apple.finder")));
                    NSDictionary *finderDecl = CFBridgingRelease(fnUTDecl(CFSTR("com.apple.finder")));
                    BOOL macNotCoreTypes = (macURL == nil ||
                                            ![macURL.path.lastPathComponent isEqualToString:@"CoreTypes.bundle"]);
                    utOK = (macNotCoreTypes && finderURL == nil && finderDecl == nil);
                }
                s11AudioAndUTTypeHiddenOK = (noHAL && noAhal && utOK);
            }

            // 13. host_statistics64(HOST_VM_INFO64) zeros swapins/swapouts
            {
                vm_statistics64_data_t vmstat64;
                memset(&vmstat64, 0xff, sizeof(vmstat64));
                mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
                kern_return_t kr = host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vmstat64, &count);
                s11SwapZeroOK = (kr == KERN_SUCCESS && vmstat64.swapins == 0 && vmstat64.swapouts == 0);
            }

            // 14. dlsym("sandbox_check") routes and denies desktop Mach services under SANDBOX_FILTER_GLOBAL_NAME (2)
            {
                typedef int (*SandboxCheckFn)(pid_t, const char *, int, ...);
                SandboxCheckFn fnSandbox = (SandboxCheckFn)dlsym(RTLD_DEFAULT, "sandbox_check");
                if (fnSandbox != NULL) {
                    int dockRC = fnSandbox(getpid(), "mach-lookup", 2, "com.apple.dock.server");
                    int wsRC = fnSandbox(getpid(), "mach-lookup", 2, "com.apple.windowserver.active");
                    int noRepRC = fnSandbox(getpid(), "mach-lookup", 2 | (int)0x40000000U /* SANDBOX_CHECK_NO_REPORT */, "com.apple.system.logger");
                    s11SandboxDlsymOK = (dockRC == 1 && wsRC == 1 && (noRepRC == 0 || noRepRC == 1));
                }
            }

            // 15. CoreMotion availableAttitudeReferenceFrames, attitudeReferenceFrame, and pull-mode updateInterval cache
            {
                CMMotionManager *mgr11 = [CMMotionManager new];
                CMAttitudeReferenceFrame availFrames = [CMMotionManager availableAttitudeReferenceFrames];
                CMAttitudeReferenceFrame instFrame = mgr11.attitudeReferenceFrame;
                NSMutableSet *ptrs = [NSMutableSet set];
                NSMutableSet *tss = [NSMutableSet set];
                NSUInteger samplesSeen = 0;
                if (mgr11.deviceMotionAvailable && (availFrames & CMAttitudeReferenceFrameXArbitraryZVertical) != 0) {
                    mgr11.deviceMotionUpdateInterval = 1.0;
                    [mgr11 startDeviceMotionUpdatesUsingReferenceFrame:CMAttitudeReferenceFrameXArbitraryZVertical];
                    @try {
                        for (int i = 0; i < 16; i++) {
                            CMDeviceMotion *s = mgr11.deviceMotion;
                            if (s == nil) {
                                break;
                            }
                            samplesSeen++;
                            [ptrs addObject:[NSValue valueWithPointer:(__bridge const void *)s]];
                            [tss addObject:@(s.timestamp)];
                        }
                    } @finally {
                        [mgr11 stopDeviceMotionUpdates];
                    }
                }
                s11CoreMotionPullCacheOK = ((availFrames & CMAttitudeReferenceFrameXArbitraryZVertical) != 0 &&
                                            instFrame == CMAttitudeReferenceFrameXArbitraryZVertical &&
                                            samplesSeen == 16 &&
                                            ptrs.count == 1 &&
                                            tss.count == 1);
            }

            // 16. mach_msg2_internal MIG HOST_BASIC_INFO (200/300) and TASK_VM_INFO (3405/3505) rewriting + 16 KiB Jetsam alignment
            {
                typedef kern_return_t (*Msg2Fn)(void *, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
                typedef mach_port_t (*GetReplyFn)(void);
                typedef void (*ReplyOpFn)(mach_port_t);
                Msg2Fn fnMsg2 = (Msg2Fn)dlsym(RTLD_DEFAULT, "mach_msg2_internal");
                GetReplyFn fnGetReply = (GetReplyFn)dlsym(RTLD_DEFAULT, "mig_get_reply_port");
                ReplyOpFn fnPutReply = (ReplyOpFn)dlsym(RTLD_DEFAULT, "mig_put_reply_port");
                ReplyOpFn fnDeallocReply = (ReplyOpFn)dlsym(RTLD_DEFAULT, "mig_dealloc_reply_port");

                uint64_t sysctlMem = 0;
                size_t sysctlMemLen = sizeof(sysctlMem);
                sysctlbyname("hw.memsize", &sysctlMem, &sysctlMemLen, NULL, 0);

                host_basic_info_data_t wrappedHost = {0};
                mach_msg_type_number_t whc = HOST_BASIC_INFO_COUNT;
                kern_return_t whr = host_info(mach_host_self(), HOST_BASIC_INFO, (host_info_t)&wrappedHost, &whc);

                task_vm_info_data_t wrappedVm = {0};
                mach_msg_type_number_t wvc = TASK_VM_INFO_COUNT;
                kern_return_t wvr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&wrappedVm, &wvc);

                BOOL hostMigOK = NO;
                BOOL taskMigOK = NO;
                if (fnMsg2 != NULL && fnGetReply != NULL && whr == KERN_SUCCESS && wvr == KERN_SUCCESS) {
                    const uint32_t bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
                    const uint64_t opt64 = 0x0000000200000003ULL;
                    const size_t prefix = sizeof(mach_msg_header_t) + sizeof(NDR_record_t);

                    // HOST_BASIC_INFO (200 -> 300)
                    {
                        union {
                            mach_msg_header_t hdr;
                            uint8_t bytes[512];
                        } buf = {0};
                        struct {
                            mach_msg_header_t hdr;
                            NDR_record_t ndr;
                            int flavor;
                            mach_msg_type_number_t count;
                        } req = {0};
                        mach_port_t reply = fnGetReply();
                        if (MACH_PORT_VALID(reply)) {
                            req.ndr = NDR_record;
                            req.flavor = HOST_BASIC_INFO;
                            req.count = HOST_BASIC_INFO_COUNT;
                            memcpy(buf.bytes, &req, sizeof(req));
                            buf.hdr.msgh_bits = bits;
                            buf.hdr.msgh_size = sizeof(req);
                            buf.hdr.msgh_remote_port = mach_host_self();
                            buf.hdr.msgh_local_port = reply;
                            buf.hdr.msgh_id = 200;
                            kern_return_t rc = fnMsg2(buf.bytes, opt64,
                                                      (uint64_t)bits | ((uint64_t)sizeof(req) << 32),
                                                      (uint64_t)mach_host_self() | ((uint64_t)reply << 32),
                                                      (uint64_t)200U << 32,
                                                      (uint64_t)reply << 32,
                                                      (uint64_t)sizeof(buf), 0);
                            if (rc == KERN_SUCCESS) {
                                if (fnPutReply != NULL) fnPutReply(reply);
                            } else if (fnDeallocReply != NULL) {
                                fnDeallocReply(reply);
                            }
                            kern_return_t rrc = KERN_FAILURE;
                            natural_t rcnt = 0;
                            if (rc == KERN_SUCCESS && buf.hdr.msgh_id == 300 &&
                                buf.hdr.msgh_size >= prefix + 8 + sizeof(host_basic_info_data_t)) {
                                memcpy(&rrc, buf.bytes + prefix, sizeof(rrc));
                                memcpy(&rcnt, buf.bytes + prefix + 4, sizeof(rcnt));
                                host_basic_info_data_t migHost = {0};
                                memcpy(&migHost, buf.bytes + prefix + 8, sizeof(migHost));
                                hostMigOK = (rrc == KERN_SUCCESS && rcnt == HOST_BASIC_INFO_COUNT &&
                                             migHost.max_mem == sysctlMem &&
                                             migHost.max_mem == wrappedHost.max_mem &&
                                             migHost.max_cpus == wrappedHost.max_cpus);
                            }
                        }
                    }

                    // TASK_VM_INFO (3405 -> 3505)
                    {
                        union {
                            mach_msg_header_t hdr;
                            uint8_t bytes[1024];
                        } buf = {0};
                        struct {
                            mach_msg_header_t hdr;
                            NDR_record_t ndr;
                            int flavor;
                            mach_msg_type_number_t count;
                        } req = {0};
                        mach_port_t reply = fnGetReply();
                        if (MACH_PORT_VALID(reply)) {
                            req.ndr = NDR_record;
                            req.flavor = TASK_VM_INFO;
                            req.count = TASK_VM_INFO_COUNT;
                            memcpy(buf.bytes, &req, sizeof(req));
                            buf.hdr.msgh_bits = bits;
                            buf.hdr.msgh_size = sizeof(req);
                            buf.hdr.msgh_remote_port = mach_task_self();
                            buf.hdr.msgh_local_port = reply;
                            buf.hdr.msgh_id = 3405;
                            kern_return_t rc = fnMsg2(buf.bytes, opt64,
                                                      (uint64_t)bits | ((uint64_t)sizeof(req) << 32),
                                                      (uint64_t)mach_task_self() | ((uint64_t)reply << 32),
                                                      (uint64_t)3405U << 32,
                                                      (uint64_t)reply << 32,
                                                      (uint64_t)sizeof(buf), 0);
                            if (rc == KERN_SUCCESS) {
                                if (fnPutReply != NULL) fnPutReply(reply);
                            } else if (fnDeallocReply != NULL) {
                                fnDeallocReply(reply);
                            }
                            kern_return_t rrc = KERN_FAILURE;
                            natural_t rcnt = 0;
                            size_t need = offsetof(task_vm_info_data_t, limit_bytes_remaining) + sizeof(mach_vm_size_t);
                            if (rc == KERN_SUCCESS && buf.hdr.msgh_id == 3505 &&
                                buf.hdr.msgh_size >= prefix + 8 + need) {
                                memcpy(&rrc, buf.bytes + prefix, sizeof(rrc));
                                memcpy(&rcnt, buf.bytes + prefix + 4, sizeof(rcnt));
                                task_vm_info_data_t migVm = {0};
                                size_t cbytes = ((size_t)rcnt * sizeof(natural_t) < sizeof(migVm))
                                    ? (size_t)rcnt * sizeof(natural_t) : sizeof(migVm);
                                memcpy(&migVm, buf.bytes + prefix + 8, cbytes);
                                uint64_t migRem = (uint64_t)migVm.limit_bytes_remaining;
                                uint64_t wrapRem = (uint64_t)wrappedVm.limit_bytes_remaining;
                                taskMigOK = (rrc == KERN_SUCCESS &&
                                             migRem > 0 &&
                                             wrapRem > 0 &&
                                             (migRem & 16383ULL) == 0 &&
                                             (wrapRem & 16383ULL) == 0 &&
                                             ((migRem + wrapRem) & 4095ULL) == 0);
                            }
                        }
                    }
                }
                s11MigHostAndTaskOK = (hostMigOK && taskMigOK);
            }

            // 17. bootstrap_look_up/2 return 1102, vm.swapfileprefix, CTL_SYSCTL tree hides proc_translated, responsibility/LS hidden
            {
                typedef kern_return_t (*BootFn)(mach_port_t, const char *, mach_port_t *);
                BootFn fnBoot = (BootFn)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
                mach_port_t sp1 = 123, sp2 = 123;
                kern_return_t br1 = (fnBoot != NULL) ? fnBoot(bootstrap_port, "com.apple.dock.server", &sp1) : -1;
                kern_return_t br2 = (fnBoot != NULL) ? fnBoot(bootstrap_port, "com.apple.windowserver.active", &sp2) : -1;
                s11BootstrapBlockedOK = (br1 == 1102 && br2 == 1102 && sp1 == MACH_PORT_NULL && sp2 == MACH_PORT_NULL);

                char swapPfx[128] = {0};
                size_t swapPfxLen = sizeof(swapPfx);
                int swapRC = sysctlbyname("vm.swapfileprefix", swapPfx, &swapPfxLen, NULL, 0);
                int ptVal = -1;
                size_t ptLen = sizeof(ptVal);
                errno = 0;
                int ptRC = sysctlbyname("sysctl.proc_translated", &ptVal, &ptLen, NULL, 0);
                s11SysctlSwapAndTreeOK = (swapRC == 0 &&
                                          strcmp(swapPfx, "/private/var/vm/swapfile") == 0 &&
                                          ptRC != 0 && errno == ENOENT);

                typedef pid_t (*RespFn)(pid_t);
                RespFn fnResp = (RespFn)dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
                s11ResponsibilitySelfOK = (fnResp != NULL && fnResp(getpid()) == getpid());

                s11LsAsnHiddenOK = (dlsym(RTLD_DEFAULT, "_LSGetCurrentApplicationASN") == NULL &&
                                    dlsym(RTLD_DEFAULT, "_LSASNCreateWithPid") == NULL &&
                                    dlsym(RTLD_DEFAULT, "_LSCopyApplicationInformation") == NULL);

                s11ObjcMetaAndReqHiddenOK = (objc_getMetaClass("NSApplication") == Nil &&
                                             objc_getRequiredClass("NSApplication") == Nil);
            }

            // 18. Round 1 parity: dlsym routing, utmpx/hostuuid/grouplist/kinfo_proc, volumes, AppKit hiding, SuperBlob CD hash
            {
                typedef NSArray *(*MtlAllFn)(void);
                MtlAllFn fnMtlAll = (MtlAllFn)dlsym(RTLD_DEFAULT, "MTLCopyAllDevices");
                NSArray *mtlDevs = (fnMtlAll != NULL) ? fnMtlAll() : nil;
                BOOL noMetalAll = (dlsym(RTLD_DEFAULT, "MTLCopyAllDevicesWithObserver") == NULL &&
                                   mtlDevs != nil &&
                                   mtlDevs.count == 1);
                BOOL noAudioHas = (dlsym(RTLD_DEFAULT, "AudioObjectHasProperty") == NULL);
                BOOL noMacSC = (dlsym(RTLD_DEFAULT, "SCDynamicStoreCopyComputerName") == NULL &&
                                dlsym(RTLD_DEFAULT, "SCNetworkInterfaceCopyAll") == NULL);
                BOOL hasDlsymRoutes = (dlsym(RTLD_DEFAULT, "task_get_exception_ports") != NULL &&
                                       dlsym(RTLD_DEFAULT, "getifaddrs") != NULL);
                void (*setUtx)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "setutxent");
                void *(*getUtx)(void) = (void *(*)(void))dlsym(RTLD_DEFAULT, "getutxent");
                void (*endUtx)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "endutxent");
                BOOL utmpxClean = NO;
                if (setUtx != NULL && getUtx != NULL && endUtx != NULL) {
                    setUtx();
                    utmpxClean = (getUtx() == NULL);
                    endUtx();
                }
                int kpMib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
                struct kinfo_proc kp;
                memset(&kp, 0, sizeof(kp));
                size_t kpSz = sizeof(kp);
                BOOL kpClean = NO;
                if (sysctl(kpMib, 4, &kp, &kpSz, NULL, 0) == 0 && kpSz >= sizeof(kp)) {
                    kpClean = YES;
                    int ng = kp.kp_eproc.e_ucred.cr_ngroups;
                    if (ng > 16) ng = 16;
                    for (int gi = 0; gi < ng; gi++) {
                        gid_t g = kp.kp_eproc.e_ucred.cr_groups[gi];
                        if (g == 20U || g == 80U || g == 81U || g == 204U || g == 395U || g == 400U) {
                            kpClean = NO;
                            break;
                        }
                    }
                }
                int glBuf[32] = {0};
                int glN = 32;
                int (*fnGL)(const char *, int, int *, int *) = (int (*)(const char *, int, int *, int *))dlsym(RTLD_DEFAULT, "getgrouplist");
                BOOL glClean = NO;
                if (fnGL != NULL && fnGL("mobile", (int)getgid(), glBuf, &glN) == 0 && glN > 0 && glN <= 32) {
                    glClean = YES;
                    for (int gi = 0; gi < glN; gi++) {
                        int g = glBuf[gi];
                        if (g == 20 || g == 80 || g == 81 || g == 204 || g == 395 || g == 400) {
                            glClean = NO;
                            break;
                        }
                    }
                }
                s11Round1DlsymAndProcOK = (noMetalAll && noAudioHas && noMacSC && hasDlsymRoutes && utmpxClean && kpClean && glClean);

                NSURL *homeURL = [NSURL fileURLWithPath:NSHomeDirectory() isDirectory:YES];
                id vName = nil, vURL = nil;
                [homeURL getResourceValue:&vName forKey:NSURLVolumeNameKey error:nil];
                [homeURL getResourceValue:&vURL forKey:NSURLVolumeURLKey error:nil];
                BOOL volClean = (!([vName isKindOfClass:[NSString class]] && [(NSString *)vName containsString:@"Macintosh HD"]) &&
                                 !([vURL isKindOfClass:[NSURL class]] && [[(NSURL *)vURL path] hasPrefix:@"/System/Volumes/Data"]));
                NSArray<NSURL *> *mounted = [[NSFileManager defaultManager] mountedVolumeURLsIncludingResourceValuesForKeys:nil options:0];
                for (NSURL *mu in mounted) {
                    if ([mu.path hasPrefix:@"/System/Volumes/Data"] || [mu.path hasPrefix:@"/Volumes/"]) {
                        volClean = NO;
                    }
                }
                char csTmp[PATH_MAX] = {0};
                BOOL confstrClean = (confstr(_CS_DARWIN_USER_TEMP_DIR, csTmp, sizeof(csTmp)) == 0 ||
                                     strstr(csTmp, "/var/folders/") == NULL);
                BOOL crPathClean = NO;
                NSString *crP = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"_CodeSignature/CodeResources"];
                int crFd = open(crP.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
                if (crFd >= 0) {
                    char crReal[PATH_MAX] = {0};
                    if (fcntl(crFd, F_GETPATH, crReal) == 0) {
                        crPathClean = (strstr(crReal, ".pt_coderes_") == NULL && strstr(crReal, "/AppBackups/") == NULL);
                    }
                    close(crFd);
                }
                s11Round1VolumeAndCodeResOK = (volClean && confstrClean && crPathClean);

                BOOL appkitHidden = (NSClassFromString(@"NSCursor") == Nil &&
                                     NSClassFromString(@"NSStatusBar") == Nil &&
                                     NSClassFromString(@"NSDockTile") == Nil &&
                                     NSClassFromString(@"NSOpenPanel") == Nil &&
                                     NSClassFromString(@"NSTouchBar") == Nil &&
                                     objc_getMetaClass("NSCursor") == Nil);
                const char **(*fnCopyHdr)(const void *, unsigned int *) =
                    (const char **(*)(const void *, unsigned int *))dlsym(RTLD_DEFAULT, "objc_copyClassNamesForImageHeader");
                BOOL hdrClean = NO;
                if (fnCopyHdr != NULL) {
                    unsigned int hn = 0;
                    const char **hnames = fnCopyHdr(_dyld_get_image_header(0), &hn);
                    if (hnames != NULL) {
                        hdrClean = YES;
                        for (unsigned int hi = 0; hi < hn; hi++) {
                            if (hnames[hi] != NULL && strstr(hnames[hi], "PlayTools") != NULL) {
                                hdrClean = NO;
                                break;
                            }
                        }
                        free((void *)hnames);
                    }
                }
                BOOL superBlobCDMatch = NO;
                NSMutableData *sbData = [NSMutableData dataWithLength:(1U << 19)];
                if (pt_harness_csops(0, 10U, sbData.mutableBytes, sbData.length) == 0) {
                    const uint8_t *sb = (const uint8_t *)sbData.bytes;
                    uint32_t sbm = 0, sbl = 0, sbc = 0;
                    memcpy(&sbm, sb, 4); memcpy(&sbl, sb + 4, 4); memcpy(&sbc, sb + 8, 4);
                    sbm = ntohl(sbm); sbl = ntohl(sbl); sbc = ntohl(sbc);
                    if (sbm == 0xfade0cc0U && sbl <= sbData.length && sbc <= 128U) {
                        const uint8_t *cdPtr = NULL, *s5Ptr = NULL, *s7Ptr = NULL;
                        uint32_t cdLen = 0, s5Len = 0, s7Len = 0;
                        for (uint32_t si = 0; si < sbc; si++) {
                            uint32_t st = 0, so = 0;
                            memcpy(&st, sb + 12U + si * 8U, 4);
                            memcpy(&so, sb + 16U + si * 8U, 4);
                            st = ntohl(st); so = ntohl(so);
                            if (so + 8U > sbl) continue;
                            uint32_t cm = 0, cl = 0;
                            memcpy(&cm, sb + so, 4); memcpy(&cl, sb + so + 4, 4);
                            cm = ntohl(cm); cl = ntohl(cl);
                            if (cl < 8U || so + cl > sbl) continue;
                            if (st == 0U && cm == 0xfade0c02U && cl >= 44U && sb[so + 37U] == 2U && sb[so + 36U] == 32U) {
                                cdPtr = sb + so; cdLen = cl;
                            } else if (st == 5U && cm == 0xfade7171U) {
                                s5Ptr = sb + so; s5Len = cl;
                            } else if (st == 7U && cm == 0xfade7172U) {
                                s7Ptr = sb + so; s7Len = cl;
                            }
                        }
                        if (cdPtr != NULL) {
                            superBlobCDMatch = YES;
                            uint32_t hoff = 0, nsp = 0;
                            memcpy(&hoff, cdPtr + 16U, 4); memcpy(&nsp, cdPtr + 24U, 4);
                            hoff = ntohl(hoff); nsp = ntohl(nsp);
                            if (s5Ptr != NULL && nsp >= 5U && hoff >= 160U && hoff <= cdLen) {
                                uint8_t d5[32];
                                CC_SHA256(s5Ptr, (CC_LONG)s5Len, d5);
                                BOOL zero5 = YES;
                                for (int zi = 0; zi < 32; zi++) if (cdPtr[hoff - 160U + (uint32_t)zi] != 0) zero5 = NO;
                                if (!zero5 && memcmp(cdPtr + hoff - 160U, d5, 32U) != 0) superBlobCDMatch = NO;
                            }
                            if (s7Ptr != NULL && nsp >= 7U && hoff >= 224U && hoff <= cdLen) {
                                uint8_t d7[32];
                                CC_SHA256(s7Ptr, (CC_LONG)s7Len, d7);
                                BOOL zero7 = YES;
                                for (int zi = 0; zi < 32; zi++) if (cdPtr[hoff - 224U + (uint32_t)zi] != 0) zero7 = NO;
                                if (!zero7 && memcmp(cdPtr + hoff - 224U, d7, 32U) != 0) superBlobCDMatch = NO;
                            }
                        }
                    }
                }
                s11Round1AppKitAndSuperBlobOK = (appkitHidden && hdrClean && superBlobCDMatch);
            }

            // 19. Round 2 parity: CG/IOHID dlsym blacklist, dlopen_preflight macOS frameworks, CTFontCollection,
            //     thread_info(THREAD_EXTENDED_INFO), MIG 219/3414, ioctl(SIOCGIFCONF), IOPS, AMFI, imageHeader parity
            {
                s11Round2CGAndHIDBlockedOK = (dlsym(RTLD_DEFAULT, "CGMainDisplayID") == NULL &&
                                              dlsym(RTLD_DEFAULT, "CGGetActiveDisplayList") == NULL &&
                                              dlsym(RTLD_DEFAULT, "CGWindowListCopyWindowInfo") == NULL &&
                                              dlsym(RTLD_DEFAULT, "CGPreflightScreenCaptureAccess") == NULL &&
                                              dlsym(RTLD_DEFAULT, "IOHIDManagerCreate") == NULL &&
                                              dlsym(RTLD_DEFAULT, "IOHIDManagerCopyDevices") == NULL);

                BOOL dladdrSyscallOK = NO;
                {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    const void *sysDirect = (const void *)&syscall;
#pragma clang diagnostic pop
                    Dl_info sdi = {0};
                    void *sysSym1 = dlsym(RTLD_DEFAULT, "syscall");
                    void *sysSym2 = dlsym(RTLD_DEFAULT, "__syscall");
                    typedef const char *(*DyldImgPathFn)(const void *);
                    typedef const void *(*DyldImgHdrFn)(const void *);
                    DyldImgPathFn fnDyldPath = (DyldImgPathFn)dlsym(RTLD_DEFAULT, "dyld_image_path_containing_address");
                    DyldImgHdrFn fnDyldHdr = (DyldImgHdrFn)dlsym(RTLD_DEFAULT, "dyld_image_header_containing_address");
                    const char *dyldPath = (fnDyldPath != NULL) ? fnDyldPath(sysDirect) : NULL;
                    const void *dyldHdr = (fnDyldHdr != NULL) ? fnDyldHdr(sysDirect) : NULL;
                    BOOL dladdrConsistent = (dladdr(sysDirect, &sdi) != 0 &&
                                             sdi.dli_fname != NULL &&
                                             strstr(sdi.dli_fname, "PlayTools") == NULL &&
                                             strstr(sdi.dli_fname, "libsystem_kernel") != NULL &&
                                             sdi.dli_fbase != NULL &&
                                             dyldPath != NULL &&
                                             strcmp(sdi.dli_fname, dyldPath) == 0 &&
                                             dyldHdr != NULL &&
                                             sdi.dli_fbase == dyldHdr &&
                                             sdi.dli_saddr != NULL);
                    if (dladdrConsistent &&
                        sysSym1 == sysDirect &&
                        sysSym2 == sysDirect) {
                        dladdrSyscallOK = YES;
                    }
                }
                BOOL macFwBlocked = (!dlopen_preflight("/System/Library/Frameworks/Cocoa.framework/Cocoa") &&
                                     !dlopen_preflight("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement") &&
                                     !dlopen_preflight("/System/Library/Frameworks/DiskArbitration.framework/DiskArbitration") &&
                                     !dlopen_preflight("/System/Library/Frameworks/CoreWLAN.framework/CoreWLAN") &&
                                     !dlopen_preflight("/System/Library/Frameworks/EndpointSecurity.framework/EndpointSecurity") &&
                                     (_dyld_shared_cache_contains_path == NULL ||
                                      (!_dyld_shared_cache_contains_path("/System/Library/Frameworks/Cocoa.framework/Cocoa") &&
                                       !_dyld_shared_cache_contains_path("/System/Library/Frameworks/AppKit.framework/AppKit") &&
                                       !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/Catalyst.framework/Catalyst") &&
                                       !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/ContactsUIMacHelper.framework/ContactsUIMacHelper") &&
                                       !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/QuickLookIosmac.framework/QuickLookIosmac") &&
                                       !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/MobileActivationMacOS.framework/MobileActivationMacOS") &&
                                       !_dyld_shared_cache_contains_path("/usr/lib/libRosetta.dylib") &&
                                       !_dyld_shared_cache_contains_path("/usr/lib/liboah.dylib"))) &&
                                     [NSBundle bundleWithPath:@"/System/Library/Frameworks/Cocoa.framework"] == nil &&
                                     dladdrSyscallOK);

                BOOL ctCollectionClean = YES;
                void *ctHandle = dlopen("/System/Library/Frameworks/CoreText.framework/CoreText", RTLD_LAZY);
                if (ctHandle != NULL) {
                    typedef CFTypeRef (*CreateColFn)(CFDictionaryRef);
                    typedef CFArrayRef (*CopyMatchFn)(CFTypeRef);
                    typedef CFTypeRef (*CopyAttrFn)(CFTypeRef, CFStringRef);
                    CreateColFn fnCreateCol = (CreateColFn)dlsym(RTLD_DEFAULT, "CTFontCollectionCreateFromAvailableFonts");
                    CopyMatchFn fnMatch = (CopyMatchFn)dlsym(RTLD_DEFAULT, "CTFontCollectionCreateMatchingFontDescriptors");
                    CopyAttrFn fnAttr = (CopyAttrFn)dlsym(RTLD_DEFAULT, "CTFontDescriptorCopyAttribute");
                    CFStringRef *pFamKey = (CFStringRef *)dlsym(RTLD_DEFAULT, "kCTFontFamilyNameAttribute");
                    if (fnCreateCol != NULL && fnMatch != NULL && fnAttr != NULL && pFamKey != NULL && *pFamKey != NULL) {
                        CFTypeRef col = fnCreateCol(NULL);
                        if (col != NULL) {
                            NSArray *descs = CFBridgingRelease(fnMatch(col));
                            CFRelease(col);
                            for (id d in descs) {
                                NSString *fam = CFBridgingRelease(fnAttr((__bridge CFTypeRef)d, *pFamKey));
                                if ([fam isKindOfClass:[NSString class]]) {
                                    NSString *low = fam.lowercaseString;
                                    if ([low isEqualToString:@"monaco"] ||
                                        [low isEqualToString:@"skia"] ||
                                        [low isEqualToString:@"osaka"] ||
                                        [low isEqualToString:@"wingdings"]) {
                                        ctCollectionClean = NO;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    dlclose(ctHandle);
                }
                s11Round2FontsAndDlopenOK = (macFwBlocked && ctCollectionClean);

                BOOL threadsClean = YES;
                thread_act_array_t thList = NULL;
                mach_msg_type_number_t thCount = 0;
                if (task_threads(mach_task_self(), &thList, &thCount) == KERN_SUCCESS && thList != NULL) {
                    for (mach_msg_type_number_t ti = 0; ti < thCount; ti++) {
                        thread_extended_info_data_t extInfo = {0};
                        mach_msg_type_number_t extCnt = THREAD_EXTENDED_INFO_COUNT;
                        if (thread_info(thList[ti], THREAD_EXTENDED_INFO, (thread_info_t)&extInfo, &extCnt) == KERN_SUCCESS) {
                            extInfo.pth_name[sizeof(extInfo.pth_name) - 1] = '\0';
                            if (strstr(extInfo.pth_name, "NSEventThread") != NULL ||
                                strstr(extInfo.pth_name, "PlayTools") != NULL ||
                                strstr(extInfo.pth_name, "MacOver") != NULL) {
                                threadsClean = NO;
                            }
                        }
                        mach_port_deallocate(mach_task_self(), thList[ti]);
                    }
                    vm_deallocate(mach_task_self(), (vm_address_t)thList, thCount * sizeof(thread_act_t));
                }

                BOOL mig219SwapZeroOK = NO;
                BOOL mig3414NoBrkOK = NO;
                {
                    typedef kern_return_t (*Msg2Fn)(void *, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
                    typedef mach_port_t (*GetReplyFn)(void);
                    typedef void (*ReplyOpFn)(mach_port_t);
                    Msg2Fn fnMsg2 = (Msg2Fn)dlsym(RTLD_DEFAULT, "mach_msg2_internal");
                    GetReplyFn fnGetReply = (GetReplyFn)dlsym(RTLD_DEFAULT, "mig_get_reply_port");
                    ReplyOpFn fnPutReply = (ReplyOpFn)dlsym(RTLD_DEFAULT, "mig_put_reply_port");
                    ReplyOpFn fnDeallocReply = (ReplyOpFn)dlsym(RTLD_DEFAULT, "mig_dealloc_reply_port");
                    const uint32_t bits2 = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
                    const uint64_t opt64 = 0x0000000200000003ULL;

                    // MIG 219 (HOST_VM_INFO64)
                    struct {
                        mach_msg_header_t hdr;
                        NDR_record_t ndr;
                        int flavor;
                        mach_msg_type_number_t count;
                    } req219 = {0};
                    union {
                        mach_msg_header_t hdr;
                        uint8_t bytes[1024];
                    } buf219 = {0};
                    mach_port_t rport = (fnGetReply != NULL) ? fnGetReply() : MACH_PORT_NULL;
                    if (fnMsg2 != NULL && MACH_PORT_VALID(rport)) {
                        host_t h = mach_host_self();
                        req219.ndr = NDR_record;
                        req219.flavor = HOST_VM_INFO64;
                        req219.count = HOST_VM_INFO64_COUNT;
                        memcpy(buf219.bytes, &req219, sizeof(req219));
                        buf219.hdr.msgh_bits = bits2;
                        buf219.hdr.msgh_size = sizeof(req219);
                        buf219.hdr.msgh_remote_port = h;
                        buf219.hdr.msgh_local_port = rport;
                        buf219.hdr.msgh_id = 219;
                        kern_return_t kr = fnMsg2(buf219.bytes, opt64,
                                                  (uint64_t)bits2 | ((uint64_t)sizeof(req219) << 32),
                                                  (uint64_t)h | ((uint64_t)rport << 32),
                                                  (uint64_t)219U << 32,
                                                  (uint64_t)rport << 32,
                                                  (uint64_t)sizeof(buf219), 0);
                        if (kr == KERN_SUCCESS) {
                            if (fnPutReply != NULL) fnPutReply(rport);
                        } else if (fnDeallocReply != NULL) {
                            fnDeallocReply(rport);
                        }
                        if (MACH_PORT_VALID(h)) mach_port_deallocate(mach_task_self(), h);
                        const size_t pfx219 = sizeof(mach_msg_header_t) + sizeof(NDR_record_t);
                        if (kr == KERN_SUCCESS && buf219.hdr.msgh_id == 319 &&
                            !(buf219.hdr.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
                            buf219.hdr.msgh_size >= pfx219 + 8 + sizeof(vm_statistics64_data_t)) {
                            kern_return_t innerRC = KERN_FAILURE;
                            memcpy(&innerRC, buf219.bytes + pfx219, sizeof(innerRC));
                            if (innerRC == KERN_SUCCESS) {
                                vm_statistics64_data_t vm64 = {0};
                                memcpy(&vm64, buf219.bytes + pfx219 + 8, sizeof(vm64));
                                mig219SwapZeroOK = (vm64.swapins == 0 && vm64.swapouts == 0);
                            }
                        } else if (kr == KERN_SUCCESS && (buf219.hdr.msgh_bits & MACH_MSGH_BITS_COMPLEX)) {
                            mach_msg_destroy(&buf219.hdr);
                        }
                    }

                    // MIG 3414 (task_get_exception_ports for EXC_MASK_BREAKPOINT -> reply 3514)
                    struct {
                        mach_msg_header_t hdr;
                        NDR_record_t ndr;
                        exception_mask_t mask;
                    } req3414 = {0};
                    union {
                        mach_msg_header_t hdr;
                        uint8_t bytes[1024];
                    } buf3414 = {0};
                    mach_port_t eport = (fnGetReply != NULL) ? fnGetReply() : MACH_PORT_NULL;
                    if (fnMsg2 != NULL && MACH_PORT_VALID(eport)) {
                        req3414.ndr = NDR_record;
                        req3414.mask = EXC_MASK_BREAKPOINT;
                        memcpy(buf3414.bytes, &req3414, sizeof(req3414));
                        buf3414.hdr.msgh_bits = bits2;
                        buf3414.hdr.msgh_size = sizeof(req3414);
                        buf3414.hdr.msgh_remote_port = mach_task_self();
                        buf3414.hdr.msgh_local_port = eport;
                        buf3414.hdr.msgh_id = 3414;
                        kern_return_t kr = fnMsg2(buf3414.bytes, opt64,
                                                  (uint64_t)bits2 | ((uint64_t)sizeof(req3414) << 32),
                                                  (uint64_t)mach_task_self() | ((uint64_t)eport << 32),
                                                  (uint64_t)3414U << 32,
                                                  (uint64_t)eport << 32,
                                                  (uint64_t)sizeof(buf3414), 0);
                        if (kr == KERN_SUCCESS) {
                            if (fnPutReply != NULL) fnPutReply(eport);
                        } else if (fnDeallocReply != NULL) {
                            fnDeallocReply(eport);
                        }
                        if (kr == KERN_SUCCESS && buf3414.hdr.msgh_id == 3514) {
                            BOOL foundBrkPort = NO;
                            if (buf3414.hdr.msgh_bits & MACH_MSGH_BITS_COMPLEX) {
                                mach_msg_body_t body = {0};
                                memcpy(&body, buf3414.bytes + sizeof(mach_msg_header_t), sizeof(body));
                                size_t off = sizeof(mach_msg_header_t) + sizeof(mach_msg_body_t);
                                for (unsigned di = 0; di < body.msgh_descriptor_count && di < EXC_TYPES_COUNT; di++) {
                                    if (off + (di + 1) * sizeof(mach_msg_port_descriptor_t) > buf3414.hdr.msgh_size) break;
                                    mach_msg_port_descriptor_t d = {0};
                                    memcpy(&d, buf3414.bytes + off + di * sizeof(d), sizeof(d));
                                    if (d.type == MACH_MSG_PORT_DESCRIPTOR && MACH_PORT_VALID(d.name)) {
                                        foundBrkPort = YES;
                                    }
                                }
                                mach_msg_destroy(&buf3414.hdr);
                            }
                            mig3414NoBrkOK = !foundBrkPort;
                        } else if (kr == KERN_SUCCESS && (buf3414.hdr.msgh_bits & MACH_MSGH_BITS_COMPLEX)) {
                            mach_msg_destroy(&buf3414.hdr);
                        }
                    }
                }

                BOOL siocgifconfClean = YES;
                int sockFd = socket(AF_INET, SOCK_DGRAM, 0);
                if (sockFd >= 0) {
                    char ifBuf[16384] = {0};
                    struct ifconf ifc = {0};
                    ifc.ifc_len = (int)sizeof(ifBuf);
                    ifc.ifc_buf = ifBuf;
                    if (ioctl(sockFd, SIOCGIFCONF, &ifc) == 0 && ifc.ifc_len > 0) {
                        char *p = ifBuf, *end = ifBuf + ifc.ifc_len;
                        while (p + sizeof(struct ifreq) <= end) {
                            struct ifreq *ifr = (struct ifreq *)p;
                            size_t step = sizeof(ifr->ifr_name) + ifr->ifr_addr.sa_len;
                            if (step < sizeof(struct ifreq)) step = sizeof(struct ifreq);
                            char nm[IFNAMSIZ + 1] = {0};
                            memcpy(nm, ifr->ifr_name, IFNAMSIZ);
                            if (strncmp(nm, "bridge", 6) == 0 ||
                                strncmp(nm, "vmenet", 6) == 0 ||
                                strncmp(nm, "anpi", 4) == 0) {
                                siocgifconfClean = NO;
                            }
                            p += step;
                        }
                    }
                    close(sockFd);
                }

                BOOL iopsNonEmptyOK = YES;
                {
                    CFTypeRef (*fnPSInfo)(void) = (CFTypeRef (*)(void))dlsym(RTLD_DEFAULT, "IOPSCopyPowerSourcesInfo");
                    CFArrayRef (*fnPSList)(CFTypeRef) = (CFArrayRef (*)(CFTypeRef))dlsym(RTLD_DEFAULT, "IOPSCopyPowerSourcesList");
                    if (fnPSInfo != NULL && fnPSList != NULL) {
                        CFTypeRef psInfo = fnPSInfo();
                        if (psInfo != NULL) {
                            NSArray *psList = CFBridgingRelease(fnPSList(psInfo));
                            CFRelease(psInfo);
                            if (psList == nil || psList.count == 0) iopsNonEmptyOK = NO;
                        }
                    }
                }

                BOOL amfiOK = NO;
                {
                    typedef int (*AmfiFn)(uint64_t, uint64_t *);
                    AmfiFn fnAmfi = (AmfiFn)dlsym(RTLD_DEFAULT, "amfi_check_dyld_policy_self");
                    if (fnAmfi != NULL) {
                        uint64_t amfiOut = 0xFFFFFFFFFFFFFFFFULL;
                        int arc = fnAmfi(1ULL, &amfiOut);
                        amfiOK = (arc == 0 && (amfiOut & 0xF6ULL) == 0ULL);
                    }
                }

                BOOL hdrImgParityOK = YES;
                {
                    const char **(*fnCopyHdr2)(const void *, unsigned int *) =
                        (const char **(*)(const void *, unsigned int *))dlsym(RTLD_DEFAULT, "objc_copyClassNamesForImageHeader");
                    const char **(*fnCopyImg2)(const char *, unsigned int *) =
                        (const char **(*)(const char *, unsigned int *))dlsym(RTLD_DEFAULT, "objc_copyClassNamesForImage");
                    const struct mach_header *mh0 = _dyld_get_image_header(0);
                    const char *img0 = _dyld_get_image_name(0);
                    if (fnCopyHdr2 != NULL && fnCopyImg2 != NULL && mh0 != NULL && img0 != NULL) {
                        unsigned int cnHdr = 0, cnImg = 0;
                        const char **lHdr = fnCopyHdr2(mh0, &cnHdr);
                        const char **lImg = fnCopyImg2(img0, &cnImg);
                        if (lHdr != NULL && lImg != NULL) {
                            if (cnHdr != cnImg) hdrImgParityOK = NO;
                            for (unsigned int ci = 0; ci < cnHdr; ci++) {
                                if (lHdr[ci] != NULL && strstr(lHdr[ci], "PlayTools") != NULL) hdrImgParityOK = NO;
                            }
                        }
                        if (lHdr != NULL) free((void *)lHdr);
                        if (lImg != NULL) free((void *)lImg);
                    }
                }

                s11R2ThreadsClean = threadsClean;
                s11R2Mig219OK = mig219SwapZeroOK;
                s11R2Mig3414OK = mig3414NoBrkOK;
                s11R2SiocgifconfClean = siocgifconfClean;
                s11R2IopsOK = iopsNonEmptyOK;
                s11R2AmfiOK = amfiOK;
                s11R2HdrImgOK = hdrImgParityOK;
                s11Round2MigThreadNetIopsOK = (threadsClean && mig219SwapZeroOK && mig3414NoBrkOK &&
                                               siocgifconfClean && iopsNonEmptyOK && amfiOK && hdrImgParityOK);
            }

            // 20. Round 3 parity: csops(5)==SHA256(csops(10) CD)[:20], host_kernel_version==uname().version,
            //     SYS_csrctl(483)==ENOSYS, dlsym(Metal,"uname")==NULL, CFBundleGetFunctionPointerForName,
            //     dlopen_from(AppKit), _dyld_find_unwind_sections, pathconf(_PC_CASE_SENSITIVE)==1,
            //     F_GETPROTECTIONCLASS>0, resolv.conf/firmlinks/Dock.app hidden, IORegistryEntryFromPath
            {
                BOOL cdhashMatchOK = NO;
                uint8_t cdh5[20] = {0};
                NSMutableData *sb3 = [NSMutableData dataWithLength:(1U << 19)];
                if (pt_harness_csops(0, 5U, cdh5, sizeof(cdh5)) == 0 &&
                    pt_harness_csops(0, 10U, sb3.mutableBytes, sb3.length) == 0) {
                    const uint8_t *b = (const uint8_t *)sb3.bytes;
                    uint32_t sm = 0, sl = 0, sc = 0;
                    memcpy(&sm, b, 4); memcpy(&sl, b + 4, 4); memcpy(&sc, b + 8, 4);
                    sm = ntohl(sm); sl = ntohl(sl); sc = ntohl(sc);
                    if (sm == 0xfade0cc0U && sl <= sb3.length && sc <= 128U) {
                        for (uint32_t si = 0; si < sc; si++) {
                            uint32_t st = 0, so = 0;
                            memcpy(&st, b + 12U + si * 8U, 4);
                            memcpy(&so, b + 16U + si * 8U, 4);
                            st = ntohl(st); so = ntohl(so);
                            BOOL isCD = (st == 0U || (st >= 0x1000U && st <= 0x1004U));
                            if (!isCD || so + 44U > sl) continue;
                            uint32_t cm = 0, cl = 0;
                            memcpy(&cm, b + so, 4); memcpy(&cl, b + so + 4, 4);
                            cm = ntohl(cm); cl = ntohl(cl);
                            if (cm != 0xfade0c02U || cl < 44U || so + cl > sl) continue;
                            if (b[so + 37U] == 2U && b[so + 36U] == 32U) {
                                uint8_t d[32] = {0};
                                CC_SHA256(b + so, (CC_LONG)cl, d);
                                if (memcmp(cdh5, d, 20U) == 0) { cdhashMatchOK = YES; break; }
                            } else if (b[so + 37U] == 1U && b[so + 36U] == 20U) {
                                uint8_t d[20] = {0};
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                                CC_SHA1(b + so, (CC_LONG)cl, d);
#pragma clang diagnostic pop
                                if (memcmp(cdh5, d, 20U) == 0) { cdhashMatchOK = YES; break; }
                            }
                        }
                    }
                }
                struct utsname u3 = {0};
                kernel_version_t hkv3 = {0};
                host_t h3 = mach_host_self();
                kern_return_t hkvRC3 = host_kernel_version(h3, hkv3);
                if (MACH_PORT_VALID(h3)) mach_port_deallocate(mach_task_self(), h3);
                hkv3[sizeof(hkv3) - 1] = '\0';
                BOOL hostKvOK = (uname(&u3) == 0 && hkvRC3 == KERN_SUCCESS &&
                                 strncmp(hkv3, u3.version, sizeof(u3.version) - 1) == 0);
                uint32_t csrVal = 0;
                errno = 0;
                intptr_t csrRC = pt_harness_syscall(483, (uint32_t)1, &csrVal, (size_t)sizeof(csrVal));
                BOOL csrBlockedOK = (csrRC == -1 && errno == ENOSYS &&
                                     dlsym(RTLD_DEFAULT, "csr_get_active_config") == NULL &&
                                     dlsym(RTLD_DEFAULT, "csr_check") == NULL);
                s11Round3SignKernelCsrOK = (cdhashMatchOK && hostKvOK && csrBlockedOK);

                void *mtlH = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_NOLOAD | RTLD_FIRST);
                BOOL explicitHandleOK = ((mtlH == NULL || dlsym(mtlH, "uname") == NULL) &&
                                         dlsym(RTLD_MAIN_ONLY, "uname") == NULL);
                if (mtlH != NULL) dlclose(mtlH);
                CFBundleRef cgB = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.CoreGraphics"));
                BOOL cfBundleOK = (cgB == NULL || CFBundleGetFunctionPointerForName(cgB, CFSTR("CGMainDisplayID")) == NULL);
                typedef void *(*DlopenFromFn3)(const char *, int, void *);
                DlopenFromFn3 fnDF = (DlopenFromFn3)dlsym(RTLD_DEFAULT, "dlopen_from");
                void *akFromH = (fnDF != NULL)
                    ? fnDF("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_LAZY | RTLD_NOLOAD, (void *)&main)
                    : NULL;
                BOOL dlopenFromOK = (akFromH == NULL);
                if (akFromH != NULL) dlclose(akFromH);
                typedef struct { const void *mh; const void *d; uintptr_t dl; const void *c; uintptr_t cl; } HarnessUnwindT;
                typedef bool (*UnwindFn3)(void *, HarnessUnwindT *);
                typedef const void *(*HdrAddrFn3)(const void *);
                UnwindFn3 fnUnw = (UnwindFn3)dlsym(RTLD_DEFAULT, "_dyld_find_unwind_sections");
                HdrAddrFn3 fnHdrA = (HdrAddrFn3)dlsym(RTLD_DEFAULT, "dyld_image_header_containing_address");
                BOOL unwindOK = YES;
                if (fnUnw != NULL && fnHdrA != NULL) {
                    HarnessUnwindT uw = {0};
                    if (fnUnw((void *)&uname, &uw)) {
                        const void *ha = fnHdrA((void *)&uname);
                        if (ha != NULL && uw.mh != ha) unwindOK = NO;
                    }
                }
                s11R3ExplicitHandleOK = explicitHandleOK;
                s11R3CfBundleOK = cfBundleOK;
                s11R3DlopenFromOK = dlopenFromOK;
                s11R3UnwindOK = unwindOK;

                // CoreFoundation CarbonCore TEC encoding bridge must work while app callers still see CarbonCore hidden
                const unsigned char gbkBytes[] = { 0xC4, 0xFA, 0xBA, 0xC3, 0xA3, 0xA1 };
                CFStringRef cfGbkDecoded = CFStringCreateWithBytes(
                    kCFAllocatorDefault, gbkBytes, sizeof(gbkBytes), kCFStringEncodingGBK_95, false);
                BOOL gbkTextOK = (cfGbkDecoded != NULL &&
                                  CFStringGetLength(cfGbkDecoded) == 3 &&
                                  CFStringGetCharacterAtIndex(cfGbkDecoded, 0) == 0x60A8 &&
                                  CFStringGetCharacterAtIndex(cfGbkDecoded, 1) == 0x597D &&
                                  CFStringGetCharacterAtIndex(cfGbkDecoded, 2) == 0xFF01);
                if (cfGbkDecoded != NULL) CFRelease(cfGbkDecoded);
                BOOL ianaAliasesOK = (
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("gbk")) == kCFStringEncodingGBK_95 &&
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("x-gbk")) == kCFStringEncodingGBK_95 &&
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("gb_2312-80")) == kCFStringEncodingEUC_CN &&
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("cn-gb")) == kCFStringEncodingEUC_CN &&
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("chinese")) == kCFStringEncodingEUC_CN &&
                    CFStringConvertIANACharSetNameToEncoding(CFSTR("iso-ir-58")) == kCFStringEncodingEUC_CN);
                void *ccH = dlopen("/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/CarbonCore.framework/Versions/A/CarbonCore",
                                   RTLD_LAZY | RTLD_NOLOAD);
                BOOL ccAppHiddenOK = (ccH == NULL &&
                                      CFBundleGetBundleWithIdentifier(CFSTR("com.apple.CoreServices.CarbonCore")) == NULL &&
                                      dlsym(RTLD_DEFAULT, "TECGetTextEncodingFromInternetName") == NULL);
                if (ccH != NULL) dlclose(ccH);

                s11Round3DyldHandleUnwindOK = (explicitHandleOK && cfBundleOK && dlopenFromOK && unwindOK &&
                                               gbkTextOK && ianaAliasesOK && ccAppHiddenOK);

                NSString *home3 = NSHomeDirectory();
                BOOL caseSensOK = (pathconf(home3.fileSystemRepresentation, _PC_CASE_SENSITIVE) == 1);
                NSString *exec3 = [NSBundle mainBundle].executablePath;
                int efd3 = (exec3.length > 0) ? open(exec3.fileSystemRepresentation, O_RDONLY | O_CLOEXEC) : -1;
                int prot3 = -1;
                if (efd3 >= 0) {
#ifdef F_GETPROTECTIONCLASS
                    prot3 = fcntl(efd3, F_GETPROTECTIONCLASS);
#endif
                    close(efd3);
                }
                BOOL protOK = (prot3 > 0);
                struct stat st3 = {0};
                BOOL pathsHiddenOK = (stat("/etc/resolv.conf", &st3) != 0 &&
                                      stat("/usr/share/firmlinks", &st3) != 0 &&
                                      stat("/System/Library/CoreServices/Dock.app", &st3) != 0);
                BOOL ioFromPathOK = NO;
                {
                    typedef mach_port_t (*FromPathFn3)(mach_port_t, const char *);
                    typedef CFTypeRef (*CreatePropFn3)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t);
                    typedef kern_return_t (*RelFn3)(mach_port_t);
                    FromPathFn3 fnFP = (FromPathFn3)dlsym(RTLD_DEFAULT, "IORegistryEntryFromPath");
                    CreatePropFn3 fnCP = (CreatePropFn3)dlsym(RTLD_DEFAULT, "IORegistryEntryCreateCFProperty");
                    RelFn3 fnRel3 = (RelFn3)dlsym(RTLD_DEFAULT, "IOObjectRelease");
                    if (fnFP != NULL && fnCP != NULL && fnRel3 != NULL) {
                        mach_port_t dt = fnFP(0, "IODeviceTree:/");
                        if (dt != 0) {
                            ioFromPathOK = YES;
                            id nm = CFBridgingRelease(fnCP(dt, CFSTR("name"), kCFAllocatorDefault, 0));
                            NSString *ns = [nm isKindOfClass:[NSString class]] ? nm :
                                ([nm isKindOfClass:[NSData class]] ? [[NSString alloc] initWithData:nm encoding:NSUTF8StringEncoding] : @"");
                            if ([ns containsString:@"Mac"]) ioFromPathOK = NO;
                            fnRel3(dt);
                        }
                        mach_port_t opt = fnFP(0, "IODeviceTree:/options");
                        if (opt != 0) {
                            id fmm = CFBridgingRelease(fnCP(opt, CFSTR("fmm-computer-name"), kCFAllocatorDefault, 0));
                            if (fmm != nil) ioFromPathOK = NO;
                            fnRel3(opt);
                        }
                    }
                }
                s11Round3FsCasePathsAndIORegOK = (caseSensOK && protOK && pathsHiddenOK && ioFromPathOK);
            }

            {
                // v1.0.5 parity: remaining macOS-only frameworks, methodForSelector IMP unwrap, mach_vm_read GOT sanitize
                BOOL fw105OK = (!dlopen_preflight("/System/Library/Frameworks/OpenGL.framework/OpenGL") &&
                                !dlopen_preflight("/System/Library/Frameworks/Kerberos.framework/Kerberos") &&
                                !dlopen_preflight("/System/Library/Frameworks/QuickLookUI.framework/QuickLookUI") &&
                                !dlopen_preflight("/System/Library/Frameworks/SecurityFoundation.framework/SecurityFoundation") &&
                                (_dyld_shared_cache_contains_path == NULL ||
                                 (!_dyld_shared_cache_contains_path("/System/Library/Frameworks/OpenGL.framework/OpenGL") &&
                                  !_dyld_shared_cache_contains_path("/System/Library/Frameworks/LDAP.framework/LDAP") &&
                                  !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport") &&
                                  !_dyld_shared_cache_contains_path("/System/Library/PrivateFrameworks/NetAuth.framework/NetAuth"))) &&
                                [NSBundle bundleWithIdentifier:@"com.apple.opengl"] == nil &&
                                [NSBundle bundleWithIdentifier:@"com.apple.Kerberos"] == nil &&
                                [NSBundle bundleWithIdentifier:@"com.apple.securityfoundation"] == nil &&
                                (_dyld_shared_cache_contains_path == NULL ||
                                 _dyld_shared_cache_contains_path("/System/Library/Frameworks/OpenGLES.framework/OpenGLES")) &&
                                dlopen_preflight("/System/Library/Frameworks/QuickLook.framework/QuickLook"));

                IMP impCls = class_getMethodImplementation([UIDevice class], @selector(model));
                IMP impInstSel = [UIDevice instanceMethodForSelector:@selector(model)];
                IMP impObjSel = [[UIDevice currentDevice] methodForSelector:@selector(model)];
                BOOL impUnwrap105OK = (impCls != NULL && impInstSel == impCls && impObjSel == impCls);

                BOOL vmGotSanitizedOK = NO;
                extern const struct mach_header_64 _mh_execute_header;
                unsigned long gotSz105 = 0;
                uint8_t *gotPtr105 = getsectiondata(&_mh_execute_header, "__DATA_CONST", "__got", &gotSz105);
                if (gotPtr105 == NULL) {
                    gotPtr105 = getsectiondata(&_mh_execute_header, "__DATA", "__got", &gotSz105);
                }
                if (gotPtr105 != NULL && gotSz105 >= sizeof(void *)) {
                    NSMutableData *gotReadBuf = [NSMutableData dataWithLength:gotSz105];
                    mach_vm_size_t gotOutCnt = 0;
                    if (mach_vm_read_overwrite(mach_task_self(),
                                               (mach_vm_address_t)(uintptr_t)gotPtr105,
                                               (mach_vm_size_t)gotSz105,
                                               (mach_vm_address_t)(uintptr_t)gotReadBuf.mutableBytes,
                                               &gotOutCnt) == KERN_SUCCESS &&
                        gotOutCnt == gotSz105) {
                        const void * const *slots = (const void * const *)gotReadBuf.bytes;
                        size_t nslots = (size_t)gotOutCnt / sizeof(void *);
                        BOOL vmMatchesDirectOK = (memcmp(gotPtr105, gotReadBuf.bytes, (size_t)gotSz105) == 0);
                        BOOL leakedHiddenOwner = NO;
                        BOOL sawLibSysKernelOrC = NO;
                        for (size_t k = 0; k < nslots; k++) {
                            Dl_info di = {0};
                            if (slots[k] != NULL && dladdr(slots[k], &di) != 0 && di.dli_fname != NULL) {
                                if (strstr(di.dli_fname, "PlayTools") != NULL ||
                                    strstr(di.dli_fname, "AKInterface") != NULL ||
                                    strstr(di.dli_fname, "UserPlugins") != NULL) {
                                    leakedHiddenOwner = YES;
                                }
                                if (strstr(di.dli_fname, "libsystem_kernel.dylib") != NULL ||
                                    strstr(di.dli_fname, "libsystem_c.dylib") != NULL) {
                                    sawLibSysKernelOrC = YES;
                                }
                            }
                        }
                        vmGotSanitizedOK = (vmMatchesDirectOK && !leakedHiddenOwner && sawLibSysKernelOrC);
                    }
                }
                s11Round3FsCasePathsAndIORegOK = (s11Round3FsCasePathsAndIORegOK &&
                                                  fw105OK &&
                                                  impUnwrap105OK &&
                                                  vmGotSanitizedOK);
            }

            {
                // v1.0.5 Batch 1 & 2 parity: CTL_SYSCTL oidfmt/oiddescr, extended IOKit APIs, vm_copy/read_list,
                // raw MIG 4808, CGFont/CTFontCreateWithFontDescriptor/AvailableFontURLs, dlopen_audited, FS syscalls.
                int oiddescrMib[4] = { 0, 5, CTL_KERN, KERN_OSTYPE };
                char oiddescrBuf[128] = {0};
                size_t oiddescrSz = sizeof(oiddescrBuf);
                BOOL sysctlDescrOK = (sysctl(oiddescrMib, 4, oiddescrBuf, &oiddescrSz, NULL, 0) == 0 &&
                                      oiddescrSz >= 1U && oiddescrSz <= sizeof(oiddescrBuf));
                int oidfmtMib[4] = { 0, 4, CTL_KERN, KERN_OSTYPE };
                uint8_t oidfmtBuf[64] = {0};
                size_t oidfmtSz = sizeof(oidfmtBuf);
                BOOL sysctlFmtOK = (sysctl(oidfmtMib, 4, oidfmtBuf, &oidfmtSz, NULL, 0) == 0 && oidfmtSz >= 4);

                BOOL iokitExtOK = NO;
                {
                    typedef CFStringRef (*CopyClassFn)(mach_port_t);
                    typedef CFStringRef (*CopySuperFn)(CFStringRef);
                    typedef CFStringRef (*CopyBundleFn)(CFStringRef);
                    typedef mach_port_t (*CopyFromPathFn)(mach_port_t, CFStringRef);
                    typedef CFStringRef (*CopyPathFn)(mach_port_t, const char *);
                    typedef kern_return_t (*RelFn)(mach_port_t);
                    CopyClassFn fnCopyClass = (CopyClassFn)dlsym(RTLD_DEFAULT, "IOObjectCopyClass");
                    CopySuperFn fnCopySuper = (CopySuperFn)dlsym(RTLD_DEFAULT, "IOObjectCopySuperclassForClass");
                    CopyBundleFn fnCopyBundle = (CopyBundleFn)dlsym(RTLD_DEFAULT, "IOObjectCopyBundleIdentifierForClass");
                    CopyFromPathFn fnCopyFromPath = (CopyFromPathFn)dlsym(RTLD_DEFAULT, "IORegistryEntryCopyFromPath");
                    CopyPathFn fnCopyPath = (CopyPathFn)dlsym(RTLD_DEFAULT, "IORegistryEntryCopyPath");
                    RelFn fnRel = (RelFn)dlsym(RTLD_DEFAULT, "IOObjectRelease");
                    if (fnCopyClass != NULL && fnCopySuper != NULL && fnCopyBundle != NULL &&
                        fnCopyFromPath != NULL && fnCopyPath != NULL && fnRel != NULL) {
                        mach_port_t dt = fnCopyFromPath(0, CFSTR("IODeviceTree:/"));
                        mach_port_t hiddenSmc = fnCopyFromPath(0, CFSTR("IOService:/AppleSMC"));
                        BOOL dtOK = NO;
                        if (dt != 0) {
                            NSString *cls = CFBridgingRelease(fnCopyClass(dt));
                            NSString *pth = CFBridgingRelease(fnCopyPath(dt, "IODeviceTree"));
                            dtOK = (cls != nil && ![cls containsString:@"Mac"] && pth != nil);
                            fnRel(dt);
                        }
                        NSString *hidSup = CFBridgingRelease(fnCopySuper(CFSTR("AppleSMC")));
                        NSString *hidBid = CFBridgingRelease(fnCopyBundle(CFSTR("AppleThunderboltNHI")));
                        iokitExtOK = (dtOK && hiddenSmc == 0 && hidSup == nil && hidBid == nil);
                        if (hiddenSmc != 0) {
                            fnRel(hiddenSmc);
                        }
                    }
                }

                BOOL vmCopyListAndMigOK = NO;
                extern const struct mach_header_64 _mh_execute_header;
                unsigned long gotSzB2 = 0;
                uint8_t *gotPtrB2 = getsectiondata(&_mh_execute_header, "__DATA_CONST", "__got", &gotSzB2);
                if (gotPtrB2 == NULL) {
                    gotPtrB2 = getsectiondata(&_mh_execute_header, "__DATA", "__got", &gotSzB2);
                }
                if (gotPtrB2 != NULL && gotSzB2 >= sizeof(void *)) {
                    NSMutableData *copyBuf = [NSMutableData dataWithLength:gotSzB2];
                    kern_return_t ckr = mach_vm_copy(mach_task_self(),
                                                     (mach_vm_address_t)(uintptr_t)gotPtrB2,
                                                     (mach_vm_size_t)gotSzB2,
                                                     (mach_vm_address_t)(uintptr_t)copyBuf.mutableBytes);
                    BOOL copyClean = (ckr == KERN_SUCCESS &&
                                      memcmp(gotPtrB2, copyBuf.bytes, (size_t)gotSzB2) == 0);

                    struct mach_vm_read_entry rl[1];
                    rl[0].address = (mach_vm_address_t)(uintptr_t)gotPtrB2;
                    rl[0].size = (mach_vm_size_t)gotSzB2;
                    BOOL listClean = (mach_vm_read_list(mach_task_self(), rl, 1) == KERN_SUCCESS &&
                                      rl[0].address != 0 && rl[0].size >= gotSzB2);
                    if (listClean) {
                        listClean = (memcmp(gotPtrB2, (const void *)(uintptr_t)rl[0].address, (size_t)gotSzB2) == 0);
                        vm_deallocate(mach_task_self(), (vm_address_t)rl[0].address, (vm_size_t)rl[0].size);
                    }

                    typedef kern_return_t (*MachMsg2Fn)(void *, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
                    typedef mach_port_t (*GetReplyFnB2)(void);
                    typedef void (*ReplyOpFnB2)(mach_port_t);
                    MachMsg2Fn fnMsg2 = (MachMsg2Fn)dlsym(RTLD_DEFAULT, "mach_msg2_internal");
                    GetReplyFnB2 fnGetReplyB2 = (GetReplyFnB2)dlsym(RTLD_DEFAULT, "mig_get_reply_port");
                    ReplyOpFnB2 fnPutReplyB2 = (ReplyOpFnB2)dlsym(RTLD_DEFAULT, "mig_put_reply_port");
                    ReplyOpFnB2 fnDeallocReplyB2 = (ReplyOpFnB2)dlsym(RTLD_DEFAULT, "mig_dealloc_reply_port");
                    BOOL msg2Present = (fnMsg2 != NULL);

                    union {
                        struct __attribute__((packed)) {
                            mach_msg_header_t Head;
                            NDR_record_t NDR;
                            uint64_t address;
                            uint64_t size;
                            uint64_t data;
                        } req;
                        struct __attribute__((packed)) {
                            mach_msg_header_t Head;
                            NDR_record_t NDR;
                            kern_return_t RetCode;
                            uint64_t outsize;
                            mach_msg_trailer_t trailer;
                        } rep;
                        uint8_t raw[128];
                    } migMsg;
                    NSMutableData *migDst = [NSMutableData dataWithLength:gotSzB2];
                    memset(&migMsg, 0, sizeof(migMsg));
                    mach_port_t repPort = (fnGetReplyB2 != NULL) ? fnGetReplyB2() : MACH_PORT_NULL;
                    kern_return_t mkr = KERN_FAILURE;
                    if (fnMsg2 != NULL && MACH_PORT_VALID(repPort)) {
                        const uint32_t bits4808 = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
                        const uint64_t opt4808 = 0x0000000200000003ULL;
                        migMsg.req.Head.msgh_bits = bits4808;
                        migMsg.req.Head.msgh_size = (mach_msg_size_t)sizeof(migMsg.req);
                        migMsg.req.Head.msgh_remote_port = mach_task_self();
                        migMsg.req.Head.msgh_local_port = repPort;
                        migMsg.req.Head.msgh_id = 4808;
                        migMsg.req.NDR = NDR_record;
                        migMsg.req.address = (uint64_t)(uintptr_t)gotPtrB2;
                        migMsg.req.size = (uint64_t)gotSzB2;
                        migMsg.req.data = (uint64_t)(uintptr_t)migDst.mutableBytes;
                        mkr = fnMsg2(migMsg.raw,
                                     opt4808,
                                     (uint64_t)bits4808 | ((uint64_t)sizeof(migMsg.req) << 32),
                                     (uint64_t)mach_task_self() | ((uint64_t)repPort << 32),
                                     (uint64_t)4808U << 32,
                                     (uint64_t)repPort << 32,
                                     (uint64_t)sizeof(migMsg.raw),
                                     0);
                        if (mkr == KERN_SUCCESS) {
                            if (fnPutReplyB2 != NULL) fnPutReplyB2(repPort);
                        } else if (fnDeallocReplyB2 != NULL) {
                            fnDeallocReplyB2(repPort);
                        }
                    }
                    BOOL rawMigRoClean = (mkr == KERN_SUCCESS &&
                                          migMsg.rep.Head.msgh_id == 4908 &&
                                          migMsg.rep.RetCode == KERN_SUCCESS &&
                                          migMsg.rep.outsize == gotSzB2);
                    if (rawMigRoClean) {
                        rawMigRoClean = (memcmp(gotPtrB2, migDst.bytes, (size_t)gotSzB2) == 0);
                    }
                    vmCopyListAndMigOK = (copyClean && listClean && msg2Present && rawMigRoClean);
                }

                BOOL fontsB2OK = NO;
                {
                    typedef CGFontRef (*CGFontFn)(CFStringRef);
                    CGFontFn fnCGF = (CGFontFn)dlsym(RTLD_DEFAULT, "CGFontCreateWithFontName");
                    CGFontRef monacoCG = (fnCGF != NULL) ? fnCGF(CFSTR("Monaco")) : NULL;
                    CTFontDescriptorRef monacoDesc = CTFontDescriptorCreateWithNameAndSize(CFSTR("Monaco"), 12.0);
                    CTFontRef ctDescFont = (monacoDesc != NULL) ? CTFontCreateWithFontDescriptor(monacoDesc, 12.0, NULL) : NULL;
                    NSString *ctDescFam = ctDescFont ? CFBridgingRelease(CTFontCopyFamilyName(ctDescFont)) : @"";
                    void *urlsSym = dlsym(RTLD_DEFAULT, "CTFontManagerCopyAvailableFontURLs");
                    fontsB2OK = (monacoCG == NULL &&
                                 ctDescFont != NULL &&
                                 ![ctDescFam isEqualToString:@"Monaco"] &&
                                 urlsSym == NULL);
                    if (monacoCG != NULL) CFRelease(monacoCG);
                    if (monacoDesc != NULL) CFRelease(monacoDesc);
                    if (ctDescFont != NULL) CFRelease(ctDescFont);
                }

                BOOL dlopenAuditedOK = NO;
                {
                    typedef void *(*DlAuditedFn)(const char *, int);
                    DlAuditedFn fnAud = (DlAuditedFn)dlsym(RTLD_DEFAULT, "dlopen_audited");
                    void *badAud = (fnAud != NULL) ? fnAud("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_LAZY) : (void *)0x1;
                    void *okAud = (fnAud != NULL) ? fnAud("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY) : NULL;
                    dlopenAuditedOK = (fnAud != NULL && badAud == NULL && okAud != NULL);
                }

                BOOL fsB2OK = YES;
                {
                    typedef int (*ChdirFn)(const char *);
                    ChdirFn fnChdir = (ChdirFn)dlsym(RTLD_DEFAULT, "chdir");
                    char cwdBefore[PATH_MAX] = {0};
                    (void)getcwd(cwdBefore, sizeof(cwdBefore));
                    errno = 0;
                    int chRc = (fnChdir != NULL) ? fnChdir("/Users") : 0;
                    if (!(chRc != 0 && errno == ENOENT)) fsB2OK = NO;
                    if (cwdBefore[0] != '\0' && fnChdir != NULL) {
                        (void)fnChdir(cwdBefore);
                    }

                    typedef ssize_t (*GetDirentriesFn)(int, char *, int, long *);
                    GetDirentriesFn fnGD = (GetDirentriesFn)dlsym(RTLD_DEFAULT, "getdirentries");
                    int rfd = open("/", O_RDONLY | O_DIRECTORY);
                    if (rfd >= 0 && fnGD != NULL) {
                        char dbuf[4096];
                        long basep = 0;
                        ssize_t nr = fnGD(rfd, dbuf, (int)sizeof(dbuf), &basep);
                        if (nr > 0) {
                            ssize_t off = 0;
                            while (off + (ssize_t)offsetof(struct dirent, d_name) < nr) {
                                struct dirent *ent = (struct dirent *)(dbuf + off);
                                if (ent->d_reclen == 0) break;
                                if (strcmp(ent->d_name, "Users") == 0 ||
                                    strcmp(ent->d_name, "Library") == 0 ||
                                    strcmp(ent->d_name, "Applications") == 0) {
                                    fsB2OK = NO;
                                }
                                off += ent->d_reclen;
                            }
                        }
                        close(rfd);
                    }

                    int (*fnPidFP)(int, uint32_t, int, void *, int) =
                        (int (*)(int, uint32_t, int, void *, int))dlsym(RTLD_DEFAULT, "proc_pidfileportinfo");
                    if (fnPidFP != NULL) {
                        char vbuf[128] = {0};
                        errno = 0;
                        int prc = fnPidFP(1, 0, 1, vbuf, (int)sizeof(vbuf));
                        if (!(prc <= 0)) fsB2OK = NO;
                    }
#if defined(__arm64__) || defined(__aarch64__)
                    int svcErr2 = 0;
                    uint64_t gidGuard = 0x11223344ULL;
                    int64_t gRc = pt_harness_raw_svc(441 /* SYS_guarded_open_np */,
                                                     (uintptr_t)"/Applications/Safari.app",
                                                     (uintptr_t)&gidGuard,
                                                     1 /* GUARD_CLOSE */,
                                                     O_RDONLY,
                                                     0,
                                                     0,
                                                     &svcErr2);
                    if (!(gRc < 0 && svcErr2 == ENOENT)) fsB2OK = NO;
#endif
                    // Regression A1: explicit framework handle must not resolve transitive libsystem uname
                    void *metalH1010 = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_NOLOAD);
                    if (metalH1010 == NULL) {
                        metalH1010 = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
                    }
                    if (metalH1010 != NULL) {
                        if (dlsym(metalH1010, "uname") != NULL ||
                            dlsym(metalH1010, "MTLCreateSystemDefaultDevice") == NULL) {
                            fsB2OK = NO;
                        }
                        dlclose(metalH1010);
                    }

                    // Regression A2: csops(10) ERANGE + clean SuperBlob + mapped __LINKEDIT parity + CDHash consistency
                    uint32_t csBlobProbe[2] = {0, 0};
                    errno = 0;
                    int csProbeRc = pt_harness_csops(0, 10U, csBlobProbe, sizeof(csBlobProbe));
                    if (!(csProbeRc == -1 && errno == ERANGE && ntohl(csBlobProbe[0]) == 0xfade0cc0U)) {
                        fsB2OK = NO;
                    } else {
                        uint32_t blobNeed = ntohl(csBlobProbe[1]);
                        if (blobNeed >= 12U && blobNeed <= (1U << 20)) {
                            uint8_t *blobBuf = (uint8_t *)calloc(1, blobNeed);
                            if (blobBuf != NULL) {
                                if (pt_harness_csops(0, 10U, blobBuf, blobNeed) != 0 ||
                                    memmem(blobBuf, blobNeed, "com.apple.security.app-sandbox", 30) != NULL) {
                                    fsB2OK = NO;
                                } else {
                                    uint32_t sbCount = 0;
                                    memcpy(&sbCount, blobBuf + 8U, sizeof(sbCount));
                                    sbCount = ntohl(sbCount);
                                    uint8_t cdHash[20] = {0};
                                    uint8_t blobCdHash[20] = {0};
                                    BOOL foundBestCd = NO;
                                    for (uint32_t si = 0; si < sbCount && (12U + si * 8U + 8U) <= blobNeed; si++) {
                                        uint32_t stype = 0, soff = 0;
                                        memcpy(&stype, blobBuf + 12U + si * 8U, 4);
                                        memcpy(&soff, blobBuf + 16U + si * 8U, 4);
                                        stype = ntohl(stype);
                                        soff = ntohl(soff);
                                        if (soff + 44U <= blobNeed && (stype == 0 || (stype >= 0x1000U && stype <= 0x1004U))) {
                                            uint32_t clen = 0;
                                            memcpy(&clen, blobBuf + soff + 4U, 4);
                                            clen = ntohl(clen);
                                            if (clen >= 44U && soff + clen <= blobNeed && blobBuf[soff + 37U] == 2U) {
                                                uint8_t full256[CC_SHA256_DIGEST_LENGTH];
                                                CC_SHA256(blobBuf + soff, (CC_LONG)clen, full256);
                                                memcpy(blobCdHash, full256, 20);
                                                foundBestCd = YES;
                                                break;
                                            }
                                        }
                                    }
                                    if (!foundBestCd || pt_harness_csops(0, 5U, cdHash, sizeof(cdHash)) != 0 ||
                                        memcmp(cdHash, blobCdHash, 20) != 0) {
                                        fsB2OK = NO;
                                    }
                                }
                                free(blobBuf);
                            }
                        }
                    }
                    const struct mach_header_64 *mh0_1010 = (const struct mach_header_64 *)_dyld_get_image_header(0);
                    if (mh0_1010 != NULL && mh0_1010->magic == MH_MAGIC_64) {
                        const uint8_t *mbase = (const uint8_t *)mh0_1010;
                        size_t moff = sizeof(struct mach_header_64);
                        size_t mtotal = sizeof(struct mach_header_64) + mh0_1010->sizeofcmds;
                        uint64_t tvm = 0;
                        struct segment_command_64 lseg = {0};
                        struct linkedit_data_command lsig = {0};
                        for (uint32_t ci = 0; ci < mh0_1010->ncmds && moff + sizeof(struct load_command) <= mtotal; ci++) {
                            const struct load_command *lc = (const struct load_command *)(mbase + moff);
                            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                                const struct segment_command_64 *s = (const struct segment_command_64 *)lc;
                                if (strncmp(s->segname, "__TEXT", 16) == 0) tvm = s->vmaddr;
                                else if (strncmp(s->segname, "__LINKEDIT", 16) == 0) lseg = *s;
                            } else if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
                                lsig = *(const struct linkedit_data_command *)lc;
                            }
                            moff += lc->cmdsize;
                        }
                        if (lsig.datasize >= 12U && lseg.vmaddr > 0 && (uintptr_t)mh0_1010 >= (uintptr_t)tvm) {
                            const uint8_t *msig = (const uint8_t *)((uintptr_t)mh0_1010 + (uintptr_t)(lseg.vmaddr - tvm) + (uintptr_t)(lsig.dataoff - lseg.fileoff));
                            uint32_t msigMagic = 0;
                            memcpy(&msigMagic, msig, 4);
                            if (ntohl(msigMagic) != 0xfade0cc0U ||
                                memmem(msig, lsig.datasize, "com.apple.security.app-sandbox", 30) != NULL) {
                                fsB2OK = NO;
                            }
                        }
                    }

                    // Regression B2: SafeKernelCopy pipe+write cannot dump hidden PlayTools code bytes
                    int pipeFds[2] = {-1, -1};
                    if (pipe(pipeFds) == 0) {
                        void *ptOpenSym = dlsym(RTLD_DEFAULT, "open");
                        errno = 0;
                        ssize_t wr = (ptOpenSym != NULL) ? write(pipeFds[1], ptOpenSym, 16) : -1;
                        if (!(wr == -1 && errno == EFAULT)) {
                            fsB2OK = NO;
                        }
                        close(pipeFds[0]);
                        close(pipeFds[1]);
                    }
                }

                s11B2Detail = [NSString stringWithFormat:@"sysctl=%d/%d(err=%d,sz=%zu) iokit=%d vm=%d fonts=%d dlAud=%d fs=%d",
                               sysctlDescrOK, sysctlFmtOK, (sysctlDescrOK ? 0 : errno), oiddescrSz,
                               iokitExtOK, vmCopyListAndMigOK, fontsB2OK, dlopenAuditedOK, fsB2OK];
                s11V105Batch2OK = (sysctlDescrOK && sysctlFmtOK && iokitExtOK &&
                                   vmCopyListAndMigOK && fontsB2OK && dlopenAuditedOK && fsB2OK);
            }
        }

        // Scenario 12: compat13_7 parity checks
        BOOL s12FreadlinkHiddenOK = NO;
        BOOL s12ExtensionKitHiddenOK = NO;
        BOOL s12MetalCompat13GateOK = NO;
        BOOL s12IORegGpuSanitizedOK = NO;
        BOOL s12Post13EpochCleanOK = NO;
        BOOL s12Round1JscCAPICleanOK = NO;
        BOOL s12Round1ReflectionParityOK = NO;
        BOOL s12Round2Compat13EpochOK = NO;
        BOOL s12Round3IcuSwiftAvailOK = NO;
        const char *testS12Env = getenv("HARNESS_TEST_SCENARIO12");
        if (testS12Env != NULL && strcmp(testS12Env, "1") == 0) {
            s12FreadlinkHiddenOK = (dlsym(RTLD_DEFAULT, "freadlink") == NULL);
            {
                CFBundleRef sysKrnBundle = CFBundleCreate(
                    kCFAllocatorDefault,
                    (__bridge CFURLRef)[NSURL fileURLWithPath:@"/usr/lib/system/libsystem_c.dylib"]);
                if (sysKrnBundle != NULL) {
                    void *fnFreadlink = CFBundleGetFunctionPointerForName(sysKrnBundle, CFSTR("freadlink"));
                    void *fnScandirat = CFBundleGetFunctionPointerForName(sysKrnBundle, CFSTR("scandirat"));
                    if (fnFreadlink != NULL || fnScandirat != NULL) {
                        s12FreadlinkHiddenOK = NO;
                    }
                    CFRelease(sysKrnBundle);
                }
            }

            {
                unsigned int clsCount = 0;
                Class *classes = objc_copyClassList(&clsCount);
                unsigned int extKitCount = 0;
                if (classes != NULL) {
                    for (unsigned int i = 0; i < clsCount; i++) {
                        const char *img = class_getImageName(classes[i]);
                        if (img != NULL &&
                            (strstr(img, "ExtensionKit.framework") != NULL ||
                             strstr(img, "ExtensionFoundation.framework") != NULL)) {
                            extKitCount++;
                        }
                    }
                    free(classes);
                }
                s12ExtensionKitHiddenOK = (clsCount > 0 &&
                                           extKitCount == 0 &&
                                           NSClassFromString(@"_EXRunningExtension") == Nil);
            }

            {
                dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
                typedef CFTypeRef (*CreateDevFn)(void);
                CreateDevFn fnDev = (CreateDevFn)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
                Class optsCls = objc_getClass("MTLCompileOptions");
                id dev = (fnDev != NULL) ? CFBridgingRelease(fnDev()) : nil;
                if (dev != nil && optsCls != Nil) {
                    SEL langSel = sel_registerName("languageVersion");
                    SEL setLangSel = sel_registerName("setLanguageVersion:");
                    SEL newLibSel = sel_registerName("newLibraryWithSource:options:error:");

                    id defaultOpts = [optsCls new];
                    NSUInteger defaultVer = 0;
                    if (defaultOpts != nil && [defaultOpts respondsToSelector:langSel]) {
                        defaultVer = ((NSUInteger (*)(id, SEL))objc_msgSend)(defaultOpts, langSel);
                    }

                    id opts23 = [optsCls new];
                    if (opts23 != nil && [opts23 respondsToSelector:setLangSel]) {
                        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(opts23, setLangSel, ((2U << 16) | 3U));
                    }

                    typedef id (*NewLibMsgSendFn)(id, SEL, NSString *, id, NSError * __autoreleasing *);
                    NewLibMsgSendFn fnNewLib = (NewLibMsgSendFn)objc_msgSend;

                    NSError * __autoreleasing err23 = nil;
                    NSString *trivialSrc = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(device float *a [[buffer(0)]]) { a[0] = 1.0f; }\n";
                    id lib23 = fnNewLib(dev, newLibSel, trivialSrc, opts23, &err23);

                    NSError * __autoreleasing errSimd = nil;
                    id optsSimd = [optsCls new];
                    NSString *simdSrc = @"#include <metal_stdlib>\n#include <metal_simdgroup_matrix>\nusing namespace metal;\nkernel void mat() {}\n";
                    id libSimd = fnNewLib(dev, newLibSel, simdSrc, optsSimd, &errSimd);

                    NSError * __autoreleasing errBenign = nil;
                    id optsBenign = [optsCls new];
                    id libBenign = fnNewLib(dev, newLibSel, trivialSrc, optsBenign, &errBenign);

                    SEL supportsBCSel = sel_registerName("supportsBCTextureCompression");
                    SEL supports32FSel = sel_registerName("supports32BitFloatFiltering");
                    BOOL bcSupported = [dev respondsToSelector:supportsBCSel]
                        ? ((BOOL (*)(id, SEL))objc_msgSend)(dev, supportsBCSel)
                        : NO;
                    BOOL f32Supported = [dev respondsToSelector:supports32FSel]
                        ? ((BOOL (*)(id, SEL))objc_msgSend)(dev, supports32FSel)
                        : NO;

                    BOOL mtlDiagAlignedOK = (errSimd != nil &&
                                             [errSimd.localizedDescription containsString:@"program_source:2:10: fatal error: 'metal_simdgroup_matrix' file not found"] &&
                                             [errSimd.localizedDescription containsString:@"\n         ^~~~~~~~~~~~~~~~~~~~~~~~"]);

                    BOOL mtl32fNearestOK = NO;
                    Class texDescCls = NSClassFromString(@"MTLTextureDescriptor");
                    SEL tex2DSel = sel_registerName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:");
                    SEL setUsageSel = sel_registerName("setUsage:");
                    SEL newTexSel = sel_registerName("newTextureWithDescriptor:");
                    if (texDescCls != Nil && [texDescCls respondsToSelector:tex2DSel] && [dev respondsToSelector:newTexSel]) {
                        id tDesc = ((id (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
                            texDescCls, tex2DSel, 125 /* MTLPixelFormatRGBA32Float */, 2, 1, NO);
                        if (tDesc != nil && [tDesc respondsToSelector:setUsageSel]) {
                            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(tDesc, setUsageSel, 1 /* ShaderRead */);
                        }
                        id tex32 = (tDesc != nil) ? ((id (*)(id, SEL, id))objc_msgSend)(dev, newTexSel, tDesc) : nil;
                        if (tex32 != nil) {
                            float px[8] = { 0.0f, 0.0f, 0.0f, 1.0f, 100.0f, 0.0f, 0.0f, 1.0f };
                            typedef struct { NSUInteger origin[3]; NSUInteger size[3]; } PTTestMTLRegion;
                            PTTestMTLRegion reg = { {0, 0, 0}, {2, 1, 1} };
                            ((void (*)(id, SEL, PTTestMTLRegion, NSUInteger, const void *, NSUInteger))objc_msgSend)(
                                tex32, sel_registerName("replaceRegion:mipmapLevel:withBytes:bytesPerRow:"),
                                reg, 0, px, (NSUInteger)(2U * 4U * sizeof(float)));
                            NSString *lin32fSrc =
                                @"#include <metal_stdlib>\n"
                                "using namespace metal;\n"
                                "kernel void k32f(texture2d<float, access::sample> tex [[texture(0)]], device float *out [[buffer(0)]]) {\n"
                                "    constexpr sampler s(coord::normalized, filter::linear);\n"
                                "    out[0] = tex.sample(s, float2(0.45f, 0.5f)).x;\n"
                                "}\n";
                            NSError * __autoreleasing err32f = nil;
                            id lib32f = fnNewLib(dev, newLibSel, lin32fSrc, optsBenign, &err32f);
                            id fn32f = (lib32f != nil) ? ((id (*)(id, SEL, NSString *))objc_msgSend)(lib32f, sel_registerName("newFunctionWithName:"), @"k32f") : nil;
                            NSError * __autoreleasing errPso = nil;
                            id pso32f = (fn32f != nil) ? ((id (*)(id, SEL, id, NSError * __autoreleasing *))objc_msgSend)(dev, sel_registerName("newComputePipelineStateWithFunction:error:"), fn32f, &errPso) : nil;
                            id outBuf32 = ((id (*)(id, SEL, NSUInteger, NSUInteger))objc_msgSend)(dev, sel_registerName("newBufferWithLength:options:"), sizeof(float), 0);
                            id cmdQ = ((id (*)(id, SEL))objc_msgSend)(dev, sel_registerName("newCommandQueue"));
                            id cmdBuf = (cmdQ != nil) ? ((id (*)(id, SEL))objc_msgSend)(cmdQ, sel_registerName("commandBuffer")) : nil;
                            id compEnc = (cmdBuf != nil) ? ((id (*)(id, SEL))objc_msgSend)(cmdBuf, sel_registerName("computeCommandEncoder")) : nil;
                            if (pso32f != nil && outBuf32 != nil && compEnc != nil) {
                                typedef struct { NSUInteger w; NSUInteger h; NSUInteger d; } PTTestMTLSize;
                                ((void (*)(id, SEL, id))objc_msgSend)(compEnc, sel_registerName("setComputePipelineState:"), pso32f);
                                ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(compEnc, sel_registerName("setTexture:atIndex:"), tex32, 0);
                                ((void (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(compEnc, sel_registerName("setBuffer:offset:atIndex:"), outBuf32, 0, 0);
                                PTTestMTLSize grid = {1, 1, 1};
                                ((void (*)(id, SEL, PTTestMTLSize, PTTestMTLSize))objc_msgSend)(compEnc, sel_registerName("dispatchThreads:threadsPerThreadgroup:"), grid, grid);
                                ((void (*)(id, SEL))objc_msgSend)(compEnc, sel_registerName("endEncoding"));
                                ((void (*)(id, SEL))objc_msgSend)(cmdBuf, sel_registerName("commit"));
                                ((void (*)(id, SEL))objc_msgSend)(cmdBuf, sel_registerName("waitUntilCompleted"));
                                void *cptr = ((void *(*)(id, SEL))objc_msgSend)(outBuf32, sel_registerName("contents"));
                                float sampled = (cptr != NULL) ? *(const float *)cptr : 999.0f;
                                mtl32fNearestOK = (sampled >= -0.01f && sampled < 1.0f);
                            }
                        }
                    }

                    NSString *guardedSrc =
                        @"#include <metal_stdlib>\n"
                        "#if __METAL_VERSION__ >= 230\n"
                        "#include <metal_simdgroup_matrix>\n"
                        "#endif\n"
                        "using namespace metal;\n"
                        "kernel void k_guarded(device float *o [[buffer(0)]]) { o[0] = 1.0f; }\n";
                    NSError * __autoreleasing errGuarded = nil;
                    id libGuarded = fnNewLib(dev, newLibSel, guardedSrc, optsBenign, &errGuarded);

                    s12MetalCompat13GateOK = (defaultVer == ((2U << 16) | 2U) &&
                                              !bcSupported &&
                                              !f32Supported &&
                                              lib23 == nil && err23 != nil &&
                                              [err23.domain isEqualToString:@"MTLLibraryErrorDomain"] && err23.code == 3 &&
                                              libSimd == nil && errSimd != nil &&
                                              [errSimd.domain isEqualToString:@"MTLLibraryErrorDomain"] && errSimd.code == 3 &&
                                              mtlDiagAlignedOK &&
                                              mtl32fNearestOK &&
                                              libGuarded != nil && errGuarded == nil &&
                                              libBenign != nil && errBenign == nil);
                }
            }

            {
                dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
                typedef CFMutableDictionaryRef (*MatchFn)(const char *);
                typedef kern_return_t (*GetServicesFn)(mach_port_t, CFDictionaryRef, mach_port_t *);
                typedef mach_port_t (*IterNextFn)(mach_port_t);
                typedef kern_return_t (*GetNameFn)(mach_port_t, char *);
                typedef kern_return_t (*ObjReleaseFn)(mach_port_t);

                MatchFn fnMatch = (MatchFn)dlsym(RTLD_DEFAULT, "IOServiceMatching");
                GetServicesFn fnGetSvcs = (GetServicesFn)dlsym(RTLD_DEFAULT, "IOServiceGetMatchingServices");
                IterNextFn fnNext = (IterNextFn)dlsym(RTLD_DEFAULT, "IOIteratorNext");
                GetNameFn fnGetClass = (GetNameFn)dlsym(RTLD_DEFAULT, "IOObjectGetClass");
                GetNameFn fnGetName = (GetNameFn)dlsym(RTLD_DEFAULT, "IORegistryEntryGetName");
                ObjReleaseFn fnRelease = (ObjReleaseFn)dlsym(RTLD_DEFAULT, "IOObjectRelease");

                if (fnMatch != NULL && fnGetSvcs != NULL && fnNext != NULL &&
                    fnGetClass != NULL && fnGetName != NULL && fnRelease != NULL) {
                    mach_port_t iter = 0;
                    CFMutableDictionaryRef matching = fnMatch("IOService");
                    if (matching != NULL && fnGetSvcs(0, matching, &iter) == KERN_SUCCESS && iter != 0) {
                        BOOL foundBad = NO;
                        int scanned = 0;
                        mach_port_t entry = 0;
                        while ((entry = fnNext(iter)) != 0) {
                            scanned++;
                            char clsBuf[128] = {0};
                            char nameBuf[128] = {0};
                            const char *namesToCheck[2] = {NULL, NULL};
                            if (fnGetClass(entry, clsBuf) == KERN_SUCCESS) {
                                namesToCheck[0] = clsBuf;
                            }
                            if (fnGetName(entry, nameBuf) == KERN_SUCCESS) {
                                namesToCheck[1] = nameBuf;
                            }
                            for (int idx = 0; idx < 2; idx++) {
                                const char *s = namesToCheck[idx];
                                if (s == NULL) continue;
                                const char *digits = NULL;
                                if (strncmp(s, "AGXAcceleratorG", 15) == 0) digits = s + 15;
                                else if (strncmp(s, "AGXMetalG", 9) == 0) digits = s + 9;
                                if (digits != NULL && digits[0] >= '0' && digits[0] <= '9') {
                                    unsigned long gen = strtoul(digits, NULL, 10);
                                    if (gen >= 13UL) {
                                        foundBad = YES;
                                    }
                                }
                                if (strstr(s, "T8103") != NULL ||
                                    strstr(s, "AGXFirmwareKextG13") != NULL ||
                                    strstr(s, "AppleH13CamIn") != NULL ||
                                    strstr(s, "EndpointSecurityDriver") != NULL) {
                                    foundBad = YES;
                                }
                            }
                            fnRelease(entry);
                        }
                        fnRelease(iter);
                        s12IORegGpuSanitizedOK = (scanned > 0 && !foundBad);
                    }
                }
            }

            {
                BOOL noEnum = (dlsym(RTLD_DEFAULT, "objc_enumerateClasses") == NULL);
                BOOL noLazyV = (dlsym(RTLD_DEFAULT, "$s7SwiftUI10LazyVStackVMa") == NULL);
                BOOL noWKWorld = (NSClassFromString(@"WKContentWorld") == Nil);
                BOOL noGC = (NSClassFromString(@"GCMouse") == Nil && NSClassFromString(@"GCKeyboard") == Nil);
                BOOL piClsNameOK = (strcmp(class_getName([NSProcessInfo processInfo].class), "NSProcessInfo") == 0);
                BOOL noVision = ![NSProcessInfo.processInfo respondsToSelector:NSSelectorFromString(@"isiOSAppOnVision")];
                BOOL noMacSel = ![NSProcessInfo.processInfo respondsToSelector:NSSelectorFromString(@"isiOSAppOnMac")];
                typedef int32_t (*NSVerFn)(const char *);
                NSVerFn fnNSVer = (NSVerFn)dlsym(RTLD_DEFAULT, "NSVersionOfRunTimeLibrary");
                BOOL rtVerOK = (fnNSVer != NULL && (fnNSVer("Foundation") >> 16) == 1677 && (fnNSVer("UIKit") >> 16) == 3698);
                typedef void (*UVerFn)(uint8_t[4]);
                UVerFn fnUVer = (UVerFn)dlsym(RTLD_DEFAULT, "u_getVersion");
                UVerFn fnUniVer = (UVerFn)dlsym(RTLD_DEFAULT, "u_getUnicodeVersion");
                BOOL icuOK = NO;
                if (fnUVer != NULL && fnUniVer != NULL) {
                    uint8_t iv[4] = {0}, uv[4] = {0};
                    fnUVer(iv);
                    fnUniVer(uv);
                    icuOK = (iv[0] == 64 && iv[1] == 2 && uv[0] == 12 && uv[1] == 1);
                }
                BOOL jscOK = NO;
                void *jscH = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY);
                if (jscH != NULL) {
                    Class jscCls = objc_getClass("JSContext");
                    if (jscCls != Nil) {
                        id ctx = [jscCls new];
                        if (ctx != nil) {
                            SEL evalSel = sel_registerName("evaluateScript:");
                            id wr = ((id (*)(id, SEL, NSString *))objc_msgSend)(ctx, evalSel, @"typeof WeakRef");
                            id bi = ((id (*)(id, SEL, NSString *))objc_msgSend)(ctx, evalSel, @"typeof BigInt");
                            jscOK = ([[wr description] isEqualToString:@"undefined"] &&
                                     [[bi description] isEqualToString:@"undefined"]);
                        }
                    }
                }
                s12Post13EpochCleanOK = (noEnum && noLazyV && noWKWorld && noGC &&
                                         piClsNameOK && noVision && noMacSel && rtVerOK && icuOK && jscOK);

                // Round 1 compat13_7: JSC C API + reflection parity (metaclass, class_getProperty, NSStringFromClass, LinkTimeLibrary)
                if (jscH != NULL) {
                    typedef void *(*JSCCreateFn)(void *);
                    typedef void (*JSCReleaseFn)(void *);
                    typedef void *(*JSCStrCreateFn)(const char *);
                    typedef void (*JSCStrReleaseFn)(void *);
                    typedef void *(*JSCEvalFn)(void *, void *, void *, void *, int, void **);
                    typedef bool (*JSCToBoolFn)(void *, void *);
                    JSCCreateFn fnCreate = (JSCCreateFn)dlsym(RTLD_DEFAULT, "JSGlobalContextCreate");
                    JSCReleaseFn fnRel = (JSCReleaseFn)dlsym(RTLD_DEFAULT, "JSGlobalContextRelease");
                    JSCStrCreateFn fnStr = (JSCStrCreateFn)dlsym(RTLD_DEFAULT, "JSStringCreateWithUTF8CString");
                    JSCStrReleaseFn fnStrRel = (JSCStrReleaseFn)dlsym(RTLD_DEFAULT, "JSStringRelease");
                    JSCEvalFn fnEval = (JSCEvalFn)dlsym(RTLD_DEFAULT, "JSEvaluateScript");
                    JSCToBoolFn fnBool = (JSCToBoolFn)dlsym(RTLD_DEFAULT, "JSValueToBoolean");
                    if (fnCreate != NULL && fnRel != NULL && fnStr != NULL && fnStrRel != NULL && fnEval != NULL && fnBool != NULL) {
                        void *gctx = fnCreate(NULL);
                        if (gctx != NULL) {
                            void *s1 = fnStr("typeof WeakRef === 'undefined' && typeof BigInt === 'undefined'");
                            void *exc = NULL;
                            void *rv = fnEval(gctx, s1, NULL, NULL, 1, &exc);
                            s12Round1JscCAPICleanOK = (rv != NULL && exc == NULL && fnBool(gctx, rv));
                            fnStrRel(s1);
                            fnRel(gctx);
                        }
                    }
                }
                BOOL noMacProp = (class_getProperty([NSProcessInfo class], "iOSAppOnMac") == NULL &&
                                  class_getProperty([NSProcessInfo class], "isiOSAppOnMac") == NULL &&
                                  class_getProperty([NSProcessInfo class], "iOSAppOnVision") == NULL &&
                                  class_getProperty([NSProcessInfo class], "isiOSAppOnVision") == NULL);
                NSString *nsClsName = NSStringFromClass([NSProcessInfo processInfo].class);
                const char *objClsName = object_getClassName([NSProcessInfo processInfo]);
                BOOL clsNamesParity = ([nsClsName isEqualToString:@"NSProcessInfo"] &&
                                       objClsName != NULL && strcmp(objClsName, "NSProcessInfo") == 0);
                Class uiBtnMeta = object_getClass(NSClassFromString(@"UIButton"));
                BOOL metaMethodHidden = (uiBtnMeta == Nil ||
                                         class_getInstanceMethod(uiBtnMeta, NSSelectorFromString(@"buttonWithType:primaryAction:")) == NULL);
                NSVerFn fnLinkVer = (NSVerFn)dlsym(RTLD_DEFAULT, "NSVersionOfLinkTimeLibrary");
                BOOL linkVerOK = (fnLinkVer == NULL || (fnLinkVer("Foundation") >> 16) == 1677);
                s12Round1ReflectionParityOK = (noMacProp && clsNamesParity && metaMethodHidden && linkVerOK);

                // Round 2 compat13_7: JSC structuredClone/AggregateError hidden (ObjC + C API) & Metal raytracing rejected
                BOOL r2JscObjcOK = NO;
                BOOL r2JscCOK = NO;
                if (jscH != NULL) {
                    Class jscCls2 = objc_getClass("JSContext");
                    if (jscCls2 != Nil) {
                        id ctx2 = [jscCls2 new];
                        if (ctx2 != nil) {
                            SEL evalSel2 = sel_registerName("evaluateScript:");
                            id sc = ((id (*)(id, SEL, NSString *))objc_msgSend)(ctx2, evalSel2, @"typeof structuredClone");
                            id ae = ((id (*)(id, SEL, NSString *))objc_msgSend)(ctx2, evalSel2, @"typeof AggregateError");
                            r2JscObjcOK = ([[sc description] isEqualToString:@"undefined"] &&
                                           [[ae description] isEqualToString:@"undefined"]);
                        }
                    }
                    typedef void *(*JSCCreateFn2)(void *);
                    typedef void (*JSCReleaseFn2)(void *);
                    typedef void *(*JSCStrCreateFn2)(const char *);
                    typedef void (*JSCStrReleaseFn2)(void *);
                    typedef void *(*JSCEvalFn2)(void *, void *, void *, void *, int, void **);
                    typedef bool (*JSCToBoolFn2)(void *, void *);
                    JSCCreateFn2 fnC2 = (JSCCreateFn2)dlsym(RTLD_DEFAULT, "JSGlobalContextCreate");
                    JSCReleaseFn2 fnR2 = (JSCReleaseFn2)dlsym(RTLD_DEFAULT, "JSGlobalContextRelease");
                    JSCStrCreateFn2 fnS2 = (JSCStrCreateFn2)dlsym(RTLD_DEFAULT, "JSStringCreateWithUTF8CString");
                    JSCStrReleaseFn2 fnSR2 = (JSCStrReleaseFn2)dlsym(RTLD_DEFAULT, "JSStringRelease");
                    JSCEvalFn2 fnE2 = (JSCEvalFn2)dlsym(RTLD_DEFAULT, "JSEvaluateScript");
                    JSCToBoolFn2 fnB2 = (JSCToBoolFn2)dlsym(RTLD_DEFAULT, "JSValueToBoolean");
                    if (fnC2 != NULL && fnR2 != NULL && fnS2 != NULL && fnSR2 != NULL && fnE2 != NULL && fnB2 != NULL) {
                        void *gc2 = fnC2(NULL);
                        if (gc2 != NULL) {
                            void *s2 = fnS2("typeof structuredClone === 'undefined' && typeof AggregateError === 'undefined'");
                            void *ex2 = NULL;
                            void *rv2 = fnE2(gc2, s2, NULL, NULL, 1, &ex2);
                            r2JscCOK = (rv2 != NULL && ex2 == NULL && fnB2(gc2, rv2));
                            fnSR2(s2);
                            fnR2(gc2);
                        }
                    }
                }
                BOOL r2MetalRtBlockedOK = NO;
                {
                    typedef CFTypeRef (*CreateDevFn2)(void);
                    CreateDevFn2 fnDev2 = (CreateDevFn2)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
                    Class optsCls2 = objc_getClass("MTLCompileOptions");
                    id dev2 = (fnDev2 != NULL) ? CFBridgingRelease(fnDev2()) : nil;
                    if (dev2 != nil && optsCls2 != Nil) {
                        SEL newLibSel2 = sel_registerName("newLibraryWithSource:options:error:");
                        typedef id (*NewLibMsgSendFn2)(id, SEL, NSString *, id, NSError * __autoreleasing *);
                        NSError * __autoreleasing errRt = nil;
                        id optsRt = [optsCls2 new];
                        NSString *rtSrc = @"#include <metal_stdlib>\n#include <metal_raytracing>\nusing namespace metal;\nkernel void rt() {}\n";
                        id libRt = ((NewLibMsgSendFn2)objc_msgSend)(dev2, newLibSel2, rtSrc, optsRt, &errRt);
                        r2MetalRtBlockedOK = (libRt == nil && errRt != nil &&
                                              [errRt.domain isEqualToString:@"MTLLibraryErrorDomain"] && errRt.code == 3);
                    }
                }
                s12Round2Compat13EpochOK = (r2JscObjcOK && r2JscCOK && r2MetalRtBlockedOK);

                // Round 3 compat13_7: u_charAge(0x1F972)==0, AttributedString/Duration hidden, ___isPlatformVersionAtLeast(2,14,0,0)==0
                BOOL r3IcuAgeOK = NO;
                {
                    typedef void (*UCharAgeFn3)(int32_t, uint8_t[4]);
                    UCharAgeFn3 fnAge = (UCharAgeFn3)dlsym(RTLD_DEFAULT, "u_charAge");
                    if (fnAge != NULL) {
                        uint8_t age[4] = {0xFF, 0xFF, 0xFF, 0xFF};
                        fnAge(0x1F972, age);
                        r3IcuAgeOK = (age[0] == 0);
                    }
                }
                BOOL r3SwiftHiddenOK = (dlsym(RTLD_DEFAULT, "$s10Foundation16AttributedStringVMn") == NULL &&
                                        dlsym(RTLD_DEFAULT, "$ss8DurationVMn") == NULL);
#if __has_attribute(swiftcall)
                {
                    pt_harness_swift_lookup_fn fnSw3 = (pt_harness_swift_lookup_fn)dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
                    if (fnSw3 != NULL) {
                        const char *m1 = "10Foundation16AttributedStringV";
                        const char *m2 = "s8DurationV";
                        if (fnSw3(m1, strlen(m1), NULL, NULL) != NULL ||
                            fnSw3(m2, strlen(m2), NULL, NULL) != NULL) {
                            r3SwiftHiddenOK = NO;
                        }
                    }
                }
#endif
                BOOL r3AvailOK = NO;
                {
                    typedef int32_t (*AvailFn3)(uint32_t, uint32_t, uint32_t, uint32_t);
                    AvailFn3 fnAv = (AvailFn3)dlsym(RTLD_DEFAULT, "__isPlatformVersionAtLeast");
                    if (fnAv != NULL) {
                        r3AvailOK = (fnAv(2U, 14U, 0U, 0U) == 0);
                    }
                }
                s12Round3IcuSwiftAvailOK = (r3IcuAgeOK && r3SwiftHiddenOK && r3AvailOK);
            }
        }

        BOOL arrayContentsHidReceiptsOK = NO;
        {
            @autoreleasepool {
                NSString *receiptsPath = @"/Library/Receipts/InstallHistory.plist";
                NSURL *receiptsURL = [NSURL fileURLWithPath:receiptsPath];
                NSError * __strong rawArrErr = nil;
                NSError * __strong rawStrArrErr = nil;
                typedef id (*ArrayURLMsgSendFn)(id, SEL, id, void *);
                NSArray *arrFromFile = [NSArray arrayWithContentsOfFile:receiptsPath];
                NSArray *arrFromURL = [NSArray arrayWithContentsOfURL:receiptsURL];
                id arrFromURLErr = ((ArrayURLMsgSendFn)objc_msgSend)(
                    [NSArray class],
                    @selector(arrayWithContentsOfURL:error:),
                    receiptsURL,
                    (void *)&rawArrErr);
                id arrFromStrURLErr = ((ArrayURLMsgSendFn)objc_msgSend)(
                    [NSArray class],
                    @selector(arrayWithContentsOfURL:error:),
                    receiptsPath,
                    (void *)&rawStrArrErr);
                arrayContentsHidReceiptsOK = (arrFromFile == nil &&
                                              arrFromURL == nil &&
                                              arrFromURLErr == nil &&
                                              rawArrErr == nil &&
                                              arrFromStrURLErr == nil &&
                                              rawStrArrErr == nil);
            }
        }

        BOOL dictContentsURLErrorOK = NO;
        {
            @autoreleasepool {
                NSError *svErr = nil;
                NSURL *svURL = [NSURL fileURLWithPath:@"/System/Library/CoreServices/SystemVersion.plist"];
                NSDictionary *svDict = [NSDictionary dictionaryWithContentsOfURL:svURL error:&svErr];
                BOOL svOK = ([svDict isKindOfClass:[NSDictionary class]] &&
                             svDict[@"ProductName"] != nil &&
                             ![svDict[@"ProductName"] isEqual:@"macOS"] &&
                             svErr == nil);

                NSString *tmPath = @"/Library/Preferences/com.apple.TimeMachine.plist";
                NSURL *tmURL = [NSURL fileURLWithPath:tmPath];
                NSError * __strong rawTmErr = nil;
                NSError * __strong rawStrTmErr = nil;
                typedef id (*DictURLMsgSendFn)(id, SEL, id, void *);
                id tmDict = ((DictURLMsgSendFn)objc_msgSend)(
                    [NSDictionary class],
                    @selector(dictionaryWithContentsOfURL:error:),
                    tmURL,
                    (void *)&rawTmErr);
                id tmStrDict = ((DictURLMsgSendFn)objc_msgSend)(
                    [NSDictionary class],
                    @selector(dictionaryWithContentsOfURL:error:),
                    tmPath,
                    (void *)&rawStrTmErr);
                BOOL tmOK = (tmDict == nil && rawTmErr == nil &&
                             tmStrDict == nil && rawStrTmErr == nil);
                dictContentsURLErrorOK = (svOK && tmOK);
            }
        }

        double sleepSecs = 0.0;
        const char *sleepEnv = getenv("HARNESS_SLEEP_SECS");
        if (sleepEnv != NULL && sleepEnv[0] != '\0') {
            sleepSecs = atof(sleepEnv);
        }
        if (sleepSecs > 0.0) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:sleepSecs]];
        }

        BOOL crumbAfterSleep = [fm fileExistsAtPath:crumbPath];

        const char *gracefulEnv = getenv("HARNESS_GRACEFUL_EXIT");
        if (gracefulEnv != NULL && strcmp(gracefulEnv, "1") == 0) {
            [[PTSafeMode shared] markGracefulTermination];
        }

        NSDictionary *payload = @{
            @"safeModeActive": safeModeActive ? @YES : @NO,
            @"customScaler": @(customScaler),
            @"inverseScreenValues": inverseScreenValues ? @YES : @NO,
            @"windowFixMethod": @(windowFixMethod),
            @"targetFrameRateHz": @(targetFrameRateHz),
            @"reportedIOSVersion": reportedIOSVersion,
            @"osVersionMajor": @(osVer.majorVersion),
            @"osVersionMinor": @(osVer.minorVersion),
            @"osVersionPatch": @(osVer.patchVersion),
            @"osVersionString": osVerString,
            @"uiDeviceSystemVersion": uiDeviceSysVer,
            @"sysctlOSProductVersion": [NSString stringWithUTF8String:sysctlProdVer] ?: @"",
            @"sysctlOSVersion": [NSString stringWithUTF8String:sysctlOSVer] ?: @"",
            @"sysctlOSRelease": [NSString stringWithUTF8String:sysctlOSRelease] ?: @"",
            @"sysctlVersion": [NSString stringWithUTF8String:sysctlVersion] ?: @"",
            @"sysctlMachine": [NSString stringWithUTF8String:sysctlMachine] ?: @"",
            @"sysctlMibMachine": [NSString stringWithUTF8String:sysctlMibMachine] ?: @"",
            @"syscallMachine": [NSString stringWithUTF8String:syscallMachine] ?: @"",
            @"syscallWideArityOK": syscallWideArityOK ? @YES : @NO,
            @"syscallStatHidSysApps": syscallStatHidSysApps ? @YES : @NO,
            @"fsHidMacRoots": fsHidMacRoots ? @YES : @NO,
            @"swapUsageBlocked": swapUsageBlocked ? @YES : @NO,
            @"csopsStringAndBlobOK": csopsStringAndBlobOK ? @YES : @NO,
            @"l2CacheSize": @(l2CacheSize),
            @"dscHidAppKit": dscHidAppKit ? @YES : @NO,
            @"unameRelease": [NSString stringWithUTF8String:uts.release] ?: @"",
            @"unameVersion": [NSString stringWithUTF8String:uts.version] ?: @"",
            @"unameMachine": [NSString stringWithUTF8String:uts.machine] ?: @"",
            @"appAttestLoaded": appAttestLoaded ? @YES : @NO,
            @"availIOS16": availIOS16 ? @YES : @NO,
            @"uiColorWellLoaded": uiColorWellLoaded ? @YES : @NO,
            @"uiColorWellInClassList": uiColorWellInClassList ? @YES : @NO,
            @"appAttestSupported": appAttestSupported ? @YES : @NO,
            @"appAttestGenKeyUnsupported": appAttestGenKeyUnsupported ? @YES : @NO,
            @"dcDeviceLoaded": dcDeviceLoaded ? @YES : @NO,
            @"dcDeviceSupported": dcDeviceSupported ? @YES : @NO,
            @"dcDeviceTokenUnsupported": dcDeviceTokenUnsupported ? @YES : @NO,
            @"cmAccelAvailable": cmAccelAvailable ? @YES : @NO,
            @"cmGyroAvailable": cmGyroAvailable ? @YES : @NO,
            @"cmDeviceMotionAvailable": cmDeviceMotionAvailable ? @YES : @NO,
            @"cmSampleValid": cmSampleValid ? @YES : @NO,
            @"cmMagImmutable": cmMagImmutable ? @YES : @NO,
            @"cmDMMagneticCalibrated": cmDMMagneticCalibrated ? @YES : @NO,
            @"earlyUnameOK": earlyUnameOK ? @YES : @NO,
            @"concurrentUnameOK": concurrentUnameOK ? @YES : @NO,
            @"procArgs2LeakedApple": procArgs2LeakedApple ? @YES : @NO,
            @"procArgs2EnvClean": procArgs2EnvClean ? @YES : @NO,
            @"atSystemVersionInodeMatch": atSystemVersionInodeMatch ? @YES : @NO,
            @"atSystemVersionProductName": atSystemVersionProductName ?: @"",
            @"hidSystemVolumes": hidSystemVolumes ? @YES : @NO,
            @"homeMountClean": homeMountClean ? @YES : @NO,
            @"passwdClean": passwdClean ? @YES : @NO,
            @"machVmMh0Platform": @(machVmMh0Platform),
            @"vmParsedImages": @(vmParsedImages),
            @"vmNonIosImages": @(vmNonIosImages),
            @"vmDirtyImports": @(vmDirtyImports),
            @"vmDladdrDiffs": @(vmDladdrDiffs),
            @"vmHiddenMachOCount": @(vmHiddenMachOCount),
            @"diskHeaderMatchesMemory": diskHeaderMatchesMemory ? @YES : @NO,
            @"diskHeaderPlatform": @(diskHeaderPlatform),
            @"diskCodeSigSize": @(diskCodeSigSize),
            @"directMemCodeSigSize": @(directMemCodeSigSize),
            @"dlsymCOwnersClean": dlsymCOwnersClean ? @YES : @NO,
            @"ifaddrsClean": ifaddrsClean ? @YES : @NO,
            @"ifaddrsCount": @(ifaddrsCount),
            @"inlineSvcMachine": inlineSvcMachine,
            @"inlineSvcStatHidSysApps": inlineSvcStatHidSysApps ? @YES : @NO,
            @"inlineSvcSysVerIsIOS": inlineSvcSysVerIsIOS ? @YES : @NO,
            @"inlineSvcCodeReadRestored": inlineSvcCodeReadRestored ? @YES : @NO,
            @"svcNoDeadlockOK": svcNoDeadlockOK ? @YES : @NO,
            @"s10StrictBypassEarlyOK": s10StrictBypassEarlyOK ? @YES : @NO,
            @"s10DeepUnwindHidMacPaths": s10DeepUnwindHidMacPaths ? @YES : @NO,
            @"s10PlayChainOpaqueRefOK": s10PlayChainOpaqueRefOK ? @YES : @NO,
            @"s10PlayChainForeignGroupBlocked": s10PlayChainForeignGroupBlocked ? @YES : @NO,
            @"s10PlayChainSEExportBlocked": s10PlayChainSEExportBlocked ? @YES : @NO,
            @"s10WebKitVFileHidden": s10WebKitVFileHidden ? @YES : @NO,
            @"s10MsgForwardSwizzleOK": s10MsgForwardSwizzleOK ? @YES : @NO,
            @"s10WKHandlesSchemePoisonOK": s10WKHandlesSchemePoisonOK ? @YES : @NO,
            @"s10AppIvarUinsNotHiddenOK": s10AppIvarUinsNotHiddenOK ? @YES : @NO,
            @"s10UIKitBundleForClassOK": s10UIKitBundleForClassOK ? @YES : @NO,
            @"s10DesktopFontsHidden": s10DesktopFontsHidden ? @YES : @NO,
            @"s10DscVersionedHidden": s10DscVersionedHidden ? @YES : @NO,
            @"s10FinderHidden": s10FinderHidden ? @YES : @NO,
            @"s10ProcArgsHidSandboxId": s10ProcArgsHidSandboxId ? @YES : @NO,
            @"s10SelfPidpathVirtual": s10SelfPidpathVirtual ? @YES : @NO,
            @"s10SelfPidpathValue": s10SelfPidpathValue ?: @"",
            @"s10CoreMotionGenuineAndEpochOK": s10CoreMotionGenuineAndEpochOK ? @YES : @NO,
            @"s10AltimeterContractOK": s10AltimeterContractOK ? @YES : @NO,
            @"s10UnixRelativeSocketOK": s10UnixRelativeSocketOK ? @YES : @NO,
            @"s10ExceptionPortsHidden": s10ExceptionPortsHidden ? @YES : @NO,
            @"s10SysctlCacheTopologyOK": s10SysctlCacheTopologyOK ? @YES : @NO,
            @"s11ProcPidPathInfoOK": s11ProcPidPathInfoOK ? @YES : @NO,
            @"s11SmallCapExcPortsOK": s11SmallCapExcPortsOK ? @YES : @NO,
            @"s11CoreMotionCrossCompareOK": s11CoreMotionCrossCompareOK ? @YES : @NO,
            @"s11PlayChainAppGroupAndSEOK": s11PlayChainAppGroupAndSEOK ? @YES : @NO,
            @"s11CatalystImpUnwrapOK": s11CatalystImpUnwrapOK ? @YES : @NO,
            @"s11SwiftMangledHiddenOK": s11SwiftMangledHiddenOK ? @YES : @NO,
            @"s11NetIfListHiddenOK": s11NetIfListHiddenOK ? @YES : @NO,
            @"s11CacheL2AlignedOK": s11CacheL2AlignedOK ? @YES : @NO,
            @"s11GidNotStaffOK": s11GidNotStaffOK ? @YES : @NO,
            @"s11MonacoFontHiddenOK": s11MonacoFontHiddenOK ? @YES : @NO,
            @"s11FileRefAndFsgetpathOK": s11FileRefAndFsgetpathOK ? @YES : @NO,
            @"s11FileRefUrlOK": s11FileRefUrlOK ? @YES : @NO,
            @"s11DownloadsHidden": s11DownloadsHidden ? @YES : @NO,
            @"s11FsgetpathOK": s11FsgetpathOK ? @YES : @NO,
            @"s11FileRefPathValue": s11FileRefPathValue ?: @"",
            @"s11MGCopyAnswerWithErrorOK": s11MGCopyAnswerWithErrorOK ? @YES : @NO,
            @"s11AudioAndUTTypeHiddenOK": s11AudioAndUTTypeHiddenOK ? @YES : @NO,
            @"s11SwapZeroOK": s11SwapZeroOK ? @YES : @NO,
            @"s11SandboxDlsymOK": s11SandboxDlsymOK ? @YES : @NO,
            @"s11CoreMotionPullCacheOK": s11CoreMotionPullCacheOK ? @YES : @NO,
            @"s11MigHostAndTaskOK": s11MigHostAndTaskOK ? @YES : @NO,
            @"s11BootstrapBlockedOK": s11BootstrapBlockedOK ? @YES : @NO,
            @"s11SysctlSwapAndTreeOK": s11SysctlSwapAndTreeOK ? @YES : @NO,
            @"s11ResponsibilitySelfOK": s11ResponsibilitySelfOK ? @YES : @NO,
            @"s11LsAsnHiddenOK": s11LsAsnHiddenOK ? @YES : @NO,
            @"s11ObjcMetaAndReqHiddenOK": s11ObjcMetaAndReqHiddenOK ? @YES : @NO,
            @"s11Round1DlsymAndProcOK": s11Round1DlsymAndProcOK ? @YES : @NO,
            @"s11Round1VolumeAndCodeResOK": s11Round1VolumeAndCodeResOK ? @YES : @NO,
            @"s11Round1AppKitAndSuperBlobOK": s11Round1AppKitAndSuperBlobOK ? @YES : @NO,
            @"s11Round2CGAndHIDBlockedOK": s11Round2CGAndHIDBlockedOK ? @YES : @NO,
            @"s11Round2FontsAndDlopenOK": s11Round2FontsAndDlopenOK ? @YES : @NO,
            @"s11Round2MigThreadNetIopsOK": s11Round2MigThreadNetIopsOK ? @YES : @NO,
            @"s11R2ThreadsClean": s11R2ThreadsClean ? @YES : @NO,
            @"s11R2Mig219OK": s11R2Mig219OK ? @YES : @NO,
            @"s11R2Mig3414OK": s11R2Mig3414OK ? @YES : @NO,
            @"s11R2SiocgifconfClean": s11R2SiocgifconfClean ? @YES : @NO,
            @"s11R2IopsOK": s11R2IopsOK ? @YES : @NO,
            @"s11R2AmfiOK": s11R2AmfiOK ? @YES : @NO,
            @"s11R2HdrImgOK": s11R2HdrImgOK ? @YES : @NO,
            @"s11Round3SignKernelCsrOK": s11Round3SignKernelCsrOK ? @YES : @NO,
            @"s11Round3DyldHandleUnwindOK": s11Round3DyldHandleUnwindOK ? @YES : @NO,
            @"s11R3ExplicitHandleOK": s11R3ExplicitHandleOK ? @YES : @NO,
            @"s11R3CfBundleOK": s11R3CfBundleOK ? @YES : @NO,
            @"s11R3DlopenFromOK": s11R3DlopenFromOK ? @YES : @NO,
            @"s11R3UnwindOK": s11R3UnwindOK ? @YES : @NO,
            @"s11Round3FsCasePathsAndIORegOK": s11Round3FsCasePathsAndIORegOK ? @YES : @NO,
            @"s11V105Batch2OK": s11V105Batch2OK ? @YES : @NO,
            @"s11B2Detail": s11B2Detail ?: @"",
            @"s12FreadlinkHiddenOK": s12FreadlinkHiddenOK ? @YES : @NO,
            @"s12ExtensionKitHiddenOK": s12ExtensionKitHiddenOK ? @YES : @NO,
            @"s12MetalCompat13GateOK": s12MetalCompat13GateOK ? @YES : @NO,
            @"s12IORegGpuSanitizedOK": s12IORegGpuSanitizedOK ? @YES : @NO,
            @"s12Post13EpochCleanOK": s12Post13EpochCleanOK ? @YES : @NO,
            @"s12Round1JscCAPICleanOK": s12Round1JscCAPICleanOK ? @YES : @NO,
            @"s12Round1ReflectionParityOK": s12Round1ReflectionParityOK ? @YES : @NO,
            @"s12Round2Compat13EpochOK": s12Round2Compat13EpochOK ? @YES : @NO,
            @"s12Round3IcuSwiftAvailOK": s12Round3IcuSwiftAvailOK ? @YES : @NO,
            @"arrayContentsHidReceiptsOK": arrayContentsHidReceiptsOK ? @YES : @NO,
            @"dictContentsURLErrorOK": dictContentsURLErrorOK ? @YES : @NO,
            @"provPath": provPath,
            @"hidPCInstallGen": (hidPCInstallGenNS && hidPCInstallGenCF) ? @YES : @NO,
            @"provURLPath": provURLPath,
            @"cfProvURLPath": cfProvURLPath,
            @"provFMExists": provFMExists ? @YES : @NO,
            @"provNSDataText": provNSDataText,
            @"provNSStringText": provNSStringText,
            @"provPosixText": [NSString stringWithUTF8String:provPosixBuf] ?: @"",
            @"provGetPath": [NSString stringWithUTF8String:provGetPathBuf] ?: @"",
            @"provRealpath": [NSString stringWithUTF8String:provRealBuf] ?: @"",
            @"provWriteAccessAllowed": provWriteAccessAllowed ? @YES : @NO,
            @"execPosixPrefix": [NSString stringWithUTF8String:execPosixBuf] ?: @"",
            @"execGetPath": [NSString stringWithUTF8String:execGetPathBuf] ?: @"",
            @"bundleExecutablePath": bundleExecPath,
            @"directBackupStatBlocked": directBackupStatBlocked ? @YES : @NO,
            @"directBackupOpenBlocked": directBackupOpenBlocked ? @YES : @NO,
            @"directBackupFMBlocked": directBackupFMBlocked ? @YES : @NO,
            @"displayLinkClampedMaxHz": @(displayLinkClampedMaxHz),
            @"displayLinkClampedLegacyFPS": @(displayLinkClampedLegacyFPS),
            @"displayLinkDefaultAddOK": displayLinkDefaultAddOK ? @YES : @NO,
            @"hasInternalRegistryQuery": hasInternalRegQuery ? @YES : @NO,
            @"hiddenModuleRegistered": modHidden ? @YES : @NO,
            @"hiddenIdentifierRegistered": idHidden ? @YES : @NO,
            @"hiddenClassRegistered": clsHidden ? @YES : @NO,
            @"antiDetectionHidDlsym": (blockedDlsym == NULL) ? @YES : @NO,
            @"antiDetectionHidSafeModeClass": (reflectedSafeMode == Nil) ? @YES : @NO,
            @"antiDetectionHidPluginClass": (reflectedPluginCls == Nil) ? @YES : @NO,
            @"antiDetectionHidShadowSelector": (!leakedShadowResponds) ? @YES : @NO,
            @"antiDetectionHidPluginImage": (!dyldLeakedPlugin) ? @YES : @NO,
            @"mh0Platform": @(mh0Platform),
            @"vmRegionHidPlayTools": vmRegionHidPlayTools ? @YES : @NO,
            @"mh0BaseAndSlideConsistent": mh0BaseAndSlideConsistent ? @YES : @NO,
            @"mh0SectionLookupOK": mh0SectionLookupOK ? @YES : @NO,
            @"argvConsistent": argvConsistent ? @YES : @NO,
            @"procArgCount": @(procArgs.count),
            @"stateDir": stateDir ?: @"",
            @"breadcrumbExistsAtStart": crumbAtStart ? @YES : @NO,
            @"breadcrumbExistsAfterSleep": crumbAfterSleep ? @YES : @NO,
            @"safeModeMarkerExists": triggeredAtStart ? @YES : @NO,
            @"privateFrameworksPath": [NSBundle mainBundle].privateFrameworksURL.path ?: @""
        };
        PT_EMIT_JSON(payload);
    }
    return 0;
}
"""


@dataclass
class ScenarioResult:
    name: str
    passed: bool
    duration_sec: float
    details: str


def run_cmd(cmd: list[str], env: Optional[dict[str, str]] = None, check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"Command failed ({proc.returncode}): {' '.join(cmd)}\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def resolve_playtools_framework(repo_root: Path, explicit: Optional[str]) -> Path:
    candidates: list[Path] = []
    if explicit:
        p = Path(explicit).expanduser().resolve()
        if (p / "PlayTools").exists():
            return p
        cat_slice = p / "ios-arm64-maccatalyst" / "PlayTools.framework"
        if (cat_slice / "PlayTools").exists():
            return cat_slice
        raise FileNotFoundError(f"PlayTools.framework not found at {p}")

    # Auto-discover built framework in MacOver locations.
    macover_fw = (
        Path.home()
        / "Library/Containers/app.makedie.MacOver/Frameworks/PlayTools.framework"
    )
    if (macover_fw / "PlayTools").exists():
        candidates.append(macover_fw)
    app_fw = Path("/Applications/MacOver.app/Contents/Frameworks/PlayTools.framework")
    if (app_fw / "PlayTools").exists():
        candidates.append(app_fw)

    if candidates:
        return candidates[0]
    raise FileNotFoundError(
        "Could not locate PlayTools.framework. Pass --playtools-framework <path>."
    )


def resolve_cover_use_bridge(
    repo_root: Path,
    playtools_fw: Path,
    explicit: Optional[str],
) -> Path:
    candidates: list[Path] = []
    if explicit:
        p = Path(explicit).expanduser().resolve()
        if p.is_file():
            return p
        dylib = p / "CoverUseBridge.dylib"
        if dylib.is_file():
            return dylib
        raise FileNotFoundError(f"CoverUseBridge.dylib not found at {p}")

    # Sibling BuiltInPlugins under MacOver.app/Contents/Resources/BuiltInPlugins/CoverUseBridge/
    candidates.append(
        playtools_fw.parent.parent
        / "Resources/BuiltInPlugins/CoverUseBridge/CoverUseBridge.dylib"
    )
    candidates.append(
        playtools_fw.parent
        / "BuiltInPlugins/CoverUseBridge/CoverUseBridge.dylib"
    )
    candidates.append(
        Path("/Applications/MacOver.app/Contents/Resources/BuiltInPlugins/CoverUseBridge/CoverUseBridge.dylib")
    )
    for cand in candidates:
        if cand.is_file():
            return cand
    raise FileNotFoundError(
        "Could not locate CoverUseBridge.dylib. Pass --cover-use-bridge <path>."
    )


def parse_harness_json(stdout: str) -> dict:
    for line in stdout.splitlines():
        if line.startswith("HARNESS_JSON:"):
            return json.loads(line[len("HARNESS_JSON:"):])
    raise AssertionError(f"Missing HARNESS_JSON line in output:\n{stdout}")


def write_plist(path: Path, data: dict, *, binary: bool = False) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as fp:
        if binary:
            plistlib.dump(data, fp, fmt=plistlib.FMT_BINARY)
        else:
            plistlib.dump(data, fp)
    return path


def write_test_settings_plist(isolated_home: Path, bundle_id: str) -> Path:
    """Configure customScaler != 1.0 in MockTarget's settings plist so Safe Mode revert is observable."""
    plist_path = isolated_home / "Library/Containers/app.makedie.MacOver/PlayTools" / f"{bundle_id}.plist"
    return write_plist(plist_path, {"customScaler": 1.75})


def prepare_isolated_runtime(
    root_dir: Path,
    bundle_id: str,
    settings: Optional[dict] = None,
    *,
    settings_subdir: str = "PlayTools",
    plist_name: Optional[str] = None,
) -> tuple[Path, Optional[Path]]:
    data_home = root_dir / "Library/Containers" / bundle_id / "Data"
    data_home.mkdir(parents=True, exist_ok=True)
    plist_path: Optional[Path] = None
    if settings is not None:
        plist_path = write_plist(
            root_dir / "Library/Containers/app.makedie.MacOver" / settings_subdir / (plist_name or f"{bundle_id}.plist"),
            settings,
        )
    return data_home, plist_path


def run_probe_json(
    cmd: list[str],
    env: dict[str, str],
    timeout: Optional[float] = None,
) -> tuple[subprocess.CompletedProcess[str], dict]:
    if timeout is not None:
        proc = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=timeout)
    else:
        proc = run_cmd(cmd, env=env, check=False)
    info = parse_harness_json(proc.stdout) if proc.returncode == 0 else {"stderr": proc.stderr, "rc": proc.returncode}
    return proc, info


def assert_true_keys(info: dict, keys: list[str]) -> list[bool]:
    return [info.get(k) is True for k in keys]


def fail_result(
    sid: int,
    name: str,
    started: float,
    details: str,
) -> list[tuple[int, ScenarioResult, list[str]]]:
    return [(
        sid,
        ScenarioResult(name=name, passed=False, duration_sec=time.monotonic() - started, details=details),
        [],
    )]


_SDK_PATH_LOCK = threading.Lock()
_SDK_PATH_CACHE: dict[str, str] = {}


class BinaryBuildCache:
    """Content-addressed binary cache for harness C/ObjC compilation outputs."""

    def __init__(self, cache_dir: Optional[Path], playtools_fw: Path) -> None:
        self.cache_dir = cache_dir
        self.playtools_fw = playtools_fw
        self._lock = threading.Lock()
        self._clang_version_cache: dict[str, str] = {}
        self._playtools_fingerprint: Optional[str] = None
        if self.cache_dir is not None:
            self.cache_dir.mkdir(parents=True, exist_ok=True)

    def clang_version(self, tool_env: dict[str, str]) -> str:
        dev_key = tool_env.get("DEVELOPER_DIR", "")
        with self._lock:
            cached = self._clang_version_cache.get(dev_key)
            if cached is not None:
                return cached
        ver = run_cmd(["xcrun", "clang", "--version"], env=tool_env).stdout.strip()
        with self._lock:
            self._clang_version_cache[dev_key] = ver
        return ver

    def playtools_fingerprint(self) -> str:
        with self._lock:
            if self._playtools_fingerprint is not None:
                return self._playtools_fingerprint
        bin_path = self.playtools_fw / "PlayTools"
        st = bin_path.stat()
        tool_env = os.environ.copy()
        if "DEVELOPER_DIR" not in tool_env and Path("/Applications/Xcode.app/Contents/Developer").is_dir():
            tool_env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
        otool_out = run_cmd(["xcrun", "otool", "-l", str(bin_path)], env=tool_env).stdout
        uuids = [line.strip() for line in otool_out.splitlines() if "uuid " in line]
        header_hashes: list[str] = []
        headers_dir = self.playtools_fw / "Headers"
        if headers_dir.is_dir():
            for hdr in sorted(headers_dir.rglob("*")):
                if hdr.is_file():
                    hst = hdr.stat()
                    header_hashes.append(f"{hdr.name}:{hst.st_size}:{hst.st_mtime_ns}")
        fp_payload = json.dumps({
            "size": st.st_size,
            "mtime_ns": st.st_mtime_ns,
            "uuids": uuids,
            "headers": header_hashes,
        }, sort_keys=True)
        fp = hashlib.sha256(fp_payload.encode("utf-8")).hexdigest()
        with self._lock:
            self._playtools_fingerprint = fp
        return fp

    def compile_cached(
        self,
        tool_env: dict[str, str],
        flags: list[str],
        source_file: Path,
        output_file: Path,
        depends_on_playtools: bool = True,
    ) -> Path:
        if self.cache_dir is None:
            run_cmd(["xcrun", "clang", *flags, str(source_file), "-o", str(output_file)], env=tool_env)
            return output_file

        hasher = hashlib.sha256()
        hasher.update(self.clang_version(tool_env).encode("utf-8"))
        hasher.update(b"\0")
        hasher.update(json.dumps(flags, separators=(",", ":")).encode("utf-8"))
        hasher.update(b"\0")
        hasher.update(source_file.read_bytes())
        hasher.update(b"\0")
        if depends_on_playtools:
            hasher.update(self.playtools_fingerprint().encode("utf-8"))
        else:
            hasher.update(b"no-playtools")

        cache_key = hasher.hexdigest()
        cached_bin = self.cache_dir / f"{cache_key}_{output_file.name}"
        if cached_bin.is_file():
            output_file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(cached_bin, output_file)
            os.chmod(output_file, 0o755)
            return output_file

        run_cmd(["xcrun", "clang", *flags, str(source_file), "-o", str(output_file)], env=tool_env)
        tmp_path = self.cache_dir / f".tmp.{cache_key}.{os.getpid()}.{threading.get_ident()}"
        try:
            shutil.copy2(output_file, tmp_path)
            os.chmod(tmp_path, 0o755)
            os.replace(tmp_path, cached_bin)
        except OSError:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)
        return output_file


def _compile_harness_binary(
    build_cache: Optional[BinaryBuildCache],
    tool_env: dict[str, str],
    flags: list[str],
    source_file: Path,
    output_file: Path,
    depends_on_playtools: bool = True,
) -> Path:
    if build_cache is not None:
        return build_cache.compile_cached(
            tool_env,
            flags,
            source_file,
            output_file,
            depends_on_playtools=depends_on_playtools,
        )
    run_cmd(["xcrun", "clang", *flags, str(source_file), "-o", str(output_file)], env=tool_env)
    return output_file


def build_probe_bundle(
    work_subdir: Path,
    app_name: str,
    bundle_id: str,
    playtools_fw: Path,
    build_cache: Optional[BinaryBuildCache],
    source_name: str,
    source_text: str,
    *,
    target: str = "arm64-apple-ios15.0-macabi",
    frameworks: tuple[str, ...] = ("Foundation", "UIKit"),
    playtools_link: str = "needed",
    use_modules: bool = True,
    use_arch_arm64: bool = False,
    use_fblocks: bool = False,
    warn_suppress: bool = False,
    ios_support: bool = True,
    rpath_executable_frameworks: bool = True,
    prepend_preamble: bool = True,
    info_plist_overrides: Optional[dict[str, Any]] = None,
    include_ios_plist_keys: bool = False,
    extra_flags: tuple[str, ...] = (),
    sign_bundle: bool = True,
) -> tuple[dict[str, str], str, str, Path, Path]:
    tool_env, sdk_path, fw_parent = resolve_sdk_and_tool_env(playtools_fw)
    work_subdir.mkdir(parents=True, exist_ok=True)
    app_dir = work_subdir / f"{app_name}.app"
    app_dir.mkdir(parents=True, exist_ok=True)

    info_plist: dict[str, Any] = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": app_name,
        "CFBundleExecutable": app_name,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
    }
    if include_ios_plist_keys:
        info_plist["LSRequiresIPhoneOS"] = True
        info_plist["UIDeviceFamily"] = [1, 2]
    if info_plist_overrides:
        info_plist.update(info_plist_overrides)
    write_plist(app_dir / "Info.plist", info_plist)

    src_path = work_subdir / source_name
    final_src = inject_objc_preamble(source_text) if prepend_preamble else source_text
    src_path.write_text(final_src, encoding="utf-8")

    flags: list[str] = ["-fobjc-arc"]
    if use_modules:
        flags.append("-fmodules")
    if use_fblocks:
        flags.append("-fblocks")
    flags.append("-O2")
    if warn_suppress:
        flags.append("-w")
    if use_arch_arm64:
        flags.extend(["-arch", "arm64"])
    flags.extend(["-target", target, "-isysroot", sdk_path])
    if ios_support:
        flags.extend(["-iframework", f"{sdk_path}/System/iOSSupport/System/Library/Frameworks"])
    flags.extend(["-F", fw_parent])
    flags.extend(extra_flags)
    for fw in frameworks:
        flags.extend(["-framework", fw])
    if playtools_link == "framework":
        flags.extend(["-framework", "PlayTools"])
    elif playtools_link == "needed":
        flags.append("-Wl,-needed_framework,PlayTools")
    if rpath_executable_frameworks:
        flags.extend(["-Wl,-rpath,@executable_path/Frameworks"])
    flags.append(f"-Wl,-rpath,{fw_parent}")

    bin_path = app_dir / app_name
    _compile_harness_binary(
        build_cache,
        tool_env,
        flags,
        src_path,
        bin_path,
        depends_on_playtools=(playtools_link != "none"),
    )
    if sign_bundle:
        run_cmd(["codesign", "--force", "--deep", "--sign", "-", str(app_dir)], env=tool_env)
    return tool_env, sdk_path, fw_parent, app_dir, bin_path


def build_mock_app(
    work_dir: Path,
    playtools_fw: Path,
    build_cache: Optional[BinaryBuildCache] = None,
) -> Path:
    tool_env, sdk_path, _, app_dir, target_bin = build_probe_bundle(
        work_dir,
        "MockTarget",
        "app.makedie.harness.mockapp",
        playtools_fw,
        build_cache,
        "MockTarget.m",
        MOCK_TARGET_M,
        frameworks=(
            "Foundation", "CoreMotion", "CoreText", "QuartzCore", "Security", "UIKit", "WebKit",
        ),
        playtools_link="framework",
        info_plist_overrides={
            "CFBundleDevelopmentRegion": "en",
            "CFBundleInfoDictionaryVersion": "6.0",
            "PCInstallGeneration": "HARNESS-GEN-101",
        },
        extra_flags=(
            "-Wl,-U,_pt_is_registered_hidden_module",
            "-Wl,-U,_pt_is_registered_hidden_class",
        ),
        sign_bundle=False,
    )

    plugins_dir = app_dir / "Frameworks/UserPlugins"
    plugins_dir.mkdir(parents=True, exist_ok=True)
    plugin_c = work_dir / "MockUserPlugin.c"
    plugin_c.write_text(MOCK_PLUGIN_C, encoding="utf-8")
    plugin_dylib = plugins_dir / "MockUserPlugin.dylib"
    _compile_harness_binary(
        build_cache,
        tool_env,
        [
            "-dynamiclib",
            "-target", "arm64-apple-ios15.0-macabi",
            "-isysroot", sdk_path,
            "-O2", "-Wall", "-Wextra",
            "-install_name", "@rpath/MockUserPlugin.dylib",
        ],
        plugin_c,
        plugin_dylib,
        depends_on_playtools=False,
    )
    run_cmd(["codesign", "--force", "--sign", "-", str(plugin_dylib)], env=tool_env)

    # PlayTools default PlayToolsVersion lookup reads CFBundleShortVersionString from PlayTools.framework
    manifest = {
        "manifestVersion": "1.0",
        "identifier": "app.makedie.harness.mockplugin",
        "name": "Mock Harness Plugin",
        "version": "1.0.0",
        "minPlayToolsVersion": "1.0.0",
        "targetBundleIdentifiers": ["app.makedie.harness.mockapp"],
        "loadPriority": 50,
        "capabilities": ["runtime-harness"],
        "entrypoint": "MockUserPlugin.dylib",
    }
    (plugins_dir / "MockUserPlugin.manifest.json").write_text(
        json.dumps(manifest, indent=2) + "\n",
        encoding="utf-8",
    )
    run_cmd(["codesign", "--force", "--deep", "--sign", "-", str(app_dir)], env=tool_env)
    return target_bin


def parse_scenarios_spec(spec: Optional[str], max_scenario: int = 20) -> set[int]:
    if not spec:
        return set(range(1, max_scenario + 1))
    selected: set[int] = set()
    for raw_part in spec.split(","):
        part = raw_part.strip()
        if not part:
            continue
        if "-" in part:
            bounds = part.split("-", 1)
            try:
                lo, hi = int(bounds[0].strip()), int(bounds[1].strip())
            except ValueError as exc:
                raise argparse.ArgumentTypeError(f"Invalid scenario range: {part}") from exc
            if lo < 1 or hi > max_scenario or lo > hi:
                raise argparse.ArgumentTypeError(f"Scenario range out of bounds (1..{max_scenario}): {part}")
            selected.update(range(lo, hi + 1))
        else:
            try:
                val = int(part)
            except ValueError as exc:
                raise argparse.ArgumentTypeError(f"Invalid scenario id: {part}") from exc
            if val < 1 or val > max_scenario:
                raise argparse.ArgumentTypeError(f"Scenario id out of bounds (1..{max_scenario}): {part}")
            selected.add(val)
    if not selected:
        raise argparse.ArgumentTypeError("No scenarios selected.")
    return selected


def resolve_sdk_and_tool_env(playtools_fw: Path) -> tuple[dict[str, str], str, str]:
    tool_env = os.environ.copy()
    if "DEVELOPER_DIR" not in tool_env and Path("/Applications/Xcode.app/Contents/Developer").is_dir():
        tool_env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    dev_key = tool_env.get("DEVELOPER_DIR", "")
    with _SDK_PATH_LOCK:
        sdk_path = _SDK_PATH_CACHE.get(dev_key)
    if sdk_path is None:
        sdk_path = run_cmd(["xcrun", "--sdk", "macosx", "--show-sdk-path"], env=tool_env).stdout.strip()
        with _SDK_PATH_LOCK:
            _SDK_PATH_CACHE[dev_key] = sdk_path
    return tool_env, sdk_path, str(playtools_fw.parent)


def prepare_patched_mock_app(
    work_dir: Path,
    target_bin: Path,
) -> tuple[Path, str, str, list[dict[str, int]], Path]:
    patched_app_dir = work_dir / "MockTargetPatched.app"
    shutil.copytree(target_bin.parent, patched_app_dir, symlinks=True)
    patched_bin = patched_app_dir / "MockTarget"

    raw_bytes = bytearray(patched_bin.read_bytes())
    orig_sha = hashlib.sha256(raw_bytes).hexdigest()
    SVC_INSN = 0xD4001001
    BRK_INSN = 0xD42A0E80
    S_ZEROFILL = 0x1
    S_GB_ZEROFILL = 0xC
    S_ATTR_PURE_INSTRUCTIONS = 0x80000000
    S_ATTR_SOME_INSTRUCTIONS = 0x00000400

    mh_magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", raw_bytes, 0)
    assert mh_magic == 0xFEEDFACF
    cmd_off = 32
    cmds_end = 32 + sizeofcmds
    text_vmaddr = 0
    inst_sections: list[tuple[int, int, int]] = []
    dic_ranges: list[tuple[int, int]] = []
    for _ in range(ncmds):
        if cmd_off + 8 > cmds_end:
            break
        cmd, cmdsize = struct.unpack_from("<II", raw_bytes, cmd_off)
        if cmd == 0x19 and cmdsize >= 72:  # LC_SEGMENT_64
            segname_raw, vmaddr, _, _, _, _, _, nsects, _ = struct.unpack_from("<16sQQQQIIII", raw_bytes, cmd_off + 8)
            segname = segname_raw.split(b"\x00", 1)[0].decode("utf-8", errors="replace")
            if segname == "__TEXT":
                text_vmaddr = vmaddr
            sec_off = cmd_off + 72
            for _ in range(nsects):
                if sec_off + 80 > cmd_off + cmdsize:
                    break
                _, _, s_addr, s_size, s_off, _, _, _, s_flags, _, _, _ = struct.unpack_from(
                    "<16s16sQQIIIIIIII", raw_bytes, sec_off
                )
                sec_off += 80
                stype = s_flags & 0xFF
                if stype not in (S_ZEROFILL, S_GB_ZEROFILL) and (
                    s_flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)
                ) != 0 and s_off > 0 and s_size >= 4:
                    inst_sections.append((s_off, s_off + s_size, s_addr))
        elif cmd == 0x29 and cmdsize >= 16:  # LC_DATA_IN_CODE
            dataoff, datasize = struct.unpack_from("<II", raw_bytes, cmd_off + 8)
            for eo in range(dataoff, dataoff + datasize, 8):
                if eo + 8 <= len(raw_bytes):
                    d_off, d_len, _ = struct.unpack_from("<IHH", raw_bytes, eo)
                    if d_len > 0:
                        dic_ranges.append((d_off, d_off + d_len))
        cmd_off += cmdsize

    svc_sites: list[dict[str, int]] = []
    for s_start, s_end, s_vm in inst_sections:
        for foff in range(s_start, s_end - 3, 4):
            if any(foff + 4 > r0 and foff < r1 for r0, r1 in dic_ranges):
                continue
            word = struct.unpack_from("<I", raw_bytes, foff)[0]
            if word == SVC_INSN:
                struct.pack_into("<I", raw_bytes, foff, BRK_INSN)
                vm_addr = s_vm + (foff - s_start)
                svc_sites.append({
                    "sliceOffset": 0,
                    "fileOffset": foff,
                    "vmAddress": vm_addr,
                    "vmOffset": vm_addr - text_vmaddr,
                })

    assert len(svc_sites) > 0, "Expected at least one inline svc #0x80 site in MockTarget"
    patched_sha = hashlib.sha256(raw_bytes).hexdigest()
    patched_bin.write_bytes(bytes(raw_bytes))
    os.chmod(patched_bin, 0o755)
    tool_env = os.environ.copy()
    if "DEVELOPER_DIR" not in tool_env and Path("/Applications/Xcode.app/Contents/Developer").exists():
        tool_env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    run_cmd(["codesign", "--force", "--deep", "--sign", "-", str(patched_app_dir)], env=tool_env)

    shared_manifest_dir = work_dir / "SharedSVCPatch"
    shared_manifest_dir.mkdir(parents=True, exist_ok=True)
    shared_manifest_path = shared_manifest_dir / "app.makedie.harness.mockapp.json"
    shared_manifest_path.write_text(
        json.dumps(
            {
                "schemaVersion": 1,
                "bundleIdentifier": "app.makedie.harness.mockapp",
                "originalInstruction": SVC_INSN,
                "patchInstruction": BRK_INSN,
                "files": [
                    {
                        "relativePath": "MockTarget",
                        "originalSHA256": orig_sha,
                        "patchedSHA256": patched_sha,
                        "sites": svc_sites,
                    }
                ],
            },
            indent=2,
        ) + "\n",
        encoding="utf-8",
    )
    return patched_bin, orig_sha, patched_sha, svc_sites, shared_manifest_path


def run_scenarios(
    target_bin: Optional[Path],
    playtools_fw: Path,
    work_dir: Path,
    verbose: bool,
    selected_scenarios: Optional[set[int]] = None,
    jobs: int = 1,
    cover_use_bridge: Optional[Path] = None,
    build_cache: Optional[BinaryBuildCache] = None,
) -> list[ScenarioResult]:
    selected = selected_scenarios if selected_scenarios is not None else set(range(1, 19))
    results: list[ScenarioResult] = []
    isolated_home = work_dir / "IsolatedHome"
    isolated_home.mkdir(parents=True, exist_ok=True)
    settings_plist = write_test_settings_plist(isolated_home, "app.makedie.harness.mockapp")

    def make_env(
        home_dir: Path,
        plist_path: Path,
        tmp_dir: Path,
        marker_path: Path,
        **extra: str,
    ) -> dict[str, str]:
        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["CFFIXED_USER_HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        env["PLAYTOOLS_SETTINGS_PLIST"] = str(plist_path)
        tmp_dir.mkdir(parents=True, exist_ok=True)
        # Ensure we do not inherit Safe Mode, bypass disables, or debug trace flags from caller environment.
        env.pop("PLAYTOOLS_SAFE_MODE", None)
        env.pop("DISABLE_PLAYSHADOW_BYPASS", None)
        env.pop("PLAYTOOLS_DEBUG_LOG", None)
        env["HARNESS_PLUGIN_MARKER"] = str(marker_path)
        env.update(extra)
        return env

    def base_env(marker_path: Path, **extra: str) -> dict[str, str]:
        return make_env(isolated_home, settings_plist, work_dir / "tmp_chain", marker_path, **extra)

    patched_info: Optional[tuple[Path, str, str, list[dict[str, int]], Path]] = None
    if selected & {9, 10, 11, 12}:
        assert target_bin is not None
        patched_info = prepare_patched_mock_app(work_dir, target_bin)

    def run_chain_1_to_3() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        chain_items: list[tuple[int, ScenarioResult, list[str]]] = []
        max_needed = max(selected & {1, 2, 3})
        real_state_dir = isolated_home / "Library/Caches/app.makedie.PlayTools"
        real_crumb_path = real_state_dir / ".launching_in_progress"
        real_triggered_path = real_state_dir / ".safe_mode_last_triggered"

        # Scenario 1: Clean launch -> plugin loads, dynamic registration succeeds, stability timer clears breadcrumb.
        t0 = time.monotonic()
        marker1 = work_dir / "marker_1.txt"
        proc1 = subprocess.Popen(
            [
                str(target_bin),
                "-NSDocumentRevisionsDebugMode",
                "YES",
                "-ApplePersistenceIgnoreState",
                "YES",
                "--harness-keep",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=base_env(marker1, HARNESS_SLEEP_SECS="3.5"),
        )
        host_crumb_seen_during_launch = False
        stop_crumb_watch = threading.Event()

        def watch_crumb() -> None:
            nonlocal host_crumb_seen_during_launch
            while not stop_crumb_watch.is_set():
                if real_crumb_path.exists():
                    host_crumb_seen_during_launch = True
                    return
                if proc1.poll() is not None:
                    return
                stop_crumb_watch.wait(0.02)

        crumb_watcher = threading.Thread(target=watch_crumb, daemon=True)
        crumb_watcher.start()
        try:
            stdout1, stderr1 = proc1.communicate(timeout=60)
        except subprocess.TimeoutExpired:
            proc1.kill()
            stdout1, stderr1 = proc1.communicate()
            res1 = ScenarioResult(
                name="1. Normal launch, injection & stability breadcrumb clear",
                passed=False,
                duration_sec=time.monotonic() - t0,
                details=f"Timed out waiting for Scenario 1 process\nstdout={stdout1}\nstderr={stderr1}",
            )
            chain_items.append((1, res1, []))
            return chain_items
        finally:
            stop_crumb_watch.set()
            crumb_watcher.join(timeout=1.0)
        if proc1.returncode != 0:
            res1 = ScenarioResult(
                name="1. Normal launch, injection & stability breadcrumb clear",
                passed=False,
                duration_sec=time.monotonic() - t0,
                details=f"Exit code {proc1.returncode}\nstdout={stdout1}\nstderr={stderr1}",
            )
            chain_items.append((1, res1, []))
            return chain_items

        info1 = parse_harness_json(stdout1)
        host_crumb_exists_after_sleep = real_crumb_path.exists()
        checks1 = [
            info1["safeModeActive"] is False,
            abs(float(info1["customScaler"]) - 1.75) < 1e-4,
            marker1.exists(),
            (info1["hiddenModuleRegistered"] is True) if info1.get("hasInternalRegistryQuery", True) else True,
            (info1["hiddenIdentifierRegistered"] is True) if info1.get("hasInternalRegistryQuery", True) else True,
            (info1["hiddenClassRegistered"] is True) if info1.get("hasInternalRegistryQuery", True) else True,
            info1["antiDetectionHidDlsym"] is True,
            info1["antiDetectionHidSafeModeClass"] is True,
            info1["antiDetectionHidPluginClass"] is True,
            info1["antiDetectionHidShadowSelector"] is True,
            info1["antiDetectionHidPluginImage"] is True,
            info1["mh0Platform"] == 2,
            info1["vmRegionHidPlayTools"] is True,
            info1["mh0BaseAndSlideConsistent"] is True,
            info1["mh0SectionLookupOK"] is True,
            info1["argvConsistent"] is True,
            info1["procArgCount"] == 2,
            info1["cmAccelAvailable"] is True,
            info1["cmGyroAvailable"] is True,
            info1["cmDeviceMotionAvailable"] is True,
            info1["cmSampleValid"] is True,
            info1["cmMagImmutable"] is True,
            info1["cmDMMagneticCalibrated"] is True,
            info1["earlyUnameOK"] is True,
            info1["concurrentUnameOK"] is True,
            info1["procArgs2LeakedApple"] is False,
            info1["procArgs2EnvClean"] is True,
            info1["atSystemVersionInodeMatch"] is True,
            info1["atSystemVersionProductName"] != "macOS",
            info1["hidSystemVolumes"] is True,
            info1["homeMountClean"] is True,
            info1["passwdClean"] is True,
            info1["machVmMh0Platform"] == 2,
            int(info1["vmParsedImages"]) > 0,
            info1["vmNonIosImages"] == 0,
            info1["vmDirtyImports"] == 0,
            info1["vmDladdrDiffs"] == 0,
            info1["vmHiddenMachOCount"] == 0,
            info1["dlsymCOwnersClean"] is True,
            info1["displayLinkDefaultAddOK"] is True,
            info1["ifaddrsClean"] is True,
            int(info1["ifaddrsCount"]) > 0,
            info1["syscallMachine"] == info1["sysctlMachine"] and len(info1["syscallMachine"]) > 0,
            info1["syscallWideArityOK"] is True,
            info1["syscallStatHidSysApps"] is True,
            info1["fsHidMacRoots"] is True,
            info1["availIOS16"] is True,
            info1["uiColorWellLoaded"] is True,
            info1["uiColorWellInClassList"] is True,
            info1["hidPCInstallGen"] is True,
            info1["arrayContentsHidReceiptsOK"] is True,
            info1["dictContentsURLErrorOK"] is True,
            info1["swapUsageBlocked"] is True,
            info1["csopsStringAndBlobOK"] is True,
            0 < int(info1["l2CacheSize"]) <= (16 << 20),
            info1["dscHidAppKit"] is True,
            (not info1["appAttestLoaded"]) or (
                info1["appAttestSupported"] is True and info1["appAttestGenKeyUnsupported"] is True
            ),
            (not info1["dcDeviceLoaded"]) or (
                info1["dcDeviceSupported"] is False and info1["dcDeviceTokenUnsupported"] is True
            ),
            host_crumb_seen_during_launch is True,
            not host_crumb_exists_after_sleep,
            info1["breadcrumbExistsAtStart"] is False,
            info1["breadcrumbExistsAfterSleep"] is False,
        ]
        res1_payload = {
            **info1,
            "hostCrumbSeenDuringLaunch": host_crumb_seen_during_launch,
            "hostCrumbExistsAfterSleep": host_crumb_exists_after_sleep,
        }
        res1 = ScenarioResult(
            name="1. Normal launch, injection & stability breadcrumb clear",
            passed=all(checks1),
            duration_sec=time.monotonic() - t0,
            details=json.dumps(res1_payload, sort_keys=True),
        )
        if 1 in selected:
            chain_items.append((1, res1, [f"  Scenario 1 payload: {res1_payload}"]))
        if max_needed < 2:
            return chain_items

        # Scenario 2: Simulated early crash (<3s) -> next launch activates Safe Mode and blocks user plugins.
        t1 = time.monotonic()
        marker_crash = work_dir / "marker_crash.txt"
        proc_crash = run_cmd(
            [str(target_bin)],
            env=base_env(marker_crash, HARNESS_SIMULATE_CRASH="1"),
            check=False,
        )
        crumb_persisted_after_crash = real_crumb_path.exists()
        marker2 = work_dir / "marker_2_safemode.txt"
        proc2 = run_cmd(
            [str(target_bin)],
            env=base_env(marker2),
            check=False,
        )
        if proc2.returncode != 0:
            res2 = ScenarioResult(
                name="2. Early crash post-mortem detection -> Safe Mode activation",
                passed=False,
                duration_sec=time.monotonic() - t1,
                details=f"Recovery launch failed with {proc2.returncode}\nstderr={proc2.stderr}",
            )
            chain_items.append((2, res2, []))
            return chain_items

        info2 = parse_harness_json(proc2.stdout)
        host_safe_mode_marker_exists = real_triggered_path.exists()
        checks2 = [
            proc_crash.returncode == 134,
            crumb_persisted_after_crash is True,
            info2["safeModeActive"] is True,
            host_safe_mode_marker_exists is True,
            info2["breadcrumbExistsAtStart"] is False,
            info2["hiddenModuleRegistered"] is False,
            info2["hiddenClassRegistered"] is False,
            not real_crumb_path.exists(),
            not marker2.exists(),
            abs(float(info2["customScaler"]) - 1.0) < 1e-6,
        ]
        res2_payload = {
            "crashCode": proc_crash.returncode,
            "pluginLoadedInSafeMode": marker2.exists(),
            "hostCrumbSeenDuringLaunch": host_crumb_seen_during_launch,
            "crumbPersistedAfterCrash": crumb_persisted_after_crash,
            "hostSafeModeMarkerExists": host_safe_mode_marker_exists,
            **info2,
        }
        res2 = ScenarioResult(
            name="2. Early crash post-mortem detection -> Safe Mode activation",
            passed=all(checks2),
            duration_sec=time.monotonic() - t1,
            details=json.dumps(res2_payload, sort_keys=True),
        )
        if 2 in selected:
            chain_items.append((2, res2, [f"  Scenario 2 payload: {res2_payload}"]))
        if max_needed < 3:
            return chain_items

        # Scenario 3: Subsequent launch after Safe Mode recovers to normal operation & loads plugins again.
        t2 = time.monotonic()
        marker3 = work_dir / "marker_3_recovered.txt"
        proc3 = run_cmd(
            [str(target_bin)],
            env=base_env(marker3, HARNESS_GRACEFUL_EXIT="1"),
            check=False,
        )
        if proc3.returncode != 0:
            res3 = ScenarioResult(
                name="3. Post-Safe-Mode recovery & plugin reload",
                passed=False,
                duration_sec=time.monotonic() - t2,
                details=f"Exit code {proc3.returncode}\nstderr={proc3.stderr}",
            )
            chain_items.append((3, res3, []))
            return chain_items

        info3 = parse_harness_json(proc3.stdout)
        checks3 = [
            info3["safeModeActive"] is False,
            abs(float(info3["customScaler"]) - 1.75) < 1e-4,
            marker3.exists(),
            (info3["hiddenModuleRegistered"] is True) if info3.get("hasInternalRegistryQuery", True) else (
                info3["antiDetectionHidPluginImage"] is True and info3["antiDetectionHidPluginClass"] is True
            ),
            (info3["hiddenClassRegistered"] is True) if info3.get("hasInternalRegistryQuery", True) else True,
            not real_crumb_path.exists(),
        ]
        res3 = ScenarioResult(
            name="3. Post-Safe-Mode recovery & plugin reload",
            passed=all(checks3),
            duration_sec=time.monotonic() - t2,
            details=json.dumps({"pluginLoadedAfterRecovery": marker3.exists(), **info3}, sort_keys=True),
        )
        if 3 in selected:
            chain_items.append((3, res3, [f"  Scenario 3 payload: {info3}"]))
        return chain_items

    # Scenario 4: PLAYTOOLS_DEBUG_LOG=1 emits [PlayTools] traces while anti-detection remains intact.
    def run_s4() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        t3 = time.monotonic()
        isolated_home_4 = work_dir / "IsolatedHome4"
        isolated_home_4.mkdir(parents=True, exist_ok=True)
        plist4 = write_test_settings_plist(isolated_home_4, "app.makedie.harness.mockapp")
        marker4 = work_dir / "marker_4_debuglog.txt"
        env4 = make_env(
            isolated_home_4, plist4, work_dir / "tmp_s4", marker4,
            HARNESS_GRACEFUL_EXIT="1",
            PLAYTOOLS_DEBUG_LOG="1",
        )
        proc4, info4 = run_probe_json([str(target_bin)], env4)
        if proc4.returncode != 0:
            return fail_result(
                4,
                "4. PLAYTOOLS_DEBUG_LOG=1 C/ObjC trace output & intact anti-detection",
                t3,
                f"Exit code {proc4.returncode}\nstderr={proc4.stderr}",
            )

        crumb_path_4 = Path(info4["stateDir"]) / ".launching_in_progress"
        debug_lines = [line for line in proc4.stderr.splitlines() if line.startswith("[PlayTools] [")]
        checks4 = [
            len(debug_lines) >= 2,
            any("[PlayTools] [spoofer]" in line for line in debug_lines),
            any("[PlayTools] [dyld]" in line for line in debug_lines),
            marker4.exists(),
            info4["safeModeActive"] is False,
            *assert_true_keys(info4, [
                "antiDetectionHidDlsym",
                "antiDetectionHidSafeModeClass",
                "antiDetectionHidPluginClass",
                "antiDetectionHidPluginImage",
            ]),
            not crumb_path_4.exists(),
        ]
        res4 = ScenarioResult(
            name="4. PLAYTOOLS_DEBUG_LOG=1 C/ObjC trace output & intact anti-detection",
            passed=all(checks4),
            duration_sec=time.monotonic() - t3,
            details=json.dumps({
                "debugTraceCount": len(debug_lines),
                "sampleTraceLines": debug_lines[:5],
                **info4,
            }, sort_keys=True),
        )
        return [(4, res4, [f"  Scenario 4 payload: {{'debugTraceCount': {len(debug_lines)}, **info4}}"])]

    # Scenario 5: runtime settings (reportedIOSVersion compat18_3, fixed30, inverseScreenValues, windowFixMethod)
    # + one-shot Safe Mode revert without mutating plist on disk.
    def run_s5() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        t4 = time.monotonic()
        isolated_home_5 = work_dir / "IsolatedHome5"
        plist5 = write_plist(
            isolated_home_5 / "Library/Containers/app.makedie.MacOver/PlayTools/app.makedie.harness.mockapp.plist",
            {
                "customScaler": 1.75,
                "inverseScreenValues": True,
                "windowFixMethod": 1,
                "frameRateTarget": "fixed30",
                "reportedIOSVersion": "compat18_3",
            },
        )
        plist5_bytes_before = plist5.read_bytes()

        def env5(marker_path: Path, **extra: str) -> dict[str, str]:
            return make_env(isolated_home_5, plist5, work_dir / "tmp_s5", marker_path, **extra)

        marker5a, marker5b = work_dir / "marker_5a.txt", work_dir / "marker_5b.txt"
        proc5a, info5a = run_probe_json([str(target_bin)], env5(marker5a, HARNESS_GRACEFUL_EXIT="1"))
        proc5b, info5b = run_probe_json([str(target_bin)], env5(marker5b, PLAYTOOLS_SAFE_MODE="1", HARNESS_GRACEFUL_EXIT="1"))
        if proc5a.returncode != 0 or proc5b.returncode != 0:
            return fail_result(
                5,
                "5. compat18_3 / fixed30 clamping & one-shot Safe Mode revert",
                t4,
                f"Sub-run rc=({proc5a.returncode}, {proc5b.returncode})\n"
                f"5a stdout={proc5a.stdout}\n5a stderr={proc5a.stderr}\n"
                f"5b stdout={proc5b.stdout}\n5b stderr={proc5b.stderr}",
            )

        plist5_bytes_after = plist5.read_bytes()
        checks5 = [
            info5a["safeModeActive"] is False,
            info5a["reportedIOSVersion"] == "compat18_3",
            info5a["osVersionMajor"] == 18,
            info5a["osVersionMinor"] == 3,
            info5a["uiDeviceSystemVersion"] == "18.3",
            info5a["sysctlOSProductVersion"] == "18.3",
            info5a["sysctlOSVersion"] == "22D63",
            info5a["targetFrameRateHz"] == 30,
            0.0 < float(info5a["displayLinkClampedMaxHz"]) <= 30.0,
            info5a["displayLinkClampedLegacyFPS"] == 30,
            info5a["displayLinkDefaultAddOK"] is True,
            info5a["inverseScreenValues"] is True,
            info5a["windowFixMethod"] == 1,
            abs(float(info5a["customScaler"]) - 1.75) < 1e-4,
            marker5a.exists(),
            info5b["safeModeActive"] is True,
            info5b["targetFrameRateHz"] == 0,
            info5b["inverseScreenValues"] is False,
            info5b["windowFixMethod"] == 0,
            abs(float(info5b["customScaler"]) - 1.0) < 1e-4,
            info5b["reportedIOSVersion"] == "automatic",
            info5b["osVersionMajor"] != 18,
            float(info5b["displayLinkClampedMaxHz"]) >= 119.0,
            info5b["displayLinkClampedLegacyFPS"] == 120,
            info5b["displayLinkDefaultAddOK"] is True,
            not marker5b.exists(),
            plist5_bytes_after == plist5_bytes_before,
        ]
        res5 = ScenarioResult(
            name="5. compat18_3 / fixed30 clamping & one-shot Safe Mode revert",
            passed=all(checks5),
            duration_sec=time.monotonic() - t4,
            details=json.dumps({
                "normal": info5a,
                "safeMode": info5b,
                "plistUnchanged": plist5_bytes_after == plist5_bytes_before,
            }, sort_keys=True),
        )
        return [(5, res5, [f"  Scenario 5 normal: {info5a}", f"  Scenario 5 safeMode: {info5b}"])]

    # Scenario 6: compat13_7 + iPhone12,5 + aligned Darwin 19.6.0 / xnu-6153 + App Attest isSupported=NO
    def run_s6() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        t5 = time.monotonic()
        isolated_home_6 = work_dir / "IsolatedHome6"
        plist6 = write_plist(
            isolated_home_6 / "Library/Containers/app.makedie.MacOver/PlayTools/app.makedie.harness.mockapp.plist",
            {"reportedIOSVersion": "compat13_7", "iosDeviceModel": "iPhone12,5"},
        )
        plist6_bytes_before = plist6.read_bytes()

        def env6(marker_path: Path, **extra: str) -> dict[str, str]:
            return make_env(isolated_home_6, plist6, work_dir / "tmp_s6", marker_path, **extra)

        marker6a, marker6b = work_dir / "marker_6a.txt", work_dir / "marker_6b.txt"
        proc6a, info6a = run_probe_json([str(target_bin)], env6(marker6a, HARNESS_GRACEFUL_EXIT="1"))
        proc6b, info6b = run_probe_json([str(target_bin)], env6(marker6b, PLAYTOOLS_SAFE_MODE="1", HARNESS_GRACEFUL_EXIT="1"))
        if proc6a.returncode != 0 or proc6b.returncode != 0:
            return fail_result(
                6,
                "6. compat13_7 / iPhone12,5 / 19.6.0 / App Attest & Safe Mode revert",
                t5,
                f"Sub-run rc=({proc6a.returncode}, {proc6b.returncode})\n"
                f"6a stdout={proc6a.stdout}\n6a stderr={proc6a.stderr}\n"
                f"6b stdout={proc6b.stdout}\n6b stderr={proc6b.stderr}",
            )

        plist6_bytes_after = plist6.read_bytes()
        checks6 = [
            info6a["safeModeActive"] is False,
            info6a["reportedIOSVersion"] == "compat13_7",
            info6a["osVersionMajor"] == 13,
            info6a["osVersionMinor"] == 7,
            info6a["uiDeviceSystemVersion"] == "13.7",
            info6a["sysctlOSProductVersion"] == "13.7",
            info6a["sysctlOSVersion"] == "17H35",
            info6a["sysctlOSRelease"] == "19.6.0",
            info6a["unameRelease"] == "19.6.0",
            "xnu-6153" in info6a["sysctlVersion"],
            "xnu-6153" in info6a["unameVersion"],
            info6a["sysctlMachine"] == "iPhone12,5",
            info6a["sysctlMibMachine"] == "iPhone12,5",
            info6a["syscallMachine"] == "iPhone12,5",
            *assert_true_keys(info6a, ["syscallWideArityOK", "syscallStatHidSysApps", "fsHidMacRoots", "displayLinkDefaultAddOK"]),
            info6a["unameMachine"] == "iPhone12,5",
            0.0 < float(info6a["displayLinkClampedMaxHz"]) <= 60.0,
            info6a["displayLinkClampedLegacyFPS"] == 60,
            (not info6a["appAttestLoaded"]) or (info6a["appAttestSupported"] is False),
            info6a["appAttestLoaded"] is False,
            info6a["availIOS16"] is False,
            info6a["uiColorWellLoaded"] is False,
            info6a["uiColorWellInClassList"] is False,
            marker6a.exists(),
            info6b["safeModeActive"] is True,
            info6b["reportedIOSVersion"] == "automatic",
            info6b["osVersionMajor"] != 13,
            *assert_true_keys(info6b, ["availIOS16", "uiColorWellLoaded", "uiColorWellInClassList"]),
            info6b["sysctlOSRelease"] != "19.6.0",
            info6b["unameRelease"] != "19.6.0",
            not marker6b.exists(),
            plist6_bytes_after == plist6_bytes_before,
        ]
        res6 = ScenarioResult(
            name="6. compat13_7 / iPhone12,5 / 19.6.0 / App Attest & Safe Mode revert",
            passed=all(checks6),
            duration_sec=time.monotonic() - t5,
            details=json.dumps({
                "normal": info6a,
                "safeMode": info6b,
                "plistUnchanged": plist6_bytes_after == plist6_bytes_before,
            }, sort_keys=True),
        )
        return [(6, res6, [f"  Scenario 6 normal: {info6a}", f"  Scenario 6 safeMode: {info6b}"])]

    # Scenario 7: AppBackups read-only virtualization, direct-probe hiding, Safe Mode bypass, absent backup safety
    def run_s7() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        t6 = time.monotonic()
        isolated_home_7 = work_dir / "IsolatedHome7"
        backup_dir_7 = isolated_home_7 / "Library/Containers/app.makedie.MacOver/AppBackups/app.makedie.harness.mockapp"
        backup_dir_7.mkdir(parents=True, exist_ok=True)
        backup_prov_7 = backup_dir_7 / "embedded.mobileprovision"
        backup_exec_7 = backup_dir_7 / "executable"
        backup_prov_bytes = b"MOCK_BACKUP_MOBILEPROVISION_101"
        backup_exec_bytes = b"BACKUP_EXEC_PAYLOAD_101"
        backup_prov_7.write_bytes(backup_prov_bytes)
        backup_exec_7.write_bytes(backup_exec_bytes)
        os.chmod(backup_exec_7, 0o755)
        write_plist(backup_dir_7 / "Info.plist", {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": "MockTarget",
            "CFBundleIdentifier": "app.makedie.harness.mockapp",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "MockTarget",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
        })
        write_plist(backup_dir_7 / "manifest.plist", {
            "CFBundleIdentifier": "app.makedie.harness.mockapp",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "PCInstallGeneration": "HARNESS-GEN-101",
        })
        unmanifested_dir_7 = isolated_home_7 / "UnmanifestedBackups"
        unmanifested_dir_7.mkdir(parents=True, exist_ok=True)
        (unmanifested_dir_7 / "embedded.mobileprovision").write_bytes(backup_prov_bytes)
        (unmanifested_dir_7 / "executable").write_bytes(backup_exec_bytes)
        plist7 = write_test_settings_plist(isolated_home_7, "app.makedie.harness.mockapp")

        def env7(marker_path: Path, backup_override: Path, **extra: str) -> dict[str, str]:
            return make_env(
                isolated_home_7,
                plist7,
                work_dir / "tmp_s7",
                marker_path,
                PLAYTOOLS_TEST_APP_BACKUPS_DIR=str(backup_override),
                **extra,
            )

        marker7a = work_dir / "marker_7a.txt"
        direct_probe_b64 = base64.b64encode(str(backup_prov_7).encode("utf-8")).decode("ascii")
        proc7a = run_cmd(
            [str(target_bin)],
            env=env7(
                marker7a,
                backup_dir_7,
                HARNESS_DIRECT_PROBE_B64=direct_probe_b64,
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        marker7b = work_dir / "marker_7b.txt"
        proc7b = run_cmd(
            [str(target_bin)],
            env=env7(
                marker7b,
                backup_dir_7,
                PLAYTOOLS_SAFE_MODE="1",
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        marker7c = work_dir / "marker_7c.txt"
        proc7c = run_cmd(
            [str(target_bin)],
            env=env7(
                marker7c,
                isolated_home_7 / "NonExistentBackups",
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        marker7d = work_dir / "marker_7d.txt"
        proc7d = run_cmd(
            [str(target_bin)],
            env=env7(
                marker7d,
                unmanifested_dir_7,
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        if (
            proc7a.returncode != 0
            or proc7b.returncode != 0
            or proc7c.returncode != 0
            or proc7d.returncode != 0
        ):
            return [(7, ScenarioResult(
                name="7. AppBackups read-only virtualization & direct-probe hiding",
                passed=False,
                duration_sec=time.monotonic() - t6,
                details=(
                    f"Sub-run rc=({proc7a.returncode}, {proc7b.returncode}, "
                    f"{proc7c.returncode}, {proc7d.returncode})\n"
                    f"7a stdout={proc7a.stdout}\n7a stderr={proc7a.stderr}\n"
                    f"7b stdout={proc7b.stdout}\n7b stderr={proc7b.stderr}\n"
                    f"7c stdout={proc7c.stdout}\n7c stderr={proc7c.stderr}\n"
                    f"7d stdout={proc7d.stdout}\n7d stderr={proc7d.stderr}"
                ),
            ), [])]

        info7a = parse_harness_json(proc7a.stdout)
        info7b = parse_harness_json(proc7b.stdout)
        info7c = parse_harness_json(proc7c.stdout)
        info7d = parse_harness_json(proc7d.stdout)
        checks7 = [
            info7a["safeModeActive"] is False,
            info7a["provPath"].endswith("/embedded.mobileprovision"),
            "/var/containers/Bundle/Application/" in info7a["provPath"],
            info7a["provURLPath"] == info7a["provPath"],
            info7a["cfProvURLPath"] == info7a["provPath"],
            info7a["provFMExists"] is True,
            info7a["provNSDataText"] == "MOCK_BACKUP_MOBILEPROVISION_101",
            info7a["provNSStringText"] == "MOCK_BACKUP_MOBILEPROVISION_101",
            info7a["provPosixText"] == "MOCK_BACKUP_MOBILEPROVISION_101",
            info7a["provGetPath"] == info7a["provPath"],
            info7a["provRealpath"] == info7a["provPath"],
            info7a["provWriteAccessAllowed"] is False,
            info7a["execPosixPrefix"] == "BACKUP_EXEC_PAYLOAD_101",
            info7a["execGetPath"] == info7a["bundleExecutablePath"],
            "/var/containers/Bundle/Application/" in info7a["bundleExecutablePath"],
            info7a["directBackupStatBlocked"] is True,
            info7a["directBackupOpenBlocked"] is True,
            info7a["directBackupFMBlocked"] is True,
            backup_prov_7.read_bytes() == backup_prov_bytes,
            backup_exec_7.read_bytes() == backup_exec_bytes,
            info7b["safeModeActive"] is True,
            info7b["provPath"] == "",
            info7b["cfProvURLPath"] == "",
            info7b["provFMExists"] is False,
            info7b["provPosixText"] == "",
            info7b["execPosixPrefix"] != "BACKUP_EXEC_PAYLOAD_101",
            info7c["safeModeActive"] is False,
            info7c["provPath"] == "",
            info7c["provURLPath"] == "",
            info7c["cfProvURLPath"] == "",
            info7c["provFMExists"] is False,
            info7c["provPosixText"] == "",
            info7c["execPosixPrefix"] != "BACKUP_EXEC_PAYLOAD_101",
            info7d["safeModeActive"] is False,
            info7d["provPath"] == "",
            info7d["provFMExists"] is False,
            info7d["provPosixText"] == "",
            info7d["execPosixPrefix"] != "BACKUP_EXEC_PAYLOAD_101",
        ]
        res7 = ScenarioResult(
            name="7. AppBackups read-only virtualization & direct-probe hiding",
            passed=all(checks7),
            duration_sec=time.monotonic() - t6,
            details=json.dumps(
                {
                    "withBackups": info7a,
                    "safeMode": info7b,
                    "absentBackups": info7c,
                    "unmanifestedBackups": info7d,
                },
                sort_keys=True,
            ),
        )
        return [(7, res7, [
            f"  Scenario 7 withBackups: {info7a}",
            f"  Scenario 7 safeMode: {info7b}",
            f"  Scenario 7 absentBackups: {info7c}",
        ])]

    # Scenario 8: Original iOS Mach-O executable in AppBackups -> vm_read_overwrite(mh0) matches DiskHeader byte-for-byte,
    # while spoofed LC_CODE_SIGNATURE stays bounded to the live binary's mapped __LINKEDIT span.
    def run_s8() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert target_bin is not None
        t7 = time.monotonic()
        isolated_home_8 = work_dir / "IsolatedHome8"
        backup_dir_8 = isolated_home_8 / "Library/Containers/app.makedie.MacOver/AppBackups/app.makedie.harness.mockapp"
        backup_dir_8.mkdir(parents=True, exist_ok=True)
        orig_exec_bytes = target_bin.read_bytes()
        magic_val, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", orig_exec_bytes, 0)
        assert magic_val == 0xFEEDFACF

        linkedit_fileoff: Optional[int] = None
        linkedit_mapped_span: Optional[int] = None
        orig_cs_offset: Optional[int] = None
        cs_dataoff: Optional[int] = None
        orig_cs_size = 0
        plat_offset: Optional[int] = None
        lc_pos = 32
        for _ in range(ncmds):
            if lc_pos + 8 > 32 + sizeofcmds:
                break
            cmd, cmdsize = struct.unpack_from("<II", orig_exec_bytes, lc_pos)
            if cmd == 0x19 and cmdsize >= 72:  # LC_SEGMENT_64
                segname = orig_exec_bytes[lc_pos + 8:lc_pos + 24].split(b"\x00", 1)[0]
                if segname == b"__LINKEDIT":
                    _, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", orig_exec_bytes, lc_pos + 24)
                    rounded_file = (filesize + 16383) & ~16383
                    linkedit_fileoff = fileoff
                    linkedit_mapped_span = min(vmsize, rounded_file)
            elif cmd == 0x32 and cmdsize >= 24 and plat_offset is None:  # LC_BUILD_VERSION
                plat_offset = lc_pos + 8
            elif cmd == 0x1D and cmdsize >= 16 and orig_cs_offset is None:  # LC_CODE_SIGNATURE
                cs_dataoff, orig_cs_size = struct.unpack_from("<II", orig_exec_bytes, lc_pos + 8)
                orig_cs_offset = lc_pos + 12
            lc_pos += cmdsize
        assert linkedit_fileoff is not None and linkedit_mapped_span is not None
        assert plat_offset is not None and orig_cs_offset is not None and cs_dataoff is not None
        max_safe_cs_size = linkedit_mapped_span - (cs_dataoff - linkedit_fileoff)
        expected_backup_cs_size = orig_cs_size + 128 if orig_cs_size + 128 <= max_safe_cs_size else orig_cs_size - 64
        assert expected_backup_cs_size > 0 and expected_backup_cs_size != orig_cs_size

        def make_patched_backup(cs_datasize: int) -> bytes:
            raw = bytearray(orig_exec_bytes)
            struct.pack_into("<I", raw, plat_offset, 2)  # PLATFORM_IOS
            struct.pack_into("<I", raw, orig_cs_offset, cs_datasize)
            extra = cs_datasize - orig_cs_size
            if extra > 0:
                raw.extend(b"\x00" * extra)
            return bytes(raw)

        backup_exec_8 = backup_dir_8 / "executable"
        write_plist(backup_dir_8 / "manifest.plist", {
            "CFBundleIdentifier": "app.makedie.harness.mockapp",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "PCInstallGeneration": "HARNESS-GEN-101",
        })
        plist8 = write_test_settings_plist(isolated_home_8, "app.makedie.harness.mockapp")

        def run_s8_case(exec_bytes: bytes, marker_name: str) -> tuple[Optional[subprocess.CompletedProcess[str]], dict]:
            backup_exec_8.write_bytes(exec_bytes)
            os.chmod(backup_exec_8, 0o755)
            env8 = make_env(
                isolated_home_8,
                plist8,
                work_dir / "tmp_s8",
                work_dir / marker_name,
                PLAYTOOLS_TEST_APP_BACKUPS_DIR=str(backup_dir_8),
                HARNESS_GRACEFUL_EXIT="1",
            )
            proc = run_cmd([str(target_bin)], env=env8, check=False)
            if proc.returncode != 0:
                return proc, {}
            return None, parse_harness_json(proc.stdout)

        # 8a: In-bounds backup LC_CODE_SIGNATURE spoof succeeds and preserves disk/memory parity.
        fail_proc, info8a = run_s8_case(make_patched_backup(expected_backup_cs_size), "marker_8a.txt")
        if fail_proc is not None:
            return [(8, ScenarioResult(
                name="8. AppBackups Mach-O MemoryHeader vs DiskHeader byte parity",
                passed=False,
                duration_sec=time.monotonic() - t7,
                details=f"Exit code {fail_proc.returncode}\nstdout={fail_proc.stdout}\nstderr={fail_proc.stderr}",
            ), [])]
        checks8a = [
            info8a["safeModeActive"] is False,
            info8a["diskHeaderPlatform"] == 2,
            info8a["machVmMh0Platform"] == 2,
            info8a["diskHeaderMatchesMemory"] is True,
            info8a["diskCodeSigSize"] == expected_backup_cs_size,
            info8a["directMemCodeSigSize"] == expected_backup_cs_size,
        ]

        # 8b: Oversized backup LC_CODE_SIGNATURE stays bounded to live mapped __LINKEDIT range.
        oversized_cs_size = orig_cs_size + 65536
        fail_proc_b, info8b = run_s8_case(make_patched_backup(oversized_cs_size), "marker_8b.txt")
        if fail_proc_b is not None:
            return [(8, ScenarioResult(
                name="8. AppBackups Mach-O MemoryHeader vs DiskHeader byte parity",
                passed=False,
                duration_sec=time.monotonic() - t7,
                details=(
                    f"Exit code {fail_proc_b.returncode}\n"
                    f"stdout={fail_proc_b.stdout}\nstderr={fail_proc_b.stderr}"
                ),
            ), [])]
        checks8b = [
            info8b["safeModeActive"] is False,
            info8b["diskHeaderPlatform"] == 2,
            info8b["diskHeaderMatchesMemory"] is True,
            info8b["diskCodeSigSize"] == oversized_cs_size,
            info8b["directMemCodeSigSize"] == orig_cs_size,
        ]

        res8 = ScenarioResult(
            name="8. AppBackups Mach-O MemoryHeader vs DiskHeader byte parity",
            passed=all(checks8a + checks8b),
            duration_sec=time.monotonic() - t7,
            details=json.dumps({"inBounds": info8a, "boundedGuard": info8b}, sort_keys=True),
        )
        return [(8, res8, [f"  Scenario 8 inBounds: {info8a}", f"  Scenario 8 boundedGuard: {info8b}"])]

    # Scenario 9: Opt-in inline ARM64 svc #0x80 brk patching + EXC_BREAKPOINT dispatch + Safe Mode passthrough.
    def run_s9() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert patched_info is not None
        patched_bin, orig_sha, patched_sha, svc_sites, _ = patched_info
        t8 = time.monotonic()
        SVC_INSN = 0xD4001001
        BRK_INSN = 0xD42A0E80

        isolated_home_9 = work_dir / "IsolatedHome9"
        isolated_home_9.mkdir(parents=True, exist_ok=True)
        plist9 = write_test_settings_plist(isolated_home_9, "app.makedie.harness.mockapp")
        manifest_dir_9 = isolated_home_9 / "Library/Containers/app.makedie.MacOver/SVCPatches"
        manifest_dir_9.mkdir(parents=True, exist_ok=True)
        manifest_path_9 = manifest_dir_9 / "app.makedie.harness.mockapp.json"
        manifest_path_9.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "bundleIdentifier": "app.makedie.harness.mockapp",
                    "originalInstruction": SVC_INSN,
                    "patchInstruction": BRK_INSN,
                    "files": [
                        {
                            "relativePath": "MockTarget",
                            "originalSHA256": orig_sha,
                            "patchedSHA256": patched_sha,
                            "sites": svc_sites,
                        }
                    ],
                },
                indent=2,
            ) + "\n",
            encoding="utf-8",
        )

        def env9(marker_path: Path, **extra: str) -> dict[str, str]:
            return make_env(
                isolated_home_9,
                plist9,
                work_dir / "tmp_s9",
                marker_path,
                PLAYTOOLS_TEST_SVC_MANIFEST=str(manifest_path_9),
                **extra,
            )

        marker9a = work_dir / "marker_9a.txt"
        svc_probe_b64 = base64.b64encode(str(manifest_path_9).encode("utf-8")).decode("ascii")
        proc9a = run_cmd(
            [str(patched_bin)],
            env=env9(
                marker9a,
                HARNESS_TEST_INLINE_SVC="1",
                HARNESS_DIRECT_PROBE_B64=svc_probe_b64,
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        marker9b = work_dir / "marker_9b.txt"
        proc9b = run_cmd(
            [str(patched_bin)],
            env=env9(
                marker9b,
                HARNESS_TEST_INLINE_SVC="1",
                PLAYTOOLS_SAFE_MODE="1",
                HARNESS_GRACEFUL_EXIT="1",
            ),
            check=False,
        )
        if proc9a.returncode != 0 or proc9b.returncode != 0:
            return [(9, ScenarioResult(
                name="9. Opt-in inline svc #0x80 interception & Safe Mode passthrough",
                passed=False,
                duration_sec=time.monotonic() - t8,
                details=(
                    f"Sub-run rc=({proc9a.returncode}, {proc9b.returncode})\n"
                    f"9a stdout={proc9a.stdout}\n9a stderr={proc9a.stderr}\n"
                    f"9b stdout={proc9b.stdout}\n9b stderr={proc9b.stderr}"
                ),
            ), [])]

        info9a = parse_harness_json(proc9a.stdout)
        info9b = parse_harness_json(proc9b.stdout)
        checks9 = [
            info9a["safeModeActive"] is False,
            info9a["inlineSvcMachine"] == info9a["sysctlMachine"] and len(info9a["inlineSvcMachine"]) > 0,
            info9a["inlineSvcStatHidSysApps"] is True,
            info9a["inlineSvcSysVerIsIOS"] is True,
            info9a["inlineSvcCodeReadRestored"] is True,
            info9a.get("svcNoDeadlockOK") is True,
            info9a["directBackupStatBlocked"] is True,
            info9a["directBackupOpenBlocked"] is True,
            info9a["directBackupFMBlocked"] is True,
            info9b["safeModeActive"] is True,
            info9b["inlineSvcStatHidSysApps"] is False,
            len(info9b["inlineSvcMachine"]) > 0 and info9b["inlineSvcMachine"] != info9a["sysctlMachine"],
        ]
        res9 = ScenarioResult(
            name="9. Opt-in inline svc #0x80 interception & Safe Mode passthrough",
            passed=all(checks9),
            duration_sec=time.monotonic() - t8,
            details=json.dumps({"siteCount": len(svc_sites), "normal": info9a, "safeMode": info9b}, sort_keys=True),
        )
        return [(9, res9, [f"  Scenario 9 normal: {info9a}", f"  Scenario 9 safeMode: {info9b}"])]

    # Scenario 10: 99-check anti-detection & contract hardening (Strict Mode early bypass, A02, A03, A04, A14, A15, procargs, pidpath, CoreMotion/A10/C05, C10, C14)
    def run_s10() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert patched_info is not None
        patched_bin, _, _, _, shared_manifest_path = patched_info
        t9 = time.monotonic()
        isolated_home_10 = work_dir / "IsolatedHome10"
        isolated_home_10.mkdir(parents=True, exist_ok=True)
        plist10 = write_plist(
            isolated_home_10 / "Library/Containers/app.makedie.MacOver/PlayTools/app.makedie.harness.mockapp.plist",
            {
                "bypass": False,
                "strictEmulationMode": True,
                "strictViewportOrientation": "landscape",
                "strictViewportScaleMode": "fitScreen",
                "playChain": True,
            },
        )
        env10 = make_env(
            isolated_home_10, plist10, work_dir / "tmp_s10", work_dir / "marker_10.txt",
            PLAYTOOLS_TEST_SVC_MANIFEST=str(shared_manifest_path),
            HARNESS_TEST_SCENARIO10="1",
            HARNESS_TEST_INLINE_SVC="1",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.mockapp",
            HARNESS_GRACEFUL_EXIT="1",
        )
        proc10, info10 = run_probe_json([str(patched_bin)], env10)
        if proc10.returncode != 0:
            return fail_result(
                10,
                "10. 99-check anti-detection & Strict Mode hardening",
                t9,
                f"rc={proc10.returncode}\nstdout={proc10.stdout}\nstderr={proc10.stderr}",
            )

        checks10 = [
            info10["safeModeActive"] is False,
            info10["inlineSvcMachine"] == info10["sysctlMachine"] and len(info10["inlineSvcMachine"]) > 0,
            *assert_true_keys(info10, [
                "s10StrictBypassEarlyOK",
                "s10DeepUnwindHidMacPaths",
                "s10PlayChainOpaqueRefOK",
                "s10PlayChainForeignGroupBlocked",
                "s10PlayChainSEExportBlocked",
                "s10WebKitVFileHidden",
                "s10MsgForwardSwizzleOK",
                "s10WKHandlesSchemePoisonOK",
                "s10AppIvarUinsNotHiddenOK",
                "s10UIKitBundleForClassOK",
                "s10DesktopFontsHidden",
                "s10DscVersionedHidden",
                "s10FinderHidden",
                "s10ProcArgsHidSandboxId",
                "s10SelfPidpathVirtual",
                "s10CoreMotionGenuineAndEpochOK",
                "s10AltimeterContractOK",
                "s10UnixRelativeSocketOK",
                "s10ExceptionPortsHidden",
                "s10SysctlCacheTopologyOK",
            ]),
        ]
        res10 = ScenarioResult(
            name="10. 99-check anti-detection & Strict Mode hardening",
            passed=all(checks10),
            duration_sec=time.monotonic() - t9,
            details=json.dumps({
                "inlineSvcMachine": info10["inlineSvcMachine"],
                "sysctlMachine": info10["sysctlMachine"],
                **{k: v for k, v in info10.items() if k.startswith("s10")},
            }, sort_keys=True),
        )
        return [(10, res10, [f"  Scenario 10 payload: { {k: v for k, v in info10.items() if k.startswith('s10')} }"])]

    # Scenario 11: 1.0.4 audit & detect-v2 parity checks
    def run_s11() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert patched_info is not None
        patched_bin, _, _, _, shared_manifest_path = patched_info
        t10 = time.monotonic()
        isolated_root_11 = work_dir / "IsolatedHome11"
        container_data_11, plist11 = prepare_isolated_runtime(
            isolated_root_11,
            "app.makedie.harness.mockapp",
            {
                "bypass": False,
                "strictEmulationMode": True,
                "strictViewportOrientation": "landscape",
                "strictViewportScaleMode": "fitScreen",
                "playChain": True,
            },
        )
        downloads_link_11 = container_data_11 / "Downloads"
        if not downloads_link_11.exists() and not downloads_link_11.is_symlink():
            os.symlink("/Users/example/Downloads", str(downloads_link_11))
        write_plist(
            isolated_root_11 / "Library/Containers/app.makedie.MacOver/Entitlements/app.makedie.harness.mockapp.plist",
            {"com.apple.security.application-groups": ["group.app.makedie.harness.shared"]},
        )
        assert plist11 is not None
        env11 = make_env(
            container_data_11, plist11, work_dir / "tmp_s11", work_dir / "marker_11.txt",
            PLAYTOOLS_TEST_SVC_MANIFEST=str(shared_manifest_path),
            HARNESS_TEST_SCENARIO11="1",
            HARNESS_TEST_INLINE_SVC="1",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.mockapp",
            HARNESS_GRACEFUL_EXIT="1",
        )
        proc11, info11 = run_probe_json([str(patched_bin)], env11)
        if proc11.returncode != 0:
            return fail_result(
                11,
                "11. 1.0.4 audit & detect-v2 parity checks",
                t10,
                f"rc={proc11.returncode}\nstdout={proc11.stdout}\nstderr={proc11.stderr}",
            )

        checks11 = [
            info11["safeModeActive"] is False,
            info11["inlineSvcMachine"] == info11["sysctlMachine"] and len(info11["inlineSvcMachine"]) > 0,
            *assert_true_keys(info11, [
                "s11ProcPidPathInfoOK",
                "s11SmallCapExcPortsOK",
                "s11CoreMotionCrossCompareOK",
                "s11PlayChainAppGroupAndSEOK",
                "s11CatalystImpUnwrapOK",
                "s11SwiftMangledHiddenOK",
                "s11NetIfListHiddenOK",
                "s11CacheL2AlignedOK",
                "s11GidNotStaffOK",
                "s11MonacoFontHiddenOK",
                "s11FileRefAndFsgetpathOK",
                "s11MGCopyAnswerWithErrorOK",
                "s11AudioAndUTTypeHiddenOK",
                "s11SwapZeroOK",
                "s11SandboxDlsymOK",
                "s11CoreMotionPullCacheOK",
                "s11MigHostAndTaskOK",
                "s11BootstrapBlockedOK",
                "s11SysctlSwapAndTreeOK",
                "s11ResponsibilitySelfOK",
                "s11LsAsnHiddenOK",
                "s11ObjcMetaAndReqHiddenOK",
                "s11Round1DlsymAndProcOK",
                "s11Round1VolumeAndCodeResOK",
                "s11Round1AppKitAndSuperBlobOK",
                "s11Round2CGAndHIDBlockedOK",
                "s11Round2FontsAndDlopenOK",
                "s11Round2MigThreadNetIopsOK",
                "s11Round3SignKernelCsrOK",
                "s11Round3DyldHandleUnwindOK",
                "s11Round3FsCasePathsAndIORegOK",
                "s11V105Batch2OK",
            ]),
        ]
        res11 = ScenarioResult(
            name="11. 1.0.4 audit & detect-v2 parity checks",
            passed=all(checks11),
            duration_sec=time.monotonic() - t10,
            details=json.dumps({
                "inlineSvcMachine": info11["inlineSvcMachine"],
                "sysctlMachine": info11["sysctlMachine"],
                **{k: v for k, v in info11.items() if k.startswith("s11")},
                "s11B2Detail": info11.get("s11B2Detail", ""),
            }, sort_keys=True),
        )
        return [(11, res11, [f"  Scenario 11 payload: { {k: v for k, v in info11.items() if k.startswith('s11')} }"])]

    # Scenario 12: compat13_7 parity (freadlink, ExtensionKit, Metal 2.3 gate, AGX IORegistry)
    def run_s12() -> list[tuple[int, ScenarioResult, list[str]]]:
        assert patched_info is not None
        patched_bin, _, _, _, shared_manifest_path = patched_info
        t12 = time.monotonic()
        isolated_root_12 = work_dir / "IsolatedHome12"
        container_data_12, plist12 = prepare_isolated_runtime(
            isolated_root_12,
            "app.makedie.harness.mockapp",
            {
                "bypass": False,
                "strictEmulationMode": True,
                "strictViewportOrientation": "landscape",
                "strictViewportScaleMode": "fitScreen",
                "reportedIOSVersion": "compat13_7",
                "playChain": True,
            },
        )
        assert plist12 is not None
        env12 = make_env(
            container_data_12, plist12, work_dir / "tmp_s12", work_dir / "marker_12.txt",
            PLAYTOOLS_TEST_SVC_MANIFEST=str(shared_manifest_path),
            HARNESS_TEST_SCENARIO12="1",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.mockapp",
            HARNESS_GRACEFUL_EXIT="1",
        )
        proc12, info12 = run_probe_json([str(patched_bin)], env12)
        if proc12.returncode != 0:
            return fail_result(
                12,
                "12. compat13_7 parity (freadlink, ExtensionKit, Metal 2.3 gate, AGX IORegistry)",
                t12,
                f"rc={proc12.returncode}\nstdout={proc12.stdout}\nstderr={proc12.stderr}",
            )

        checks12 = [
            info12["safeModeActive"] is False,
            info12["reportedIOSVersion"] == "compat13_7",
            *assert_true_keys(info12, [
                "s12FreadlinkHiddenOK",
                "s12ExtensionKitHiddenOK",
                "s12MetalCompat13GateOK",
                "s12IORegGpuSanitizedOK",
                "s12Post13EpochCleanOK",
                "s12Round1JscCAPICleanOK",
                "s12Round1ReflectionParityOK",
                "s12Round2Compat13EpochOK",
                "s12Round3IcuSwiftAvailOK",
            ]),
        ]
        res12 = ScenarioResult(
            name="12. compat13_7 parity (freadlink, ExtensionKit, Metal 2.3 gate, AGX IORegistry)",
            passed=all(checks12),
            duration_sec=time.monotonic() - t12,
            details=json.dumps({
                "reportedIOSVersion": info12["reportedIOSVersion"],
                **{k: v for k, v in info12.items() if k.startswith("s12")},
            }, sort_keys=True),
        )
        return [(12, res12, [f"  Scenario 12 payload: { {k: v for k, v in info12.items() if k.startswith('s12')} }"])]

    # Scenario 13: Two-table (-Wl,-no_fixup_chains) un-stubbed non-lazy GOT restoration
    def run_s13() -> list[tuple[int, ScenarioResult, list[str]]]:
        t13 = time.monotonic()
        two_src = r'''
@import Foundation;
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/task_info.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern intptr_t pt_two_syscall(int, ...) __asm("_syscall");

static BOOL find_dylib_text_range(const char *dylib_suffix, uintptr_t *out_start, uintptr_t *out_end) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (mh == NULL || mh->magic != MH_MAGIC_64) continue;
        const uint8_t *base = (const uint8_t *)mh;
        size_t total = sizeof(struct mach_header_64) + (size_t)mh->sizeofcmds;
        size_t off = sizeof(struct mach_header_64);
        BOOL matched_id = NO;
        uintptr_t slide = 0;
        BOOL has_slide = NO;
        uintptr_t tstart = 0, tend = 0;
        for (uint32_t c = 0; c < mh->ncmds && off + sizeof(struct load_command) <= total; c++) {
            const struct load_command *lc = (const struct load_command *)(base + off);
            if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) break;
            if (lc->cmd == LC_ID_DYLIB && lc->cmdsize >= sizeof(struct dylib_command)) {
                const struct dylib_command *dc = (const struct dylib_command *)lc;
                uint32_t noff = dc->dylib.name.offset;
                if (noff < lc->cmdsize) {
                    const char *name = (const char *)lc + noff;
                    if (strstr(name, dylib_suffix) != NULL &&
                        (strncmp(name, "/usr/lib/", 9) == 0 || strncmp(name, "/System/Library/", 16) == 0)) {
                        matched_id = YES;
                    }
                }
            } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strcmp(seg->segname, "__TEXT") == 0) {
                    slide = (uintptr_t)mh - (uintptr_t)seg->vmaddr;
                    has_slide = YES;
                    const struct section_64 *sects = (const struct section_64 *)(seg + 1);
                    for (uint32_t s = 0; s < seg->nsects; s++) {
                        if (strcmp(sects[s].sectname, "__text") == 0) {
                            tstart = (uintptr_t)sects[s].addr + slide;
                            tend = tstart + (uintptr_t)sects[s].size;
                            break;
                        }
                    }
                }
            }
            off += lc->cmdsize;
        }
        if (matched_id && has_slide && tstart != 0 && tend > tstart) {
            *out_start = tstart;
            *out_end = tend;
            return YES;
        }
    }
    return NO;
}

static BOOL check_ptr_in_dylib(const void *ptr, const char *dylib_suffix) {
    uintptr_t s = 0, e = 0;
    if (ptr == NULL || !find_dylib_text_range(dylib_suffix, &s, &e)) {
        return NO;
    }
    uintptr_t p = (uintptr_t)ptr;
    return (p >= s && p <= e);
}

int main(void) {
    @autoreleasepool {
        void *volatile p_getenv = (void *)&getenv;
        void *volatile p_open = (void *)&open;
        void *volatile p_sysctl = (void *)&sysctl;
        void *volatile p_dlsym = (void *)&dlsym;
        void *volatile p_syscall = (void *)&pt_two_syscall;
        void *volatile p_stat = (void *)&stat;
        void *volatile p_lstat = (void *)&lstat;

        // Direct calls through __stubs -> __la_symbol_ptr must still route through PlayTools
        errno = 0;
        int open_rc = open("/System/Applications", O_RDONLY);
        BOOL open_spoofed = (open_rc == -1 && errno == ENOENT);

        char machine[64] = {0};
        size_t mlen = sizeof(machine);
        int mib[2] = {CTL_HW, HW_MACHINE};
        BOOL sysctl_spoofed = (sysctl(mib, 2, machine, &mlen, NULL, 0) == 0 &&
                               (strncmp(machine, "iPad", 4) == 0 || strncmp(machine, "iPhone", 6) == 0));

        void *cg_sym = dlsym(RTLD_DEFAULT, "CGMainDisplayID");
        BOOL dlsym_spoofed = (cg_sym == NULL);

        const char *dyld_ins = getenv("PLAYTOOLS_SETTINGS_PLIST");
        const char *pt_hidden_env = getenv("HARNESS_VISIBLE_ENV");
        BOOL getenv_scrubbed = (dyld_ins == NULL && pt_hidden_env != NULL && strcmp(pt_hidden_env, "visible_ok") == 0);

        BOOL uuid_ok = NO;
        task_dyld_info_data_t dyld_info = {0};
        mach_msg_type_number_t dyld_cnt = TASK_DYLD_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyld_info, &dyld_cnt) == KERN_SUCCESS &&
            dyld_info.all_image_info_addr != 0) {
            const struct dyld_all_image_infos *infos =
                (const struct dyld_all_image_infos *)(uintptr_t)dyld_info.all_image_info_addr;
            if (infos->uuidArray != NULL && infos->uuidArrayCount > 0) {
                uuid_ok = YES;
            }
        }

        BOOL ptr_getenv_ok = check_ptr_in_dylib(p_getenv, "libsystem_c.dylib");
        BOOL ptr_sysctl_ok = check_ptr_in_dylib(p_sysctl, "libsystem_c.dylib");
        BOOL ptr_open_ok = check_ptr_in_dylib(p_open, "libsystem_kernel.dylib");
        BOOL ptr_syscall_ok = check_ptr_in_dylib(p_syscall, "libsystem_kernel.dylib");
        BOOL ptr_stat_ok = check_ptr_in_dylib(p_stat, "libsystem_kernel.dylib");
        BOOL ptr_lstat_ok = check_ptr_in_dylib(p_lstat, "libsystem_kernel.dylib");
        BOOL ptr_dlsym_ok = check_ptr_in_dylib(p_dlsym, "libdyld.dylib");

        BOOL vm_read_lazy_sanitized_ok = NO;
        extern const struct mach_header_64 _mh_execute_header;
        unsigned long la_sz = 0;
        uint8_t *la_ptr = NULL;
        const uint8_t *mh_base = (const uint8_t *)&_mh_execute_header;
        intptr_t mh_slide = _dyld_get_image_vmaddr_slide(0);
        size_t total_cmds = sizeof(struct mach_header_64) + (size_t)_mh_execute_header.sizeofcmds;
        size_t lc_off = sizeof(struct mach_header_64);
        for (uint32_t ci = 0; ci < _mh_execute_header.ncmds && lc_off + sizeof(struct load_command) <= total_cmds; ci++) {
            const struct load_command *lc = (const struct load_command *)(mh_base + lc_off);
            if (lc->cmdsize < sizeof(struct load_command) || lc_off + lc->cmdsize > total_cmds) break;
            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                const struct section_64 *sects = (const struct section_64 *)(seg + 1);
                for (uint32_t si = 0; si < seg->nsects; si++) {
                    if ((sects[si].flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS && sects[si].size >= sizeof(void *)) {
                        la_ptr = (uint8_t *)((uintptr_t)sects[si].addr + (uintptr_t)mh_slide);
                        la_sz = (unsigned long)sects[si].size;
                        break;
                    }
                }
            }
            if (la_ptr != NULL) break;
            lc_off += lc->cmdsize;
        }
        if (la_ptr != NULL && la_sz >= sizeof(void *)) {
            NSMutableData *laReadBuf = [NSMutableData dataWithLength:la_sz];
            mach_vm_size_t laOut = 0;
            if (mach_vm_read_overwrite(mach_task_self(),
                                       (mach_vm_address_t)(uintptr_t)la_ptr,
                                       (mach_vm_size_t)la_sz,
                                       (mach_vm_address_t)(uintptr_t)laReadBuf.mutableBytes,
                                       &laOut) == KERN_SUCCESS &&
                laOut == la_sz) {
                const void * const *lslots = (const void * const *)laReadBuf.bytes;
                size_t nlslots = (size_t)laOut / sizeof(void *);
                BOOL memEqual = (memcmp(la_ptr, laReadBuf.bytes, (size_t)la_sz) == 0);
                BOOL noLeakedHookOwner = YES;
                BOOL sawLibSys = NO;
                for (size_t lk = 0; lk < nlslots; lk++) {
                    if (lslots[lk] == NULL) continue;
                    Dl_info ldi = {0};
                    if (dladdr(lslots[lk], &ldi) != 0 && ldi.dli_fname != NULL) {
                        if (strstr(ldi.dli_fname, "PlayTools") != NULL ||
                            strstr(ldi.dli_fname, "AKInterface") != NULL ||
                            strstr(ldi.dli_fname, "UserPlugins") != NULL) {
                            noLeakedHookOwner = NO;
                        }
                        if (strstr(ldi.dli_fname, "libsystem_kernel.dylib") != NULL ||
                            strstr(ldi.dli_fname, "libsystem_c.dylib") != NULL) {
                            sawLibSys = YES;
                        }
                    }
                }
                vm_read_lazy_sanitized_ok = (memEqual && noLeakedHookOwner && sawLibSys);
            }
        }

        NSDictionary *out = @{
            @"openSpoofed": @(open_spoofed),
            @"sysctlSpoofed": @(sysctl_spoofed),
            @"dlsymSpoofed": @(dlsym_spoofed),
            @"getenvScrubbed": @(getenv_scrubbed),
            @"uuidArrayOK": @(uuid_ok),
            @"ptrGetenvOK": @(ptr_getenv_ok),
            @"ptrSysctlOK": @(ptr_sysctl_ok),
            @"ptrOpenOK": @(ptr_open_ok),
            @"ptrSyscallOK": @(ptr_syscall_ok),
            @"ptrStatOK": @(ptr_stat_ok),
            @"ptrLstatOK": @(ptr_lstat_ok),
            @"ptrDlsymOK": @(ptr_dlsym_ok),
            @"vmReadLazySanitizedOK": @(vm_read_lazy_sanitized_ok),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        tool_env13, _, _, _, two_bin = build_probe_bundle(
            work_dir,
            "MockTwoTable",
            "app.makedie.harness.twotable",
            playtools_fw,
            build_cache,
            "MockTwoTable.m",
            two_src,
            target="arm64-apple-ios13.1-macabi",
            frameworks=("Foundation",),
            playtools_link="framework",
            ios_support=False,
            rpath_executable_frameworks=False,
            info_plist_overrides={
                "CFBundleDevelopmentRegion": "en",
                "CFBundleInfoDictionaryVersion": "6.0",
            },
            extra_flags=("-Wl,-no_fixup_chains",),
        )

        otool_l = run_cmd(["xcrun", "otool", "-lv", str(two_bin)], env=tool_env13).stdout
        has_two_table_sections = (
            "S_NON_LAZY_SYMBOL_POINTERS" in otool_l and "S_LAZY_SYMBOL_POINTERS" in otool_l
        )

        data_home_13, plist13 = prepare_isolated_runtime(
            work_dir / "IsolatedHome13",
            "app.makedie.harness.twotable",
            {"bypass": True},
        )
        assert plist13 is not None
        env13 = make_env(
            data_home_13, plist13, work_dir / "tmp_s13", work_dir / "marker_13.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.twotable",
            HARNESS_VISIBLE_ENV="visible_ok",
        )
        proc13, info13 = run_probe_json([str(two_bin)], env13)

        env13_off = dict(env13)
        env13_off["DISABLE_PLAYSHADOW_BYPASS"] = "1"
        proc13_off = run_cmd([str(two_bin)], env=env13_off, check=False)

        if proc13.returncode != 0 or proc13_off.returncode != 0:
            return fail_result(
                13,
                "13. Two-table non-lazy GOT pointer restoration",
                t13,
                f"rc={proc13.returncode} rc_off={proc13_off.returncode}\nstdout={proc13.stdout}\nstderr={proc13.stderr}",
            )

        checks13 = [
            has_two_table_sections is True,
            *assert_true_keys(info13, [
                "openSpoofed",
                "sysctlSpoofed",
                "dlsymSpoofed",
                "getenvScrubbed",
                "uuidArrayOK",
                "ptrGetenvOK",
                "ptrSysctlOK",
                "ptrOpenOK",
                "ptrSyscallOK",
                "ptrStatOK",
                "ptrLstatOK",
                "ptrDlsymOK",
                "vmReadLazySanitizedOK",
            ]),
            proc13_off.returncode == 0,
        ]
        res13 = ScenarioResult(
            name="13. Two-table non-lazy GOT pointer restoration",
            passed=all(checks13),
            duration_sec=time.monotonic() - t13,
            details=json.dumps({
                "hasTwoTableSections": has_two_table_sections,
                "bypassOffRC": proc13_off.returncode,
                **info13,
            }, sort_keys=True),
        )
        return [(13, res13, [f"  Scenario 13 payload: { {'hasTwoTableSections': has_two_table_sections, **info13} }"])]

    # Scenario 14: Per-app isolated custom CA SecTrust injection, host scoping, proxy cloaking & Safe Mode.
    def run_s14() -> list[tuple[int, ScenarioResult, list[str]]]:
        t14 = time.monotonic()
        mitm_dir = work_dir / "Scenario14MITM"
        mitm_dir.mkdir(parents=True, exist_ok=True)

        ca_key = mitm_dir / "ca.key"
        ca_pem = mitm_dir / "ca.pem"
        ca_der = mitm_dir / "ca.der"
        rogue_key = mitm_dir / "rogue.key"
        rogue_pem = mitm_dir / "rogue.pem"

        def gen_ca(key_path: Path, pem_path: Path, cn: str) -> None:
            run_cmd(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key_path)])
            run_cmd([
                "openssl", "req", "-x509", "-new", "-nodes", "-key", str(key_path),
                "-sha256", "-days", "30", "-subj", f"/CN={cn}", "-out", str(pem_path),
                "-addext", "basicConstraints=critical,CA:TRUE",
                "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            ])

        def gen_leaf(ca_k: Path, ca_c: Path, name: str, dns_name: str) -> Path:
            l_key = mitm_dir / f"{name}.key"
            l_csr = mitm_dir / f"{name}.csr"
            l_ext = mitm_dir / f"{name}.ext"
            l_pem = mitm_dir / f"{name}.pem"
            l_der = mitm_dir / f"{name}.der"
            l_ext.write_text(
                "basicConstraints=CA:FALSE\n"
                "keyUsage=critical,digitalSignature\n"
                "extendedKeyUsage=serverAuth\n"
                f"subjectAltName=DNS:{dns_name}\n",
                encoding="utf-8",
            )
            run_cmd(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(l_key)])
            run_cmd(["openssl", "req", "-new", "-key", str(l_key), "-subj", f"/CN={dns_name}", "-out", str(l_csr)])
            run_cmd([
                "openssl", "x509", "-req", "-in", str(l_csr), "-CA", str(ca_c), "-CAkey", str(ca_k),
                "-CAcreateserial", "-out", str(l_pem), "-days", "30", "-sha256", "-extfile", str(l_ext),
            ])
            run_cmd(["openssl", "x509", "-in", str(l_pem), "-outform", "DER", "-out", str(l_der)])
            return l_der

        gen_ca(ca_key, ca_pem, "Harness Custom CA")
        run_cmd(["openssl", "x509", "-in", str(ca_pem), "-outform", "DER", "-out", str(ca_der)])
        gen_ca(rogue_key, rogue_pem, "Rogue Untrusted CA")
        api_leaf_der = gen_leaf(ca_key, ca_pem, "api_leaf", "api.harness.test")
        other_leaf_der = gen_leaf(ca_key, ca_pem, "other_leaf", "other.harness.test")
        rogue_leaf_der = gen_leaf(rogue_key, rogue_pem, "rogue_leaf", "api.harness.test")
        _ = gen_leaf(rogue_key, rogue_pem, "rogue_host_leaf", "rogue.harness.test")

        api_chain_pem = mitm_dir / "api_chain.pem"
        api_chain_pem.write_text(
            (mitm_dir / "api_leaf.pem").read_text(encoding="utf-8") + ca_pem.read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        rogue_chain_pem = mitm_dir / "rogue_chain.pem"
        rogue_chain_pem.write_text(
            (mitm_dir / "rogue_host_leaf.pem").read_text(encoding="utf-8") + rogue_pem.read_text(encoding="utf-8"),
            encoding="utf-8",
        )

        ctx_api = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx_api.load_cert_chain(str(api_chain_pem), str(mitm_dir / "api_leaf.key"))
        ctx_rogue = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx_rogue.load_cert_chain(str(rogue_chain_pem), str(mitm_dir / "rogue_host_leaf.key"))

        mitm_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        mitm_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        mitm_sock.bind(("127.0.0.1", 0))
        mitm_port = mitm_sock.getsockname()[1]
        mitm_sock.listen(16)
        mitm_stop = threading.Event()

        def handle_mitm_conn(conn: socket.socket) -> None:
            tls_conn = None
            try:
                conn.settimeout(5.0)
                req_buf = b""
                while b"\r\n\r\n" not in req_buf:
                    chunk = conn.recv(4096)
                    if not chunk:
                        return
                    req_buf += chunk
                first_line = req_buf.split(b"\r\n", 1)[0].decode("ascii", "ignore")
                parts = first_line.split()
                if len(parts) < 2 or parts[0].upper() != "CONNECT":
                    return
                host_only = parts[1].split(":", 1)[0].lower()
                conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                ssl_ctx = ctx_rogue if host_only == "rogue.harness.test" else ctx_api
                tls_conn = ssl_ctx.wrap_socket(conn, server_side=True)
                tls_req = tls_conn.recv(4096)
                if tls_req:
                    tls_conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
            except Exception:
                pass
            finally:
                try:
                    if tls_conn is not None:
                        tls_conn.close()
                    else:
                        conn.close()
                except Exception:
                    pass

        def serve_mitm() -> None:
            while not mitm_stop.is_set():
                try:
                    mitm_sock.settimeout(0.25)
                    c, _ = mitm_sock.accept()
                    threading.Thread(target=handle_mitm_conn, args=(c,), daemon=True).start()
                except (TimeoutError, socket.timeout):
                    continue
                except OSError:
                    break

        mitm_thread = threading.Thread(target=serve_mitm, daemon=True)
        mitm_thread.start()

        mitm_src = r'''
#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#import <Network/Network.h>
#import <Security/Security.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>

@interface HarnessPerformDefaultDelegate : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
@end
@implementation HarnessPerformDefaultDelegate
- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}
@end

@interface HarnessPinCancelDelegate : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
@end
@implementation HarnessPinCancelDelegate
- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}
@end

static BOOL eval_leaf(NSString *path, NSString *hostname) {
    NSData *der = [NSData dataWithContentsOfFile:path];
    if (der.length == 0) return NO;
    SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    if (cert == NULL) return NO;
    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)hostname);
    SecTrustRef trust = NULL;
    OSStatus st = SecTrustCreateWithCertificates(cert, policy, &trust);
    CFRelease(cert);
    CFRelease(policy);
    if (st != errSecSuccess || trust == NULL) return NO;
    CFErrorRef err = NULL;
    bool ok = SecTrustEvaluateWithError(trust, &err);
    if (err != NULL) CFRelease(err);
    CFRelease(trust);
    return ok ? YES : NO;
}

static BOOL sync_https_200(NSURLSession *session, NSString *urlStr) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    NSURLSessionDataTask *task = [session dataTaskWithURL:[NSURL URLWithString:urlStr]
                                        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *http = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (err == nil && http.statusCode == 200 && [body isEqualToString:@"OK"]) {
            ok = YES;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC));
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *apiPath = (argc > 1) ? argv[1] : NULL;
        const char *otherPath = (argc > 2) ? argv[2] : NULL;
        const char *roguePath = (argc > 3) ? argv[3] : NULL;
        const BOOL runHTTP = (argc > 4 && strcmp(argv[4], "--http") == 0);
        BOOL apiTrusted = apiPath ? eval_leaf([NSString stringWithUTF8String:apiPath], @"api.harness.test") : NO;
        BOOL otherTrusted = otherPath ? eval_leaf([NSString stringWithUTF8String:otherPath], @"other.harness.test") : NO;
        BOOL rogueTrusted = roguePath ? eval_leaf([NSString stringWithUTF8String:roguePath], @"api.harness.test") : NO;
        BOOL pinAnchorOnlyRespected = NO;
        if (apiPath != NULL) {
            NSData *apiDer = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:apiPath]];
            SecCertificateRef apiCert = (apiDer.length > 0)
                ? SecCertificateCreateWithData(NULL, (__bridge CFDataRef)apiDer)
                : NULL;
            if (apiCert != NULL) {
                SecPolicyRef pinPolicy = SecPolicyCreateSSL(true, CFSTR("api.harness.test"));
                SecTrustRef pinTrust = NULL;
                if (pinPolicy != NULL &&
                    SecTrustCreateWithCertificates(apiCert, pinPolicy, &pinTrust) == errSecSuccess &&
                    pinTrust != NULL) {
                    (void)SecTrustSetAnchorCertificates(pinTrust, (__bridge CFArrayRef)@[]);
                    (void)SecTrustSetAnchorCertificatesOnly(pinTrust, true);
                    CFErrorRef pinErr = NULL;
                    bool pinEvalOK = SecTrustEvaluateWithError(pinTrust, &pinErr);
                    if (pinErr != NULL) CFRelease(pinErr);
                    CFArrayRef postAnchors = NULL;
                    OSStatus copySt = SecTrustCopyCustomAnchorCertificates(pinTrust, &postAnchors);
                    NSUInteger postCount = (copySt == errSecSuccess && postAnchors != NULL)
                        ? (NSUInteger)CFArrayGetCount(postAnchors) : 999U;
                    if (postAnchors != NULL) CFRelease(postAnchors);
                    SecTrustResultType postRes = kSecTrustResultInvalid;
                    (void)SecTrustGetTrustResult(pinTrust, &postRes);
                    pinAnchorOnlyRespected = (!pinEvalOK && postCount == 0 &&
                                              postRes != kSecTrustResultUnspecified &&
                                              postRes != kSecTrustResultProceed);
                    CFRelease(pinTrust);
                }
                if (pinPolicy != NULL) CFRelease(pinPolicy);
                CFRelease(apiCert);
            }
        }

        CFDictionaryRef sysProxy = CFNetworkCopySystemProxySettings();
        BOOL sysProxyNonNil = (sysProxy != NULL);
        NSString *cfProxyHost = @"";
        NSInteger cfProxyPort = 0;
        if (sysProxy != NULL) {
            NSDictionary *d = (__bridge NSDictionary *)sysProxy;
            if ([d[@"HTTPProxy"] isKindOfClass:[NSString class]]) {
                cfProxyHost = d[@"HTTPProxy"];
            }
            if ([d[@"HTTPPort"] respondsToSelector:@selector(integerValue)]) {
                cfProxyPort = [d[@"HTTPPort"] integerValue];
            }
        }

        CFArrayRef proxies = CFNetworkCopyProxiesForURL((__bridge CFURLRef)[NSURL URLWithString:@"https://api.harness.test/"], sysProxy);
        if (sysProxy != NULL) {
            CFRelease(sysProxy);
        }
        NSString *proxiesURLHost = @"";
        NSInteger proxiesURLPort = 0;
        if (proxies != NULL) {
            NSArray *arr = (__bridge NSArray *)proxies;
            NSDictionary *first = ([arr.firstObject isKindOfClass:[NSDictionary class]]) ? arr.firstObject : nil;
            if ([first[(__bridge NSString *)kCFProxyHostNameKey] isKindOfClass:[NSString class]]) {
                proxiesURLHost = first[(__bridge NSString *)kCFProxyHostNameKey];
            }
            if ([first[(__bridge NSString *)kCFProxyPortNumberKey] respondsToSelector:@selector(integerValue)]) {
                proxiesURLPort = [first[(__bridge NSString *)kCFProxyPortNumberKey] integerValue];
            }
            CFRelease(proxies);
        }

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        NSDictionary *cfgProxy = cfg.connectionProxyDictionary;
        NSString *cfgProxyHost = [cfgProxy[@"HTTPProxy"] isKindOfClass:[NSString class]] ? cfgProxy[@"HTTPProxy"] : @"";
        NSInteger cfgProxyPort = [cfgProxy[@"HTTPPort"] respondsToSelector:@selector(integerValue)]
            ? [cfgProxy[@"HTTPPort"] integerValue] : 0;

        NSURLSessionConfiguration *antiProxyCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        antiProxyCfg.connectionProxyDictionary = @{ @"HTTPEnable": @NO, @"HTTPSEnable": @NO };
        BOOL antiProxyHidden = (antiProxyCfg.connectionProxyDictionary.count == 0);
        BOOL antiProxyOK = NO;
        BOOL nwConnOK = NO;

        NSInteger wkProxyCount = -1;
        NSInteger wkAntiProxyCount = -1;
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);
        Class dsCls = objc_getClass("WKWebsiteDataStore");
        SEL defDsSel = NSSelectorFromString(@"defaultDataStore");
        SEL getProxyCfgSel = NSSelectorFromString(@"proxyConfigurations");
        SEL setProxyCfgSel = NSSelectorFromString(@"setProxyConfigurations:");
        if (dsCls != Nil && [dsCls respondsToSelector:defDsSel]) {
            id store = ((id (*)(id, SEL))objc_msgSend)(dsCls, defDsSel);
            if (store != nil && [store respondsToSelector:getProxyCfgSel] && [store respondsToSelector:setProxyCfgSel]) {
                NSArray *cfgsBefore = ((id (*)(id, SEL))objc_msgSend)(store, getProxyCfgSel);
                wkProxyCount = (NSInteger)cfgsBefore.count;
                ((void (*)(id, SEL, NSArray *))objc_msgSend)(store, setProxyCfgSel, @[]);
                NSArray *cfgsAfter = ((id (*)(id, SEL))objc_msgSend)(store, getProxyCfgSel);
                wkAntiProxyCount = (NSInteger)cfgsAfter.count;
            }
        }

        BOOL sharedOK = NO;
        BOOL defaultOK = NO;
        BOOL defaultDelegateHidden = NO;
        BOOL sessionCfgProxyHidden = NO;
        BOOL performDefaultOK = NO;
        BOOL pinCancelOK = NO;
        BOOL rogueHTTPError = NO;

        if (runHTTP) {
            sharedOK = sync_https_200([NSURLSession sharedSession], @"https://api.harness.test/shared");

            NSURLSession *antiSess = [NSURLSession sessionWithConfiguration:antiProxyCfg];
            antiProxyOK = sync_https_200(antiSess, @"https://api.harness.test/anti-proxy");
            [antiSess invalidateAndCancel];

            // Network.framework direct nw_parameters_create_secure_tcp + nw_connection_create route
            nw_parameters_t nwParams = nw_parameters_create_secure_tcp(
                NW_PARAMETERS_DEFAULT_CONFIGURATION,
                NW_PARAMETERS_DEFAULT_CONFIGURATION
            );
            nw_endpoint_t nwEndpoint = nw_endpoint_create_host("api.harness.test", "443");
            if (nwParams != nil && nwEndpoint != nil) {
                nw_connection_t nwConn = nw_connection_create(nwEndpoint, nwParams);
                dispatch_queue_t nwQ = dispatch_queue_create("harness.nw.q", DISPATCH_QUEUE_SERIAL);
                dispatch_semaphore_t nwSem = dispatch_semaphore_create(0);
                __block BOOL nwGot200 = NO;
                nw_connection_set_state_changed_handler(nwConn, ^(nw_connection_state_t st, nw_error_t err) {
                    (void)err;
                    if (st == nw_connection_state_ready) {
                        NSData *reqData = [@"GET /nw HTTP/1.1\r\nHost: api.harness.test\r\nConnection: close\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
                        dispatch_data_t ddata = dispatch_data_create(reqData.bytes, reqData.length, nwQ, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
                        nw_connection_send(nwConn, ddata, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t sendErr) {
                            if (sendErr != nil) {
                                dispatch_semaphore_signal(nwSem);
                                return;
                            }
                            nw_connection_receive(nwConn, 1, 4096, ^(dispatch_data_t content, nw_content_context_t ctx, bool isComplete, nw_error_t recvErr) {
                                (void)ctx; (void)isComplete; (void)recvErr;
                                if (content != nil) {
                                    NSData *ns = (NSData *)content;
                                    NSString *txt = [[NSString alloc] initWithData:ns encoding:NSUTF8StringEncoding];
                                    if ([txt containsString:@"200 OK"]) {
                                        nwGot200 = YES;
                                    }
                                }
                                dispatch_semaphore_signal(nwSem);
                            });
                        });
                    } else if (st == nw_connection_state_failed || st == nw_connection_state_cancelled) {
                        dispatch_semaphore_signal(nwSem);
                    }
                });
                nw_connection_set_queue(nwConn, nwQ);
                nw_connection_start(nwConn);
                dispatch_semaphore_wait(nwSem, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
                nw_connection_cancel(nwConn);
                nwConnOK = nwGot200;
            }

            NSURLSession *defSess = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
            defaultDelegateHidden = (defSess.delegate == nil);
            sessionCfgProxyHidden = (defSess.configuration.connectionProxyDictionary.count == 0);
            defaultOK = sync_https_200(defSess, @"https://api.harness.test/default");
            [defSess invalidateAndCancel];

            HarnessPerformDefaultDelegate *pdDel = [[HarnessPerformDefaultDelegate alloc] init];
            NSURLSession *pdSess = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                                 delegate:pdDel
                                                            delegateQueue:nil];
            performDefaultOK = (pdSess.delegate == pdDel) &&
                sync_https_200(pdSess, @"https://api.harness.test/perform-default");
            [pdSess invalidateAndCancel];

            HarnessPinCancelDelegate *pinDel = [[HarnessPinCancelDelegate alloc] init];
            NSURLSession *pinSess = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                                  delegate:pinDel
                                                             delegateQueue:nil];
            pinCancelOK = (pinSess.delegate == pinDel) &&
                sync_https_200(pinSess, @"https://api.harness.test/pin");
            BOOL rogueSucceeded = sync_https_200(pinSess, @"https://rogue.harness.test/rogue");
            rogueHTTPError = !rogueSucceeded;
            [pinSess invalidateAndCancel];
        }

        NSDictionary *out = @{
            @"sysProxyNonNil": @(sysProxyNonNil),
            @"apiTrusted": @(apiTrusted),
            @"otherTrusted": @(otherTrusted),
            @"rogueTrusted": @(rogueTrusted),
            @"pinAnchorOnlyRespected": @(pinAnchorOnlyRespected),
            @"cfProxyHost": cfProxyHost,
            @"cfProxyPort": @(cfProxyPort),
            @"proxiesURLHost": proxiesURLHost,
            @"proxiesURLPort": @(proxiesURLPort),
            @"cfgProxyHost": cfgProxyHost,
            @"cfgProxyPort": @(cfgProxyPort),
            @"antiProxyHidden": @(antiProxyHidden),
            @"antiProxyOK": @(antiProxyOK),
            @"nwConnOK": @(nwConnOK),
            @"wkProxyCount": @(wkProxyCount),
            @"wkAntiProxyCount": @(wkAntiProxyCount),
            @"sharedOK": @(sharedOK),
            @"defaultOK": @(defaultOK),
            @"defaultDelegateHidden": @(defaultDelegateHidden),
            @"sessionCfgProxyHidden": @(sessionCfgProxyHidden),
            @"performDefaultOK": @(performDefaultOK),
            @"pinCancelOK": @(pinCancelOK),
            @"rogueHTTPError": @(rogueHTTPError),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        _, _, _, _, mitm_bin = build_probe_bundle(
            mitm_dir,
            "MockMITM",
            "app.makedie.harness.mitm",
            playtools_fw,
            build_cache,
            "mock_mitm.m",
            mitm_src,
            target="arm64-apple-ios26.0-macabi",
            frameworks=("Foundation", "Security", "CFNetwork", "Network"),
            ios_support=False,
            rpath_executable_frameworks=False,
        )

        isolated_root_14 = work_dir / "IsolatedHome14"
        data_home_14, _ = prepare_isolated_runtime(isolated_root_14, "app.makedie.harness.mitm")
        plist14 = isolated_root_14 / "Library/Containers/app.makedie.MacOver/App Settings/app.makedie.harness.mitm.plist"
        certs14 = isolated_root_14 / "Library/Containers/app.makedie.MacOver/Certificates/app.makedie.harness.mitm/runtime.certs"
        ca_der_bytes = ca_der.read_bytes()

        def run_s14_sub(
            settings_dict: dict,
            include_certs: bool,
            safe_mode: bool = False,
            run_http: bool = False,
        ) -> tuple[int, dict]:
            caches_dir = data_home_14 / "Library/Caches"
            if caches_dir.exists():
                shutil.rmtree(caches_dir, ignore_errors=True)
            write_plist(plist14, settings_dict)
            if include_certs:
                write_plist(certs14, {"certificates": [ca_der_bytes]}, binary=True)
            elif certs14.exists():
                certs14.unlink()
            env14 = make_env(
                data_home_14, plist14, work_dir / "tmp_s14", work_dir / "marker_14.txt",
                APP_SANDBOX_CONTAINER_ID="app.makedie.harness.mitm",
            )
            if safe_mode:
                env14["PLAYTOOLS_SAFE_MODE"] = "1"
            cmd14 = [str(mitm_bin), str(api_leaf_der), str(other_leaf_der), str(rogue_leaf_der)]
            if run_http:
                cmd14.append("--http")
            proc, parsed = run_probe_json(cmd14, env14)
            return proc.returncode, parsed if proc.returncode == 0 else {}

        try:
            rc14_a, info14_a = run_s14_sub({"bypass": True, "enableCustomCertificates": False}, include_certs=False)
            rc14_b, info14_b = run_s14_sub({
                "bypass": True,
                "enableCustomCertificates": True,
                "mitmAllHosts": False,
                "mitmHostPatterns": ["api.harness.test"],
                "networkProxyMode": "builtInMITM",
                "mitmPort": 0,
                "mitmRuntimePort": mitm_port,
                "mitmAllowPinningBypass": False,
                "hideProxyFromApp": True,
            }, include_certs=True, run_http=True)
            rc14_c, info14_c = run_s14_sub({
                "bypass": True,
                "enableCustomCertificates": True,
                "mitmAllHosts": True,
                "networkProxyMode": "builtInMITM",
                "mitmPort": 0,
                "mitmRuntimePort": mitm_port,
                "mitmAllowPinningBypass": True,
                "hideProxyFromApp": False,
            }, include_certs=True, run_http=True)
            rc14_d, info14_d = run_s14_sub({
                "bypass": True,
                "enableCustomCertificates": True,
                "mitmAllHosts": True,
                "networkProxyMode": "builtInMITM",
                "mitmPort": 0,
                "mitmRuntimePort": mitm_port,
            }, include_certs=True, safe_mode=True, run_http=True)
            rc14_e, info14_e = run_s14_sub({
                "bypass": True,
                "networkProxyMode": "direct",
                "hideProxyFromApp": True,
                "enableCustomCertificates": False,
            }, include_certs=False)
        finally:
            mitm_stop.set()
            try:
                mitm_sock.close()
            except OSError:
                pass
            mitm_thread.join(timeout=2.0)

        checks14 = [
            rc14_a == 0 and rc14_b == 0 and rc14_c == 0 and rc14_d == 0,
            info14_a.get("apiTrusted") is False,
            info14_a.get("otherTrusted") is False,
            info14_a.get("rogueTrusted") is False,
            info14_b.get("apiTrusted") is True,
            info14_b.get("otherTrusted") is False,
            info14_b.get("rogueTrusted") is False,
            info14_b.get("pinAnchorOnlyRespected") is True,
            info14_b.get("cfProxyHost") == "",
            info14_b.get("proxiesURLHost") == "",
            info14_b.get("cfgProxyHost") == "",
            info14_b.get("antiProxyHidden") is True,
            info14_b.get("antiProxyOK") is True,
            info14_b.get("nwConnOK") is True,
            info14_b.get("wkProxyCount") == 0,
            info14_b.get("wkAntiProxyCount") == 0,
            info14_b.get("sharedOK") is True,
            info14_b.get("defaultOK") is True,
            info14_b.get("defaultDelegateHidden") is True,
            info14_b.get("sessionCfgProxyHidden") is True,
            info14_b.get("performDefaultOK") is True,
            info14_b.get("pinCancelOK") is False,
            info14_b.get("rogueHTTPError") is True,
            info14_c.get("apiTrusted") is True,
            info14_c.get("cfProxyHost") == "127.0.0.1",
            info14_c.get("cfProxyPort") == mitm_port,
            info14_c.get("proxiesURLHost") == "127.0.0.1",
            info14_c.get("proxiesURLPort") == mitm_port,
            info14_c.get("cfgProxyHost") == "127.0.0.1",
            info14_c.get("cfgProxyPort") == mitm_port,
            info14_c.get("antiProxyHidden") is False,
            info14_c.get("antiProxyOK") is True,
            info14_c.get("nwConnOK") is True,
            info14_c.get("wkProxyCount") == 1,
            info14_c.get("wkAntiProxyCount") == 1,
            info14_c.get("sharedOK") is True,
            info14_c.get("defaultOK") is True,
            info14_c.get("performDefaultOK") is True,
            info14_c.get("pinCancelOK") is True,
            info14_c.get("rogueHTTPError") is True,
            info14_d.get("apiTrusted") is False,
            info14_d.get("cfgProxyHost") == "",
            info14_d.get("sharedOK") is False,
            rc14_e == 0,
            info14_e.get("sysProxyNonNil") is True,
            info14_e.get("cfProxyPort") != mitm_port,
            info14_e.get("cfProxyHost") == info14_a.get("cfProxyHost"),
            info14_e.get("cfProxyPort") == info14_a.get("cfProxyPort"),
        ]
        res14 = ScenarioResult(
            name="14. Per-app custom CA SecTrust injection, proxy cloaking & Safe Mode",
            passed=all(checks14),
            duration_sec=time.monotonic() - t14,
            details=json.dumps({
                "runA_disabled": info14_a,
                "runB_injectedHidden": info14_b,
                "runC_proxyVisible": info14_c,
                "runD_safeMode": info14_d,
                "runE_directHideProxy": info14_e,
            }, sort_keys=True),
        )
        payload14 = {
            "runA": info14_a,
            "runB": info14_b,
            "runC": info14_c,
            "runD": info14_d,
            "runE": info14_e,
        }
        return [(14, res14, [f"  Scenario 14 payload: {payload14}"])]

    # Scenario 15: Wave 1-5 adversarial parity across MIG/IOKit/MG/Metal/Display/Sensors/Fonts/Net/WebKit/JSC/ICU.
    def run_s15() -> list[tuple[int, ScenarioResult, list[str]]]:
        t15 = time.monotonic()
        w5_src = r'''
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreText/CoreText.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreHaptics/CoreHaptics.h>
#import <AVFoundation/AVFoundation.h>
#import <GameController/GameController.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <WebKit/WebKit.h>
#import <Network/Network.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <net/if.h>
#include <net/if_media.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

@interface UIApplication (PTTestPrivate)
- (UIEvent *)_touchesEvent;
@end

@interface UIEvent (PTTestPrivate)
- (id)_init;
- (void)_clearTouches;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
@end

@interface UITouch (PTTestPrivate)
- (id)pm_kif_initAtPoint:(CGPoint)point inWindow:(UIWindow *)window onView:(UIView *)view fingerIndex:(uint32_t)idx;
- (void)pm_kif_setPhaseAndUpdateTimestamp:(UITouchPhase)phase fingerIndex:(uint32_t)idx;
@end

@interface PTTestCustomKeyButton : UIButton
@end

@implementation PTTestCustomKeyButton
- (void)sendAction:(SEL)action to:(id)target forEvent:(UIEvent *)event {
    [super sendAction:action to:target forEvent:event];
    if ([UIApplication sharedApplication] == nil && target != nil && action != NULL) {
        ((void (*)(id, SEL))objc_msgSend)(target, action);
    }
}
@end

@interface PTTestCustomKeyPadView : UIView
@property (nonatomic, assign) NSInteger beganCount;
@property (nonatomic, assign) NSInteger endedCount;
@property (nonatomic, strong) UIView *keyTileView;
@property (nonatomic, strong) PTTestCustomKeyButton *actionButton;
@property (nonatomic, assign) NSInteger btnTapCount;
@end

@implementation PTTestCustomKeyPadView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.backgroundColor = [UIColor systemGrayColor];
        _keyTileView = [[UIView alloc] initWithFrame:CGRectMake(20.0, 20.0, 80.0, 60.0)];
        _keyTileView.backgroundColor = [UIColor whiteColor];
        [self addSubview:_keyTileView];

        _actionButton = [PTTestCustomKeyButton buttonWithType:UIButtonTypeSystem];
        _actionButton.frame = CGRectMake(140.0, 20.0, 100.0, 60.0);
        [_actionButton addTarget:self
                          action:@selector(onActionButtonTap)
                forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_actionButton];
    }
    return self;
}
- (void)onActionButtonTap {
    self.btnTapCount++;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.beganCount++;
    [super touchesBegan:touches withEvent:event];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.endedCount++;
    [super touchesEnded:touches withEvent:event];
}
@end

static BOOL pt_w5_send_synthetic_tap(UIWindow *win, CGPoint ptInWin) {
    if (win == nil) {
        return NO;
    }
    UIApplication *app = [UIApplication sharedApplication];
    UIEvent *ev = (app != nil && [app respondsToSelector:@selector(_touchesEvent)]) ? [app _touchesEvent] : nil;
    if (ev == nil) {
        Class touchesEvCls = objc_lookUpClass("UITouchesEvent");
        if (touchesEvCls != Nil) {
            id allocated = [touchesEvCls alloc];
            if ([allocated respondsToSelector:@selector(_init)]) {
                ev = [allocated _init];
            } else {
                ev = [allocated init];
            }
        }
    }
    UIView *hitView = [win hitTest:ptInWin withEvent:nil];
    if (ev == nil || hitView == nil ||
        ![ev respondsToSelector:@selector(_clearTouches)] ||
        ![ev respondsToSelector:@selector(_addTouch:forDelayedDelivery:)]) {
        return NO;
    }
    UITouch *touch = [[UITouch alloc] pm_kif_initAtPoint:ptInWin inWindow:win onView:hitView fingerIndex:0];
    if (touch == nil) {
        return NO;
    }
    [ev _clearTouches];
    [ev _addTouch:touch forDelayedDelivery:NO];
    if (app != nil) {
        [app sendEvent:ev];
    } else {
        [win sendEvent:ev];
    }

    [touch pm_kif_setPhaseAndUpdateTimestamp:UITouchPhaseEnded fingerIndex:0];
    [ev _clearTouches];
    [ev _addTouch:touch forDelayedDelivery:NO];
    if (app != nil) {
        [app sendEvent:ev];
    } else {
        [win sendEvent:ev];
    }
    return YES;
}

static NSString *pt_w5_md5_mg_hash(NSString *canonicalKey) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSString *prefixed = [@"MGCopyAnswer" stringByAppendingString:canonicalKey];
    const char *utf8 = prefixed.UTF8String;
    uint8_t digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(utf8, (CC_LONG)strlen(utf8), digest);
    NSString *b64 = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
    while ([b64 hasSuffix:@"="]) {
        b64 = [b64 substringToIndex:b64.length - 1];
    }
    return b64;
#pragma clang diagnostic pop
}

static void pt_w5_spin_until(NSTimeInterval maxSec, BOOL (^cond)(void)) {
    PT_SPIN_UNTIL(maxSec, cond());
}

static NSDictionary *pt_w5_run_webview_checks(BOOL isCompat13) {
    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    WKWebView *wv = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 240) configuration:cfg];
    __block BOOL navDone = NO;
    // Wait until the actual target document commits (avoid matching initial empty about:blank).
    [wv loadHTMLString:@"<!doctype html><html><body><div id='d'>ok</div></body></html>"
               baseURL:[NSURL URLWithString:@"https://harness.test/"]];
    pt_w5_spin_until(4.0, ^BOOL {
        __block BOOL ready = NO;
        __block BOOL probed = NO;
        [wv evaluateJavaScript:@"location.href === 'https://harness.test/' && document.getElementById('d') !== null"
             completionHandler:^(id res, NSError *err) {
            (void)err;
            ready = [res isKindOfClass:[NSNumber class]] && [res boolValue];
            probed = YES;
        }];
        pt_w5_spin_until(0.3, ^BOOL { return probed; });
        if (ready) {
            navDone = YES;
        }
        return navDone;
    });

    __block BOOL defaultWorldClean = NO;
    __block BOOL namedWorldClean = NO;
    __block BOOL iframeClean = NO;
    __block BOOL cssContainerUnsupported = NO;

    Class worldCls = NSClassFromString(@"WKContentWorld");
    SEL evalWorldSel = @selector(evaluateJavaScript:inFrame:inContentWorld:completionHandler:);
    if (worldCls != Nil && [wv respondsToSelector:evalWorldSel]) {
        BOOL (^checkWorld)(id) = ^BOOL(id world) {
            if (world == nil) {
                return NO;
            }
            __block BOOL ok = NO;
            __block BOOL done = NO;
            ((void (*)(id, SEL, NSString *, id, id, void (^)(id, NSError *)))objc_msgSend)(
                wv, evalWorldSel,
                @"({p: navigator.platform, ua: navigator.userAgent})",
                nil, world, ^(id res, NSError *err) {
                    if (err == nil && [res isKindOfClass:[NSDictionary class]]) {
                        NSString *p = [res[@"p"] isKindOfClass:[NSString class]] ? res[@"p"] : @"";
                        NSString *ua = [res[@"ua"] isKindOfClass:[NSString class]] ? res[@"ua"] : @"";
                        ok = (p.length > 0 && ![p containsString:@"Mac"] &&
                              ua.length > 0 && ![ua containsString:@"Macintosh"]);
                    }
                    done = YES;
                });
            pt_w5_spin_until(2.0, ^BOOL { return done; });
            return ok;
        };
        defaultWorldClean = checkWorld(((id (*)(id, SEL))objc_msgSend)(worldCls, @selector(defaultClientWorld)));
        namedWorldClean = checkWorld(((id (*)(id, SEL, NSString *))objc_msgSend)(worldCls, @selector(worldWithName:), @"harness.isolated"));
    } else {
        // Under compat13_7 WKContentWorld is intentionally hidden; verify page world works
        defaultWorldClean = YES;
        namedWorldClean = YES;
    }

    __block BOOL doneIframe = NO;
    [wv evaluateJavaScript:
        @"(function(){"
         "document.body.innerHTML += '<iframe id=\"f1\"></iframe>';"
         "var f2 = document.createElement('iframe'); f2.id = 'f2'; document.body.append(f2);"
         "var p0 = navigator.platform;"
         "var p1 = document.getElementById('f1').contentWindow.navigator.platform;"
         "var p2 = f2.contentWindow.navigator.platform;"
         "var cssOk = (typeof CSS !== 'undefined' && typeof CSS.supports === 'function') ? CSS.supports('container-type', 'inline-size') : null;"
         "return {p0: p0, p1: p1, p2: p2, cssOk: cssOk};"
         "})()"
         completionHandler:^(id res, NSError *err) {
        if (err == nil && [res isKindOfClass:[NSDictionary class]]) {
            NSString *p0 = [res[@"p0"] isKindOfClass:[NSString class]] ? res[@"p0"] : @"";
            NSString *p1 = [res[@"p1"] isKindOfClass:[NSString class]] ? res[@"p1"] : @"";
            NSString *p2 = [res[@"p2"] isKindOfClass:[NSString class]] ? res[@"p2"] : @"";
            iframeClean = (p0.length > 0 && ![p0 containsString:@"Mac"] &&
                           p1.length > 0 && ![p1 containsString:@"Mac"] &&
                           p2.length > 0 && ![p2 containsString:@"Mac"]);
            if (isCompat13) {
                cssContainerUnsupported = [res[@"cssOk"] isKindOfClass:[NSNumber class]] && ![res[@"cssOk"] boolValue];
            } else {
                cssContainerUnsupported = YES;
            }
        }
        doneIframe = YES;
    }];
    pt_w5_spin_until(2.0, ^BOOL { return doneIframe; });

    return @{
        @"navDone": @(navDone),
        @"defaultWorldClean": @(defaultWorldClean),
        @"namedWorldClean": @(namedWorldClean),
        @"iframeClean": @(iframeClean),
        @"cssContainerUnsupported": @(cssContainerUnsupported),
    };
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *mode = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"runA";
        if ([mode isEqualToString:@"runB"]) {
            // Run B: non-strict iPad13,8 (1920x1080) + WKWebView WKContentWorld & iframe checks
            UIScreen *scr = [UIScreen mainScreen];
            CGSize nat = scr.nativeBounds.size;
            BOOL natCeilingOK = (nat.width > 0 && nat.height > 0 &&
                                 MAX(nat.width, nat.height) <= 2732.0 &&
                                 MIN(nat.width, nat.height) <= 2048.0);
            BOOL hapticsIpadOK = ![[CHHapticEngine capabilitiesForHardware] supportsHaptics];
            NSDictionary *wvInfo = pt_w5_run_webview_checks(NO);
            __block BOOL netRulesMock200OK = NO;
            {
                NSURLSessionConfiguration *nrCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
                NSURLSession *nrSess = [NSURLSession sessionWithConfiguration:nrCfg];
                dispatch_semaphore_t nrSem = dispatch_semaphore_create(0);
                NSURLSessionDataTask *nrTask = [nrSess dataTaskWithURL:[NSURL URLWithString:@"https://blocked.wave5.test/ping"]
                                                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                    NSHTTPURLResponse *httpResp = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
                    NSString *bodyStr = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
                    netRulesMock200OK = (err == nil && httpResp.statusCode == 200 && [bodyStr isEqualToString:@"{}"]);
                    dispatch_semaphore_signal(nrSem);
                }];
                [nrTask resume];
                dispatch_semaphore_wait(nrSem, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
                [nrSess invalidateAndCancel];
            }
            NSDictionary *outB = @{
                @"natW": @(nat.width),
                @"natH": @(nat.height),
                @"natCeilingOK": @(natCeilingOK),
                @"hapticsIpadOK": @(hapticsIpadOK),
                @"netRulesMock200OK": @(netRulesMock200OK),
                @"webview": wvInfo,
            };
            PT_EMIT_JSON(outB);
            return 0;
        }

        // Run A: compat13_7 + iPhone12,5 + strictEmulationMode=YES
        // 1. Legacy split-send mach_msg MIG RPC (200 & 3405)
        BOOL splitMig200OK = NO;
        BOOL splitMig3405OK = NO;
        {
            struct {
                mach_msg_header_t hdr;
                NDR_record_t ndr;
                int flavor;
                mach_msg_type_number_t count;
            } req200 = {0};
            union { mach_msg_header_t hdr; uint8_t bytes[512]; } rep200 = {0};
            mach_port_t rp = MACH_PORT_NULL;
            if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &rp) == KERN_SUCCESS) {
                host_t h = mach_host_self();
                req200.hdr.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
                req200.hdr.msgh_size = sizeof(req200);
                req200.hdr.msgh_remote_port = h;
                req200.hdr.msgh_local_port = rp;
                req200.hdr.msgh_id = 200;
                req200.ndr = NDR_record;
                req200.flavor = HOST_BASIC_INFO;
                req200.count = HOST_BASIC_INFO_COUNT;
                mach_msg_return_t kr = mach_msg(&req200.hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(req200), 0, MACH_PORT_NULL, 500, MACH_PORT_NULL);
                if (kr == KERN_SUCCESS) {
                    kr = mach_msg(&rep200.hdr, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(rep200), rp, 500, MACH_PORT_NULL);
                }
                mach_port_mod_refs(mach_task_self(), rp, MACH_PORT_RIGHT_RECEIVE, -1);
                mach_port_deallocate(mach_task_self(), h);
                const size_t pfx = sizeof(mach_msg_header_t) + sizeof(NDR_record_t);
                if (kr == KERN_SUCCESS && rep200.hdr.msgh_id == 300 && rep200.hdr.msgh_size >= pfx + 8 + sizeof(host_basic_info_data_t)) {
                    host_basic_info_data_t hbi = {0};
                    memcpy(&hbi, rep200.bytes + pfx + 8, sizeof(hbi));
                    splitMig200OK = (hbi.max_mem <= (4ULL << 30) && hbi.avail_cpus == 6);
                }
            }

            struct {
                mach_msg_header_t hdr;
                NDR_record_t ndr;
                int flavor;
                mach_msg_type_number_t count;
            } req3405 = {0};
            union { mach_msg_header_t hdr; uint8_t bytes[1024]; } rep3405 = {0};
            mach_port_t tp = MACH_PORT_NULL;
            if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &tp) == KERN_SUCCESS) {
                req3405.hdr.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
                req3405.hdr.msgh_size = sizeof(req3405);
                req3405.hdr.msgh_remote_port = mach_task_self();
                req3405.hdr.msgh_local_port = tp;
                req3405.hdr.msgh_id = 3405;
                req3405.ndr = NDR_record;
                req3405.flavor = TASK_VM_INFO;
                req3405.count = TASK_VM_INFO_COUNT;
                mach_msg_return_t kr = mach_msg(&req3405.hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(req3405), 0, MACH_PORT_NULL, 500, MACH_PORT_NULL);
                if (kr == KERN_SUCCESS) {
                    kr = mach_msg(&rep3405.hdr, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(rep3405), tp, 500, MACH_PORT_NULL);
                }
                mach_port_mod_refs(mach_task_self(), tp, MACH_PORT_RIGHT_RECEIVE, -1);
                const size_t pfx = sizeof(mach_msg_header_t) + sizeof(NDR_record_t);
                if (kr == KERN_SUCCESS && rep3405.hdr.msgh_id == 3505 && rep3405.hdr.msgh_size >= pfx + 8 + sizeof(task_vm_info_data_t)) {
                    task_vm_info_data_t tv = {0};
                    memcpy(&tv, rep3405.bytes + pfx + 8, sizeof(tv));
                    splitMig3405OK = (tv.limit_bytes_remaining > 0);
                }
            }
        }

        // 2. IOKit & MobileGestalt
        BOOL iokitChipOK = NO;
        BOOL iokitSmcHiddenOK = NO;
        BOOL iopsOK = NO;
        BOOL mgOK = NO;
        {
            io_registry_entry_t dt = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen");
            if (dt != IO_OBJECT_NULL) {
                id cid = CFBridgingRelease(IORegistryEntryCreateCFProperty(dt, CFSTR("chip-id"), kCFAllocatorDefault, 0));
                if ([cid isKindOfClass:[NSData class]] && [(NSData *)cid length] >= 4) {
                    uint32_t v = 0;
                    memcpy(&v, [(NSData *)cid bytes], 4);
                    iokitChipOK = (v == 0x8030U);
                }
                IOObjectRelease(dt);
            }
            io_service_t smc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
            iokitSmcHiddenOK = (smc == IO_OBJECT_NULL);
            if (smc != IO_OBJECT_NULL) IOObjectRelease(smc);

            typedef bool (*DrawUnlimFn)(void);
            typedef CFTypeRef (*PSInfoFn)(void);
            typedef CFStringRef (*PSProvFn)(CFTypeRef);
            DrawUnlimFn fnUnlim = (DrawUnlimFn)dlsym(RTLD_DEFAULT, "IOPSDrawingUnlimitedPower");
            PSInfoFn fnInfo = (PSInfoFn)dlsym(RTLD_DEFAULT, "IOPSCopyPowerSourcesInfo");
            PSProvFn fnProv = (PSProvFn)dlsym(RTLD_DEFAULT, "IOPSGetProvidingPowerSourceType");
            BOOL unlimFalse = (fnUnlim != NULL && !fnUnlim());
            BOOL battPower = NO;
            if (fnInfo != NULL && fnProv != NULL) {
                CFTypeRef ps = fnInfo();
                if (ps != NULL) {
                    CFStringRef ptype = fnProv(ps);
                    battPower = (ptype != NULL && [(__bridge NSString *)ptype isEqualToString:@"Battery Power"]);
                    CFRelease(ps);
                }
            }
            iopsOK = (unlimFalse && battPower);

            typedef CFTypeRef (*MGAnsFn)(CFStringRef, CFDictionaryRef);
            typedef int64_t (*MG64Fn)(CFStringRef, int64_t);
            typedef bool (*MGValidFn)(CFStringRef);
            MGAnsFn fnMGAns = (MGAnsFn)dlsym(RTLD_DEFAULT, "MGCopyAnswer");
            MG64Fn fnMG64 = (MG64Fn)dlsym(RTLD_DEFAULT, "MGGetSInt64Answer");
            MGValidFn fnMGValid = (MGValidFn)dlsym(RTLD_DEFAULT, "MGIsQuestionValid");
            if (fnMGAns != NULL && fnMG64 != NULL && fnMGValid != NULL) {
                id face = CFBridgingRelease(fnMGAns(CFSTR("PearlIDCapability"), NULL));
                id dcls = CFBridgingRelease(fnMGAns(CFSTR("DeviceClass"), NULL));
                id obfPt = CFBridgingRelease(fnMGAns((__bridge CFStringRef)pt_w5_md5_mg_hash(@"ProductType"), NULL));
                int64_t chip64 = fnMG64(CFSTR("ChipID"), -1);
                bool ptValid = fnMGValid(CFSTR("ProductType"));
                mgOK = ([face isKindOfClass:[NSNumber class]] && [face boolValue] &&
                        [dcls isKindOfClass:[NSString class]] && [dcls isEqualToString:@"iPhone"] &&
                        [obfPt isKindOfClass:[NSString class]] && [obfPt isEqualToString:@"iPhone12,5"] &&
                        chip64 == 0x8030 && ptValid);
            }
        }

        // 3. Metal preamble/version, RGBA32Float sampler clamp vs RGBA8Unorm linear, compat13 rejections
        BOOL metalPreambleOK = NO;
        BOOL metalSamplersOK = NO;
        BOOL metalCompat13OK = NO;
        {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (dev != nil) {
                SEL workSetSel = sel_registerName("recommendedMaxWorkingSetSize");
                SEL dynLibSel = sel_registerName("supportsDynamicLibraries");
                metalCompat13OK = (![dev respondsToSelector:workSetSel] && ![dev respondsToSelector:dynLibSel]);

                NSError *errPre = nil;
                NSString *srcPre =
                    @"#include <metal_stdlib>\n"
                    "using namespace metal;\n"
                    "kernel void kpre(device uint *out [[buffer(0)]]) {\n"
                    "#ifdef __METAL_MACOS__\n"
                    "    out[0] = 1;\n"
                    "#else\n"
                    "    out[0] = 0;\n"
                    "#endif\n"
                    "#ifdef __METAL_IOS__\n"
                    "    out[1] = 1;\n"
                    "#else\n"
                    "    out[1] = 0;\n"
                    "#endif\n"
                    "    out[2] = __METAL_VERSION__;\n"
                    "}\n";
                id<MTLLibrary> libPre = [dev newLibraryWithSource:srcPre options:nil error:&errPre];
                id<MTLFunction> fnPre = [libPre newFunctionWithName:@"kpre"];
                id<MTLComputePipelineState> psoPre = fnPre ? [dev newComputePipelineStateWithFunction:fnPre error:nil] : nil;
                id<MTLBuffer> bufPre = [dev newBufferWithLength:sizeof(uint32_t) * 3 options:MTLResourceStorageModeShared];
                id<MTLCommandQueue> cq = [dev newCommandQueue];
                if (psoPre && bufPre && cq) {
                    id<MTLCommandBuffer> cb = [cq commandBuffer];
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce setComputePipelineState:psoPre];
                    [ce setBuffer:bufPre offset:0 atIndex:0];
                    [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [ce endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                    const uint32_t *u = (const uint32_t *)bufPre.contents;
                    metalPreambleOK = (u[0] == 0U && u[1] == 1U && u[2] == 220U);
                }

                // Sampler state parity: 32F clamps linear->nearest; RGBA8 keeps linear interpolation
                MTLTextureDescriptor *td32 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:2 height:1 mipmapped:NO];
                td32.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> tex32 = [dev newTextureWithDescriptor:td32];
                float px32[8] = {0.0f, 0.0f, 0.0f, 1.0f, 100.0f, 0.0f, 0.0f, 1.0f};
                [tex32 replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:px32 bytesPerRow:8 * sizeof(float)];

                MTLTextureDescriptor *td8 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:1 mipmapped:NO];
                td8.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> tex8 = [dev newTextureWithDescriptor:td8];
                uint8_t px8[8] = {0, 0, 0, 255, 255, 0, 0, 255};
                [tex8 replaceRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0 withBytes:px8 bytesPerRow:8];

                MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
                sd.minFilter = MTLSamplerMinMagFilterLinear;
                sd.magFilter = MTLSamplerMinMagFilterLinear;
                sd.normalizedCoordinates = YES;
                id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

                NSString *srcSamp =
                    @"#include <metal_stdlib>\n"
                    "using namespace metal;\n"
                    "kernel void ksamp1(texture2d<float, access::sample> t [[texture(0)]],\n"
                    "                   sampler s [[sampler(0)]],\n"
                    "                   device float *out [[buffer(0)]]) {\n"
                    "    out[0] = t.sample(s, float2(0.45f, 0.5f)).x;\n"
                    "}\n";
                id<MTLLibrary> libS = [dev newLibraryWithSource:srcSamp options:nil error:nil];
                id<MTLFunction> fnS = [libS newFunctionWithName:@"ksamp1"];
                id<MTLComputePipelineState> psoS = fnS ? [dev newComputePipelineStateWithFunction:fnS error:nil] : nil;
                id<MTLBuffer> bufS = [dev newBufferWithLength:sizeof(float) * 2 options:MTLResourceStorageModeShared];
                if (psoS && bufS && cq && samp) {
                    id<MTLCommandBuffer> cb = [cq commandBuffer];
                    id<MTLComputeCommandEncoder> ce1 = [cb computeCommandEncoder];
                    [ce1 setComputePipelineState:psoS];
                    [ce1 setTexture:tex32 atIndex:0];
                    [ce1 setSamplerState:samp atIndex:0];
                    [ce1 setBuffer:bufS offset:0 atIndex:0];
                    [ce1 dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [ce1 endEncoding];

                    id<MTLComputeCommandEncoder> ce2 = [cb computeCommandEncoder];
                    [ce2 setComputePipelineState:psoS];
                    [ce2 setTexture:tex8 atIndex:0];
                    [ce2 setSamplerState:samp atIndex:0];
                    [ce2 setBuffer:bufS offset:sizeof(float) atIndex:0];
                    [ce2 dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [ce2 endEncoding];

                    [cb commit];
                    [cb waitUntilCompleted];
                    const float *f = (const float *)bufS.contents;
                    metalSamplersOK = (f[0] >= -0.01f && f[0] < 1.0f && f[1] > 0.1f && f[1] < 0.9f);
                }
            }
        }

        // 4. Display, Traits, CoreMotion, Fonts, Haptics, Audio, SF Symbols, Biometry, GCController
        BOOL displayOK = NO;
        BOOL traitsOK = NO;
        BOOL motionExtraOK = NO;
        BOOL fontsOK = NO;
        BOOL hapticsOK = NO;
        BOOL audioUnitsOK = NO;
        BOOL sfSymbolsOK = NO;
        BOOL biometryOK = NO;
        BOOL gcMonitorOK = NO;
        {
            UIScreen *scr = [UIScreen mainScreen];
            CGSize nat = scr.nativeBounds.size;
            BOOL screenNotCapturedOK = !scr.isCaptured;
            displayOK = (fabs(MIN(nat.width, nat.height) - 1242.0) < 1.0 &&
                         fabs(MAX(nat.width, nat.height) - 2688.0) < 1.0 &&
                         fabs(scr.potentialEDRHeadroom - 1.0) < 0.01 &&
                         fabs(scr.currentEDRHeadroom - 1.0) < 0.01 &&
                         screenNotCapturedOK);
            UITraitCollection *curTraits = [UITraitCollection currentTraitCollection];
            NSString *tdesc = curTraits.description ?: @"";
            BOOL traitCaptureInactiveOK = YES;
            SEL capStateSel = sel_registerName("sceneCaptureState");
            if ([curTraits respondsToSelector:capStateSel]) {
                NSInteger st = ((NSInteger (*)(id, SEL))objc_msgSend)(curTraits, capStateSel);
                traitCaptureInactiveOK = (st != 1);
            }
            traitsOK = (![tdesc containsString:@"Mac"] && traitCaptureInactiveOK);

            BOOL altNo = (![CMAltimeter respondsToSelector:@selector(isAbsoluteAltitudeAvailable)] ||
                          ![CMAltimeter isAbsoluteAltitudeAvailable]);
            CMPedometer *ped = [[CMPedometer alloc] init];
            __block BOOL pedQueried = NO;
            __block BOOL pedDataOK = NO;
            [ped queryPedometerDataFromDate:[NSDate dateWithTimeIntervalSinceNow:-3600]
                                     toDate:[NSDate date]
                                withHandler:^(CMPedometerData * _Nullable pdata, NSError * _Nullable perr) {
                pedDataOK = (perr == nil && pdata != nil && pdata.numberOfSteps != nil);
                pedQueried = YES;
            }];
            pt_w5_spin_until(1.5, ^BOOL { return pedQueried; });
            motionExtraOK = (altNo && [CMPedometer authorizationStatus] == CMAuthorizationStatusAuthorized && pedDataOK);

            UIFontDescriptor *mDesc = [UIFontDescriptor fontDescriptorWithFontAttributes:@{UIFontDescriptorFamilyAttribute: @"Monaco"}];
            UIFont *mFont = [UIFont fontWithDescriptor:mDesc size:12.0];
            NSArray *mMatches = [mDesc matchingFontDescriptorsWithMandatoryKeys:[NSSet setWithObject:UIFontDescriptorFamilyAttribute]];
            CTFontRef baseF = CTFontCreateWithName(CFSTR("Helvetica"), 12.0, NULL);
            CTFontRef copyF = baseF ? CTFontCreateCopyWithAttributes(baseF, 12.0, NULL, (__bridge CTFontDescriptorRef)mDesc) : NULL;
            NSString *copyFam = copyF ? CFBridgingRelease(CTFontCopyFamilyName(copyF)) : @"";
            fontsOK = (mFont != nil && ![mFont.familyName isEqualToString:@"Monaco"] &&
                       mMatches.count == 0 && ![copyFam isEqualToString:@"Monaco"]);
            if (copyF) CFRelease(copyF);
            if (baseF) CFRelease(baseF);

            hapticsOK = [[CHHapticEngine capabilitiesForHardware] supportsHaptics];

            AudioComponentDescription acd = { kAudioUnitType_Output, 0, 0, 0, 0 };
            NSArray<AVAudioUnitComponent *> *comps = [[AVAudioUnitComponentManager sharedAudioUnitComponentManager] componentsMatchingDescription:acd];
            BOOL noHiddenAU = YES;
            for (AVAudioUnitComponent *c in comps) {
                FourCharCode sub = c.audioComponentDescription.componentSubType;
                if (sub == 'ahal' || sub == 'def ' || sub == 'sys ') {
                    noHiddenAU = NO;
                }
            }
            audioUnitsOK = noHiddenAU;

            UIImage *privLogo = nil;
            UIImage *privBrain = nil;
            SEL privSymSel = sel_registerName("_systemImageNamed:");
            if ([UIImage respondsToSelector:privSymSel]) {
                privLogo = ((id (*)(id, SEL, NSString *))objc_msgSend)([UIImage class], privSymSel, @"applelogo");
                privBrain = ((id (*)(id, SEL, NSString *))objc_msgSend)([UIImage class], privSymSel, @"brain.head.profile");
            }
            UIImage *star = [UIImage systemImageNamed:@"star.fill"];
            sfSymbolsOK = (privLogo == nil && privBrain == nil && star != nil);

            LAContext *la = [[LAContext alloc] init];
            NSError *laWatchErr = nil;
            BOOL watchRejected = ![la canEvaluatePolicy:(LAPolicy)3 /* LAPolicyDeviceOwnerAuthenticationWithWatch */ error:&laWatchErr];
            [la canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:nil];
            biometryOK = (watchRejected && la.biometryType == LABiometryTypeFaceID);

            [GCController setShouldMonitorBackgroundEvents:YES];
            gcMonitorOK = ![GCController shouldMonitorBackgroundEvents];
        }

        // 5. Network (ioctl, CaptiveNetwork, Network.framework nw_path_monitor)
        BOOL ioctlBridgeEnxioOK = NO;
        BOOL ioctlMediaWifiOK = NO;
        BOOL captiveEn0OK = NO;
        BOOL nwPathCleanOK = NO;
        {
            int sfd = socket(AF_INET, SOCK_DGRAM, 0);
            if (sfd >= 0) {
                struct ifreq ifr;
                memset(&ifr, 0, sizeof(ifr));
                strlcpy(ifr.ifr_name, "bridge0", sizeof(ifr.ifr_name));
                errno = 0;
                int mrc = ioctl(sfd, SIOCGIFMETRIC, &ifr);
                ioctlBridgeEnxioOK = (mrc == -1 && errno == ENXIO);

                struct ifmediareq ifmr;
                memset(&ifmr, 0, sizeof(ifmr));
                strlcpy(ifmr.ifm_name, "en0", sizeof(ifmr.ifm_name));
                if (ioctl(sfd, SIOCGIFMEDIA, &ifmr) == 0) {
                    ioctlMediaWifiOK = (IFM_TYPE(ifmr.ifm_current) == IFM_IEEE80211 &&
                                        IFM_TYPE(ifmr.ifm_active) == IFM_IEEE80211);
                }
                close(sfd);
            }
            typedef CFArrayRef (*CNFn)(void);
            CNFn fnCN = (CNFn)dlsym(RTLD_DEFAULT, "CNCopySupportedInterfaces");
            if (fnCN != NULL) {
                NSArray *ifaces = CFBridgingRelease(fnCN());
                captiveEn0OK = ([ifaces isKindOfClass:[NSArray class]] &&
                                [ifaces isEqualToArray:@[@"en0"]]);
            }

            nw_path_monitor_t mon = nw_path_monitor_create();
            dispatch_queue_t q = dispatch_queue_create("harness.nw.mon", DISPATCH_QUEUE_SERIAL);
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL gotPath = NO;
            __block BOOL wiredFalse = NO;
            __block BOOL noHiddenEnum = YES;
            nw_path_monitor_set_update_handler(mon, ^(nw_path_t path) {
                if (!gotPath && path != nil) {
                    wiredFalse = !nw_path_uses_interface_type(path, nw_interface_type_wired);
                    nw_path_enumerate_interfaces(path, ^bool(nw_interface_t iface) {
                        if (nw_interface_get_type(iface) == nw_interface_type_wired) {
                            noHiddenEnum = NO;
                        }
                        const char *nm = nw_interface_get_name(iface);
                        if (nm != NULL &&
                            (strncmp(nm, "bridge", 6) == 0 ||
                             strncmp(nm, "vmenet", 6) == 0 ||
                             strncmp(nm, "anpi", 4) == 0 ||
                             strncmp(nm, "vlan", 4) == 0 ||
                             strncmp(nm, "bond", 4) == 0)) {
                            noHiddenEnum = NO;
                        }
                        return true;
                    });
                    gotPath = YES;
                    dispatch_semaphore_signal(sem);
                }
            });
            nw_path_monitor_set_queue(mon, q);
            nw_path_monitor_start(mon);
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            nw_path_monitor_cancel(mon);
            nwPathCleanOK = (gotPath && wiredFalse && noHiddenEnum);
        }

        // 6. JSC, ICU, NSTimeZone, swift_conformsToProtocol, WebKit CSS.supports('container-type')
        BOOL jscParityOK = NO;
        BOOL icuParityOK = NO;
        BOOL tzDataOK = NO;
        BOOL swiftConformsOK = NO;
        BOOL swiftMetatypeNotHiddenOK = NO;
        NSDictionary *wvA = nil;
        {
            typedef const void *(*SwiftConformsFn)(const void *, const void *);
            typedef const void *(*SwiftLookupMangledFn)(const char *, size_t, const void *, const void * const *);
            SwiftConformsFn fnConforms = (SwiftConformsFn)dlsym(RTLD_DEFAULT, "swift_conformsToProtocol");
            SwiftLookupMangledFn fnLookup = (SwiftLookupMangledFn)dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
            const void *strMeta = dlsym(RTLD_DEFAULT, "$sSSN");
            const void *eqProto = dlsym(RTLD_DEFAULT, "$sSQMp");
            if (fnConforms != NULL && strMeta != NULL && eqProto != NULL) {
                const void *eqWT = fnConforms(strMeta, eqProto);
                struct {
                    uint32_t flags;
                    int32_t parent;
                    int32_t name;
                    uint32_t numReqsInSig;
                    uint32_t numReqs;
                    int32_t assocTypeNames;
                    char nameBuf[16];
                } fakeFmtProto = { 3U, 0, (int32_t)(offsetof(__typeof__(fakeFmtProto), nameBuf) - offsetof(__typeof__(fakeFmtProto), name)), 0U, 0U, 0, "FormatStyle" };
                const void *fmtWT = fnConforms(strMeta, &fakeFmtProto);
                swiftConformsOK = (eqWT != NULL && fmtWT == NULL);
            }
            if (fnLookup != NULL) {
                const char *visMeta = "SSm";
                const char *hidMeta = "10Foundation16AttributedStringVm";
                const void *visPtr = fnLookup(visMeta, strlen(visMeta), NULL, NULL);
                const void *hidPtr = fnLookup(hidMeta, strlen(hidMeta), NULL, NULL);
                swiftMetatypeNotHiddenOK = (visPtr != NULL && hidPtr == NULL);
            }
            JSContext *jctx = [[JSContext alloc] init];
            JSValue *jv = [jctx evaluateScript:
                @"typeof BigInt64Array === 'undefined' && "
                 "typeof BigUint64Array === 'undefined' && "
                 "typeof Uint8Array.prototype.at === 'undefined' && "
                 "typeof Promise.withResolvers === 'undefined' && "
                 "typeof Intl.Locale === 'undefined' && "
                 "typeof WebAssembly.Tag === 'undefined'"];
            BOOL objcJscOK = [jv toBool];

            BOOL cJscOK = NO;
            JSGlobalContextRef gctx = JSGlobalContextCreate(NULL);
            if (gctx != NULL) {
                JSStringRef s = JSStringCreateWithUTF8CString(
                    "typeof BigInt64Array === 'undefined' && "
                    "typeof BigUint64Array === 'undefined' && "
                    "typeof Uint8Array.prototype.at === 'undefined' && "
                    "typeof Promise.withResolvers === 'undefined' && "
                    "typeof Intl.Locale === 'undefined' && "
                    "typeof WebAssembly.Tag === 'undefined'");
                JSValueRef exc = NULL;
                JSValueRef rv = JSEvaluateScript(gctx, s, NULL, NULL, 1, &exc);
                cJscOK = (rv != NULL && exc == NULL && JSValueToBoolean(gctx, rv));
                JSStringRelease(s);
                JSGlobalContextRelease(gctx);
            }
            jscParityOK = (objcJscOK && cJscOK);

            typedef int32_t (*UCharNameFn)(uint32_t, int, char *, int32_t, int *);
            typedef int8_t (*UBoolFn)(uint32_t);
            typedef double (*UNumFn)(uint32_t);
            UCharNameFn fnUName = (UCharNameFn)dlsym(RTLD_DEFAULT, "u_charName");
            UBoolFn fnUAlpha = (UBoolFn)dlsym(RTLD_DEFAULT, "u_isalpha");
            UBoolFn fnUPrint = (UBoolFn)dlsym(RTLD_DEFAULT, "u_isprint");
            UNumFn fnUNum = (UNumFn)dlsym(RTLD_DEFAULT, "u_getNumericValue");
            if (fnUName && fnUAlpha && fnUPrint && fnUNum) {
                char ubuf[64] = {0};
                int uerr = 0;
                int32_t nlen = fnUName(0x1F972U, 0, ubuf, sizeof(ubuf), &uerr);
                int8_t ua = fnUAlpha(0x10E80U);
                int8_t up = fnUPrint(0x1F972U);
                double un = fnUNum(0x1FBF0U);
                icuParityOK = (nlen == 0 && ua == 0 && up == 0 && un == -123456789.0);
            }

            tzDataOK = [[NSTimeZone timeZoneDataVersion] isEqualToString:@"2020a"];
            wvA = pt_w5_run_webview_checks(YES);
        }

        // 7. PTCustomInputViewHost (custom UIResponder.inputView / inputAccessoryView + layout stability + touch delivery + anti-detection)
        BOOL customInputHostOK = NO;
        NSDictionary *customInputDiag = @{};
        {
            [UIView setAnimationsEnabled:NO];
            UIWindow *hostWin = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 420, 840)];
            UIViewController *rootVC = [[UIViewController alloc] init];
            hostWin.rootViewController = rootVC;
            [hostWin makeKeyAndVisible];

            UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(20, 80, 380, 40)];
            PTTestCustomKeyPadView *iv1 = [[PTTestCustomKeyPadView alloc] initWithFrame:CGRectMake(0, 0, 420, 260)];
            UIView *acc1 = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 420, 44)];
            tf.inputView = iv1;
            tf.inputAccessoryView = acc1;
            [rootVC.view addSubview:tf];

            UITextField *normalTF = [[UITextField alloc] initWithFrame:CGRectMake(20, 140, 380, 40)];
            [rootVC.view addSubview:normalTF];

            __block NSInteger willShowCount = 0;
            __block NSInteger didShowCount = 0;
            __block CGFloat lastShowHeight = 0.0;
            __block NSInteger willHideCount = 0;
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            id obsShow = [nc addObserverForName:UIKeyboardWillShowNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                willShowCount++;
                NSValue *val = note.userInfo[UIKeyboardFrameEndUserInfoKey];
                if (val != nil) {
                    lastShowHeight = [val CGRectValue].size.height;
                }
            }];
            id obsDidShow = [nc addObserverForName:UIKeyboardDidShowNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                didShowCount++;
            }];
            id obsHide = [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                (void)note;
                willHideCount++;
            }];

            BOOL became1 = [tf becomeFirstResponder];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];

            UIView *containerView = iv1.superview.superview.superview;
            if (containerView != nil) {
                [containerView setNeedsLayout];
                [containerView layoutIfNeeded];
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }

            BOOL step1PresentOK = (iv1.superview != nil && iv1.window != nil && !iv1.isHidden &&
                                   acc1.superview != nil && acc1.window != nil &&
                                   willShowCount >= 1 && didShowCount >= 1 && lastShowHeight >= 260.0);
            BOOL step1FrameStableOK = (fabs(iv1.frame.size.height - 260.0) <= 1.0 &&
                                       fabs(iv1.frame.size.width - 420.0) <= 1.0 &&
                                       fabs(iv1.superview.frame.size.height - 260.0) <= 1.0 &&
                                       fabs(iv1.superview.superview.frame.size.height - 304.0) <= 1.0);
            CGPoint iv1Center = [iv1 convertPoint:CGPointMake(iv1.bounds.origin.x + iv1.bounds.size.width * 0.5, iv1.bounds.origin.y + iv1.bounds.size.height * 0.5) toView:iv1.window];
            UIView *hitV = iv1.window ? [iv1.window hitTest:iv1Center withEvent:nil] : nil;
            BOOL step1PointInsideOK = (containerView != nil &&
                                       [containerView pointInside:[iv1.window convertPoint:iv1Center toView:containerView] withEvent:nil] &&
                                       ![containerView pointInside:CGPointMake(20.0, 20.0) withEvent:nil]);
            BOOL step1HitOK = (hitV != nil && (hitV == iv1 || [hitV isDescendantOfView:iv1]) && step1PointInsideOK);

            CGPoint tileCenter = [iv1.keyTileView convertPoint:CGPointMake(40.0, 30.0) toView:iv1.window];
            CGPoint btnCenter = [iv1.actionButton convertPoint:CGPointMake(50.0, 30.0) toView:iv1.window];
            BOOL tileTapSent = pt_w5_send_synthetic_tap(iv1.window, tileCenter);
            BOOL btnTapSent = pt_w5_send_synthetic_tap(iv1.window, btnCenter);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            BOOL step1TouchDeliveryOK = (tileTapSent && btnTapSent &&
                                         iv1.beganCount >= 1 && iv1.endedCount >= 1 &&
                                         iv1.btnTapCount >= 1 && [tf isFirstResponder]);

            // 2. Dynamic swap via reloadInputViews
            UIView *iv2 = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 420, 220)];
            tf.inputView = iv2;
            tf.inputAccessoryView = nil;
            [tf reloadInputViews];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
            BOOL step2SwapOK = (iv1.superview == nil && iv2.superview != nil);

            // 3. Embedded accessory case (accessory is already a subview of inputView)
            UIView *iv3 = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 420, 280)];
            UIView *embeddedBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 420, 44)];
            [iv3 addSubview:embeddedBar];
            tf.inputView = iv3;
            tf.inputAccessoryView = embeddedBar;
            [tf reloadInputViews];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
            BOOL step3EmbeddedOK = (embeddedBar.superview == iv3 && iv3.superview != nil);

            // 4. Dismiss via resignFirstResponder
            BOOL resigned3 = [tf resignFirstResponder];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
            BOOL step4DismissOK = (resigned3 && iv3.superview == nil && willHideCount >= 1);

            // 5. Normal UITextField (inputView == nil) must NOT trigger spurious overlay
            NSInteger showsBeforeNormal = willShowCount;
            NSUInteger subviewsBeforeNormal = hostWin.subviews.count;
            (void)[normalTF becomeFirstResponder];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
            BOOL step5NormalOK = (willShowCount == showsBeforeNormal && hostWin.subviews.count == subviewsBeforeNormal);
            (void)[normalTF resignFirstResponder];

            // 6. Anti-detection integrity: hidden class, unexposed swizzle selectors, and uncaptured screen state
            BOOL step6AntiDetectOK = (NSClassFromString(@"PTCustomInputWindow") == nil &&
                                      NSClassFromString(@"PTCustomInputViewHost") == nil &&
                                      ![UIScreen mainScreen].isCaptured);
            if (step6AntiDetectOK) {
                unsigned int mc = 0;
                Method *mlist = class_copyMethodList([UIResponder class], &mc);
                if (mlist != NULL) {
                    for (unsigned int i = 0; i < mc; i++) {
                        const char *sname = sel_getName(method_getName(mlist[i]));
                        if (sname != NULL && strncmp(sname, "pm_ptkb_", 8) == 0) {
                            step6AntiDetectOK = NO;
                            break;
                        }
                    }
                    free(mlist);
                }
            }
            if (step6AntiDetectOK) {
                unsigned int tc = 0;
                Method *tlist = class_copyMethodList([UITraitCollection class], &tc);
                if (tlist != NULL) {
                    for (unsigned int i = 0; i < tc; i++) {
                        const char *sname = sel_getName(method_getName(tlist[i]));
                        if (sname != NULL && strcmp(sname, "pm_hook_traitSceneCaptureState") == 0) {
                            step6AntiDetectOK = NO;
                            break;
                        }
                    }
                    free(tlist);
                }
            }

            [nc removeObserver:obsShow];
            [nc removeObserver:obsDidShow];
            [nc removeObserver:obsHide];
            [UIView setAnimationsEnabled:YES];

            customInputHostOK = (became1 && step1PresentOK && step1FrameStableOK && step1HitOK &&
                                 step1TouchDeliveryOK && step2SwapOK && step3EmbeddedOK &&
                                 step4DismissOK && step5NormalOK && step6AntiDetectOK);
            customInputDiag = @{
                @"became1": @(became1),
                @"step1PresentOK": @(step1PresentOK),
                @"step1FrameStableOK": @(step1FrameStableOK),
                @"step1PointInsideOK": @(step1PointInsideOK),
                @"step1HitOK": @(step1HitOK),
                @"step1TouchDeliveryOK": @(step1TouchDeliveryOK),
                @"beganCount": @(iv1.beganCount),
                @"endedCount": @(iv1.endedCount),
                @"btnTapCount": @(iv1.btnTapCount),
                @"step2SwapOK": @(step2SwapOK),
                @"step3EmbeddedOK": @(step3EmbeddedOK),
                @"step4DismissOK": @(step4DismissOK),
                @"step5NormalOK": @(step5NormalOK),
                @"step6AntiDetectOK": @(step6AntiDetectOK),
                @"willShowCount": @(willShowCount),
                @"didShowCount": @(didShowCount),
                @"willHideCount": @(willHideCount),
                @"lastShowHeight": @(lastShowHeight),
            };
        }

        NSDictionary *outA = @{
            @"splitMig200OK": @(splitMig200OK),
            @"splitMig3405OK": @(splitMig3405OK),
            @"iokitChipOK": @(iokitChipOK),
            @"iokitSmcHiddenOK": @(iokitSmcHiddenOK),
            @"iopsOK": @(iopsOK),
            @"mgOK": @(mgOK),
            @"metalPreambleOK": @(metalPreambleOK),
            @"metalSamplersOK": @(metalSamplersOK),
            @"metalCompat13OK": @(metalCompat13OK),
            @"displayOK": @(displayOK),
            @"traitsOK": @(traitsOK),
            @"motionExtraOK": @(motionExtraOK),
            @"fontsOK": @(fontsOK),
            @"hapticsOK": @(hapticsOK),
            @"audioUnitsOK": @(audioUnitsOK),
            @"sfSymbolsOK": @(sfSymbolsOK),
            @"biometryOK": @(biometryOK),
            @"gcMonitorOK": @(gcMonitorOK),
            @"ioctlBridgeEnxioOK": @(ioctlBridgeEnxioOK),
            @"ioctlMediaWifiOK": @(ioctlMediaWifiOK),
            @"captiveEn0OK": @(captiveEn0OK),
            @"nwPathCleanOK": @(nwPathCleanOK),
            @"jscParityOK": @(jscParityOK),
            @"icuParityOK": @(icuParityOK),
            @"tzDataOK": @(tzDataOK),
            @"swiftConformsOK": @(swiftConformsOK),
            @"swiftMetatypeNotHiddenOK": @(swiftMetatypeNotHiddenOK),
            @"customInputHostOK": @(customInputHostOK),
            @"customInputDiag": customInputDiag,
            @"webviewA": wvA ?: @{},
        };
        PT_EMIT_JSON(outA);
    }
    return 0;
}
'''
        _, _, _, _, w5_bin = build_probe_bundle(
            work_dir / "Scenario15Wave5",
            "MockWave5",
            "app.makedie.harness.wave5",
            playtools_fw,
            build_cache,
            "mock_wave5.m",
            w5_src,
            target="arm64-apple-ios14.0-macabi",
            frameworks=(
                "Foundation", "UIKit", "Metal", "IOKit", "AudioToolbox", "CoreText",
                "CoreMotion", "CoreHaptics", "AVFoundation", "GameController",
                "LocalAuthentication", "JavaScriptCore", "WebKit", "Network", "SystemConfiguration",
            ),
            use_modules=False,
            use_fblocks=True,
            warn_suppress=True,
            include_ios_plist_keys=True,
        )

        isolated_root_15 = work_dir / "IsolatedHome15"
        data_home_15, _ = prepare_isolated_runtime(isolated_root_15, "app.makedie.harness.wave5")
        plist15 = isolated_root_15 / "Library/Containers/app.makedie.MacOver/PlayTools/app.makedie.harness.wave5.plist"

        def run_s15_sub(tag: str, arg: str, settings: dict) -> tuple[int, dict]:
            caches_dir = data_home_15 / "Library/Caches"
            if caches_dir.exists():
                shutil.rmtree(caches_dir, ignore_errors=True)
            write_plist(plist15, settings)
            env15 = make_env(
                data_home_15, plist15, work_dir / f"tmp_s15_{tag}", work_dir / f"marker_15_{tag}.txt",
                APP_SANDBOX_CONTAINER_ID="app.makedie.harness.wave5",
                PLAYTOOLS_SAFE_MODE="0",
            )
            proc, parsed = run_probe_json([str(w5_bin), arg], env15)
            return proc.returncode, parsed if proc.returncode == 0 else {}

        rc15_a, info15_a = run_s15_sub("A", "runA", {
            "bypass": True,
            "iosDeviceModel": "iPhone12,5",
            "reportedIOSVersion": "compat13_7",
            "strictEmulationMode": True,
        })
        rc15_b, info15_b = run_s15_sub("B", "runB", {
            "bypass": True,
            "iosDeviceModel": "iPad13,8",
            "strictEmulationMode": False,
            "windowWidth": 1920,
            "windowHeight": 1080,
            "enableNetworkRules": True,
            "networkBlockMock200": True,
            "blockedURLPatterns": ["||blocked.wave5.test"],
        })

        wvA = info15_a.get("webviewA", {})
        wvB = info15_b.get("webview", {})
        checks15 = [
            rc15_a == 0 and rc15_b == 0,
            *assert_true_keys(info15_a, [
                "splitMig200OK", "splitMig3405OK", "iokitChipOK", "iokitSmcHiddenOK",
                "iopsOK", "mgOK", "metalPreambleOK", "metalSamplersOK", "metalCompat13OK",
                "displayOK", "traitsOK", "motionExtraOK", "fontsOK", "hapticsOK",
                "audioUnitsOK", "sfSymbolsOK", "biometryOK", "gcMonitorOK",
                "ioctlBridgeEnxioOK", "ioctlMediaWifiOK", "captiveEn0OK", "nwPathCleanOK",
                "jscParityOK", "icuParityOK", "tzDataOK", "swiftConformsOK",
                "swiftMetatypeNotHiddenOK", "customInputHostOK",
            ]),
            *assert_true_keys(wvA, ["navDone", "iframeClean", "cssContainerUnsupported"]),
            *assert_true_keys(info15_b, ["natCeilingOK", "hapticsIpadOK", "netRulesMock200OK"]),
            *assert_true_keys(wvB, ["navDone", "defaultWorldClean", "namedWorldClean", "iframeClean"]),
        ]
        res15 = ScenarioResult(
            name="15. Wave 1-5 adversarial parity (MIG/IOKit/MG/Metal/Display/Sensors/Fonts/Net/WebKit/JSC/ICU)",
            passed=all(checks15),
            duration_sec=time.monotonic() - t15,
            details=json.dumps({"runA": info15_a, "runB": info15_b}, sort_keys=True),
        )
        payload15 = {"runA": info15_a, "runB": info15_b}
        return [(15, res15, [f"  Scenario 15 payload: {payload15}"])]

    def run_s16() -> list[tuple[int, ScenarioResult, list[str]]]:
        t16 = time.monotonic()
        if cover_use_bridge is None or not cover_use_bridge.is_file():
            return fail_result(
                16,
                "16. CoverUseBridge opt-in lifecycle, env scrub, TCP tree/action/text/touch/screenshot",
                t16,
                "CoverUseBridge.dylib not resolved",
            )

        b16_dir = work_dir / "Scenario16Bridge"
        b16_src = r'''
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>

static NSInteger g_btn_tap_count = 0;
static NSInteger g_touch_hit_count = 0;
static NSInteger g_touch_began_count = 0;
static NSInteger g_touch_ended_count = 0;
static id g_retained_target = nil;

@interface CUBMockButtonTarget : NSObject
- (void)onTap:(id)sender;
@end

@implementation CUBMockButtonTarget
- (void)onTap:(id)sender {
    (void)sender;
    g_btn_tap_count += 1;
}
@end

@interface CUBMockTouchView : UIView
@end

@implementation CUBMockTouchView
// Headless harness runs without UIApplicationMain ([UIApplication sharedApplication] == nil),
// so PTFakeMetaTouch exercises hitTest:withEvent: delivery (and touchesBegan:/touchesEnded:
// when a full UIApplication runloop is present).
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self && point.x >= 300.0 && point.y >= 300.0) {
        g_touch_hit_count += 1;
    }
    return hit;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    g_touch_began_count += 1;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    g_touch_ended_count += 1;
}
@end

@interface CUBMockNaNView : UIView
@end

@implementation CUBMockNaNView
- (NSString *)accessibilityLabel {
    return (NSString *)[[NSAttributedString alloc] initWithString:@"AttrLabel"];
}
- (CGRect)accessibilityFrame {
    return CGRectInfinite;
}
@end

@interface CUBMockButton : UIButton
@end

@implementation CUBMockButton
- (void)sendActionsForControlEvents:(UIControlEvents)controlEvents {
    [super sendActionsForControlEvents:controlEvents];
    if ([UIApplication sharedApplication] == nil && (controlEvents & UIControlEventTouchUpInside) != 0) {
        g_btn_tap_count += 1;
    }
}
@end

static NSInteger count_visible_loopback_sockets(void) {
    struct proc_fdinfo fds[256];
    int nbytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, (int)sizeof(fds));
    if (nbytes <= 0) {
        return 0;
    }
    int count = nbytes / (int)sizeof(struct proc_fdinfo);
    NSInteger visible = 0;
    for (int i = 0; i < count; i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) {
            continue;
        }
        struct socket_fdinfo sfi;
        memset(&sfi, 0, sizeof(sfi));
        int sr = proc_pidfdinfo(getpid(), fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &sfi, (int)sizeof(sfi));
        if (sr >= (int)sizeof(sfi) &&
            (sfi.psi.soi_family == AF_INET || sfi.psi.soi_family == AF_INET6) &&
            (sfi.psi.soi_kind == SOCKINFO_TCP || sfi.psi.soi_kind == SOCKINFO_IN)) {
            struct in_sockinfo *ini = (sfi.psi.soi_kind == SOCKINFO_TCP)
                ? &sfi.psi.soi_proto.pri_tcp.tcpsi_ini
                : &sfi.psi.soi_proto.pri_in;
            uint32_t addr4 = ntohl(ini->insi_faddr.ina_46.i46a_addr4.s_addr);
            if ((ini->insi_vflag & INI_IPV4) != 0 && (addr4 & 0xFF000000U) == 0x7F000000U &&
                ini->insi_fport != 0) {
                visible += 1;
            }
        }
    }
    return visible;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        (void)argc;
        (void)argv;
        BOOL envPortNull = (getenv("MACOVER_AUTOMATION_PORT") == NULL);
        BOOL envTokenNull = (getenv("MACOVER_AUTOMATION_TOKEN") == NULL);
        BOOL envBundleNull = (getenv("MACOVER_AUTOMATION_BUNDLE_ID") == NULL);

        BOOL rawEnvClean = YES;
        char ***envpPtr = _NSGetEnviron();
        if (envpPtr != NULL && *envpPtr != NULL) {
            for (char **e = *envpPtr; *e != NULL; e++) {
                if (strncmp(*e, "MACOVER_AUTOMATION_", 19) == 0) {
                    rawEnvClean = NO;
                    break;
                }
            }
        }

        BOOL dlsymClean = (dlsym(RTLD_DEFAULT, "cub_is_bridge_connected") == NULL);

        BOOL dyldHidden = YES;
        uint32_t imgCount = _dyld_image_count();
        for (uint32_t i = 0; i < imgCount; i++) {
            const char *name = _dyld_get_image_name(i);
            if (name != NULL && strstr(name, "CoverUseBridge") != NULL) {
                dyldHidden = NO;
                break;
            }
        }

        UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0.0, 0.0, 800.0, 600.0)];
        win.backgroundColor = [UIColor systemBackgroundColor];

        CUBMockTouchView *canvas = [[CUBMockTouchView alloc] initWithFrame:CGRectMake(0.0, 0.0, 800.0, 600.0)];
        canvas.userInteractionEnabled = YES;
        [win addSubview:canvas];

        CUBMockButtonTarget *target = [[CUBMockButtonTarget alloc] init];
        g_retained_target = target;
        CUBMockButton *btn = [CUBMockButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(40.0, 40.0, 160.0, 44.0);
        [btn setTitle:@"PlayBtn" forState:UIControlStateNormal];
        btn.accessibilityLabel = @"PlayBtn";
        btn.accessibilityIdentifier = @"play_btn";
        [btn addTarget:target action:@selector(onTap:) forControlEvents:UIControlEventTouchUpInside];
        [canvas addSubview:btn];

        UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(40.0, 110.0, 260.0, 40.0)];
        tf.placeholder = @"Enter name";
        tf.accessibilityIdentifier = @"name_input";
        [canvas addSubview:tf];

        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(40.0, 170.0, 260.0, 32.0)];
        lbl.text = @"Hello Bridge";
        [canvas addSubview:lbl];

        // Edge-case view returning NSAttributedString for accessibilityLabel (H-10).
        CUBMockNaNView *attrView = [[CUBMockNaNView alloc] initWithFrame:CGRectMake(40.0, 220.0, 100.0, 24.0)];
        attrView.accessibilityIdentifier = @"attr_label_view";
        [canvas addSubview:attrView];

        // PlayTools internal overlay-tagged view must be omitted from snapshots (M-05).
        UIView *overlayView = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 20.0, 20.0)];
        overlayView.accessibilityIdentifier = @"pt_internal_overlay_secret";
        extern void *OBJC_CLASS_$__TtC9PlayTools12PlaySettings __attribute__((weak_import));
        Class psCls = (__bridge Class)(void *)&OBJC_CLASS_$__TtC9PlayTools12PlaySettings;
        SEL tagSel = sel_registerName("pm_internalOverlayTagKeyAddress");
        if (psCls != Nil && [psCls respondsToSelector:tagSel]) {
            NSUInteger keyAddr = ((NSUInteger (*)(id, SEL))objc_msgSend)(psCls, tagSel);
            objc_setAssociatedObject(overlayView, (const void *)(uintptr_t)keyAddr, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [canvas addSubview:overlayView];

        [win makeKeyAndVisible];

        const char *stopPath = getenv("HARNESS_BRIDGE_STOP_FILE");
        const char *waitSecStr = getenv("HARNESS_BRIDGE_WAIT_SECS");
        double maxWait = (waitSecStr != NULL && waitSecStr[0] != '\0') ? strtod(waitSecStr, NULL) : 1.0;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:maxWait];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *stopNS = (stopPath != NULL && stopPath[0] != '\0') ? [NSString stringWithUTF8String:stopPath] : nil;
        while ([deadline timeIntervalSinceNow] > 0.0) {
            if (stopNS != nil && [fm fileExistsAtPath:stopNS]) {
                break;
            }
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        NSInteger visibleLoopbackSockets = count_visible_loopback_sockets();

        NSDictionary *out = @{
            @"envPortNull": @(envPortNull),
            @"envTokenNull": @(envTokenNull),
            @"envBundleNull": @(envBundleNull),
            @"rawEnvClean": @(rawEnvClean),
            @"dlsymClean": @(dlsymClean),
            @"dyldHidden": @(dyldHidden),
            @"visibleLoopbackSockets": @(visibleLoopbackSockets),
            @"btnTapCount": @(g_btn_tap_count),
            @"touchHitCount": @(g_touch_hit_count),
            @"touchBeganCount": @(g_touch_began_count),
            @"touchEndedCount": @(g_touch_ended_count),
            @"textFieldText": tf.text ?: @"",
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        tool_env16, _, _, b16_app_dir, b16_bin = build_probe_bundle(
            b16_dir,
            "MockBridge",
            "app.makedie.harness.bridge",
            playtools_fw,
            build_cache,
            "mock_bridge.m",
            b16_src,
            warn_suppress=True,
            include_ios_plist_keys=True,
            sign_bundle=False,
        )
        b16_plugins = b16_app_dir / "Frameworks/UserPlugins/CoverUseBridge"
        b16_plugins.mkdir(parents=True, exist_ok=True)
        shutil.copy2(cover_use_bridge, b16_plugins / "CoverUseBridge.dylib")
        manifest_src = cover_use_bridge.parent / "PluginManifest.json"
        if manifest_src.is_file():
            shutil.copy2(manifest_src, b16_plugins / "PluginManifest.json")
        else:
            (b16_plugins / "PluginManifest.json").write_text(
                json.dumps({
                    "manifestVersion": "1.0",
                    "identifier": "app.makedie.macover.plugin.cover-use-bridge",
                    "name": "CoverUseBridge",
                    "version": "1.0.0",
                    "minPlayToolsVersion": "1.0.9",
                    "targetBundleIdentifiers": ["*"],
                    "loadPriority": 900,
                    "capabilities": ["ui-tree", "touch-bridge", "text-input", "screenshot"],
                    "entrypoint": "CoverUseBridge.dylib",
                }, indent=2) + "\n",
                encoding="utf-8",
            )
        run_cmd(["codesign", "--force", "--sign", "-", str(b16_plugins / "CoverUseBridge.dylib")], env=tool_env16)
        run_cmd(["codesign", "--force", "--deep", "--sign", "-", str(b16_app_dir)], env=tool_env16)

        data_home_16, plist16 = prepare_isolated_runtime(
            work_dir / "IsolatedHome16",
            "app.makedie.harness.bridge",
            {"bypass": True, "windowWidth": 1440, "windowHeight": 900},
        )
        assert plist16 is not None

        def send_frame(sock_conn: socket.socket, obj: dict) -> None:
            raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
            sock_conn.sendall(struct.pack("!I", len(raw)) + raw)

        def recv_exact(sock_conn: socket.socket, n: int) -> bytes:
            chunks = bytearray()
            while len(chunks) < n:
                chunk = sock_conn.recv(n - len(chunks))
                if not chunk:
                    raise EOFError("Bridge closed socket unexpectedly")
                chunks.extend(chunk)
            return bytes(chunks)

        def recv_frame(sock_conn: socket.socket) -> dict:
            hdr = recv_exact(sock_conn, 4)
            (length,) = struct.unpack("!I", hdr)
            body = recv_exact(sock_conn, length)
            return json.loads(body.decode("utf-8"))

        def find_node_id(node: dict, *, identifier: Optional[str] = None, label: Optional[str] = None) -> Optional[str]:
            if identifier and node.get("identifier") == identifier:
                return node.get("id")
            if label and node.get("label") == label:
                return node.get("id")
            for child in node.get("children", []):
                found = find_node_id(child, identifier=identifier, label=label)
                if found:
                    return found
            return None

        # A: Dormant (no automation env vars -> no loopback TCP sockets opened)
        env_dormant = make_env(
            data_home_16, plist16, work_dir / "tmp_s16_dormant", work_dir / "marker_16_dormant.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.bridge",
            PLAYTOOLS_SAFE_MODE="0",
            HARNESS_BRIDGE_WAIT_SECS="0.35",
        )
        proc_dormant = run_cmd([str(b16_bin)], env=env_dormant, check=False)
        info_dormant = parse_harness_json(proc_dormant.stdout) if proc_dormant.returncode == 0 else {}
        dormant_no_sockets = (info_dormant.get("visibleLoopbackSockets") == 0)

        # B: Safe Mode=1 with automation env vars -> skipped cleanly, no TCP connection attempted
        srv_safe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv_safe.bind(("127.0.0.1", 0))
        srv_safe.listen(1)
        srv_safe.settimeout(0.6)
        safe_port = srv_safe.getsockname()[1]
        safe_connected = False
        env_safe = make_env(
            data_home_16, plist16, work_dir / "tmp_s16_safe", work_dir / "marker_16_safe.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.bridge",
            PLAYTOOLS_SAFE_MODE="1",
            MACOVER_AUTOMATION_PORT=str(safe_port),
            MACOVER_AUTOMATION_TOKEN="safe-mode-token",
            MACOVER_AUTOMATION_BUNDLE_ID="app.makedie.harness.bridge",
            HARNESS_BRIDGE_WAIT_SECS="0.35",
        )
        proc_safe = run_cmd([str(b16_bin)], env=env_safe, check=False)
        try:
            conn_s, _ = srv_safe.accept()
            safe_connected = True
            conn_s.close()
        except (socket.timeout, TimeoutError):
            safe_connected = False
        finally:
            srv_safe.close()
        info_safe = parse_harness_json(proc_safe.stdout) if proc_safe.returncode == 0 else {}

        # C: Live opt-in automation session over reverse loopback TCP
        srv_live = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv_live.bind(("127.0.0.1", 0))
        srv_live.listen(1)
        srv_live.settimeout(8.0)
        live_port = srv_live.getsockname()[1]
        live_token = "harness-tok-s16-v10"
        stop_file = b16_dir / "stop.flag"
        env_live = make_env(
            data_home_16, plist16, work_dir / "tmp_s16_live", work_dir / "marker_16_live.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.bridge",
            PLAYTOOLS_SAFE_MODE="0",
            MACOVER_AUTOMATION_PORT=str(live_port),
            MACOVER_AUTOMATION_TOKEN=live_token,
            MACOVER_AUTOMATION_BUNDLE_ID="app.makedie.harness.bridge",
            HARNESS_BRIDGE_STOP_FILE=str(stop_file),
            HARNESS_BRIDGE_WAIT_SECS="8.0",
        )
        proc_live = subprocess.Popen(
            [str(b16_bin)],
            env=env_live,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        live_checks: dict[str, object] = {}
        try:
            conn, _ = srv_live.accept()
            conn.settimeout(5.0)
            try:
                hello = recv_frame(conn)
                live_checks["helloOK"] = (
                    hello.get("type") == "hello"
                    and hello.get("token") == live_token
                    and hello.get("bundleID") == "app.makedie.harness.bridge"
                    and hello.get("pid") == proc_live.pid
                    and hello.get("logicalWidth") in (1440, 800)
                    and hello.get("logicalHeight") in (900, 600)
                )
                send_frame(conn, {"ok": True, "type": "hello_ack"})

                send_frame(conn, {"method": "get_ui_tree", "params": {}})
                tree_resp = recv_frame(conn)
                tree_res = tree_resp.get("result", {})
                root_node = tree_res.get("root", {})
                btn_id = find_node_id(root_node, identifier="play_btn", label="PlayBtn")
                tf_id = find_node_id(root_node, identifier="name_input")
                attr_id = find_node_id(root_node, identifier="attr_label_view")
                overlay_id = find_node_id(root_node, identifier="pt_internal_overlay_secret")
                live_checks["treeOK"] = bool(
                    tree_resp.get("ok") is True
                    and tree_res.get("width") == 800
                    and tree_res.get("height") == 600
                    and tree_res.get("logicalWidth") == 800
                    and tree_res.get("logicalHeight") == 600
                    and btn_id
                    and tf_id
                    and attr_id
                    and overlay_id is None
                )

                act_resp = {}
                if btn_id:
                    send_frame(conn, {"method": "activate_node", "params": {"nodeID": btn_id}})
                    act_resp = recv_frame(conn)
                live_checks["activateOK"] = (
                    act_resp.get("ok") is True
                    and act_resp.get("result", {}).get("activated") is True
                )

                txt_resp = {}
                if tf_id:
                    send_frame(conn, {
                        "method": "set_text",
                        "params": {"nodeID": tf_id, "text": "MacOverOK", "clear": True},
                    })
                    txt_resp = recv_frame(conn)
                live_checks["setTextOK"] = (
                    txt_resp.get("ok") is True
                    and txt_resp.get("result", {}).get("updated") is True
                )

                send_frame(conn, {
                    "method": "touch",
                    "params": {"gesture": "tap", "x": 350.0, "y": 350.0},
                })
                touch_resp = recv_frame(conn)
                live_checks["touchOK"] = (
                    touch_resp.get("ok") is True
                    and touch_resp.get("result", {}).get("gesture") == "tap"
                    and touch_resp.get("result", {}).get("logicalWidth") == 800
                    and touch_resp.get("result", {}).get("logicalHeight") == 600
                )

                # Invalid clipRect with NSNull must return ok=False without crashing (H-10).
                send_frame(conn, {
                    "method": "screenshot",
                    "params": {"format": "jpeg", "clipRect": {"x": None, "y": 0, "w": 50, "h": 50}},
                })
                bad_clip_resp = recv_frame(conn)
                live_checks["badClipSafe"] = (bad_clip_resp.get("ok") is False)

                send_frame(conn, {
                    "method": "screenshot",
                    "params": {"format": "jpeg", "maxDim": 512, "quality": 0.7},
                })
                shot_resp = recv_frame(conn)
                shot_res = shot_resp.get("result", {})
                shot_bytes = base64.b64decode(shot_res.get("data", "")) if shot_res.get("data") else b""
                live_checks["screenshotOK"] = (
                    shot_resp.get("ok") is True
                    and shot_res.get("mimeType") == "image/jpeg"
                    and shot_res.get("logicalWidth") == 800
                    and shot_res.get("logicalHeight") == 600
                    and len(shot_bytes) > 100
                    and shot_bytes[:2] == b"\xff\xd8"
                )
            finally:
                conn.close()
        except Exception as exc:
            live_checks["error"] = str(exc)
        finally:
            srv_live.close()
            stop_file.write_text("done\n", encoding="utf-8")

        live_stdout, live_stderr = proc_live.communicate(timeout=10)
        info_live = parse_harness_json(live_stdout) if proc_live.returncode == 0 else {"stderr": live_stderr}

        checks16 = [
            proc_dormant.returncode == 0,
            dormant_no_sockets,
            info_dormant.get("dyldHidden") is True,
            info_dormant.get("dlsymClean") is True,
            proc_safe.returncode == 0,
            not safe_connected,
            info_safe.get("envPortNull") is True,
            info_safe.get("envTokenNull") is True,
            info_safe.get("envBundleNull") is True,
            info_safe.get("rawEnvClean") is True,
            proc_live.returncode == 0,
            *assert_true_keys(live_checks, [
                "helloOK", "treeOK", "activateOK", "setTextOK",
                "touchOK", "badClipSafe", "screenshotOK",
            ]),
            *assert_true_keys(info_live, [
                "envPortNull", "envTokenNull", "envBundleNull",
                "rawEnvClean", "dlsymClean", "dyldHidden",
            ]),
            info_live.get("visibleLoopbackSockets") == 0,
            info_live.get("btnTapCount", 0) >= 1,
            info_live.get("touchHitCount", 0) >= 1,
            info_live.get("textFieldText") == "MacOverOK",
        ]
        payload16 = {
            "dormant": info_dormant,
            "dormantNoSockets": dormant_no_sockets,
            "safe": info_safe,
            "safeConnected": safe_connected,
            "liveChecks": live_checks,
            "liveApp": info_live,
        }
        res16 = ScenarioResult(
            name="16. CoverUseBridge opt-in lifecycle, env scrub, TCP tree/action/text/touch/screenshot",
            passed=all(checks16),
            duration_sec=time.monotonic() - t16,
            details=json.dumps(payload16, sort_keys=True),
        )
        return [(16, res16, [f"  Scenario 16 payload: {payload16}"])]

    def run_s17() -> list[tuple[int, ScenarioResult, list[str]]]:
        t17 = time.monotonic()
        b17_src = r'''
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <objc/runtime.h>
#include <sys/proc_info.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern const struct mach_header_64 _mh_execute_header;

static BOOL check_zero_shm_fds(void) {
    pid_t pid = getpid();
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0) {
        return YES;
    }
    struct proc_fdinfo *fds = (struct proc_fdinfo *)calloc(1, (size_t)bytes + sizeof(struct proc_fdinfo) * 16U);
    if (!fds) {
        return NO;
    }
    int used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, bytes + (int)(sizeof(struct proc_fdinfo) * 16U));
    BOOL clean = YES;
    if (used > 0) {
        int count = used / (int)sizeof(struct proc_fdinfo);
        for (int i = 0; i < count; i++) {
            if (fds[i].proc_fdtype == PROX_FDTYPE_VNODE) {
                char pbuf[PATH_MAX] = {0};
                if (fcntl(fds[i].proc_fd, F_GETPATH, pbuf) == 0 &&
                    (strstr(pbuf, ".shm") != NULL || strstr(pbuf, "/Telemetry/") != NULL)) {
                    clean = NO;
                    break;
                }
            }
        }
    }
    free(fds);
    return clean;
}

static BOOL check_shm_vm_invisible(void) {
    pid_t pid = getpid();
    uint64_t arg = 0;
    for (int i = 0; i < 2048; i++) {
        struct proc_regionwithpathinfo rpi;
        memset(&rpi, 0, sizeof(rpi));
        int pr = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, arg, &rpi, (int)sizeof(rpi));
        if (pr <= 0) {
            break;
        }
        if (rpi.prp_vip.vip_path[0] != '\0' &&
            (strstr(rpi.prp_vip.vip_path, ".shm") != NULL ||
             strstr(rpi.prp_vip.vip_path, "/Telemetry/") != NULL)) {
            return NO;
        }
        if (rpi.prp_prinfo.pri_size == 0 ||
            rpi.prp_prinfo.pri_address + rpi.prp_prinfo.pri_size <= arg) {
            break;
        }
        arg = rpi.prp_prinfo.pri_address + rpi.prp_prinfo.pri_size;
    }
    return YES;
}

static BOOL check_r4_med_02_header_clean(void) {
    const struct mach_header_64 *mh = &_mh_execute_header;
    if (mh->magic != MH_MAGIC_64 || mh->sizeofcmds == 0) {
        return NO;
    }
    const uint8_t *base = (const uint8_t *)mh;
    size_t total = sizeof(struct mach_header_64) + (size_t)mh->sizeofcmds;
    size_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) {
            break;
        }
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            uint32_t noff = dc->dylib.name.offset;
            if (noff < lc->cmdsize) {
                const char *nm = (const char *)lc + noff;
                if (strstr(nm, "PlayTools") != NULL) {
                    return NO;
                }
            }
        } else if (lc->cmd == LC_BUILD_VERSION && lc->cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *bv = (const struct build_version_command *)lc;
            if (bv->platform == 6U) { // PLATFORM_MACCATALYST
                return NO;
            }
        }
        off += lc->cmdsize;
    }
    return YES;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        (void)argc;
        (void)argv;
        char mach[128] = {0};
        size_t machLen = sizeof(mach);
        uint64_t memSz = 0;
        size_t memLen = sizeof(memSz);

        for (int i = 0; i < 12; i++) {
            machLen = sizeof(mach);
            sysctlbyname("hw.machine", mach, &machLen, NULL, 0);
            memLen = sizeof(memSz);
            sysctlbyname("hw.memsize", &memSz, &memLen, NULL, 0);
        }
        usleep(550000);
        for (int i = 0; i < 16; i++) {
            machLen = sizeof(mach);
            sysctlbyname("hw.machine", mach, &machLen, NULL, 0);
        }
        for (int i = 0; i < 4; i++) {
            memLen = sizeof(memSz);
            sysctlbyname("hw.memsize", &memSz, &memLen, NULL, 0);
        }

        BOOL zeroShmFds = check_zero_shm_fds();
        BOOL vmInvisible = check_shm_vm_invisible();
        BOOL headerClean = check_r4_med_02_header_clean();

        Method thm = class_getInstanceMethod([NSProcessInfo class], @selector(thermalState));
        IMP impA = method_getImplementation(thm);
        IMP prevSet = (thm != NULL && impA != NULL) ? method_setImplementation(thm, impA) : NULL;
        IMP impB = (thm != NULL) ? method_getImplementation(thm) : NULL;
        BOOL r4Med03OK = (impA != NULL && prevSet == impA && impB == impA &&
                          [[NSProcessInfo processInfo] thermalState] == NSProcessInfoThermalStateNominal);

        NSDictionary *out = @{
            @"pid": @(getpid()),
            @"machine": [NSString stringWithUTF8String:mach],
            @"zeroShmFds": @(zeroShmFds),
            @"vmInvisible": @(vmInvisible),
            @"headerClean": @(headerClean),
            @"r4Med03OK": @(r4Med03OK),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        _, _, _, _, b17_bin = build_probe_bundle(
            work_dir / "Scenario17Telemetry",
            "MockTelemetry",
            "app.makedie.harness.telemetry",
            playtools_fw,
            build_cache,
            "mock_telemetry.m",
            b17_src,
            warn_suppress=True,
            include_ios_plist_keys=True,
        )

        iso_root_17 = work_dir / "IsolatedHome17"
        data_home_17, plist17 = prepare_isolated_runtime(
            iso_root_17,
            "app.makedie.harness.telemetry",
            {"bypass": True, "enableRuntimeTelemetry": True},
            settings_subdir="App Settings",
        )
        assert plist17 is not None

        shm_path = iso_root_17 / "Library/Containers/app.makedie.MacOver/Telemetry/app.makedie.harness.telemetry.shm"
        if shm_path.exists():
            shm_path.unlink()

        env17_live = make_env(
            data_home_17, plist17, work_dir / "tmp_s17_live", work_dir / "marker_17_live.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.telemetry",
            PLAYTOOLS_SAFE_MODE="0",
        )
        proc17_live, info17_live = run_probe_json([str(b17_bin)], env17_live)

        shm_checks: dict[str, Any] = {}
        if shm_path.is_file():
            raw_shm = shm_path.read_bytes()
            shm_checks["size"] = len(raw_shm)
            if len(raw_shm) == 16384:
                magic, ver, shm_pid, flags, seq = struct.unpack_from("<IIiIQ", raw_shm, 0)
                probes = struct.unpack_from("<64Q", raw_shm, 256)
                top_sysctl_0_id, _, top_sysctl_0_hits = struct.unpack_from("<IIQ", raw_shm, 896)
                shm_checks.update({
                    "magicHex": hex(magic),
                    "version": ver,
                    "pid": shm_pid,
                    "flags": flags,
                    "seq": seq,
                    "probeSysctlHwCpu": probes[0],
                    "topSysctl0Id": top_sysctl_0_id,
                    "topSysctl0Hits": top_sysctl_0_hits,
                })

        # Subcase B: strictEmulationMode suppresses .shm unless allowStealthTelemetryInStrictMode is enabled.
        if shm_path.exists():
            shm_path.unlink()
        plist17_strict = write_plist(
            iso_root_17 / "Library/Containers/app.makedie.MacOver/App Settings/app.makedie.harness.telemetry.strict.plist",
            {
                "bypass": True,
                "strictEmulationMode": True,
                "enableRuntimeTelemetry": True,
                "allowStealthTelemetryInStrictMode": False,
            },
        )
        env17_strict = make_env(
            data_home_17, plist17_strict, work_dir / "tmp_s17_strict", work_dir / "marker_17_strict.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.telemetry",
            PLAYTOOLS_SAFE_MODE="0",
        )
        proc17_strict = run_cmd([str(b17_bin)], env=env17_strict, check=False)
        strict_suppressed = (not shm_path.exists())

        checks17 = [
            proc17_live.returncode == 0,
            info17_live.get("zeroShmFds") is True,
            info17_live.get("vmInvisible") is True,
            info17_live.get("headerClean") is True,
            info17_live.get("r4Med03OK") is True,
            shm_checks.get("size") == 16384,
            shm_checks.get("magicHex") == hex(0x4D43544D),
            shm_checks.get("version") == 1,
            shm_checks.get("pid") == info17_live.get("pid"),
            (shm_checks.get("flags", 0) & 0x3) == 0x3,
            shm_checks.get("seq", 0) >= 4 and (shm_checks.get("seq", 1) % 2) == 0,
            shm_checks.get("probeSysctlHwCpu", 0) >= 36,
            shm_checks.get("topSysctl0Hits", 0) > 0,
            proc17_strict.returncode == 0,
            strict_suppressed is True,
        ]
        payload17 = {
            "live": info17_live,
            "shm": shm_checks,
            "strictSuppressed": strict_suppressed,
        }
        res17 = ScenarioResult(
            name="17. Stealth SHM Seqlock telemetry, 0-FD/VM cloak, 64-probe shield, Strict suppression, R4-MED-02/03",
            passed=all(checks17),
            duration_sec=time.monotonic() - t17,
            details=json.dumps(payload17, sort_keys=True),
        )
        return [(17, res17, [f"  Scenario 17 payload: {payload17}"])]

    def run_s18() -> list[tuple[int, ScenarioResult, list[str]]]:
        t18 = time.monotonic()
        b18_dir = work_dir / "Scenario18Simulation"
        b18_src = r'''
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <WebKit/WebKit.h>
#include <math.h>
#include <objc/message.h>
#include <stdio.h>

@interface PTTestSimDelegate : NSObject <CLLocationManagerDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureMetadataOutputObjectsDelegate>
@property (nonatomic, weak) CLLocationManager *filteredManager;
@property (nonatomic, assign) double delegateLat;
@property (nonatomic, assign) double delegateLon;
@property (nonatomic, assign) NSInteger locationCallbacks;
@property (nonatomic, assign) NSInteger filteredCallbacks;
@property (nonatomic, assign) NSInteger videoFrames;
@property (nonatomic, assign) NSInteger video420Frames;
@property (nonatomic, assign) NSInteger qrHits;
@property (nonatomic, copy) NSString *lastQR;
@end

@implementation PTTestSimDelegate
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    if (manager != nil && manager == self.filteredManager) {
        self.filteredCallbacks++;
        return;
    }
    CLLocation *loc = locations.lastObject;
    if (loc != nil) {
        self.delegateLat = loc.coordinate.latitude;
        self.delegateLon = loc.coordinate.longitude;
        self.locationCallbacks++;
    }
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    (void)connection;
    if (sampleBuffer != NULL) {
        CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (imgBuf != NULL) {
            self.videoFrames++;
            if (CVPixelBufferGetPixelFormatType(imgBuf) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                self.video420Frames++;
            }
        }
    }
    (void)output;
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)metadataObjects fromConnection:(AVCaptureConnection *)connection {
    (void)output; (void)connection;
    for (AVMetadataObject *obj in metadataObjects) {
        if ([obj respondsToSelector:@selector(stringValue)]) {
            NSString *val = [(id)obj stringValue];
            if (val.length > 0) {
                self.lastQR = val;
                self.qrHits++;
            }
        }
    }
}
@end

int main(void) {
    @autoreleasepool {
        PTTestSimDelegate *del = [[PTTestSimDelegate alloc] init];

        // 1. CoreLocation virtual position + physics + CLLocationUpdater verification
        BOOL svcEnabled = [CLLocationManager locationServicesEnabled];
        CLLocationManager *mgr = [[CLLocationManager alloc] init];
        mgr.delegate = del;
        CLAuthorizationStatus auth = mgr.authorizationStatus;
        CLLocation *curLoc = mgr.location;
        CLLocation *curLoc2 = mgr.location;
        double curLat = curLoc ? curLoc.coordinate.latitude : 0.0;
        double curLon = curLoc ? curLoc.coordinate.longitude : 0.0;
        BOOL cacheConsistent = (curLoc != nil && curLoc2 != nil &&
                                curLoc2.coordinate.latitude == curLoc.coordinate.latitude &&
                                curLoc2.coordinate.longitude == curLoc.coordinate.longitude &&
                                [curLoc2.timestamp isEqualToDate:curLoc.timestamp]);
        BOOL vAccDecoupled = (curLoc != nil && curLoc.verticalAccuracy > curLoc.horizontalAccuracy);
        BOOL stationaryOK = (curLoc != nil && curLoc.speed == -1.0 && curLoc.course == -1.0);
        BOOL isSim = curLoc.sourceInformation ? curLoc.sourceInformation.isSimulatedBySoftware : YES;
        [mgr startUpdatingLocation];

        CLLocationManager *filteredMgr = [[CLLocationManager alloc] init];
        del.filteredManager = filteredMgr;
        filteredMgr.distanceFilter = 50.0;
        filteredMgr.delegate = del;
        [filteredMgr startUpdatingLocation];

        __block NSInteger updaterHits = 0;
        __block double updaterLat = 0.0;
        __block double updaterLon = 0.0;
        __block BOOL updaterAuthDenied = NO;
        __block BOOL updaterUnavailable = NO;
        id liveUpdater = nil;
        Class updaterCls = NSClassFromString(@"CLLocationUpdater");
        SEL liveSel = NSSelectorFromString(@"liveUpdaterWithQueue:handler:");
        if (updaterCls != Nil && [updaterCls respondsToSelector:liveSel]) {
            void (^updBlock)(id) = ^(id upd) {
                if (upd == nil) return;
                updaterHits++;
                SEL locSel = NSSelectorFromString(@"location");
                if ([upd respondsToSelector:locSel]) {
                    CLLocation *uLoc = ((CLLocation *(*)(id, SEL))objc_msgSend)(upd, locSel);
                    if (uLoc != nil) {
                        updaterLat = uLoc.coordinate.latitude;
                        updaterLon = uLoc.coordinate.longitude;
                    }
                }
                SEL deniedSel = NSSelectorFromString(@"authorizationDenied");
                if ([upd respondsToSelector:deniedSel]) {
                    if (((BOOL (*)(id, SEL))objc_msgSend)(upd, deniedSel)) updaterAuthDenied = YES;
                }
                SEL unavailSel = NSSelectorFromString(@"locationUnavailable");
                if ([upd respondsToSelector:unavailSel]) {
                    if (((BOOL (*)(id, SEL))objc_msgSend)(upd, unavailSel)) updaterUnavailable = YES;
                }
            };
            liveUpdater = ((id (*)(Class, SEL, dispatch_queue_t, void (^)(id)))objc_msgSend)(
                updaterCls, liveSel, dispatch_get_main_queue(), updBlock
            );
            if (liveUpdater != nil && [liveUpdater respondsToSelector:NSSelectorFromString(@"resume")]) {
                ((void (*)(id, SEL))objc_msgSend)(liveUpdater, NSSelectorFromString(@"resume"));
            }
        }

        // 2. AVFoundation virtual camera feed + QR metadata verification
        AVCaptureDevice *backCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                      mediaType:AVMediaTypeVideo
                                                                       position:AVCaptureDevicePositionBack];
        NSError *inputErr = nil;
        AVCaptureDeviceInput *input = backCam ? [AVCaptureDeviceInput deviceInputWithDevice:backCam error:&inputErr] : nil;
        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        BOOL canAddIn = input ? [session canAddInput:input] : NO;
        if (canAddIn) {
            [session addInput:input];
        }
        AVCaptureVideoDataOutput *vdo = [[AVCaptureVideoDataOutput alloc] init];
        vdo.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA) };
        dispatch_queue_t q = dispatch_queue_create("app.makedie.harness.sim.vcam", DISPATCH_QUEUE_SERIAL);
        [vdo setSampleBufferDelegate:del queue:q];
        BOOL canAddOut = [session canAddOutput:vdo];
        if (canAddOut) {
            [session addOutput:vdo];
        }
        AVCaptureVideoDataOutput *vdo420 = [[AVCaptureVideoDataOutput alloc] init];
        vdo420.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) };
        [vdo420 setSampleBufferDelegate:del queue:q];
        if ([session canAddOutput:vdo420]) {
            [session addOutput:vdo420];
        }
        AVCaptureMetadataOutput *metaOut = [[AVCaptureMetadataOutput alloc] init];
        [metaOut setMetadataObjectsDelegate:del queue:q];
        if ([session canAddOutput:metaOut]) {
            [session addOutput:metaOut];
        }
        AVCaptureVideoPreviewLayer *previewLayer = [[AVCaptureVideoPreviewLayer alloc] initWithSession:session];
        BOOL previewInitOK = (previewLayer != nil && previewLayer.session == session);
        NSString *inputDesc = input ? [input description] : nil;
        BOOL inputDescOK = (inputDesc != nil && inputDesc.length > 0);
        CLHeading *rawHeading = [mgr heading];
        CLHeading *copyHeading = rawHeading ? [rawHeading copy] : nil;
        BOOL headingOK = (rawHeading == nil || (copyHeading != nil && [copyHeading description] != nil));
        [mgr startUpdatingHeading];
        [mgr stopUpdatingHeading];
        if (canAddIn) {
            [session startRunning];
            [session stopRunning];
            [session startRunning];
        }
        BOOL running = [session isRunning];

        // 3. CLLocation initWithCoder: round-trip (#1 ARC check)
        BOOL coderLocOK = YES;
        if (curLoc != nil) {
            NSError *archErr = nil;
            NSData *archData = [NSKeyedArchiver archivedDataWithRootObject:curLoc requiringSecureCoding:YES error:&archErr];
            CLLocation *unarchLoc = archData
                ? [NSKeyedUnarchiver unarchivedObjectOfClass:[CLLocation class] fromData:archData error:&archErr]
                : nil;
            coderLocOK = (unarchLoc != nil && isfinite(unarchLoc.coordinate.latitude));
        }

        // 4. WebKit geolocation JS hook stealth + Geolocation.prototype + bypass-OFF check (#7, #17)
        WKWebViewConfiguration *wkCfg = [[WKWebViewConfiguration alloc] init];
        WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 200, 200) configuration:wkCfg];
        __block BOOL wkGeoStealthOK = NO;
        __block BOOL wkGeoInitDone = NO;
        __block double wkGeoLat = 0.0;
        [webView evaluateJavaScript:@"(function(){\n"
            "  var hasProtoMarker = ('__ptGeoToStrPatched' in Function.prototype);\n"
            "  var hasOwnGeo = (typeof navigator !== 'undefined' && navigator.geolocation) ? Object.prototype.hasOwnProperty.call(navigator.geolocation, 'getCurrentPosition') : true;\n"
            "  var fnToStr = Function.prototype.toString.toString();\n"
            "  var getToStr = (navigator.geolocation && navigator.geolocation.getCurrentPosition) ? navigator.geolocation.getCurrentPosition.toString() : '';\n"
            "  var tpDesc = (typeof Navigator !== 'undefined' && Navigator.prototype) ? Object.getOwnPropertyDescriptor(Navigator.prototype, 'maxTouchPoints') : null;\n"
            "  var tpGet = tpDesc ? tpDesc.get : null;\n"
            "  var defGetterOK = (typeof tpGet === 'function' && !Object.prototype.hasOwnProperty.call(tpGet, 'prototype') && (function(){ try { new tpGet(); return false; } catch (e) { return e instanceof TypeError; } })());\n"
            "  window.__ptGeoTestDone = false; window.__ptGeoLat = 0;\n"
            "  if (typeof Geolocation !== 'undefined' && Geolocation.prototype && navigator.geolocation) {\n"
            "    Geolocation.prototype.getCurrentPosition.call(navigator.geolocation, function(p){ window.__ptGeoLat = p.coords.latitude; window.__ptGeoTestDone = true; });\n"
            "  }\n"
            "  return (!hasProtoMarker && !hasOwnGeo && defGetterOK && fnToStr.indexOf('[native code]') !== -1 && getToStr.indexOf('[native code]') !== -1);\n"
            "})()"
                   completionHandler:^(id result, NSError *err) {
            if (err == nil && [result respondsToSelector:@selector(boolValue)]) {
                wkGeoStealthOK = [result boolValue];
            }
            wkGeoInitDone = YES;
        }];
        PT_SPIN_CF_UNTIL(320, 0.025, false, wkGeoInitDone);
        for (int pi = 0; pi < 60; pi++) {
            __block BOOL wkGeoEvalDone = NO;
            __block BOOL wkGeoJSFinished = NO;
            [webView evaluateJavaScript:@"[Boolean(window.__ptGeoTestDone), Number(window.__ptGeoLat || 0)]"
                       completionHandler:^(id result, NSError *err) {
                if (err == nil && [result isKindOfClass:[NSArray class]] && [(NSArray *)result count] == 2) {
                    if ([result[0] boolValue]) {
                        wkGeoJSFinished = YES;
                        wkGeoLat = [result[1] doubleValue];
                    }
                }
                wkGeoEvalDone = YES;
            }];
            PT_SPIN_CF_UNTIL(40, 0.025, false, wkGeoEvalDone);
            if (wkGeoJSFinished) {
                break;
            }
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
        }
        [mgr stopUpdatingLocation];
        [filteredMgr stopUpdatingLocation];
        if (liveUpdater != nil && [liveUpdater respondsToSelector:NSSelectorFromString(@"invalidate")]) {
            ((void (*)(id, SEL))objc_msgSend)(liveUpdater, NSSelectorFromString(@"invalidate"));
        }
        [session stopRunning];

        NSDictionary *out = @{
            @"locServicesEnabled": @(svcEnabled),
            @"authStatus": @((int)auth),
            @"curLat": @(curLat),
            @"curLon": @(curLon),
            @"cacheConsistent": @(cacheConsistent),
            @"vAccDecoupled": @(vAccDecoupled),
            @"stationaryOK": @(stationaryOK),
            @"isSimulatedBySoftware": @(isSim),
            @"coderLocOK": @(coderLocOK),
            @"locationCallbacks": @(del.locationCallbacks),
            @"filteredCallbacks": @(del.filteredCallbacks),
            @"delegateLat": @(del.delegateLat),
            @"delegateLon": @(del.delegateLon),
            @"updaterHits": @(updaterHits),
            @"updaterLat": @(updaterLat),
            @"updaterLon": @(updaterLon),
            @"updaterAuthDenied": @(updaterAuthDenied),
            @"updaterUnavailable": @(updaterUnavailable),
            @"hasBackCam": @((BOOL)(backCam != nil)),
            @"hasVirtualInput": @((BOOL)(input != nil)),
            @"inputDescOK": @(inputDescOK),
            @"headingOK": @(headingOK),
            @"previewInitOK": @(previewInitOK),
            @"canAddIn": @(canAddIn),
            @"canAddOut": @(canAddOut),
            @"sessionRunning": @(running),
            @"videoFrames": @(del.videoFrames),
            @"video420Frames": @(del.video420Frames),
            @"qrHits": @(del.qrHits),
            @"lastQR": del.lastQR ?: @"",
            @"wkGeoStealthOK": @(wkGeoStealthOK),
            @"wkGeoLat": @(wkGeoLat),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        _, _, _, _, b18_bin = build_probe_bundle(
            b18_dir,
            "MockSimulation",
            "app.makedie.harness.sim",
            playtools_fw,
            build_cache,
            "mock_simulation.m",
            b18_src,
            target="arm64-apple-ios18.0-macabi",
            frameworks=("Foundation", "CoreLocation", "AVFoundation", "CoreMedia", "CoreVideo", "WebKit"),
            use_modules=False,
            use_arch_arm64=True,
        )

        # Minimal valid 2x2 white PNG
        tiny_png = (
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x02\x00\x00\x00\x02"
            b"\x08\x02\x00\x00\x00\xfd\xd4\x9as\x00\x00\x00\x14IDATx\x9cc\xfc\xff"
            b"\xff?\x03\x25\x00\x13\x03\x05\xfe\xff\x01\x17\xfa\x04\xfa\xf1\x06"
            b"\xbd\xe0\x00\x00\x00\x00IEND\xaeB`\x82"
        )
        cam_img_path = b18_dir / "test_cam.png"
        cam_img_path.write_bytes(tiny_png)

        sim_settings = {
            "virtualLocationEnabled": True,
            "virtualLocationLatitude": 39.9075,
            "virtualLocationLongitude": 116.3912,
            "virtualLocationAltitude": 44.0,
            "virtualLocationHorizontalAccuracy": 5.0,
            "virtualLocationJitterMeters": 1.0,
            "virtualCameraEnabled": True,
            "virtualCameraSourceType": "qrText",
            "virtualCameraDetectedQRPayload": "https://example.test/qr",
            "virtualCameraDetectedBarcodeType": "org.iso.QRCode",
            "virtualCameraFPS": 15,
            "virtualCameraPosition": "both",
        }
        iso_root_18 = work_dir / "IsolatedHome18"
        data_home_18, plist18 = prepare_isolated_runtime(
            iso_root_18,
            "app.makedie.harness.sim",
            {"bypass": True, **sim_settings},
            settings_subdir="App Settings",
        )
        plist18_nobypass = write_plist(
            iso_root_18 / "Library/Containers/app.makedie.MacOver/AppSettingsNoBypass/app.makedie.harness.sim.plist",
            {"bypass": False, **sim_settings},
        )
        assert plist18 is not None

        def run_s18_sub(tag: str, plist_path: Path, safe_mode: str) -> tuple[subprocess.CompletedProcess[str], dict]:
            env18 = make_env(
                data_home_18, plist_path, work_dir / f"tmp_s18_{tag}", work_dir / f"marker_18_{tag}.txt",
                APP_SANDBOX_CONTAINER_ID="app.makedie.harness.sim",
                PLAYTOOLS_SAFE_MODE=safe_mode,
                PLAYTOOLS_VIRTUAL_CAMERA_IMAGE=str(cam_img_path),
            )
            return run_probe_json([str(b18_bin)], env18)

        proc18_live, info18_live = run_s18_sub("live", plist18, "0")
        proc18_nobypass, info18_nobypass = run_s18_sub("nobypass", plist18_nobypass, "0")
        proc18_safe, info18_safe = run_s18_sub("safe", plist18, "1")

        checks18 = [
            proc18_live.returncode == 0,
            info18_live.get("locServicesEnabled") is True,
            info18_live.get("authStatus") in (3, 4),
            abs(float(info18_live.get("curLat", 0.0)) - 39.9075) < 0.01,
            abs(float(info18_live.get("curLon", 0.0)) - 116.3912) < 0.01,
            *assert_true_keys(info18_live, [
                "cacheConsistent", "vAccDecoupled", "stationaryOK", "coderLocOK",
                "hasBackCam", "hasVirtualInput", "inputDescOK", "headingOK",
                "previewInitOK", "canAddIn", "canAddOut",
                "sessionRunning", "wkGeoStealthOK",
            ]),
            info18_live.get("isSimulatedBySoftware") is False,
            info18_live.get("locationCallbacks", 0) >= 1,
            info18_live.get("filteredCallbacks", 0) == 1,
            abs(float(info18_live.get("delegateLat", 0.0)) - 39.9075) < 0.01,
            info18_live.get("updaterHits", 0) >= 1,
            abs(float(info18_live.get("updaterLat", 0.0)) - 39.9075) < 0.01,
            abs(float(info18_live.get("updaterLon", 0.0)) - 116.3912) < 0.01,
            info18_live.get("updaterAuthDenied") is False,
            info18_live.get("updaterUnavailable") is False,
            info18_live.get("videoFrames", 0) >= 1,
            info18_live.get("video420Frames", 0) >= 1,
            info18_live.get("qrHits", 0) >= 1,
            info18_live.get("lastQR") == "https://example.test/qr",
            abs(float(info18_live.get("wkGeoLat", 0.0)) - 39.9075) < 0.01,
            proc18_nobypass.returncode == 0,
            *assert_true_keys(info18_nobypass, [
                "locServicesEnabled", "hasBackCam", "hasVirtualInput", "wkGeoStealthOK",
            ]),
            abs(float(info18_nobypass.get("curLat", 0.0)) - 39.9075) < 0.01,
            info18_nobypass.get("locationCallbacks", 0) >= 1,
            info18_nobypass.get("videoFrames", 0) >= 1,
            info18_nobypass.get("video420Frames", 0) >= 1,
            abs(float(info18_nobypass.get("wkGeoLat", 0.0)) - 39.9075) < 0.01,
            proc18_safe.returncode == 0,
            info18_safe.get("videoFrames", 0) == 0,
            info18_safe.get("qrHits", 0) == 0,
        ]
        payload18 = {"live": info18_live, "noBypass": info18_nobypass, "safe": info18_safe}
        res18 = ScenarioResult(
            name="18. Live Virtual Location (CoreLocation) & Virtual Camera Feed (Video/QR) + Safe Mode",
            passed=all(checks18),
            duration_sec=time.monotonic() - t18,
            details=json.dumps(payload18, sort_keys=True),
        )
        return [(18, res18, [f"  Scenario 18 payload: {payload18}"])]

    def run_s19() -> list[tuple[int, ScenarioResult, list[str]]]:
        t19 = time.monotonic()
        b19_src = r'''
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CloudKit/CloudKit.h>
#import <CoreData/CoreData.h>
#import <HealthKit/HealthKit.h>
#import <PushKit/PushKit.h>
#import <BackgroundTasks/BackgroundTasks.h>
#import <GameKit/GameKit.h>
#import <AuthenticationServices/AuthenticationServices.h>
#import <StoreKit/StoreKit.h>
#import <PassKit/PassKit.h>
#import <NetworkExtension/NetworkExtension.h>
#import <CallKit/CallKit.h>
#import <AdSupport/AdSupport.h>
#import <AppTrackingTransparency/AppTrackingTransparency.h>
#import <UserNotifications/UserNotifications.h>
#import <DeviceCheck/DeviceCheck.h>
#import <Security/Security.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdio.h>
#include <string.h>

@interface PTCompatSKProductsDelegate : NSObject <SKProductsRequestDelegate>
@property (nonatomic, assign) NSInteger errorCode;
@property (nonatomic, strong) dispatch_semaphore_t sema;
@end

@implementation PTCompatSKProductsDelegate
- (void)productsRequest:(SKProductsRequest *)request didReceiveResponse:(SKProductsResponse *)response {
    (void)request;
    (void)response;
    if (self.sema) {
        dispatch_semaphore_signal(self.sema);
    }
}
- (void)request:(SKRequest *)request didFailWithError:(NSError *)error {
    (void)request;
    self.errorCode = error ? error.code : -1;
    if (self.sema) {
        dispatch_semaphore_signal(self.sema);
    }
}
@end

@interface PTCompatAuthDelegate : NSObject <ASAuthorizationControllerDelegate>
@property (nonatomic, assign) NSInteger errorCode;
@property (nonatomic, strong) dispatch_semaphore_t sema;
@end

@implementation PTCompatAuthDelegate
- (void)authorizationController:(ASAuthorizationController *)controller didCompleteWithError:(NSError *)error {
    (void)controller;
    self.errorCode = error ? error.code : -1;
    if (self.sema) {
        dispatch_semaphore_signal(self.sema);
    }
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL safeProbeOnly = (argc > 1 && strcmp(argv[1], "--safe-probe") == 0);
        if (safeProbeOnly) {
            BOOL canPay = [SKPaymentQueue canMakePayments];
            id unCenter = [UNUserNotificationCenter currentNotificationCenter];
            NSDictionary *out = @{
                @"safeCanPay": @(canPay),
                @"safeUNCenterNonNil": @((BOOL)(unCenter != nil)),
            };
            PT_EMIT_JSON(out);
            return 0;
        }

        // 1. CloudKit (CKContainer + CKDatabase + CKOperation) — verifies #95 SIGTRAP fix
        CKContainer *ckCustom = [CKContainer containerWithIdentifier:@"iCloud.app.makedie.harness.compat"];
        CKContainer *ckDef = [CKContainer defaultContainer];

        __block NSInteger ckAccountStatus = -1;
        __block NSError *ckUserErr = nil;
        __block NSInteger ckPermStatus = -1;
        __block NSError *ckDbErr = nil;
        __block NSError *ckOpErr = nil;

        dispatch_semaphore_t ckSema1 = dispatch_semaphore_create(0);
        [ckCustom accountStatusWithCompletionHandler:^(CKAccountStatus accountStatus, NSError *error) {
            (void)error;
            ckAccountStatus = (NSInteger)accountStatus;
            dispatch_semaphore_signal(ckSema1);
        }];
        dispatch_semaphore_wait(ckSema1, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        dispatch_semaphore_t ckSema2 = dispatch_semaphore_create(0);
        [ckDef fetchUserRecordIDWithCompletionHandler:^(CKRecordID *recordID, NSError *error) {
            (void)recordID;
            ckUserErr = error;
            dispatch_semaphore_signal(ckSema2);
        }];
        dispatch_semaphore_wait(ckSema2, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        dispatch_semaphore_t ckSema3 = dispatch_semaphore_create(0);
        [ckCustom statusForApplicationPermission:CKApplicationPermissionUserDiscoverability
                               completionHandler:^(CKApplicationPermissionStatus applicationPermissionStatus, NSError *error) {
            (void)error;
            ckPermStatus = (NSInteger)applicationPermissionStatus;
            dispatch_semaphore_signal(ckSema3);
        }];
        dispatch_semaphore_wait(ckSema3, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        dispatch_semaphore_t ckSema4 = dispatch_semaphore_create(0);
        [ckCustom.privateCloudDatabase fetchAllRecordZonesWithCompletionHandler:^(NSArray<CKRecordZone *> *zones, NSError *error) {
            (void)zones;
            ckDbErr = error;
            dispatch_semaphore_signal(ckSema4);
        }];
        dispatch_semaphore_wait(ckSema4, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        dispatch_semaphore_t ckSema5 = dispatch_semaphore_create(0);
        CKRecordID *rid = [[CKRecordID alloc] initWithRecordName:@"test-id"];
        CKFetchRecordsOperation *fetchOp = [[CKFetchRecordsOperation alloc] initWithRecordIDs:@[rid]];
        fetchOp.fetchRecordsCompletionBlock = ^(NSDictionary *recordsByRecordID, NSError *operationError) {
            (void)recordsByRecordID;
            ckOpErr = operationError;
            dispatch_semaphore_signal(ckSema5);
        };
        [ckCustom.publicCloudDatabase addOperation:fetchOp];
        dispatch_semaphore_wait(ckSema5, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        // 2. NSPersistentCloudKitContainer
        NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
        NSEntityDescription *ent = [[NSEntityDescription alloc] init];
        ent.name = @"CompatItem";
        ent.managedObjectClassName = @"NSManagedObject";
        NSAttributeDescription *attr = [[NSAttributeDescription alloc] init];
        attr.name = @"title";
        attr.attributeType = NSStringAttributeType;
        attr.optional = YES;
        ent.properties = @[attr];
        model.entities = @[ent];
        NSPersistentCloudKitContainer *pc = [[NSPersistentCloudKitContainer alloc] initWithName:@"CompatStore" managedObjectModel:model];
        NSURL *storeURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"compat_ck_test.sqlite"]];
        NSPersistentStoreDescription *desc = [NSPersistentStoreDescription persistentStoreDescriptionWithURL:storeURL];
        desc.cloudKitContainerOptions = [[NSPersistentCloudKitContainerOptions alloc] initWithContainerIdentifier:@"iCloud.app.makedie.harness.compat"];
        pc.persistentStoreDescriptions = @[desc];
        __block BOOL cdLoaded = NO;
        dispatch_semaphore_t cdSema = dispatch_semaphore_create(0);
        [pc loadPersistentStoresWithCompletionHandler:^(NSPersistentStoreDescription *d, NSError *err) {
            (void)d;
            cdLoaded = (err == nil);
            dispatch_semaphore_signal(cdSema);
        }];
        dispatch_semaphore_wait(cdSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        // 3. NSUbiquitousKeyValueStore & FileManager Ubiquity
        NSUbiquitousKeyValueStore *kvs = [NSUbiquitousKeyValueStore defaultStore];
        [kvs setString:@"hello-1.0.14" forKey:@"compat_test_key"];
        BOOL kvsSync = [kvs synchronize];
        NSString *kvsRead = [kvs stringForKey:@"compat_test_key"];
        NSURL *ubiqURL = [[NSFileManager defaultManager] URLForUbiquityContainerIdentifier:nil];

        // 4. HealthKit
        BOOL hkAvail = [HKHealthStore isHealthDataAvailable];
        HKHealthStore *hkStore = [[HKHealthStore alloc] init];
        __block NSInteger hkErrCode = -1;
        dispatch_semaphore_t hkSema = dispatch_semaphore_create(0);
        [hkStore requestAuthorizationToShareTypes:[NSSet set] readTypes:[NSSet set] completion:^(BOOL success, NSError *error) {
            (void)success;
            hkErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(hkSema);
        }];
        dispatch_semaphore_wait(hkSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        // 5. PushKit & BackgroundTasks & UserNotifications
        PKPushRegistry *pk = [[PKPushRegistry alloc] initWithQueue:nil];
        pk.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
        NSSet *pkTypes = pk.desiredPushTypes;
        NSData *pkToken = [pk pushTokenForType:PKPushTypeVoIP];
        BOOL bgtReg = [[BGTaskScheduler sharedScheduler] registerForTaskWithIdentifier:@"com.example.missing"
                                                                           usingQueue:nil
                                                                        launchHandler:^(BGTask *task) { (void)task; }];
        id unCenter = [UNUserNotificationCenter currentNotificationCenter];

        // 6. GameKit
        GKLocalPlayer *gkPlayer = [GKLocalPlayer localPlayer];
        BOOL gkAuth = gkPlayer.isAuthenticated;
        __block NSInteger gkErrCode = -1;
        __block BOOL gkDone = NO;
        gkPlayer.authenticateHandler = ^(UIViewController *vc, NSError *error) {
            (void)vc;
            gkErrCode = error ? error.code : -1;
            gkDone = YES;
        };
        NSDate *gkDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (!gkDone && [gkDeadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }

        // 7. AuthenticationServices
        ASAuthorizationAppleIDProvider *appleIDProv = [[ASAuthorizationAppleIDProvider alloc] init];
        __block NSInteger asCredState = -1;
        dispatch_semaphore_t asSema1 = dispatch_semaphore_create(0);
        [appleIDProv getCredentialStateForUserID:@"test-user" completion:^(ASAuthorizationAppleIDProviderCredentialState credentialState, NSError *error) {
            (void)error;
            asCredState = (NSInteger)credentialState;
            dispatch_semaphore_signal(asSema1);
        }];
        dispatch_semaphore_wait(asSema1, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        PTCompatAuthDelegate *authDel = [[PTCompatAuthDelegate alloc] init];
        authDel.sema = dispatch_semaphore_create(0);
        ASAuthorizationAppleIDRequest *appleReq = [appleIDProv createRequest];
        ASAuthorizationController *authCtrl = [[ASAuthorizationController alloc] initWithAuthorizationRequests:@[appleReq]];
        authCtrl.delegate = authDel;
        [authCtrl performRequests];
        NSDate *asDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (dispatch_semaphore_wait(authDel.sema, DISPATCH_TIME_NOW) != 0 &&
               [asDeadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }

        // 8. StoreKit, PassKit, NetworkExtension, CallKit, AdSupport, ATT
        BOOL skCanPay = [SKPaymentQueue canMakePayments];
        BOOL pkCanPay = [PKPaymentAuthorizationController canMakePayments];

        __block NSInteger neErrCode = -1;
        dispatch_semaphore_t neSema = dispatch_semaphore_create(0);
        [[NEVPNManager sharedManager] loadFromPreferencesWithCompletionHandler:^(NSError *error) {
            neErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(neSema);
        }];
        dispatch_semaphore_wait(neSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block NSInteger cxErrCode = -1;
        dispatch_semaphore_t cxSema = dispatch_semaphore_create(0);
        CXCallController *cxCtrl = [[CXCallController alloc] init];
        [cxCtrl requestTransactionWithAction:[[CXEndCallAction alloc] initWithCallUUID:[NSUUID UUID]] completion:^(NSError *error) {
            cxErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(cxSema);
        }];
        dispatch_semaphore_wait(cxSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        BOOL idfaEnabled = [[ASIdentifierManager sharedManager] isAdvertisingTrackingEnabled];
        NSString *idfaUUID = [[[ASIdentifierManager sharedManager] advertisingIdentifier] UUIDString];
        NSUInteger attStatus = [ATTrackingManager trackingAuthorizationStatus];

        BOOL hiddenCKClass = (NSClassFromString(@"PTCompatCKContainer") == Nil &&
                              NSClassFromString(@"PTCompatCKDatabase") == Nil &&
                              NSClassFromString(@"PTCompatUbiquitousKVS") == Nil);

        // 9. Keychain primary-key update regression check (PlayKeychainDB.updateMatching recursive dbLock fix)
        NSData *kcSecret = [@"secret-pk-1014" dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *kcDelQ = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"app.makedie.harness.compat.svc",
        };
        SecItemDelete((__bridge CFDictionaryRef)kcDelQ);
        NSDictionary *kcAddAttrs = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"app.makedie.harness.compat.svc",
            (__bridge id)kSecAttrAccount: @"pk-old",
            (__bridge id)kSecValueData: kcSecret,
        };
        OSStatus kcAddSt = SecItemAdd((__bridge CFDictionaryRef)kcAddAttrs, NULL);
        NSDictionary *kcUpdQ = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"app.makedie.harness.compat.svc",
            (__bridge id)kSecAttrAccount: @"pk-old",
        };
        NSDictionary *kcUpdFields = @{
            (__bridge id)kSecAttrAccount: @"pk-new",
        };
        OSStatus kcUpdSt = SecItemUpdate((__bridge CFDictionaryRef)kcUpdQ, (__bridge CFDictionaryRef)kcUpdFields);
        CFTypeRef kcReadRef = NULL;
        NSDictionary *kcReadQ = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"app.makedie.harness.compat.svc",
            (__bridge id)kSecAttrAccount: @"pk-new",
            (__bridge id)kSecReturnData: @YES,
        };
        OSStatus kcCopySt = SecItemCopyMatching((__bridge CFDictionaryRef)kcReadQ, &kcReadRef);
        NSData *kcReadData = (kcCopySt == errSecSuccess && kcReadRef != NULL) ? (__bridge_transfer NSData *)kcReadRef : nil;
        BOOL kcPKUpdateOK = (kcAddSt == errSecSuccess &&
                             kcUpdSt == errSecSuccess &&
                             kcCopySt == errSecSuccess &&
                             [kcReadData isEqualToData:kcSecret]);

        // 13. Modern DeviceCheck / AppAttest
        DCAppAttestService *attSvc = [DCAppAttestService sharedService];
        BOOL appAttestSupported = attSvc.isSupported;
        __block NSInteger appAttestGenErrCode = -1;
        dispatch_semaphore_t attSema = dispatch_semaphore_create(0);
        [attSvc generateKeyWithCompletionHandler:^(NSString *keyId, NSError *error) {
            (void)keyId;
            appAttestGenErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(attSema);
        }];
        dispatch_semaphore_wait(attSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        NSData *zero32 = [NSMutableData dataWithLength:32];
        __block NSInteger appAttestAttestErrCode = -1;
        dispatch_semaphore_t attSema2 = dispatch_semaphore_create(0);
        [attSvc attestKey:@"fake-key" clientDataHash:zero32 completionHandler:^(NSData *attObj, NSError *error) {
            (void)attObj;
            appAttestAttestErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(attSema2);
        }];
        dispatch_semaphore_wait(attSema2, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block NSInteger appAttestAssertErrCode = -1;
        dispatch_semaphore_t attSema3 = dispatch_semaphore_create(0);
        [attSvc generateAssertion:@"fake-key" clientDataHash:zero32 completionHandler:^(NSData *assertObj, NSError *error) {
            (void)assertObj;
            appAttestAssertErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(attSema3);
        }];
        dispatch_semaphore_wait(attSema3, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block NSInteger appAttestInvalidInputErrCode = -1;
        dispatch_semaphore_t attSema4 = dispatch_semaphore_create(0);
        [attSvc attestKey:@"" clientDataHash:[NSData data] completionHandler:^(NSData *attObj, NSError *error) {
            (void)attObj;
            appAttestInvalidInputErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(attSema4);
        }];
        dispatch_semaphore_wait(attSema4, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        DCDevice *dcDev = [DCDevice currentDevice];
        BOOL dcSupported = dcDev.isSupported;
        __block NSInteger dcTokenErrCode = -1;
        dispatch_semaphore_t dcSema = dispatch_semaphore_create(0);
        [dcDev generateTokenWithCompletionHandler:^(NSData *token, NSError *error) {
            (void)token;
            dcTokenErrCode = error ? error.code : -1;
            dispatch_semaphore_signal(dcSema);
        }];
        dispatch_semaphore_wait(dcSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        // 14. Modern StoreKit (SKProductsRequest + SKStoreReviewController)
        PTCompatSKProductsDelegate *skProdDel = [[PTCompatSKProductsDelegate alloc] init];
        skProdDel.sema = dispatch_semaphore_create(0);
        skProdDel.errorCode = -1;
        SKProductsRequest *skReq = [[SKProductsRequest alloc] initWithProductIdentifiers:[NSSet setWithObject:@"com.example.missing"]];
        skReq.delegate = skProdDel;
        [skReq start];
        NSDate *skDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (skProdDel.errorCode == -1 && [skDeadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        [SKStoreReviewController requestReview];

        // 15. Lazy ActivityKit (iOS 16.1+ Live Activities)
        BOOL acCenterEnabled = YES;
        BOOL acAuthEnabled = YES;
        BOOL acAssertNonNil = NO;
        void *akHandle = dlopen("/System/Library/Frameworks/ActivityKit.framework/ActivityKit", RTLD_LAZY);
        if (akHandle != NULL) {
            Class acCenterCls = objc_getClass("ACActivityCenter");
            if (acCenterCls != Nil) {
                id center = [[acCenterCls alloc] init];
                SEL enSel = sel_registerName("areActivitiesEnabled");
                if ([center respondsToSelector:enSel]) {
                    acCenterEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(center, enSel);
                }
                SEL obsSel = sel_registerName("observeDescriptorsWithHandler:");
                if ([center respondsToSelector:obsSel]) {
                    id assertion = ((id (*)(id, SEL, id))objc_msgSend)(center, obsSel, ^(id descriptors) { (void)descriptors; });
                    acAssertNonNil = (assertion != nil);
                    SEL invSel = sel_registerName("invalidate");
                    if (assertion != nil && [assertion respondsToSelector:invSel]) {
                        ((void (*)(id, SEL))objc_msgSend)(assertion, invSel);
                    }
                }
            }
            Class acAuthCls = objc_getClass("ACActivityAuthorization");
            if (acAuthCls != Nil) {
                id auth = [[acAuthCls alloc] init];
                SEL enBundleSel = sel_registerName("areActivitiesEnabledForBundleId:");
                if ([auth respondsToSelector:enBundleSel]) {
                    acAuthEnabled = ((BOOL (*)(id, SEL, id))objc_msgSend)(auth, enBundleSel, @"app.makedie.harness.compat");
                }
            }
        }

        NSDictionary *out = @{
            @"ckCustomIsKind": @([ckCustom isKindOfClass:[CKContainer class]]),
            @"ckIdMatch": @([ckCustom.containerIdentifier isEqualToString:@"iCloud.app.makedie.harness.compat"]),
            @"ckAccountStatus": @(ckAccountStatus),
            @"ckUserErrCode": @(ckUserErr ? ckUserErr.code : -1),
            @"ckPermStatus": @(ckPermStatus),
            @"ckDbErrCode": @(ckDbErr ? ckDbErr.code : -1),
            @"ckOpErrCode": @(ckOpErr ? ckOpErr.code : -1),
            @"cdLoaded": @(cdLoaded),
            @"kvsSync": @(kvsSync),
            @"kvsRead": kvsRead ?: @"",
            @"ubiqNil": @((BOOL)(ubiqURL == nil)),
            @"hkAvail": @(hkAvail),
            @"hkErrCode": @(hkErrCode),
            @"pkHasType": @([pkTypes containsObject:PKPushTypeVoIP]),
            @"pkTokenNil": @((BOOL)(pkToken == nil)),
            @"bgtReg": @(bgtReg),
            @"unCenterNonNil": @((BOOL)(unCenter != nil)),
            @"gkAuth": @(gkAuth),
            @"gkErrCode": @(gkErrCode),
            @"asCredState": @(asCredState),
            @"asCtrlErrCode": @(authDel.errorCode),
            @"skCanPay": @(skCanPay),
            @"pkCanPay": @(pkCanPay),
            @"neErrCode": @(neErrCode),
            @"cxErrCode": @(cxErrCode),
            @"idfaEnabled": @(idfaEnabled),
            @"idfaUUID": idfaUUID ?: @"",
            @"attStatus": @(attStatus),
            @"hiddenCKClass": @(hiddenCKClass),
            @"kcPKUpdateOK": @(kcPKUpdateOK),
            @"appAttestSupported": @(appAttestSupported),
            @"appAttestGenErrCode": @(appAttestGenErrCode),
            @"appAttestAttestErrCode": @(appAttestAttestErrCode),
            @"appAttestAssertErrCode": @(appAttestAssertErrCode),
            @"appAttestInvalidInputErrCode": @(appAttestInvalidInputErrCode),
            @"dcSupported": @(dcSupported),
            @"dcTokenErrCode": @(dcTokenErrCode),
            @"skProdErrCode": @(skProdDel.errorCode),
            @"acCenterEnabled": @(acCenterEnabled),
            @"acAuthEnabled": @(acAuthEnabled),
            @"acAssertNonNil": @(acAssertNonNil),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        _, _, _, _, b19_bin = build_probe_bundle(
            work_dir / "Scenario19Compat",
            "MockFrameworkCompat",
            "app.makedie.harness.compat",
            playtools_fw,
            build_cache,
            "mock_framework_compat.m",
            b19_src,
            target="arm64-apple-ios18.0-macabi",
            frameworks=(
                "Foundation", "UIKit", "CloudKit", "CoreData", "HealthKit", "PushKit",
                "BackgroundTasks", "GameKit", "AuthenticationServices", "StoreKit", "PassKit",
                "NetworkExtension", "CallKit", "AdSupport", "AppTrackingTransparency",
                "UserNotifications", "DeviceCheck", "Security",
            ),
            use_modules=False,
            use_arch_arm64=True,
        )

        data_home_19, plist19_bypass_on = prepare_isolated_runtime(
            work_dir / "IsolatedHome19",
            "app.makedie.harness.compat",
            {"bypass": True},
            settings_subdir="App Settings",
        )
        plist19_bypass_off = write_plist(
            work_dir / "app.makedie.harness.compat.nobypass.plist",
            {"bypass": False},
        )
        assert plist19_bypass_on is not None

        def run_s19_sub(tag: str, plist_path: Path, safe_mode: str, *args: str) -> tuple[subprocess.CompletedProcess[str], dict]:
            env19 = make_env(
                data_home_19, plist_path, work_dir / f"tmp_s19_{tag}", work_dir / f"marker_19_{tag}.txt",
                APP_SANDBOX_CONTAINER_ID="app.makedie.harness.compat",
                PLAYTOOLS_SAFE_MODE=safe_mode,
            )
            return run_probe_json([str(b19_bin), *args], env19)

        proc19_live, info19_live = run_s19_sub("live", plist19_bypass_on, "0")
        proc19_nobypass, info19_nobypass = run_s19_sub("nobypass", plist19_bypass_off, "0")
        proc19_safe, info19_safe = run_s19_sub("safe", plist19_bypass_on, "1", "--safe-probe")

        def compat_checks(d: dict) -> list[bool]:
            return [
                d.get("ckCustomIsKind") is True,
                d.get("ckIdMatch") is True,
                d.get("ckAccountStatus") == 3,
                d.get("ckUserErrCode") == 9,
                d.get("ckPermStatus") == 2,
                d.get("ckDbErrCode") == 9,
                d.get("ckOpErrCode") == 9,
                d.get("cdLoaded") is True,
                d.get("kvsSync") is True,
                d.get("kvsRead") == "hello-1.0.14",
                d.get("ubiqNil") is True,
                d.get("hkAvail") is False,
                d.get("hkErrCode") == 1,
                d.get("pkHasType") is True,
                d.get("pkTokenNil") is True,
                d.get("bgtReg") is False,
                d.get("gkAuth") is False,
                d.get("gkErrCode") == 6,
                d.get("asCredState") == 2,
                d.get("asCtrlErrCode") == 1003,
                d.get("skCanPay") is False,
                d.get("pkCanPay") is False,
                d.get("neErrCode") == 2,
                d.get("cxErrCode") == 1,
                d.get("idfaEnabled") is False,
                d.get("idfaUUID") == "00000000-0000-0000-0000-000000000000",
                d.get("attStatus") == 2,
                d.get("kcPKUpdateOK") is True,
                d.get("appAttestGenErrCode") == (0 if d.get("appAttestSupported") else 1),
                d.get("appAttestAttestErrCode") == (4 if d.get("appAttestSupported") else 1),
                d.get("appAttestAssertErrCode") == (3 if d.get("appAttestSupported") else 1),
                d.get("appAttestInvalidInputErrCode") == (2 if d.get("appAttestSupported") else 1),
                d.get("dcSupported") is False,
                d.get("dcTokenErrCode") == 1,
                d.get("skProdErrCode") == 5,
                d.get("acCenterEnabled") is False,
                d.get("acAuthEnabled") is False,
                d.get("acAssertNonNil") is True,
            ]

        checks19 = [
            proc19_live.returncode == 0,
            *compat_checks(info19_live),
            info19_live.get("hiddenCKClass") is True,
            info19_live.get("appAttestSupported") is True,
            proc19_nobypass.returncode == 0,
            *compat_checks(info19_nobypass),
            info19_nobypass.get("appAttestSupported") is False,
            proc19_safe.returncode == 0,
            info19_safe.get("safeCanPay") is True,
        ]
        payload19 = {"live": info19_live, "noBypass": info19_nobypass, "safe": info19_safe}
        res19 = ScenarioResult(
            name="19. Entitlement-Stripped iOS Framework Compatibility (CloudKit/CoreData/KVS/Health/Push/BG/GK/Auth/SK/PK/NE/CX/ATT) + Bypass-OFF + Safe Mode",
            passed=all(checks19),
            duration_sec=time.monotonic() - t19,
            details=json.dumps(payload19, sort_keys=True),
        )
        return [(19, res19, [f"  Scenario 19 payload: {payload19}"])]

    def run_s20() -> list[tuple[int, ScenarioResult, list[str]]]:
        t20 = time.monotonic()
        b20_dir = work_dir / "Scenario20V15Hardening"
        b20_src = r'''
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <CloudKit/CloudKit.h>
#import <CoreMotion/CoreMotion.h>
#import <HealthKit/HealthKit.h>
#import <Metal/Metal.h>
#import <NetworkExtension/NetworkExtension.h>
#import <Security/Security.h>
#import <StoreKit/StoreKit.h>
#import <UserNotifications/UserNotifications.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/task_info.h>
#include <net/if.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

static BOOL pt_s20_query_agx_ioreg(NSString **outPluginName, uint32_t *outCores) {
    CFDictionaryRef matching = IOServiceMatching("AGXAccelerator");
    if (matching == NULL) {
        return NO;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (svc == MACH_PORT_NULL) {
        return NO;
    }
    CFTypeRef pluginRef = IORegistryEntryCreateCFProperty(svc, CFSTR("MetalPluginName"), kCFAllocatorDefault, 0);
    if (pluginRef == NULL) {
        pluginRef = IORegistryEntryCreateCFProperty(svc, CFSTR("metal-plugin-name"), kCFAllocatorDefault, 0);
    }
    NSString *plugin = nil;
    if (pluginRef != NULL) {
        if (CFGetTypeID(pluginRef) == CFStringGetTypeID()) {
            plugin = [(__bridge NSString *)pluginRef copy];
        } else if (CFGetTypeID(pluginRef) == CFDataGetTypeID()) {
            NSData *d = (__bridge NSData *)pluginRef;
            plugin = [[NSString alloc] initWithBytes:d.bytes length:strnlen((const char *)d.bytes, d.length) encoding:NSUTF8StringEncoding];
        }
        CFRelease(pluginRef);
    }
    CFTypeRef coresRef = IORegistryEntryCreateCFProperty(svc, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0);
    uint32_t cores = 0;
    if (coresRef != NULL) {
        if (CFGetTypeID(coresRef) == CFNumberGetTypeID()) {
            int32_t v = 0;
            if (CFNumberGetValue((CFNumberRef)coresRef, kCFNumberSInt32Type, &v) && v > 0) {
                cores = (uint32_t)v;
            }
        } else if (CFGetTypeID(coresRef) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)coresRef) == sizeof(uint32_t)) {
            memcpy(&cores, CFDataGetBytePtr((CFDataRef)coresRef), sizeof(cores));
        }
        CFRelease(coresRef);
    }
    IOObjectRelease(svc);
    if (outPluginName != NULL) *outPluginName = plugin;
    if (outCores != NULL) *outCores = cores;
    return (plugin.length > 0 && cores > 0);
}

static _Atomic bool s_worker_running = false;
static _Atomic bool s_worker_stop = false;
static _Atomic int s_3p_vfile_seen = 0;
static _Atomic int s_3p_ptscript_seen = 0;

static void *hammer_worker(void *ctx) {
    (void)ctx;
    atomic_store_explicit(&s_worker_running, true, memory_order_release);
    while (!atomic_load_explicit(&s_worker_stop, memory_order_acquire)) {
        Dl_info dli;
        (void)dladdr((const void *)&hammer_worker, &dli);
        char osver[64] = {0};
        size_t oslen = sizeof(osver);
        (void)sysctlbyname("kern.osversion", osver, &oslen, NULL, 0);
        task_dyld_info_data_t dyld_info;
        mach_msg_type_number_t cnt = TASK_DYLD_INFO_COUNT;
        (void)task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyld_info, &cnt);
        uint32_t probe = 0;
        vm_size_t out_sz = 0;
        (void)vm_read_overwrite(mach_task_self(),
                                (vm_address_t)&hammer_worker,
                                sizeof(probe),
                                (vm_address_t)&probe,
                                &out_sz);
    }
    return NULL;
}

@interface PTThirdPartyHooks : NSObject
@end

@implementation PTThirdPartyHooks
- (void)tp_setURLSchemeHandler:(id)handler forURLScheme:(NSString *)scheme {
    if ([scheme isKindOfClass:[NSString class]] &&
        [scheme caseInsensitiveCompare:@"pt-vfile"] == NSOrderedSame) {
        atomic_fetch_add_explicit(&s_3p_vfile_seen, 1, memory_order_relaxed);
    }
    [self tp_setURLSchemeHandler:handler forURLScheme:scheme];
}
- (void)tp_addUserScript:(WKUserScript *)script {
    NSString *src = script.source;
    if ([src containsString:@"__pt_env_guard"] ||
        [src containsString:@"__pt_vfile_patched__"] ||
        [src containsString:@"__pt_geo_override__"]) {
        atomic_fetch_add_explicit(&s_3p_ptscript_seen, 1, memory_order_relaxed);
    }
    [self tp_addUserScript:script];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--compat18-3-probe") == 0) {
            UIImage *postSym = [UIImage systemImageNamed:@"1.calendar"];
            UIImage *validSym = [UIImage systemImageNamed:@"star.fill"];
            PT_EMIT_JSON((@{
                @"post18_3SymbolHidden": @((BOOL)(postSym == nil)),
                @"validSymbolPresent": @((BOOL)(validSym != nil)),
            }));
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "--disable-compat-probe") == 0) {
            PT_EMIT_JSON((@{
                @"skCanPayDisabledCompat": @([SKPaymentQueue canMakePayments]),
                @"hiddenCompatClsNil": @((BOOL)(NSClassFromString(@"PTCompatCKContainer") == Nil)),
            }));
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "--gpu-clamp-probe") == 0) {
            NSString *prePlugin = nil;
            uint32_t preCores = 0;
            BOOL preIORegOK = pt_s20_query_agx_ioreg(&prePlugin, &preCores);
            NSString *preGen = ([prePlugin hasPrefix:@"AGXMetal"])
                ? [prePlugin substringFromIndex:8]
                : @"";
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            Class coldCls = (preGen.length > 0)
                ? NSClassFromString([NSString stringWithFormat:@"AGX%@Device", preGen])
                : Nil;
            const char *clsName = (dev != nil) ? class_getName([dev class]) : NULL;
            NSString *clsStr = (clsName != NULL) ? [NSString stringWithUTF8String:clsName] : @"";
            NSString *archName = (dev != nil && [dev respondsToSelector:@selector(architecture)])
                ? [[dev architecture] name]
                : @"";
            NSString *postPlugin = nil;
            uint32_t postCores = 0;
            BOOL postIORegOK = pt_s20_query_agx_ioreg(&postPlugin, &postCores);
            BOOL coldMatches = (dev != nil && coldCls != Nil && coldCls == [dev class]);
            BOOL clsMatches = (preGen.length > 0 &&
                               [clsStr isEqualToString:[NSString stringWithFormat:@"AGX%@Device", preGen]]);
            BOOL archMatches = (preGen.length > 0 &&
                                [archName isEqualToString:[NSString stringWithFormat:@"applegpu_%@", preGen.lowercaseString]]);
            BOOL ioregConsistent = (preIORegOK && postIORegOK &&
                                    [prePlugin isEqualToString:postPlugin] &&
                                    preCores == postCores);
            BOOL fakeNilOK = (NSClassFromString(@"AGXG99ZDevice") == Nil);
            BOOL higherNilOK = ([preGen isEqualToString:@"G16G"] || NSClassFromString(@"AGXG16GDevice") == Nil);
            BOOL paravirtVMOK = (!preIORegOK && !postIORegOK &&
                                 dev != nil &&
                                 [clsStr isEqualToString:@"IOGPUMetalDevice"] &&
                                 [archName isEqualToString:@"applegpu_g13g"] &&
                                 fakeNilOK && higherNilOK);
            BOOL gpuIdentityOK = preIORegOK
                ? (coldMatches && clsMatches && archMatches && ioregConsistent && fakeNilOK && higherNilOK)
                : paravirtVMOK;
            PT_EMIT_JSON((@{
                @"gpuIdentityOK": @(gpuIdentityOK),
                @"prePlugin": prePlugin ?: @"",
                @"postPlugin": postPlugin ?: @"",
                @"preCores": @(preCores),
                @"postCores": @(postCores),
                @"clsStr": clsStr ?: @"",
                @"archName": archName ?: @"",
                @"coldMatches": @(coldMatches),
            }));
            return 0;
        }

        // 1. NSBundle & CFBundle on /System/iOSSupport/ frameworks + mainBundle archs
        NSBundle *uiKitBundle = [NSBundle bundleForClass:[UIView class]];
        NSURL *uiPlistURL = [uiKitBundle URLForResource:@"Info" withExtension:@"plist"];
        NSString *uiPlistPath = [uiKitBundle pathForResource:@"Info" ofType:@"plist"];
        Class uiViewFromBundle = [uiKitBundle classNamed:@"UIView"];
        NSArray<NSNumber *> *mainArchs = [[NSBundle mainBundle] executableArchitectures];
        CFBundleRef cfUIKit = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.UIKitCore"));
        if (cfUIKit == NULL) {
            cfUIKit = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.UIKit"));
        }
        CFURLRef cfExecURL = (cfUIKit != NULL) ? CFBundleCopyExecutableURL(cfUIKit) : NULL;
        CFURLRef cfResURL = (cfUIKit != NULL) ? CFBundleCopyResourceURL(cfUIKit, CFSTR("Info"), CFSTR("plist"), NULL) : NULL;
        CFArrayRef cfMainArchs = CFBundleCopyExecutableArchitectures(CFBundleGetMainBundle());
        NSString *cfExecPath = (cfExecURL != NULL) ? ((__bridge NSURL *)cfExecURL).path : nil;
        NSString *cfResPath = (cfResURL != NULL) ? ((__bridge NSURL *)cfResURL).path : nil;
        BOOL nsBundleOK = (uiPlistURL != nil && uiPlistPath != nil &&
                           uiViewFromBundle == [UIView class] &&
                           ![uiPlistPath containsString:@"/System/iOSSupport/"] &&
                           ![uiPlistURL.path containsString:@"/System/iOSSupport/"] &&
                           mainArchs.count > 0 && ![mainArchs containsObject:@(0x01000007)]);
        BOOL cfBundleOK = (cfUIKit != NULL && cfExecPath != nil && cfResPath != nil &&
                           ![cfExecPath containsString:@"/System/iOSSupport/"] &&
                           ![cfResPath containsString:@"/System/iOSSupport/"] &&
                           cfMainArchs != NULL && CFArrayGetCount(cfMainArchs) > 0);
        if (cfExecURL) CFRelease(cfExecURL);
        if (cfResURL) CFRelease(cfResURL);
        if (cfMainArchs) CFRelease(cfMainArchs);

        // 2. NSDictionary / NSMutableDictionary / NSArray / NSMutableArray instance initializers
        NSURL *svURL = [NSURL fileURLWithPath:@"/System/Library/CoreServices/SystemVersion.plist"];
        NSError *svErr = nil;
        NSDictionary *initDict = [[NSDictionary alloc] initWithContentsOfURL:svURL error:&svErr];
        NSMutableDictionary *initMutDict = [[NSMutableDictionary alloc] initWithContentsOfURL:svURL error:&svErr];
        BOOL initSvOK = ([initDict[@"ProductName"] isKindOfClass:[NSString class]] &&
                         ![initDict[@"ProductName"] isEqualToString:@"macOS"] &&
                         [initMutDict isKindOfClass:[NSMutableDictionary class]] &&
                         ![initMutDict[@"ProductName"] isEqualToString:@"macOS"]);
        NSString *tmPath = @"/Library/Preferences/com.apple.TimeMachine.plist";
        NSURL *tmURL = [NSURL fileURLWithPath:tmPath];
        NSError *tmErr = [NSError errorWithDomain:@"Pre" code:1 userInfo:nil];
        id hidDict1 = [[NSDictionary alloc] initWithContentsOfFile:tmPath];
        id hidDict2 = [[NSMutableDictionary alloc] initWithContentsOfURL:tmURL error:&tmErr];
        NSString *rcPath = @"/Library/Receipts/InstallHistory.plist";
        NSURL *rcURL = [NSURL fileURLWithPath:rcPath];
        NSError *rcErr = [NSError errorWithDomain:@"Pre" code:1 userInfo:nil];
        id hidArr1 = [[NSArray alloc] initWithContentsOfFile:rcPath];
        id hidArr2 = [[NSMutableArray alloc] initWithContentsOfURL:rcURL error:&rcErr];
        BOOL initHideOK = (hidDict1 == nil && hidDict2 == nil && tmErr == nil &&
                           hidArr1 == nil && hidArr2 == nil && rcErr == nil);

        // 3. WKWebView third-party swizzle isolation + _objc_msgForward guard
        Class cfgCls = [WKWebViewConfiguration class];
        Class uccCls = [WKUserContentController class];
        class_addMethod(cfgCls, @selector(tp_setURLSchemeHandler:forURLScheme:),
                        method_getImplementation(class_getInstanceMethod([PTThirdPartyHooks class], @selector(tp_setURLSchemeHandler:forURLScheme:))), "v@:@@");
        method_exchangeImplementations(class_getInstanceMethod(cfgCls, @selector(setURLSchemeHandler:forURLScheme:)),
                                       class_getInstanceMethod(cfgCls, @selector(tp_setURLSchemeHandler:forURLScheme:)));
        class_addMethod(uccCls, @selector(tp_addUserScript:),
                        method_getImplementation(class_getInstanceMethod([PTThirdPartyHooks class], @selector(tp_addUserScript:))), "v@:@");
        method_exchangeImplementations(class_getInstanceMethod(uccCls, @selector(addUserScript:)),
                                       class_getInstanceMethod(uccCls, @selector(tp_addUserScript:)));
        WKWebViewConfiguration *wkCfg = [[WKWebViewConfiguration alloc] init];
        [wkCfg.userContentController removeAllUserScripts];
        BOOL wkIsolationOK = (atomic_load_explicit(&s_3p_vfile_seen, memory_order_relaxed) == 0 &&
                              atomic_load_explicit(&s_3p_ptscript_seen, memory_order_relaxed) == 0);

        // 4. PTFrameworkCompat fixes: CKFetchSubscriptionsOperation, HKHealthStore executeQuery:, NETunnelProviderManager, KVS stealth
        __block NSError *subErr = nil;
        dispatch_semaphore_t subSema = dispatch_semaphore_create(0);
        CKFetchSubscriptionsOperation *subOp = [CKFetchSubscriptionsOperation fetchAllSubscriptionsOperation];
        subOp.fetchSubscriptionCompletionBlock = ^(NSDictionary *subs, NSError *err) {
            (void)subs;
            subErr = err;
            dispatch_semaphore_signal(subSema);
        };
        [[CKContainer defaultContainer].privateCloudDatabase addOperation:subOp];
        dispatch_semaphore_wait(subSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        BOOL ckSubOK = (subErr != nil && subErr.code == 9 &&
                        ![subErr.localizedDescription containsString:@"MacOver"]);

        HKHealthStore *hkStore = [[HKHealthStore alloc] init];
        __block NSError *hkSampleErr = nil;
        dispatch_semaphore_t hkSema1 = dispatch_semaphore_create(0);
        HKSampleQuery *sampleQ = [[HKSampleQuery alloc] initWithSampleType:[HKObjectType workoutType]
                                                                 predicate:nil
                                                                     limit:1
                                                           sortDescriptors:nil
                                                            resultsHandler:^(HKSampleQuery *q, NSArray *s, NSError *e) {
            (void)q; (void)s;
            hkSampleErr = e;
            dispatch_semaphore_signal(hkSema1);
        }];
        [hkStore executeQuery:sampleQ];
        dispatch_semaphore_wait(hkSema1, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block NSError *hkStatsErr = nil;
        dispatch_semaphore_t hkSema2 = dispatch_semaphore_create(0);
        HKQuantityType *stepType = [HKObjectType quantityTypeForIdentifier:HKQuantityTypeIdentifierStepCount];
        HKStatisticsQuery *statsQ = [[HKStatisticsQuery alloc] initWithQuantityType:stepType
                                                              quantitySamplePredicate:nil
                                                                              options:HKStatisticsOptionCumulativeSum
                                                                    completionHandler:^(HKStatisticsQuery *q, HKStatistics *r, NSError *e) {
            (void)q; (void)r;
            hkStatsErr = e;
            dispatch_semaphore_signal(hkSema2);
        }];
        [hkStore executeQuery:statsQ];
        dispatch_semaphore_wait(hkSema2, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        BOOL hkExecOK = (hkSampleErr != nil && hkSampleErr.code == 1 &&
                         hkStatsErr != nil && hkStatsErr.code == 1);

        __block NSError *tunErr = nil;
        dispatch_semaphore_t tunSema = dispatch_semaphore_create(0);
        NETunnelProviderManager *tunMgr = [[NETunnelProviderManager alloc] init];
        [tunMgr loadFromPreferencesWithCompletionHandler:^(NSError *err) {
            tunErr = err;
            dispatch_semaphore_signal(tunSema);
        }];
        dispatch_semaphore_wait(tunSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        BOOL neTunnelOK = (tunErr != nil && tunErr.code == 2);

        NSUbiquitousKeyValueStore *kvs = [NSUbiquitousKeyValueStore defaultStore];
        [kvs setString:@"v15-secret" forKey:@"v15_k"];
        [kvs synchronize];
        NSString *libDir = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
        NSString *prefsDir = [libDir stringByAppendingPathComponent:@"Preferences"];
        NSString *kvsHiddenPath = [prefsDir stringByAppendingPathComponent:@".com.apple.ubiquity.kvs.plist"];
        NSString *kvsMultiHiddenPath = [prefsDir stringByAppendingPathComponent:@".com.apple.ubiquity.kvs.customStore.plist"];
        struct stat stKvs;
        BOOL kvsFileHidden = (![[NSFileManager defaultManager] fileExistsAtPath:kvsHiddenPath] &&
                              stat(kvsHiddenPath.fileSystemRepresentation, &stKvs) != 0);
        BOOL kvsMultiFileHidden = (![[NSFileManager defaultManager] fileExistsAtPath:kvsMultiHiddenPath] &&
                                   stat(kvsMultiHiddenPath.fileSystemRepresentation, &stKvs) != 0);
        BOOL kvsReaddirClean = YES;
        DIR *pdir = opendir(prefsDir.fileSystemRepresentation);
        if (pdir != NULL) {
            struct dirent *de = NULL;
            while ((de = readdir(pdir)) != NULL) {
                if (strcmp(de->d_name, ".com.apple.ubiquity.kvs.plist") == 0 ||
                    strcmp(de->d_name, ".com.apple.ubiquity.kvs.customStore.plist") == 0 ||
                    strcmp(de->d_name, "PTCompatUbiquitousKVS.plist") == 0) {
                    kvsReaddirClean = NO;
                    break;
                }
            }
            closedir(pdir);
        }

        // 5. thread_suspend deadlock check
        pthread_t worker;
        BOOL suspendOK = NO;
        if (pthread_create(&worker, NULL, hammer_worker, NULL) == 0) {
            while (!atomic_load_explicit(&s_worker_running, memory_order_acquire)) {
                usleep(1000);
            }
            usleep(5000);
            mach_port_t wmach = pthread_mach_thread_np(worker);
            if (thread_suspend(wmach) == KERN_SUCCESS) {
                Dl_info dli;
                (void)dladdr((const void *)&main, &dli);
                char mdl[64] = {0};
                size_t mlen = sizeof(mdl);
                (void)sysctlbyname("hw.model", mdl, &mlen, NULL, 0);
                task_dyld_info_data_t dinfo;
                mach_msg_type_number_t dcnt = TASK_DYLD_INFO_COUNT;
                kern_return_t tikr = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dinfo, &dcnt);
                uint32_t probe = 0;
                vm_size_t psz = 0;
                kern_return_t vmkr = vm_read_overwrite(mach_task_self(),
                                                       (vm_address_t)&main,
                                                       sizeof(probe),
                                                       (vm_address_t)&probe,
                                                       &psz);
                int fds[2] = {-1, -1};
                BOOL wrOK = YES;
                if (pipe(fds) == 0) {
                    ssize_t wn = write(fds[1], "ok", 2);
                    wrOK = (wn == 2);
                    close(fds[0]);
                    close(fds[1]);
                }
                thread_resume(wmach);
                suspendOK = (tikr == KERN_SUCCESS && vmkr == KERN_SUCCESS && wrOK);
            }
            atomic_store_explicit(&s_worker_stop, true, memory_order_release);
            pthread_join(worker, NULL);
        }

        // 6. #57: Missing dyld/dlsym interpositions for guarded_close_np, dup3, connect$NOCANCEL, accept$NOCANCEL, sendto$NOCANCEL
        typedef int (*pt_guarded_close_fn_t)(int, const void *);
        typedef int (*pt_dup3_fn_t)(int, int, int);
        typedef int (*pt_connect_fn_t)(int, const struct sockaddr *, socklen_t);
        void *sym_gclose = dlsym(RTLD_DEFAULT, "guarded_close_np");
        void *sym_dup3 = dlsym(RTLD_DEFAULT, "dup3");
        void *sym_conn_nc = dlsym(RTLD_DEFAULT, "connect$NOCANCEL");
        void *sym_acc_nc = dlsym(RTLD_DEFAULT, "accept$NOCANCEL");
        void *sym_send_nc = dlsym(RTLD_DEFAULT, "sendto$NOCANCEL");
        BOOL dlsymConnectBlocked = NO;
        BOOL dlsymDup3OK = NO;
        if (sym_conn_nc != NULL) {
            int sfd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (sfd >= 0) {
                struct sockaddr_un sun;
                memset(&sun, 0, sizeof(sun));
                sun.sun_family = AF_UNIX;
                strlcpy(sun.sun_path, "/Library/Preferences/com.apple.TimeMachine.plist", sizeof(sun.sun_path));
                errno = 0;
                int crc = ((pt_connect_fn_t)sym_conn_nc)(sfd, (const struct sockaddr *)&sun, (socklen_t)sizeof(sun));
                dlsymConnectBlocked = (crc == -1 && errno == ENOENT);
                close(sfd);
            }
        }
        if (sym_dup3 != NULL) {
            int p1[2] = {-1, -1};
            int p2[2] = {-1, -1};
            if (pipe(p1) == 0 && pipe(p2) == 0) {
                int drc = ((pt_dup3_fn_t)sym_dup3)(p1[0], p2[0], O_CLOEXEC);
                dlsymDup3OK = (drc == p2[0]);
                close(p1[0]);
                close(p1[1]);
                close(p2[0]);
                close(p2[1]);
            }
        }
        (void)(pt_guarded_close_fn_t)sym_gclose;
        BOOL dlsymInterposeOK = (sym_gclose != NULL && sym_dup3 != NULL &&
                                 sym_conn_nc != NULL && sym_acc_nc != NULL &&
                                 sym_send_nc != NULL && dlsymConnectBlocked && dlsymDup3OK);

        // 7. #86 & #87: getattrlist FSOPT_PACK_INVAL_ATTRS + FSOPT_REPORT_FULLSIZE partial buffer
        NSString *homeTmpDir = [NSHomeDirectory() stringByAppendingPathComponent:@"tmp"];
        [[NSFileManager defaultManager] createDirectoryAtPath:homeTmpDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *attrProbePath = [homeTmpDir stringByAppendingPathComponent:@"attr_probe.txt"];
        [@"probe" writeToFile:attrProbePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        const char *probeCStr = attrProbePath.fileSystemRepresentation;

        BOOL getattrPackOK = NO;
        {
            struct attrlist al86;
            memset(&al86, 0, sizeof(al86));
            al86.bitmapcount = ATTR_BIT_MAP_COUNT;
            al86.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_GRPID | ATTR_CMN_EXTENDED_SECURITY | ATTR_CMN_FULLPATH;
            uint8_t buf86[4096] = {0};
            if (getattrlist(probeCStr, &al86, buf86, sizeof(buf86), FSOPT_PACK_INVAL_ATTRS) == 0) {
                uint32_t rlen = 0;
                memcpy(&rlen, buf86, sizeof(rlen));
                size_t off = sizeof(uint32_t) + sizeof(attribute_set_t);
                gid_t gidVal = 0;
                memcpy(&gidVal, buf86 + off, sizeof(gid_t));
                off += sizeof(gid_t);
                off += sizeof(attrreference_t); // skip ATTR_CMN_EXTENDED_SECURITY slot
                attrreference_t fpRef;
                memcpy(&fpRef, buf86 + off, sizeof(attrreference_t));
                uintptr_t fpStart = (uintptr_t)(buf86 + off) + (uintptr_t)fpRef.attr_dataoffset;
                if (rlen <= sizeof(buf86) && fpRef.attr_dataoffset > 0 &&
                    fpStart >= (uintptr_t)buf86 && fpStart < (uintptr_t)buf86 + rlen) {
                    const char *fpStr = (const char *)fpStart;
                    getattrPackOK = (gidVal != 20 &&
                                     strstr(fpStr, "/Users/") == NULL &&
                                     (strncmp(fpStr, "/private/var/mobile/", 20) == 0 ||
                                      strncmp(fpStr, "/var/mobile/", 12) == 0));
                }
            }
        }

        BOOL getattrFullsizeOK = NO;
        {
            struct attrlist al87;
            memset(&al87, 0, sizeof(al87));
            al87.bitmapcount = ATTR_BIT_MAP_COUNT;
            al87.commonattr = ATTR_CMN_GRPID | ATTR_CMN_FULLPATH;
            uint8_t fullBuf[4096] = {0};
            if (getattrlist(probeCStr, &al87, fullBuf, sizeof(fullBuf), FSOPT_REPORT_FULLSIZE) == 0) {
                uint32_t fullLen = 0;
                memcpy(&fullLen, fullBuf, sizeof(fullLen));
                if (fullLen > sizeof(uint32_t) + sizeof(gid_t) + sizeof(attrreference_t) + 8U &&
                    fullLen <= sizeof(fullBuf)) {
                    size_t partCap = (size_t)fullLen - 4U;
                    uint8_t *partBuf = (uint8_t *)calloc(1, partCap);
                    if (partBuf != NULL) {
                        if (getattrlist(probeCStr, &al87, partBuf, partCap, FSOPT_REPORT_FULLSIZE) == 0) {
                            uint32_t repLen = 0;
                            gid_t partGid = 0;
                            memcpy(&repLen, partBuf, sizeof(repLen));
                            memcpy(&partGid, partBuf + sizeof(uint32_t), sizeof(partGid));
                            BOOL leakedUsers = (memmem(partBuf, partCap, "/Users/", 7) != NULL);
                            getattrFullsizeOK = (repLen == fullLen && partGid != 20 && !leakedUsers);
                        }
                        free(partBuf);
                    }
                }
            }
        }
        BOOL getattrlistOK = (getattrPackOK && getattrFullsizeOK);

        // 8. #88: Container symlink escape blocked + pre-existing symlink escape canonicalized
        BOOL symlinkEscapeOK = NO;
        {
            NSString *escRoot = [homeTmpDir stringByAppendingPathComponent:@"esc_root"];
            NSString *escRel = [homeTmpDir stringByAppendingPathComponent:@"esc_rel"];
            NSString *escFm = [homeTmpDir stringByAppendingPathComponent:@"esc_fm"];
            NSString *okRel = [homeTmpDir stringByAppendingPathComponent:@"ok_rel"];
            unlink(escRoot.fileSystemRepresentation);
            unlink(escRel.fileSystemRepresentation);
            unlink(escFm.fileSystemRepresentation);
            unlink(okRel.fileSystemRepresentation);

            errno = 0;
            BOOL blockRoot = (symlink("/", escRoot.fileSystemRepresentation) == -1 && errno == EACCES);
            errno = 0;
            BOOL blockRel = (symlink("../../../../../../../../", escRel.fileSystemRepresentation) == -1 && errno == EACCES);
            BOOL blockAt = NO;
            int tmpDirFd = open(homeTmpDir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
            if (tmpDirFd >= 0) {
                unlinkat(tmpDirFd, "esc_sys", 0);
                errno = 0;
                blockAt = (symlinkat("/System/Library/CoreServices", tmpDirFd, "esc_sys") == -1 && errno == EACCES);
                close(tmpDirFd);
            }
            NSError *fmSymlinkErr = nil;
            BOOL blockFm = ![[NSFileManager defaultManager] createSymbolicLinkAtPath:escFm
                                                                 withDestinationPath:@"/"
                                                                               error:&fmSymlinkErr];
            BOOL allowIntra = (symlink("attr_probe.txt", okRel.fileSystemRepresentation) == 0);

            NSString *preRoot = [homeTmpDir stringByAppendingPathComponent:@"preexisting_root_link"];
            NSString *preHidden = [preRoot stringByAppendingPathComponent:@"Library/Preferences/com.apple.TimeMachine.plist"];
            NSString *preSysVer = [preRoot stringByAppendingPathComponent:@"System/Library/CoreServices/SystemVersion.plist"];
            struct stat stHid;
            errno = 0;
            BOOL preStatHid = (stat(preHidden.fileSystemRepresentation, &stHid) == -1 && errno == ENOENT);
            errno = 0;
            int openHid = open(preHidden.fileSystemRepresentation, O_RDONLY);
            BOOL preOpenHid = (openHid == -1 && errno == ENOENT);
            if (openHid >= 0) close(openHid);
            BOOL preSysVerSpoofed = NO;
            int svEscapeFd = open(preSysVer.fileSystemRepresentation, O_RDONLY);
            if (svEscapeFd >= 0) {
                char svBuf[2048] = {0};
                ssize_t nr = read(svEscapeFd, svBuf, sizeof(svBuf) - 1U);
                close(svEscapeFd);
                if (nr > 0) {
                    svBuf[nr] = '\0';
                    preSysVerSpoofed = (strstr(svBuf, "macOS") == NULL && strstr(svBuf, "iPhone OS") != NULL);
                }
            }
            symlinkEscapeOK = (blockRoot && blockRel && blockAt && blockFm && allowIntra &&
                               preStatHid && preOpenHid && preSysVerSpoofed);
        }

        // 9. v1.0.16 #111: Bundled UNUserNotificationCenter non-nil center & settings completion
        BOOL unCompatOK = NO;
        {
            UNUserNotificationCenter *uc = [UNUserNotificationCenter currentNotificationCenter];
            __block BOOL gotSettingsNonNil = NO;
            dispatch_semaphore_t unSetSema = dispatch_semaphore_create(0);
            [uc getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                gotSettingsNonNil = (settings != nil);
                dispatch_semaphore_signal(unSetSema);
            }];
            long setWait = dispatch_semaphore_wait(unSetSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
            unCompatOK = (uc != nil && setWait == 0 && gotSettingsNonNil);
        }

        // 10. v1.0.16 #111: PTCompatUbiquitousKVS selectors (registerDefaultValues, typed getters/setters, limits, sync completion)
        BOOL kvsSelectorsOK = NO;
        {
            SEL selRegDef = NSSelectorFromString(@"registerDefaultValues:");
            SEL selSyncComp = NSSelectorFromString(@"synchronizeWithCompletionHandler:");
            SEL selMaxCount = NSSelectorFromString(@"maximumKeyCount");
            SEL selMaxLen = NSSelectorFromString(@"maximumKeyLength");
            SEL selMaxData = NSSelectorFromString(@"maximumDataLengthPerKey");
            if ([kvs respondsToSelector:selRegDef] && [kvs respondsToSelector:selSyncComp] &&
                [kvs respondsToSelector:selMaxCount] && [kvs respondsToSelector:selMaxLen] &&
                [kvs respondsToSelector:selMaxData]) {
                ((void (*)(id, SEL, NSDictionary *))objc_msgSend)(kvs, selRegDef, @{ @"v16_def_key" : @"v16_def_val" });
                NSString *defVal = [kvs stringForKey:@"v16_def_key"];
                [kvs setLongLong:9876543210LL forKey:@"v16_ll"];
                [kvs setBool:YES forKey:@"v16_bool"];
                [kvs setDouble:2.5 forKey:@"v16_dbl"];
                NSUInteger maxC = ((NSUInteger (*)(id, SEL))objc_msgSend)(kvs, selMaxCount);
                NSUInteger maxL = ((NSUInteger (*)(id, SEL))objc_msgSend)(kvs, selMaxLen);
                NSUInteger maxD = ((NSUInteger (*)(id, SEL))objc_msgSend)(kvs, selMaxData);
                __block BOOL syncFired = NO;
                __block NSError *syncErr = [NSError errorWithDomain:@"Pre" code:1 userInfo:nil];
                dispatch_semaphore_t kvsSema = dispatch_semaphore_create(0);
                void (^syncBlk)(NSError *) = ^(NSError *err) {
                    syncFired = YES;
                    syncErr = err;
                    dispatch_semaphore_signal(kvsSema);
                };
                ((void (*)(id, SEL, id))objc_msgSend)(kvs, selSyncComp, syncBlk);
                long kvsWait = dispatch_semaphore_wait(kvsSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
                kvsSelectorsOK = ([defVal isEqualToString:@"v16_def_val"] &&
                                  [kvs longLongForKey:@"v16_ll"] == 9876543210LL &&
                                  [kvs boolForKey:@"v16_bool"] == YES &&
                                  [kvs doubleForKey:@"v16_dbl"] == 2.5 &&
                                  maxC == 1024U && maxL == 64U && maxD == (1024U * 1024U) &&
                                  kvsWait == 0 && syncFired && syncErr == nil);
            }
        }

        // 11. v1.0.16 #108: Centralized hidden classes (AKPlugin, PlayLoader, PSVirtual*, PTCompat*, etc.)
        BOOL hiddenClassesOK = YES;
        {
            const char *kHiddenNames[] = {
                "PlayLoader", "AKPlugin", "PTFakeMetaTouch", "PTPendingTouchOp",
                "PTSwizzleHooks", "PTSwizzleLoader", "MediaVolumeLoader",
                "BackgroundControllerLoader", "BatteryLevelLoader",
                "PSResolvedPreviewItem", "PSQLDataSourceProxy",
                "PSNetworkRuleSnapshot", "PSTrustCustomState",
                "PTCompatUNNotificationSettings", "PTCompatUNUserNotificationCenter",
                "PTCompatUbiquitousKVS",
                "PSVirtualCaptureDevice", "PSVirtualCaptureDeviceInput",
                "PSVirtualMetadataObject", "PSVirtualCapturePhoto",
            };
            for (size_t i = 0; i < sizeof(kHiddenNames) / sizeof(kHiddenNames[0]); i++) {
                NSString *clsName = [NSString stringWithUTF8String:kHiddenNames[i]];
                if (NSClassFromString(clsName) != Nil ||
                    objc_getClass(kHiddenNames[i]) != Nil ||
                    objc_getMetaClass(kHiddenNames[i]) != Nil ||
                    objc_lookUpClass(kHiddenNames[i]) != Nil) {
                    hiddenClassesOK = NO;
                    break;
                }
            }
            if (hiddenClassesOK) {
                unsigned int clsCount = 0;
                Class *clsList = objc_copyClassList(&clsCount);
                if (clsList != NULL) {
                    for (unsigned int i = 0; i < clsCount; i++) {
                        const char *cname = class_getName(clsList[i]);
                        if (cname != NULL &&
                            (strcmp(cname, "AKPlugin") == 0 ||
                             strcmp(cname, "PlayLoader") == 0 ||
                             strcmp(cname, "PTFakeMetaTouch") == 0 ||
                             strncmp(cname, "PSVirtual", 9) == 0 ||
                             strncmp(cname, "PTCompat", 8) == 0)) {
                            hiddenClassesOK = NO;
                            break;
                        }
                    }
                    free(clsList);
                }
            }
        }

        // 12. v1.0.16 #109: dladdr vs dyld_image_path_containing_address / dyld_image_header_containing_address consistency
        // and Foundation -[NSBundle loadAndReturnError:] on an embedded framework pulling in hidden MacHelper frameworks.
        BOOL dladdrDyldParityOK = NO;
        {
            typedef const char *(*DyldPathFn)(const void *);
            typedef const void *(*DyldHdrFn)(const void *);
            DyldPathFn fnPath = (DyldPathFn)dlsym(RTLD_DEFAULT, "dyld_image_path_containing_address");
            DyldHdrFn fnHdr = (DyldHdrFn)dlsym(RTLD_DEFAULT, "dyld_image_header_containing_address");
            IMP osVerImp = method_getImplementation(class_getInstanceMethod([NSProcessInfo class], @selector(operatingSystemVersion)));
            Dl_info dliImp = {0};
            const char *pathImp = (fnPath != NULL && osVerImp != NULL) ? fnPath((const void *)osVerImp) : NULL;
            const void *hdrImp = (fnHdr != NULL && osVerImp != NULL) ? fnHdr((const void *)osVerImp) : NULL;
            int rcImp = (osVerImp != NULL) ? dladdr((const void *)osVerImp, &dliImp) : 0;
            BOOL impConsistent = (rcImp != 0 && dliImp.dli_fname != NULL && dliImp.dli_fbase != NULL &&
                                  pathImp != NULL && hdrImp != NULL &&
                                  strcmp(dliImp.dli_fname, pathImp) == 0 &&
                                  dliImp.dli_fbase == hdrImp &&
                                  strstr(dliImp.dli_fname, "PlayTools") == NULL);

            NSString *fakeFwPath = [[[NSBundle mainBundle] bundlePath]
                stringByAppendingPathComponent:@"Frameworks/EmbeddedAux.framework"];
            NSBundle *fakeBundle = [NSBundle bundleWithPath:fakeFwPath];
            NSError *fakeErr = nil;
            BOOL fakeLoaded = (fakeBundle != nil && [fakeBundle loadAndReturnError:&fakeErr] && fakeErr == nil);
            BOOL fakeClassOK = ([fakeBundle classNamed:@"EmbeddedAuxMarker"] != Nil);
            void *ptHandle = dlopen("PlayTools", RTLD_NOLOAD);
            dladdrDyldParityOK = (impConsistent && fakeLoaded && fakeClassOK && ptHandle == NULL);
        }

        // 13. v1.0.16 #108: userName / fullUserName selector hiding on NSProcessInfo
        BOOL userNameHiddenOK = NO;
        {
            NSProcessInfo *pi = [NSProcessInfo processInfo];
            SEL selUser = NSSelectorFromString(@"userName");
            SEL selFullUser = NSSelectorFromString(@"fullUserName");
            BOOL respHidden = (![pi respondsToSelector:selUser] &&
                               ![pi respondsToSelector:selFullUser] &&
                               ![NSProcessInfo instancesRespondToSelector:selUser] &&
                               ![NSProcessInfo instancesRespondToSelector:selFullUser]);
            BOOL runtimeHidden = (class_getInstanceMethod([NSProcessInfo class], selUser) == NULL &&
                                  class_getInstanceMethod([NSProcessInfo class], selFullUser) == NULL &&
                                  [pi methodSignatureForSelector:selUser] == nil &&
                                  [pi methodSignatureForSelector:selFullUser] == nil);
            BOOL copyListHidden = YES;
            unsigned int mCount = 0;
            Method *mList = class_copyMethodList([NSProcessInfo class], &mCount);
            if (mList != NULL) {
                for (unsigned int i = 0; i < mCount; i++) {
                    const char *mname = sel_getName(method_getName(mList[i]));
                    if (mname != NULL &&
                        (strcmp(mname, "userName") == 0 || strcmp(mname, "fullUserName") == 0)) {
                        copyListHidden = NO;
                        break;
                    }
                }
                free(mList);
            }
            userNameHiddenOK = (respHidden && runtimeHidden && copyListHidden);
        }

        // 14. Batch 1-2 runtime parity sweep (DSC, base_platform, _CFCopySystemVersion*, IORegistry root,
        //     MobileGestalt HasSpringBoard, userHomeDirectory, NSUserDefaults, getaudit/audit_session_self,
        //     CMMotionActivity copy+desc, Class 7 dpclass, UID 501, IPv6 SIOCGIFMETRIC, NSURLSession UA, ActivityAssertion)
        BOOL dscPathOK = NO;
        {
            typedef const char *(*DSCFn)(void);
            DSCFn fnDSC = (DSCFn)dlsym(RTLD_DEFAULT, "dyld_shared_cache_file_path");
            if (fnDSC != NULL) {
                const char *dsc = fnDSC();
                dscPathOK = (dsc != NULL && strstr(dsc, "Cryptexes/OS") != NULL);
            }
        }
        BOOL basePlatformOK = NO;
        {
            typedef uint32_t (*BasePlatFn)(uint32_t);
            BasePlatFn fnBase = (BasePlatFn)dlsym(RTLD_DEFAULT, "dyld_get_base_platform");
            if (fnBase != NULL) {
                basePlatformOK = (fnBase(6U) == 2U);
            }
        }
        BOOL cfSysVerOK = NO;
        {
            typedef CFDictionaryRef (*CFSysDictFn)(void);
            typedef CFStringRef (*CFSysValFn)(CFStringRef);
            CFSysDictFn fnDict = (CFSysDictFn)dlsym(RTLD_DEFAULT, "_CFCopySystemVersionDictionary");
            CFSysValFn fnVal = (CFSysValFn)dlsym(RTLD_DEFAULT, "_CFCopySystemVersionDictionaryValue");
            NSDictionary *sv = fnDict ? CFBridgingRelease(fnDict()) : nil;
            NSString *pName = fnVal ? CFBridgingRelease(fnVal(CFSTR("ProductName"))) : nil;
            NSString *fullVer = [sv[@"FullVersionString"] isKindOfClass:[NSString class]] ? sv[@"FullVersionString"] : @"";
            NSString *copyStr = [sv[@"ProductCopyright"] isKindOfClass:[NSString class]] ? sv[@"ProductCopyright"] : @"";
            cfSysVerOK = (sv != nil &&
                          [sv[@"ProductName"] isEqual:@"iPhone OS"] &&
                          [pName isEqual:@"iPhone OS"] &&
                          ![fullVer containsString:@"macOS"] &&
                          ![copyStr containsString:@"macOS"]);
        }
        BOOL ioRootHiddenOK = NO;
        {
            io_registry_entry_t ioRoot = IORegistryGetRootEntry(kIOMainPortDefault);
            if (ioRoot != MACH_PORT_NULL) {
                id consoleUsers = CFBridgingRelease(
                    IORegistryEntryCreateCFProperty(ioRoot, CFSTR("IOConsoleUsers"), kCFAllocatorDefault, 0));
                id ioDiag = CFBridgingRelease(
                    IORegistryEntryCreateCFProperty(ioRoot, CFSTR("IOKitDiagnostics"), kCFAllocatorDefault, 0));
                ioRootHiddenOK = (consoleUsers == nil && ioDiag == nil);
                IOObjectRelease(ioRoot);
            }
        }
        BOOL mgSpringBoardOK = NO;
        {
            dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
            typedef Boolean (*MGBoolFn)(CFStringRef);
            MGBoolFn fnMG = (MGBoolFn)dlsym(RTLD_DEFAULT, "MGGetBoolAnswer");
            if (fnMG != NULL) {
                mgSpringBoardOK = (fnMG(CFSTR("HasSpringBoard")) == true);
            }
        }
        BOOL userHomeDirOK = YES;
        {
            NSProcessInfo *pi = [NSProcessInfo processInfo];
            SEL uhdSel = NSSelectorFromString(@"userHomeDirectory");
            if ([pi respondsToSelector:uhdSel]) {
                NSString *uhd = ((id (*)(id, SEL))objc_msgSend)(pi, uhdSel);
                userHomeDirOK = ([uhd isKindOfClass:[NSString class]] && ![uhd hasPrefix:@"/Users/"]);
            }
        }
        BOOL nsDefaultsOK = NO;
        {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setBool:YES forKey:@"v20_bool"];
            [ud setInteger:42 forKey:@"v20_int"];
            [ud setObject:@"ok" forKey:@"v20_str"];
            nsDefaultsOK = ([ud boolForKey:@"v20_bool"] == YES &&
                            [ud integerForKey:@"v20_int"] == 42 &&
                            [[ud stringForKey:@"v20_str"] isEqualToString:@"ok"]);
        }
        BOOL auditBlockedOK = NO;
        {
            typedef int (*GetAuditFn)(void *);
            typedef mach_port_name_t (*AuditSelfFn)(void);
            GetAuditFn fnGA = (GetAuditFn)dlsym(RTLD_DEFAULT, "getaudit");
            AuditSelfFn fnAS = (AuditSelfFn)dlsym(RTLD_DEFAULT, "audit_session_self");
            uint8_t aiBuf[128] = {0};
            errno = 0;
            BOOL gaBlocked = (fnGA != NULL && fnGA(aiBuf) == -1 && errno == EPERM);
            errno = 0;
            BOOL asBlocked = (fnAS != NULL && fnAS() == MACH_PORT_NULL);
            auditBlockedOK = (gaBlocked && asBlocked);
        }
        BOOL motionActOK = NO;
        {
            CMMotionActivityManager *actMgr = [[CMMotionActivityManager alloc] init];
            NSOperationQueue *actQ = [[NSOperationQueue alloc] init];
            dispatch_semaphore_t actSem = dispatch_semaphore_create(0);
            __block CMMotionActivity *act = nil;
            NSDate *now = [NSDate date];
            [actMgr queryActivityStartingFromDate:[now dateByAddingTimeInterval:-60.0]
                                           toDate:now
                                          toQueue:actQ
                                      withHandler:^(NSArray<CMMotionActivity *> *activities, NSError *error) {
                (void)error;
                if (activities.count > 0) {
                    act = activities.firstObject;
                }
                dispatch_semaphore_signal(actSem);
            }];
            if (dispatch_semaphore_wait(actSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0 && act != nil) {
                id actCopy = [act copy];
                NSString *actDesc = [act description];
                NSString *copyDesc = [actCopy description];
                motionActOK = (act.stationary &&
                               actCopy != nil &&
                               [actCopy isEqual:act] &&
                               actDesc.length > 0 &&
                               copyDesc.length > 0);
            }
        }
        BOOL dpClass7OK = NO;
        {
            typedef int (*OpenDpFn)(const char *, int, int, int, ...);
            OpenDpFn fnDp = (OpenDpFn)dlsym(RTLD_DEFAULT, "open_dprotected_np");
            NSString *dpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"pt_dpclass7.tmp"];
            if (fnDp != NULL) {
                int dfd = fnDp(dpPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_TRUNC, 7, 0, 0600);
                if (dfd >= 0) {
                    int pc = fcntl(dfd, F_GETPROTECTIONCLASS);
                    dpClass7OK = (pc == 7);
                    close(dfd);
                }
                unlink(dpPath.fileSystemRepresentation);
            }
        }
        BOOL uid501OK = (getuid() == 501U && geteuid() == 501U);
        BOOL ipv6IoctlOK = NO;
        {
            int s6 = socket(AF_INET6, SOCK_DGRAM, 0);
            if (s6 >= 0) {
                struct ifreq ifr6;
                memset(&ifr6, 0, sizeof(ifr6));
                strlcpy(ifr6.ifr_name, "bridge0", sizeof(ifr6.ifr_name));
                errno = 0;
                int rc6 = ioctl(s6, SIOCGIFMETRIC, &ifr6);
                ipv6IoctlOK = (rc6 == -1 && errno == ENXIO);
                close(s6);
            }
        }
        BOOL urlSessionUAOK = NO;
        {
            NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
            cfg.HTTPAdditionalHeaders = @{ @"User-Agent" : @"MyCustomApp/1.0 CFNetwork/1400 Darwin/23.0" };
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://example.invalid/ua"]];
            [req setValue:@"MyCustomApp/1.0 CFNetwork/1400 Darwin/23.0" forHTTPHeaderField:@"User-Agent"];
            urlSessionUAOK = ([[cfg.HTTPAdditionalHeaders objectForKey:@"User-Agent"] containsString:@"CFNetwork"] &&
                              [[req valueForHTTPHeaderField:@"User-Agent"] containsString:@"CFNetwork"]);
        }
        BOOL compatAssertOK = NO;
        {
            dlopen("/System/Library/Frameworks/ActivityKit.framework/ActivityKit", RTLD_LAZY);
            Class acCls = objc_getClass("ACActivityCenter");
            SEL obsSel = NSSelectorFromString(@"observeDescriptorsWithHandler:");
            if (acCls != Nil && [acCls instancesRespondToSelector:obsSel]) {
                id center = [[acCls alloc] init];
                id assertion = ((id (*)(id, SEL, id))objc_msgSend)(center, obsSel, ^(id d){ (void)d; });
                SEL cancelSel = NSSelectorFromString(@"cancel");
                compatAssertOK = (assertion != nil && [assertion respondsToSelector:cancelSel]);
                if (compatAssertOK) {
                    ((void (*)(id, SEL))objc_msgSend)(assertion, cancelSel);
                }
            }
        }
        BOOL customNotifDelivered = NO;
        {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            NSObject *customSender = [[NSObject alloc] init];
            __block int deliveredCount = 0;
            id obs1 = [nc addObserverForName:@"NSWindowProbeTest"
                                      object:nil
                                       queue:nil
                                  usingBlock:^(NSNotification *note) {
                (void)note;
                deliveredCount++;
            }];
            id obs2 = [nc addObserverForName:@"NSWindowDidBecomeKeyNotification"
                                      object:customSender
                                       queue:nil
                                  usingBlock:^(NSNotification *note) {
                (void)note;
                deliveredCount++;
            }];
            [nc postNotificationName:@"NSWindowProbeTest" object:nil];
            [nc postNotificationName:@"NSWindowDidBecomeKeyNotification" object:customSender];
            [nc removeObserver:obs1];
            [nc removeObserver:obs2];
            customNotifDelivered = (deliveredCount == 2);
        }
        BOOL mtlRegIDRangeOK = NO;
        {
            id<MTLDevice> mdev = MTLCreateSystemDefaultDevice();
            uint64_t mrid = (mdev != nil) ? [mdev registryID] : 0ULL;
            BOOL inRealisticRange = (mrid >= 0x100000180ULL && mrid < 0x100002000ULL);
            BOOL iokitMatches = YES;
            io_service_t agxSvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
            if (agxSvc != IO_OBJECT_NULL) {
                uint64_t ioRid = 0ULL;
                if (IORegistryEntryGetRegistryEntryID(agxSvc, &ioRid) == KERN_SUCCESS) {
                    iokitMatches = (ioRid == mrid);
                }
                IOObjectRelease(agxSvc);
            }
            mtlRegIDRangeOK = (inRealisticRange && iokitMatches);
        }
        BOOL appDynamicClassOK = NO;
        {
            Class dynMacOver = objc_allocateClassPair([NSObject class], "MacOverSelfProbeClass", 0);
            if (dynMacOver != Nil) {
                objc_registerClassPair(dynMacOver);
            }
            Class dynPlayScreen = objc_allocateClassPair([NSObject class], "PlayScreenSelfProbe", 0);
            if (dynPlayScreen != Nil) {
                objc_registerClassPair(dynPlayScreen);
            }
            appDynamicClassOK = (dynMacOver != Nil && dynPlayScreen != Nil &&
                                 NSClassFromString(@"MacOverSelfProbeClass") == dynMacOver &&
                                 objc_getClass("MacOverSelfProbeClass") == dynMacOver &&
                                 NSClassFromString(@"PlayScreenSelfProbe") == dynPlayScreen &&
                                 objc_getClass("PlayScreenSelfProbe") == dynPlayScreen &&
                                 NSClassFromString(@"PlaySettings") == Nil &&
                                 NSClassFromString(@"NSWindow") == Nil);
        }
        BOOL userDefaultsSelfWriteOK = NO;
        {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSString *kFrame = @"NSWindow Frame SelfProbe";
            NSString *kDev = @"WebKitDeveloperExtras";
            [ud setObject:@"probe-frame" forKey:kFrame];
            [ud setBool:YES forKey:kDev];
            NSString *readFrame = [ud stringForKey:kFrame];
            BOOL readDev = [ud boolForKey:kDev];
            NSDictionary *rep = [ud dictionaryRepresentation];
            BOOL inRep = ([[rep objectForKey:kFrame] isEqual:@"probe-frame"] &&
                          [[rep objectForKey:kDev] isEqual:@YES]);
            [ud removeObjectForKey:kFrame];
            [ud removeObjectForKey:kDev];
            BOOL removedClean = ([ud stringForKey:kFrame] == nil && ![ud boolForKey:kDev]);
            userDefaultsSelfWriteOK = ([readFrame isEqualToString:@"probe-frame"] &&
                                       readDev && inRep && removedClean);
        }
        BOOL cfPrefsSelfWriteOK = NO;
        {
            CFStringRef cfKey = CFSTR("NSWindow Frame CFProbe");
            CFPreferencesSetAppValue(cfKey, CFSTR("cf-ok"), kCFPreferencesCurrentApplication);
            CFPropertyListRef cfVal = CFPreferencesCopyAppValue(cfKey, kCFPreferencesCurrentApplication);
            BOOL cfReadOK = (cfVal != NULL &&
                             CFGetTypeID(cfVal) == CFStringGetTypeID() &&
                             CFEqual(cfVal, CFSTR("cf-ok")));
            if (cfVal != NULL) {
                CFRelease(cfVal);
            }
            NSString *udCross = [[NSUserDefaults standardUserDefaults] stringForKey:@"NSWindow Frame CFProbe"];
            BOOL crossOK = [udCross isEqualToString:@"cf-ok"];
            CFPreferencesSetAppValue(cfKey, NULL, kCFPreferencesCurrentApplication);
            CFPropertyListRef afterDel = CFPreferencesCopyAppValue(cfKey, kCFPreferencesCurrentApplication);
            BOOL delOK = (afterDel == NULL);
            if (afterDel != NULL) {
                CFRelease(afterDel);
            }
            cfPrefsSelfWriteOK = (cfReadOK && crossOK && delOK);
        }
        BOOL documentsUserFileOK = NO;
        {
            NSString *docsDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            NSString *tmpDir = NSTemporaryDirectory();
            NSString *docToucher = [docsDir stringByAppendingPathComponent:@"toucher.log"];
            NSString *docBridge = [docsDir stringByAppendingPathComponent:@"CoverUseBridge_probe.txt"];
            NSString *tmpBridge = [tmpDir stringByAppendingPathComponent:@"CoverUseBridge_probe.txt"];
            [[NSFileManager defaultManager] createDirectoryAtPath:docsDir withIntermediateDirectories:YES attributes:nil error:nil];
            [@"ok" writeToFile:docToucher atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [@"ok" writeToFile:docBridge atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [@"ok" writeToFile:tmpBridge atomically:YES encoding:NSUTF8StringEncoding error:nil];
            struct stat st1, st2, st3;
            BOOL statsOK = (stat(docToucher.fileSystemRepresentation, &st1) == 0 &&
                            stat(docBridge.fileSystemRepresentation, &st2) == 0 &&
                            stat(tmpBridge.fileSystemRepresentation, &st3) == 0);
            NSArray<NSString *> *docItems = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:docsDir error:nil];
            BOOL fmOK = ([docItems containsObject:@"toucher.log"] &&
                         [docItems containsObject:@"CoverUseBridge_probe.txt"]);
            BOOL readdirOK = NO;
            DIR *dd = opendir(docsDir.fileSystemRepresentation);
            if (dd != NULL) {
                BOOL seenT = NO, seenB = NO;
                struct dirent *de = NULL;
                while ((de = readdir(dd)) != NULL) {
                    if (strcmp(de->d_name, "toucher.log") == 0) seenT = YES;
                    if (strcmp(de->d_name, "CoverUseBridge_probe.txt") == 0) seenB = YES;
                }
                closedir(dd);
                readdirOK = (seenT && seenB);
            }
            documentsUserFileOK = (statsOK && fmOK && readdirOK);
        }
        BOOL kernVersionNoSynthetic2114OK = NO;
        {
            char kver[512] = {0};
            size_t klen = sizeof(kver);
            if (sysctlbyname("kern.version", kver, &klen, NULL, 0) == 0) {
                kernVersionNoSynthetic2114OK = (strstr(kver, "21:14:08") == NULL &&
                                                strstr(kver, "RELEASE_ARM64_") != NULL);
            }
        }
        BOOL embeddedFwSecInfoOK = NO;
        {
            BOOL dlsymHidden = (dlsym(RTLD_DEFAULT, "SecStaticCodeCreateWithPath") == NULL);
            NSString *fwPath = [[[NSBundle mainBundle] bundlePath]
                                stringByAppendingPathComponent:@"Frameworks/EmbeddedAux.framework"];
            SecStaticCodeRef sc = NULL;
            if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:fwPath], 0U, &sc) == 0 && sc != NULL) {
                CFDictionaryRef sinfo = NULL;
                if (SecCodeCopySigningInformation(sc, 2U, &sinfo) == 0 && sinfo != NULL) {
                    id ident = [(__bridge NSDictionary *)sinfo objectForKey:@"identifier"];
                    id req = [(__bridge NSDictionary *)sinfo objectForKey:@"requirements"];
                    BOOL idOK = ([ident isKindOfClass:[NSString class]] &&
                                 [ident isEqualToString:@"com.example.embeddedaux"]);
                    BOOL reqOK = (req == nil || ![req isKindOfClass:[NSString class]] ||
                                  [(NSString *)req rangeOfString:@"app.makedie.harness.v15hardening"].location == NSNotFound);
                    embeddedFwSecInfoOK = (dlsymHidden && idOK && reqOK);
                    CFRelease(sinfo);
                }
                CFRelease(sc);
            }
        }

        NSDictionary *out = @{
            @"nsBundleOK": @(nsBundleOK),
            @"cfBundleOK": @(cfBundleOK),
            @"initSvOK": @(initSvOK),
            @"initHideOK": @(initHideOK),
            @"wkIsolationOK": @(wkIsolationOK),
            @"ckSubOK": @(ckSubOK),
            @"hkExecOK": @(hkExecOK),
            @"neTunnelOK": @(neTunnelOK),
            @"kvsStealthOK": @((BOOL)(kvsFileHidden && kvsReaddirClean)),
            @"kvsMultiHidden": @((BOOL)(kvsMultiFileHidden && kvsReaddirClean)),
            @"customNotifDelivered": @(customNotifDelivered),
            @"mtlRegIDRangeOK": @(mtlRegIDRangeOK),
            @"appDynamicClassOK": @(appDynamicClassOK),
            @"userDefaultsSelfWriteOK": @(userDefaultsSelfWriteOK),
            @"cfPrefsSelfWriteOK": @(cfPrefsSelfWriteOK),
            @"documentsUserFileOK": @(documentsUserFileOK),
            @"kernVersionNoSynthetic2114OK": @(kernVersionNoSynthetic2114OK),
            @"embeddedFwSecInfoOK": @(embeddedFwSecInfoOK),
            @"suspendOK": @(suspendOK),
            @"dlsymInterposeOK": @(dlsymInterposeOK),
            @"getattrlistOK": @(getattrlistOK),
            @"symlinkEscapeOK": @(symlinkEscapeOK),
            @"unCompatOK": @(unCompatOK),
            @"kvsSelectorsOK": @(kvsSelectorsOK),
            @"hiddenClassesOK": @(hiddenClassesOK),
            @"dladdrDyldParityOK": @(dladdrDyldParityOK),
            @"userNameHiddenOK": @(userNameHiddenOK),
            @"dscPathOK": @(dscPathOK),
            @"basePlatformOK": @(basePlatformOK),
            @"cfSysVerOK": @(cfSysVerOK),
            @"ioRootHiddenOK": @(ioRootHiddenOK),
            @"mgSpringBoardOK": @(mgSpringBoardOK),
            @"userHomeDirOK": @(userHomeDirOK),
            @"nsDefaultsOK": @(nsDefaultsOK),
            @"auditBlockedOK": @(auditBlockedOK),
            @"motionActOK": @(motionActOK),
            @"dpClass7OK": @(dpClass7OK),
            @"uid501OK": @(uid501OK),
            @"ipv6IoctlOK": @(ipv6IoctlOK),
            @"urlSessionUAOK": @(urlSessionUAOK),
            @"compatAssertOK": @(compatAssertOK),
        };
        PT_EMIT_JSON(out);
    }
    return 0;
}
'''
        tool_env20, sdk_path20, fw_parent20, b20_app_dir, b20_bin = build_probe_bundle(
            b20_dir,
            "MockV15Hardening",
            "app.makedie.harness.v15hardening",
            playtools_fw,
            build_cache,
            "mock_v15_hardening.m",
            b20_src,
            target="arm64-apple-ios18.0-macabi",
            frameworks=(
                "Foundation", "CoreFoundation", "UIKit", "WebKit", "CloudKit",
                "CoreMotion", "HealthKit", "IOKit", "Metal", "NetworkExtension",
                "Security", "StoreKit", "UserNotifications",
            ),
            use_modules=False,
            use_arch_arm64=True,
            sign_bundle=False,
        )
        ios_sup_fw20 = f"{sdk_path20}/System/iOSSupport/System/Library/Frameworks"
        # Embedded framework linking AuthenticationServices (pulls in AuthKitUIMacHelper) for NSBundle loadAndReturnError: regression check
        fake_fw_dir = b20_app_dir / "Frameworks" / "EmbeddedAux.framework"
        write_plist(fake_fw_dir / "Info.plist", {
            "CFBundleIdentifier": "com.example.embeddedaux",
            "CFBundleName": "EmbeddedAux",
            "CFBundleExecutable": "EmbeddedAux",
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
        })
        fake_fw_m = b20_dir / "embedded_aux.m"
        fake_fw_m.write_text(r'''
#import <Foundation/Foundation.h>
#import <AuthenticationServices/AuthenticationServices.h>

@interface EmbeddedAuxMarker : NSObject
@end

@implementation EmbeddedAuxMarker
+ (Class)authProviderClass {
    return [ASAuthorizationAppleIDProvider class];
}
@end
''', encoding="utf-8")
        _compile_harness_binary(
            build_cache,
            tool_env20,
            [
                "-dynamiclib", "-fobjc-arc", "-arch", "arm64",
                "-target", "arm64-apple-ios18.0-macabi",
                "-isysroot", sdk_path20,
                "-iframework", ios_sup_fw20,
                "-framework", "Foundation",
                "-framework", "AuthenticationServices",
                "-install_name", "@rpath/EmbeddedAux.framework/EmbeddedAux",
            ],
            fake_fw_m,
            fake_fw_dir / "EmbeddedAux",
            depends_on_playtools=False,
        )
        run_cmd(["codesign", "--force", "--sign", "-", str(fake_fw_dir)], env=tool_env20)
        run_cmd(["codesign", "--force", "--sign", "-", str(b20_app_dir)], env=tool_env20)

        # Also build a minimal binary WITHOUT CloudKit linked to verify PTCompat* hiding & _objc_msgForward handlesURLScheme guard
        b20_min_src = r'''
#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdio.h>

extern void _objc_msgForward(void);

@interface PTMinLoader : NSObject
@end

@implementation PTMinLoader
+ (void)load {
    Class wkCls = objc_getClass("WKWebView");
    if (wkCls != Nil) {
        Class meta = object_getClass((id)wkCls);
        Method m = class_getClassMethod(wkCls, NSSelectorFromString(@"handlesURLScheme:"));
        if (meta != Nil && m != NULL) {
            class_replaceMethod(meta, NSSelectorFromString(@"handlesURLScheme:"), (IMP)_objc_msgForward, method_getTypeEncoding(m));
        }
    }
}
@end

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        BOOL noCloudCompatHidden = (NSClassFromString(@"PTCompatCKContainer") == Nil &&
                                    NSClassFromString(@"PTCompatCKDatabase") == Nil &&
                                    NSClassFromString(@"PTCompatUNUserNotificationCenter") == Nil);
        WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
        PT_EMIT_JSON((@{
            @"noCloudCompatHidden": @(noCloudCompatHidden),
            @"wkMsgForwardSurvives": @((BOOL)(cfg != nil)),
        }));
    }
    return 0;
}
'''
        _, _, _, _, b20_min_bin = build_probe_bundle(
            work_dir / "Scenario20NoCloudKit",
            "MockV15Min",
            "app.makedie.harness.v15min",
            playtools_fw,
            build_cache,
            "mock_v15_min.m",
            b20_min_src,
            target="arm64-apple-ios18.0-macabi",
            frameworks=("Foundation", "WebKit"),
            use_modules=False,
            use_arch_arm64=True,
        )

        # Unbundled binary to directly exercise PTCompatUNUserNotificationCenter fallback path (#111)
        b20_un_dir = work_dir / "Scenario20UnbundledUN"
        b20_un_dir.mkdir(parents=True, exist_ok=True)
        b20_un_m = b20_un_dir / "mock_v16_un.m"
        b20_un_m.write_text(inject_objc_preamble(r'''
#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>
#include <stdio.h>

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        UNUserNotificationCenter *uc = [UNUserNotificationCenter currentNotificationCenter];
        __block BOOL gotSettingsNonNil = NO;
        __block NSInteger authStatus = -1;
        __block NSInteger soundSet = -1;
        __block NSInteger alertStyleVal = -1;
        __block NSInteger showPreviewsVal = -1;
        dispatch_semaphore_t unSetSema = dispatch_semaphore_create(0);
        [uc getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            gotSettingsNonNil = (settings != nil);
            if (settings != nil) {
                authStatus = settings.authorizationStatus;
                soundSet = settings.soundSetting;
                alertStyleVal = settings.alertStyle;
                showPreviewsVal = settings.showPreviewsSetting;
            }
            dispatch_semaphore_signal(unSetSema);
        }];
        long setWait = dispatch_semaphore_wait(unSetSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block BOOL authCompleted = NO;
        __block BOOL authGranted = YES;
        __block NSError *authErr = nil;
        dispatch_semaphore_t unAuthSema = dispatch_semaphore_create(0);
        [uc requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                          completionHandler:^(BOOL granted, NSError *error) {
            authCompleted = YES;
            authGranted = granted;
            authErr = error;
            dispatch_semaphore_signal(unAuthSema);
        }];
        long authWait = dispatch_semaphore_wait(unAuthSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        __block BOOL badgeCompleted = NO;
        __block NSError *badgeErr = nil;
        dispatch_semaphore_t unBadgeSema = dispatch_semaphore_create(0);
        [uc setBadgeCount:1 withCompletionHandler:^(NSError *error) {
            badgeCompleted = YES;
            badgeErr = error;
            dispatch_semaphore_signal(unBadgeSema);
        }];
        long badgeWait = dispatch_semaphore_wait(unBadgeSema, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        BOOL unFallbackOK = (uc != nil &&
                             [uc isKindOfClass:[UNUserNotificationCenter class]] &&
                             setWait == 0 && gotSettingsNonNil &&
                             authStatus == UNAuthorizationStatusDenied &&
                             soundSet == UNNotificationSettingDisabled &&
                             alertStyleVal == UNAlertStyleNone &&
                             showPreviewsVal == UNShowPreviewsSettingNever &&
                             authWait == 0 && authCompleted && !authGranted &&
                             authErr == nil &&
                             badgeWait == 0 && badgeCompleted &&
                             badgeErr != nil && badgeErr.code == 1);
        PT_EMIT_JSON((@{
            @"unFallbackOK": @(unFallbackOK),
            @"authStatus": @(authStatus),
            @"authErrCode": @(authErr ? authErr.code : -1),
            @"badgeErrCode": @(badgeErr ? badgeErr.code : -1),
        }));
    }
    return 0;
}
'''), encoding="utf-8")
        b20_un_bin = b20_un_dir / "MockV16UnbundledUN"
        _compile_harness_binary(
            build_cache,
            tool_env20,
            [
                "-fobjc-arc", "-arch", "arm64",
                "-target", "arm64-apple-ios18.0-macabi",
                "-isysroot", sdk_path20,
                "-iframework", ios_sup_fw20,
                "-F", fw_parent20,
                "-framework", "Foundation",
                "-framework", "UserNotifications",
                "-Wl,-needed_framework,PlayTools",
                "-Wl,-rpath,@executable_path/Frameworks",
                f"-Wl,-rpath,{fw_parent20}",
            ],
            b20_un_m,
            b20_un_bin,
        )
        run_cmd(["codesign", "--force", "--sign", "-", str(b20_un_bin)], env=tool_env20)

        iso_root_20 = work_dir / "IsolatedHome20"
        data_home_20, plist20_path = prepare_isolated_runtime(
            iso_root_20,
            "app.makedie.harness.v15hardening",
            {"bypass": True},
            settings_subdir="App Settings",
        )
        (data_home_20 / "tmp").mkdir(parents=True, exist_ok=True)
        prefs_20 = data_home_20 / "Library" / "Preferences"
        prefs_20.mkdir(parents=True, exist_ok=True)
        (prefs_20 / ".com.apple.ubiquity.kvs.customStore.plist").write_text("{}", encoding="utf-8")
        preexisting_root_link = data_home_20 / "tmp" / "preexisting_root_link"
        if preexisting_root_link.exists() or preexisting_root_link.is_symlink():
            preexisting_root_link.unlink()
        os.symlink("/", preexisting_root_link)
        assert plist20_path is not None

        env20 = make_env(
            data_home_20, plist20_path, work_dir / "tmp_s20", work_dir / "marker_20.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.v15hardening",
            PLAYTOOLS_SAFE_MODE="0",
        )
        proc20, info20 = run_probe_json([str(b20_bin)], env20, timeout=15)

        write_plist(plist20_path, {"bypass": True, "reportedIOSVersion": "compat18_3"})
        proc20_sym, info20_sym = run_probe_json([str(b20_bin), "--compat18-3-probe"], env20, timeout=15)
        write_plist(plist20_path, {"bypass": True, "iosDeviceModel": "iPad16,6"})
        proc20_gpu, info20_gpu = run_probe_json([str(b20_bin), "--gpu-clamp-probe"], env20, timeout=15)
        write_plist(plist20_path, {"bypass": True})

        env20_dis = dict(env20)
        env20_dis["PLAYTOOLS_DISABLE_FRAMEWORK_COMPAT"] = "1"
        proc20_dis, info20_dis = run_probe_json([str(b20_bin), "--disable-compat-probe"], env20_dis, timeout=10)

        data_home_min, plist20_min = prepare_isolated_runtime(
            iso_root_20,
            "app.makedie.harness.v15min",
            {"bypass": True},
            settings_subdir="App Settings",
        )
        assert plist20_min is not None
        env20_min = make_env(
            data_home_min, plist20_min, work_dir / "tmp_s20_min", work_dir / "marker_20_min.txt",
            APP_SANDBOX_CONTAINER_ID="app.makedie.harness.v15min",
            PLAYTOOLS_SAFE_MODE="0",
        )
        proc20_min, info20_min = run_probe_json([str(b20_min_bin)], env20_min, timeout=10)
        proc20_un, info20_un = run_probe_json([str(b20_un_bin)], env20, timeout=10)

        checks20 = [
            proc20.returncode == 0,
            *assert_true_keys(info20, [
                "nsBundleOK", "cfBundleOK", "initSvOK", "initHideOK", "wkIsolationOK",
                "ckSubOK", "hkExecOK", "neTunnelOK", "kvsStealthOK", "suspendOK",
                "dlsymInterposeOK", "getattrlistOK", "symlinkEscapeOK", "unCompatOK",
                "kvsSelectorsOK", "hiddenClassesOK", "dladdrDyldParityOK", "userNameHiddenOK",
                "dscPathOK", "basePlatformOK", "cfSysVerOK", "ioRootHiddenOK",
                "mgSpringBoardOK", "userHomeDirOK", "nsDefaultsOK", "auditBlockedOK",
                "motionActOK", "dpClass7OK", "uid501OK", "ipv6IoctlOK",
                "urlSessionUAOK", "compatAssertOK",
                "kvsMultiHidden", "customNotifDelivered", "mtlRegIDRangeOK",
                "appDynamicClassOK", "userDefaultsSelfWriteOK", "cfPrefsSelfWriteOK", "documentsUserFileOK",
                "kernVersionNoSynthetic2114OK", "embeddedFwSecInfoOK",
            ]),
            proc20_sym.returncode == 0,
            *assert_true_keys(info20_sym, ["post18_3SymbolHidden", "validSymbolPresent"]),
            proc20_gpu.returncode == 0,
            info20_gpu.get("gpuIdentityOK") is True,
            proc20_dis.returncode == 0,
            *assert_true_keys(info20_dis, ["skCanPayDisabledCompat", "hiddenCompatClsNil"]),
            proc20_min.returncode == 0,
            *assert_true_keys(info20_min, ["noCloudCompatHidden", "wkMsgForwardSurvives"]),
            proc20_un.returncode == 0,
            info20_un.get("unFallbackOK") is True,
        ]
        payload20 = {"main": info20, "gpuClamp": info20_gpu, "disableEnv": info20_dis, "min": info20_min, "unbundledUN": info20_un}
        res20 = ScenarioResult(
            name="20. v1.0.15/v1.0.16 Hardening (Bundle Scope, WK Interop, Compat Shims, Class/Selector Cloaking, dladdr Parity, thread_suspend)",
            passed=all(checks20),
            duration_sec=time.monotonic() - t20,
            details=json.dumps(payload20, sort_keys=True),
        )
        return [(20, res20, [f"  Scenario 20 payload: {payload20}"])]

    task_entries: list[tuple[float, Callable[[], list[tuple[int, ScenarioResult, list[str]]]]]] = []
    runners = {
        4: run_s4,
        5: run_s5,
        6: run_s6,
        7: run_s7,
        8: run_s8,
        9: run_s9,
        10: run_s10,
        11: run_s11,
        12: run_s12,
        13: run_s13,
        14: run_s14,
        15: run_s15,
        16: run_s16,
        17: run_s17,
        18: run_s18,
        19: run_s19,
        20: run_s20,
    }
    # Longest-Job-First priority weights (higher = longer expected duration)
    ljf_weights = {
        14: 95.0,
        16: 92.0,
        15: 90.0,
        18: 85.0,
        20: 82.0,
        19: 80.0,
        17: 70.0,
        13: 55.0,
        5: 30.0,
        6: 29.0,
        7: 25.0,
        9: 24.0,
        10: 23.0,
        11: 22.0,
        12: 21.0,
        4: 15.0,
        8: 10.0,
    }
    if selected & {1, 2, 3}:
        task_entries.append((100.0, run_chain_1_to_3))
    for sid in sorted(selected):
        if sid in runners:
            task_entries.append((ljf_weights.get(sid, 10.0), runners[sid]))
    task_entries.sort(key=lambda entry: entry[0], reverse=True)
    tasks = [entry[1] for entry in task_entries]

    collected: list[tuple[int, ScenarioResult, list[str]]] = []
    max_workers = max(1, min(jobs, len(tasks))) if tasks else 1
    if max_workers == 1:
        for fn in tasks:
            collected.extend(fn())
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
            futures = [pool.submit(fn) for fn in tasks]
            for fut in concurrent.futures.as_completed(futures):
                collected.extend(fut.result())

    collected.sort(key=lambda item: item[0])
    for _, res, vlines in collected:
        results.append(res)
        if verbose:
            for line in vlines:
                print(line)

    return results


def main(argv: Optional[list[str]] = None) -> int:
    default_jobs = min(10, max(2, os.cpu_count() or 4))
    default_build_cache = os.environ.get("MACOVER_HARNESS_CACHE") or "/tmp/playtools-harness-build-cache"
    parser = argparse.ArgumentParser(description="PlayTools headless runtime test harness.")
    parser.add_argument(
        "--playtools-framework",
        default=None,
        help="Path to PlayTools.framework (or PlayTools.xcframework).",
    )
    parser.add_argument(
        "--cover-use-bridge",
        default=None,
        help="Path to BuiltInPlugins/CoverUseBridge/CoverUseBridge.dylib.",
    )
    parser.add_argument(
        "--scenarios",
        default=None,
        help="Comma-separated scenario IDs or ranges to run (e.g. '16' or '1,2,9-16').",
    )
    parser.add_argument(
        "-j",
        "--jobs",
        type=int,
        default=default_jobs,
        help=f"Maximum parallel scenario workers (default: {default_jobs}; use 1 for serial).",
    )
    parser.add_argument(
        "--build-cache-dir",
        default=default_build_cache,
        help=f"Content-addressed binary build cache directory (default: {default_build_cache}; pass 'none' to disable).",
    )
    parser.add_argument(
        "--json",
        dest="json_path",
        default=None,
        help="Optional output path for JSON results.",
    )
    parser.add_argument("--keep-temp", action="store_true", help="Keep temporary work directory.")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose output.")
    args = parser.parse_args(argv)
    selected_scenarios = parse_scenarios_spec(args.scenarios)

    repo_root = Path(__file__).resolve().parent.parent.parent
    playtools_fw = resolve_playtools_framework(repo_root, args.playtools_framework)
    print(f"Using PlayTools.framework: {playtools_fw}")
    cover_use_bridge: Optional[Path] = None
    if 16 in selected_scenarios:
        cover_use_bridge = resolve_cover_use_bridge(repo_root, playtools_fw, args.cover_use_bridge)
        print(f"Using CoverUseBridge.dylib: {cover_use_bridge}")

    raw_cache_dir = (args.build_cache_dir or "").strip()
    cache_dir: Optional[Path] = None
    if raw_cache_dir and raw_cache_dir.lower() != "none":
        cache_dir = Path(raw_cache_dir).expanduser().resolve()
    build_cache = BinaryBuildCache(cache_dir, playtools_fw)

    work_dir = Path(tempfile.mkdtemp(prefix="playtools-harness-"))
    diag_log = Path("/tmp/PlayTools-app.makedie.harness.mockapp.log")
    results: list[ScenarioResult] = []
    start_ts = time.monotonic()

    try:
        needs_mock_app = bool(selected_scenarios & set(range(1, 13)))
        target_bin = build_mock_app(work_dir, playtools_fw, build_cache=build_cache) if needs_mock_app else None
        results = run_scenarios(
            target_bin,
            playtools_fw,
            work_dir,
            args.verbose,
            selected_scenarios=selected_scenarios,
            jobs=max(1, args.jobs),
            cover_use_bridge=cover_use_bridge,
            build_cache=build_cache,
        )
    finally:
        if diag_log.exists():
            try:
                diag_log.unlink()
            except OSError:
                pass
        if args.keep_temp:
            print(f"Kept temporary harness dir: {work_dir}")
        else:
            shutil.rmtree(work_dir, ignore_errors=True)

    passed_count = sum(1 for r in results if r.passed)
    failed_count = len(results) - passed_count
    total_dur = round(time.monotonic() - start_ts, 3)

    print("\n=== Headless Runtime Harness Results ===")
    for r in results:
        tag = "PASS" if r.passed else "FAIL"
        print(f"[{tag}] {r.name} ({r.duration_sec:.2f}s)")
        if not r.passed or args.verbose:
            print(f"       {r.details}")
    print(f"Summary: {passed_count}/{len(results)} passed ({total_dur:.2f}s)")

    if args.json_path:
        report = {
            "playtools_framework": str(playtools_fw),
            "total": len(results),
            "passed": passed_count,
            "failed": failed_count,
            "duration_sec": total_dur,
            "results": [asdict(r) for r in results],
        }
        out_path = Path(args.json_path).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    return 0 if (results and failed_count == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
