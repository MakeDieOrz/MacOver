//
//  PTDetectionRules.c
//  PlayTools
//
//  Pure-C anti-detection rule matchers, path normalizers, and xattr/network filters.
//

#include "PTDetectionRules.h"
#include "PTSFSymbols13Allowlist.h"
#include "PTSFSymbolsPost18_3Denylist.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define PT_HAS_PREFIX_LIT(s, lit) (strncmp((s), (lit), sizeof(lit) - 1) == 0)

__attribute__((visibility("hidden"))) const char *pt_normalize_lexical_path(const char *src, char *dst,
                                                                            size_t dst_size) {
    if (src == NULL || dst == NULL || dst_size < 2 || src[0] != '/') {
        return NULL;
    }
    size_t seg_starts[512];
    size_t seg_depth = 0;
    size_t out = 0;
    dst[out++] = '/';

    const char *p = src + 1;
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *seg_end = p;
        while (*seg_end != '\0' && *seg_end != '/') {
            seg_end++;
        }
        size_t seg_len = (size_t)(seg_end - p);
        if (seg_len == 1 && p[0] == '.') {
            // Skip "."
        } else if (seg_len == 2 && p[0] == '.' && p[1] == '.') {
            if (seg_depth > 0) {
                out = seg_starts[--seg_depth];
                if (out == 0) {
                    out = 1;
                }
            }
        } else {
            if (out > 1) {
                if (out + 1 >= dst_size) {
                    return NULL;
                }
                dst[out++] = '/';
            }
            if (seg_depth < 512) {
                seg_starts[seg_depth++] = (out > 1) ? (out - 1) : 0;
            }
            if (out + seg_len >= dst_size) {
                return NULL;
            }
            memcpy(dst + out, p, seg_len);
            out += seg_len;
        }
        p = seg_end;
    }
    dst[out] = '\0';
    return dst;
}

__attribute__((visibility("hidden"))) const char *pt_match_prefix_modulo_private(const char *path, const char *base,
                                                                                 size_t base_len) {
    if (path == NULL || base == NULL || base_len == 0) {
        return NULL;
    }
    if (strncmp(path, base, base_len) == 0 && (path[base_len] == '/' || path[base_len] == '\0')) {
        return path + base_len;
    }
    if (strncasecmp(path, base, base_len) == 0 && (path[base_len] == '/' || path[base_len] == '\0')) {
        return path + base_len;
    }
    if (base_len > 8 && strncasecmp(base, "/private/", 9) == 0) {
        const char *sbase = base + 8;
        size_t slen = base_len - 8;
        if (strncasecmp(path, sbase, slen) == 0 && (path[slen] == '/' || path[slen] == '\0')) {
            return path + slen;
        }
    } else if (strncasecmp(path, "/private/", 9) == 0) {
        const char *spath = path + 8;
        if (strncasecmp(spath, base, base_len) == 0 && (spath[base_len] == '/' || spath[base_len] == '\0')) {
            return spath + base_len;
        }
    }
    return NULL;
}

__attribute__((visibility("hidden"))) bool pt_path_has_component(const char *path, const char *comp) {
    if (path == NULL || comp == NULL || comp[0] == '\0') {
        return false;
    }
    size_t comp_len = strlen(comp);
    const char *cursor = path;
    while ((cursor = strstr(cursor, comp)) != NULL) {
        bool left_ok = (cursor == path || cursor[-1] == '/');
        char right = cursor[comp_len];
        bool right_ok = (right == '\0' || right == '/');
        if (left_ok && right_ok) {
            return true;
        }
        cursor += 1;
    }
    return false;
}

static bool pt_table_contains_ci_slice(const char *const *table, size_t n, const char *seg, size_t seg_len) {
    if (seg == NULL || seg_len == 0U) {
        return false;
    }
    unsigned char c0 = (unsigned char)tolower((unsigned char)seg[0]);
    for (size_t i = 0; i < n; i++) {
        const char *entry = table[i];
        if ((unsigned char)tolower((unsigned char)entry[0]) != c0) {
            continue;
        }
        if (strncasecmp(entry, seg, seg_len) == 0 && entry[seg_len] == '\0') {
            return true;
        }
    }
    return false;
}

static bool pt_sorted_cstr_contains(const char *const *table, size_t n, const char *key) {
    size_t lo = 0;
    size_t hi = n;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2U;
        int cmp = strcmp(table[mid], key);
        if (cmp == 0) {
            return true;
        }
        if (cmp < 0) {
            lo = mid + 1U;
        } else {
            hi = mid;
        }
    }
    return false;
}

static bool pt_path_has_sorted_bundle_component(const char *path, const char *const *sorted_table, size_t n) {
    if (path == NULL || path[0] == '\0') {
        return false;
    }
    const char *p = path;
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *end = p;
        while (*end != '\0' && *end != '/') {
            end++;
        }
        size_t len = (size_t)(end - p);
        if ((len > 10U && strncasecmp(end - 10U, ".framework", 10U) == 0) ||
            (len > 6U && strncasecmp(end - 6U, ".dylib", 6U) == 0)) {
            if (pt_table_contains_ci_slice(sorted_table, n, p, len)) {
                return true;
            }
        }
        p = end;
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_macos_only_framework_path_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    // Sorted strictly in ASCII byte order (strcmp). Keep sorted if adding entries.
    static const char *const kMacOSOnlyFrameworks[] = {
        "AE.framework",
        "AGL.framework",
        "AVKitMacHelper.framework",
        "AmbientDisplay.framework",
        "AppKit.framework",
        "AppleLDAP.framework",
        "AppleScriptObjC.framework",
        "AppleSystemInfo.framework",
        "AppleVA.framework",
        "ApplicationServices.framework",
        "AuthKitUIMacHelper.framework",
        "Automator.framework",
        "BezelServices.framework",
        "Carbon.framework",
        "CarbonCore.framework",
        "Catalyst.framework",
        "Cocoa.framework",
        "Collaboration.framework",
        "CombineCocoa.framework",
        "CommerceCore.framework",
        "CommerceKit.framework",
        "ContactsUIMacHelper.framework",
        "CoreDisplay.framework",
        "CoreMediaIO.framework",
        "CoreWLAN.framework",
        "DFRFoundation.framework",
        "DSExternalDisplay.framework",
        "DVDPlayback.framework",
        "DebugSymbols.framework",
        "DesktopServicesPriv.framework",
        "DictionaryServices.framework",
        "DirectoryService.framework",
        "DiscRecording.framework",
        "DiskArbitration.framework",
        "DiskImages.framework",
        "DiskManagement.framework",
        "DisplayServices.framework",
        "DriverKit.framework",
        "EFILogin.framework",
        "EndpointSecurity.framework",
        "ExceptionHandling.framework",
        "FSEvents.framework",
        "FaceTimeNotificationViewBridge.framework",
        "FinderKit.framework",
        "FinderSync.framework",
        "ForceFeedback.framework",
        "GLUT.framework",
        "HIDDisplay.framework",
        "HIToolbox.framework",
        "Hypervisor.framework",
        "ICADevices.framework",
        "IO80211.framework",
        "IOBluetooth.framework",
        "IOBluetoothUI.framework",
        "IOUSBHost.framework",
        "InputMethodKit.framework",
        "InstallerPlugins.framework",
        "JITAppKit.framework",
        "Kerberos.framework",
        "LDAP.framework",
        "LaunchServices.framework",
        "LoginUIKit.framework",
        "MachineSettings.framework",
        "MenuBarClientCore.framework",
        "MessageUIMacHelper.framework",
        "Metadata.framework",
        "MobileActivationMacOS.framework",
        "MonitorPanel.framework",
        "NetAuth.framework",
        "NetFS.framework",
        "OSAKit.framework",
        "OSServices.framework",
        "OpenCL.framework",
        "OpenDirectory.framework",
        "OpenGL.framework",
        "PCSC.framework",
        "PackageKit.framework",
        "ParavirtualizedGraphics.framework",
        "PreferencePanes.framework",
        "PreferencePanesSupport.framework",
        "PreviewsUIKitMacHelper.framework",
        "ProDisplayLibrary.framework",
        "Quartz.framework",
        "QuickLookIosmac.framework",
        "QuickLookNonBaseSystem.framework",
        "QuickLookUI.framework",
        "QuickLookUIIosmac.framework",
        "ReplayKitMacHelper.framework",
        "ScreenCaptureKit.framework",
        "ScreenSaver.framework",
        "ScriptingBridge.framework",
        "SearchKit.framework",
        "SecurityFoundation.framework",
        "SecurityInterface.framework",
        "ServiceManagement.framework",
        "SharedFileList.framework",
        "SkyLight.framework",
        "SpeechObjects.framework",
        "SyncServices.framework",
        "SystemAdministration.framework",
        "SystemPolicy.framework",
        "TWAIN.framework",
        "TextInputUIMacHelper.framework",
        "UIKitMacHelper.framework",
        "Uninstall.framework",
        "UniversalAccess.framework",
        "UniversalControl.framework",
        "VideoToolboxParavirtualizationSupport.framework",
        "ViewBridge.framework",
        "Virtualization.framework",
        "WatchdogServiceManagement.framework",
        "WindowManagement.framework",
        "XprotectFramework.framework",
        "_AppIntents_AppKit.framework",
        "_FoundationModels_AppKit.framework",
        "_GroupActivities_AppKit.framework",
        "_PermissionKit_AppKit.framework",
        "libCoreStorage.dylib",
        "libEndpointSecuritySystem.dylib",
        "libRosetta.dylib",
        "libSMC.dylib",
        "libUniversalAccess.dylib",
        "liboah.dylib",
        "login.framework",
        "loginsupport.framework",
    };
    const size_t n = sizeof(kMacOSOnlyFrameworks) / sizeof(kMacOSOnlyFrameworks[0]);
    return pt_path_has_sorted_bundle_component(name, kMacOSOnlyFrameworks, n);
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_macos_only_dlsym_symbol_cstr(const char *symbol) {
    if (symbol == NULL || symbol[0] == '\0') {
        return false;
    }
    switch (symbol[0]) {
    case 'S':
        if (symbol[1] == 'e') {
            return PT_HAS_PREFIX_LIT(symbol, "SecCode") || PT_HAS_PREFIX_LIT(symbol, "SecStaticCode") ||
                   PT_HAS_PREFIX_LIT(symbol, "SecRequirementCreate") || PT_HAS_PREFIX_LIT(symbol, "SecKeychain") ||
                   PT_HAS_PREFIX_LIT(symbol, "SecACL") ||
                   (PT_HAS_PREFIX_LIT(symbol, "SecAccess") && !PT_HAS_PREFIX_LIT(symbol, "SecAccessControl")) ||
                   PT_HAS_PREFIX_LIT(symbol, "SecTrustedApplication");
        }
        if (symbol[1] == 'C') {
            return PT_HAS_PREFIX_LIT(symbol, "SCDynamicStore") || PT_HAS_PREFIX_LIT(symbol, "SCPreferences") ||
                   PT_HAS_PREFIX_LIT(symbol, "SCNetworkSet") || PT_HAS_PREFIX_LIT(symbol, "SCNetworkService") ||
                   PT_HAS_PREFIX_LIT(symbol, "SCBondInterface") || PT_HAS_PREFIX_LIT(symbol, "SCVLANInterface") ||
                   strcmp(symbol, "SCNetworkInterfaceCopyAll") == 0;
        }
        return false;
    case 'A':
        return PT_HAS_PREFIX_LIT(symbol, "Authorization") || PT_HAS_PREFIX_LIT(symbol, "AudioObject") ||
               PT_HAS_PREFIX_LIT(symbol, "AudioHardware") || strcmp(symbol, "AudioDeviceCreateIOProcID") == 0 ||
               strcmp(symbol, "AudioDeviceDestroyIOProcID") == 0 || strcmp(symbol, "AudioDeviceStart") == 0 ||
               strcmp(symbol, "AudioDeviceStop") == 0 || PT_HAS_PREFIX_LIT(symbol, "AudioDeviceGetProperty") ||
               strcmp(symbol, "AudioDeviceSetProperty") == 0 || strcmp(symbol, "AECreateDesc") == 0 ||
               strcmp(symbol, "AESendMessage") == 0;
    case 'M':
        return strcmp(symbol, "MTLCopyAllDevicesWithObserver") == 0 || strcmp(symbol, "MTLRemoveDeviceObserver") == 0 ||
               PT_HAS_PREFIX_LIT(symbol, "MDQuery");
    case 'C':
        if (symbol[1] == 'G') {
            return strcmp(symbol, "CGMainDisplayID") == 0 || strcmp(symbol, "CGGetActiveDisplayList") == 0 ||
                   strcmp(symbol, "CGGetOnlineDisplayList") == 0 || PT_HAS_PREFIX_LIT(symbol, "CGGetDisplaysWith") ||
                   PT_HAS_PREFIX_LIT(symbol, "CGDisplay") || PT_HAS_PREFIX_LIT(symbol, "CGWindowList") ||
                   PT_HAS_PREFIX_LIT(symbol, "CGEventCreate") || PT_HAS_PREFIX_LIT(symbol, "CGEventPost") ||
                   PT_HAS_PREFIX_LIT(symbol, "CGEventSource") || PT_HAS_PREFIX_LIT(symbol, "CGEventTap") ||
                   strcmp(symbol, "CGPreflightScreenCaptureAccess") == 0 ||
                   strcmp(symbol, "CGRequestScreenCaptureAccess") == 0 ||
                   strcmp(symbol, "CGPreflightListenEventAccess") == 0 ||
                   strcmp(symbol, "CGRequestListenEventAccess") == 0 ||
                   strcmp(symbol, "CGPreflightPostEventAccess") == 0 ||
                   strcmp(symbol, "CGRequestPostEventAccess") == 0 ||
                   strcmp(symbol, "CGWarpMouseCursorPosition") == 0 ||
                   strcmp(symbol, "CGAssociateMouseAndMouseCursorPosition") == 0 ||
                   strcmp(symbol, "CGCursorIsVisible") == 0 || strcmp(symbol, "CGSessionCopyCurrentDictionary") == 0;
        }
        return PT_HAS_PREFIX_LIT(symbol, "CVDisplayLink") || strcmp(symbol, "CTFontManagerCopyAvailableFontURLs") == 0;
    case 'F':
        return PT_HAS_PREFIX_LIT(symbol, "FSEventStream");
    case 'L':
        return PT_HAS_PREFIX_LIT(symbol, "LSOpen") || PT_HAS_PREFIX_LIT(symbol, "LSCopyApplicationURLs") ||
               PT_HAS_PREFIX_LIT(symbol, "LSFindApplication");
    case 'c':
        return strcmp(symbol, "csr_check") == 0 || strcmp(symbol, "csr_get_active_config") == 0 ||
               strcmp(symbol, "csrctl") == 0;
    case 'I':
        return PT_HAS_PREFIX_LIT(symbol, "IOBluetooth") || PT_HAS_PREFIX_LIT(symbol, "IOHIDManager") ||
               PT_HAS_PREFIX_LIT(symbol, "IOHIDDevice");
    case '_':
        return PT_HAS_PREFIX_LIT(symbol, "_LSASN") || PT_HAS_PREFIX_LIT(symbol, "_LSCopyApplicationInformation") ||
               strcmp(symbol, "_LSGetCurrentApplicationASN") == 0 || strcmp(symbol, "_dyld_present") == 0 ||
               strcmp(symbol, "_dyld_bind_fully_image_containing_address") == 0 ||
               strcmp(symbol, "_dyld_image_containing_address") == 0 ||
               PT_HAS_PREFIX_LIT(symbol, "_dyld_lookup_and_bind") ||
               strcmp(symbol, "_dyld_get_image_header_containing_address") == 0 ||
               strcmp(symbol, "_dyld_process_info_for_each_aot_image") == 0 ||
               strcmp(symbol, "_dyld_process_info_get_aot_cache") == 0;
    case 'N':
        return strcmp(symbol, "NSAddImage") == 0 || strcmp(symbol, "NSAddLibrary") == 0 ||
               strcmp(symbol, "NSAddLibraryWithSearching") == 0 ||
               strcmp(symbol, "NSCreateObjectFileImageFromFile") == 0 ||
               strcmp(symbol, "NSCreateObjectFileImageFromMemory") == 0 ||
               strcmp(symbol, "NSDestroyObjectFileImage") == 0 ||
               strcmp(symbol, "NSIsSymbolDefinedInObjectFileImage") == 0 ||
               strcmp(symbol, "NSGetSectionDataInObjectFileImage") == 0 || strcmp(symbol, "NSNameOfModule") == 0 ||
               strcmp(symbol, "NSLibraryNameForModule") == 0 || strcmp(symbol, "NSLinkModule") == 0 ||
               strcmp(symbol, "NSUnLinkModule") == 0 || PT_HAS_PREFIX_LIT(symbol, "NSIsSymbolNameDefined") ||
               PT_HAS_PREFIX_LIT(symbol, "NSLookupAndBindSymbol") || strcmp(symbol, "NSLookupSymbolInModule") == 0 ||
               strcmp(symbol, "NSLookupSymbolInImage") == 0 || strcmp(symbol, "NSAddressOfSymbol") == 0 ||
               strcmp(symbol, "NSModuleForSymbol") == 0 || strcmp(symbol, "NSLinkEditError") == 0;
    case 'd':
        return strcmp(symbol, "dyld_shared_cache_for_each_subcache4Rosetta") == 0 ||
               strcmp(symbol, "dyld_shared_subcache_get_info4Rosetta") == 0;
    default:
        return false;
    }
}

__attribute__((visibility("hidden"))) bool pt_is_desktop_supplemental_gid_c(gid_t g) {
    switch (g) {
    case 12:  // everyone
    case 29:  // certusers
    case 33:  // _appstore
    case 61:  // localaccounts
    case 79:  // _appserverusr
    case 80:  // admin
    case 81:  // _appserveradm
    case 98:  // _lpadmin
    case 100: // _lpoperator
    case 101: // _developer
    case 204: // _developer
    case 250: // _analyticsusers
    case 395: // com.apple.access_ftp
    case 398: // com.apple.access_screensharing
    case 399: // com.apple.access_ssh
    case 400: // com.apple.access_remote_ae
    case 701: // com.apple.sharepoint.group
        return true;
    default:
        return (g >= 390U && g <= 410U);
    }
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_thread_name_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    if (strcmp(name, "com.apple.NSEventThread") == 0 || strncmp(name, "NIO-", 4) == 0 ||
        strcmp(name, "com.apple.uikit.axbridge") == 0 || strcasestr(name, "NSEventThread") != NULL ||
        strcasestr(name, "PlayTools") != NULL || strcasestr(name, "PlayCover") != NULL ||
        strcasestr(name, "MacOver") != NULL || strcasestr(name, "PlayChain") != NULL ||
        strcasestr(name, "PlaySettings") != NULL || strcasestr(name, "PlayShadow") != NULL ||
        strcasestr(name, "PTMediaVolume") != NULL || strcasestr(name, "CoverUse") != NULL ||
        strcasestr(name, "Lumine") != NULL) {
        return true;
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_env_key_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    if (strncmp(name, "XPC_", 4) == 0 || strncmp(name, "DYLD_", 5) == 0 || strncmp(name, "__XPC_DYLD_", 11) == 0 ||
        strncmp(name, "SIMULATOR_", 10) == 0 || strncmp(name, "METAL_", 6) == 0 || strncmp(name, "MTL_", 4) == 0 ||
        strncmp(name, "HOMEBREW_", 9) == 0 || strncmp(name, "PLAYSHADOW_", 11) == 0 ||
        strncmp(name, "LUMINE_", 7) == 0 || strncmp(name, "VPHONE_", 7) == 0 || strcasestr(name, "playcover") != NULL ||
        strcasestr(name, "macover") != NULL || strcasestr(name, "playtools") != NULL) {
        return true;
    }
    // Sorted strictly in ASCII byte order (strcmp).
    static const char *const kHiddenKeys[] = {
        "APP_SANDBOX_CONTAINER_ID",
        "Apple_PubSub_Socket_Render",
        "CFNETWORK_DIAGNOSTICS",
        "CLASSIC",
        "COMMAND_MODE",
        "DARWIN_USER_CACHE_DIR",
        "DARWIN_USER_DIR",
        "DARWIN_USER_TEMP_DIR",
        "DISABLE_PLAYSHADOW_BYPASS",
        "DISPLAY",
        "LOGNAME",
        "LaunchInstanceID",
        "MTLCaptureEnabled",
        "MallocErrorAbort",
        "MallocGuardEdges",
        "MallocLogFile",
        "MallocNanoZone",
        "MallocScribble",
        "MallocStackLogging",
        "MallocStackLoggingNoCompact",
        "NSUnbufferedIO",
        "NSZombieEnabled",
        "OBJC_DISABLE_INITIALIZE_FORK_SAFETY",
        "OBJC_HELP",
        "OBJC_PRINT_IMAGES",
        "OLDPWD",
        "OSSignpostLogging",
        "OS_ACTIVITY_DT_MODE",
        "OS_ACTIVITY_MODE",
        "SECURITYSESSIONID",
        "SHELL",
        "SHLVL",
        "SQLITE_ENABLE_THREAD_ASSERTIONS",
        "SQLITE_EXEMPT_PATH_FROM_VNODE_GUARDS",
        "SSH_AUTH_SOCK",
        "TERM",
        "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID",
        "USER",
        "USE_EXTRA_ANTIJB",
        "VPHONE_API_TOKEN",
        "_",
        "__CFBundleIdentifier",
        "__CF_USER_TEXT_ENCODING",
    };
    return pt_sorted_cstr_contains(kHiddenKeys, sizeof(kHiddenKeys) / sizeof(kHiddenKeys[0]), name);
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_bundle_id_rule_cstr(const char *bid, bool compat13_7) {
    if (bid == NULL || bid[0] == '\0') {
        return false;
    }
    if (strcasestr(bid, "PlayTools") != NULL || strcasestr(bid, "PlayCover") != NULL ||
        strcasestr(bid, "MacOver") != NULL || strcasestr(bid, "app.makedie") != NULL ||
        strcasestr(bid, "AKInterface") != NULL) {
        return true;
    }
    if (strncmp(bid, "com.apple.", 10) != 0) {
        return false;
    }
    // Both tables sorted strictly in ASCII byte order (strcmp).
    static const char *const kMacOSHiddenBundleIDs[] = {
        "com.apple.AE",
        "com.apple.AGL",
        "com.apple.AmbientDisplay",
        "com.apple.AppKit",
        "com.apple.AppleScriptObjC",
        "com.apple.AppleSystemInfo",
        "com.apple.ApplicationServices",
        "com.apple.Automator",
        "com.apple.BezelServices",
        "com.apple.Carbon",
        "com.apple.Cocoa",
        "com.apple.CoreDisplay",
        "com.apple.CoreMediaIO",
        "com.apple.CoreServices.CarbonCore",
        "com.apple.CoreWLAN",
        "com.apple.DFRFoundation",
        "com.apple.DesktopServicesPriv",
        "com.apple.DictionaryServices",
        "com.apple.DirectoryService",
        "com.apple.DiscRecording",
        "com.apple.DiskArbitration",
        "com.apple.DisplayServices",
        "com.apple.DriverKit",
        "com.apple.EndpointSecurity",
        "com.apple.FSEvents",
        "com.apple.FinderKit",
        "com.apple.FinderSync",
        "com.apple.HIToolbox",
        "com.apple.Hypervisor",
        "com.apple.IO80211",
        "com.apple.IOBluetooth",
        "com.apple.IOBluetoothUI",
        "com.apple.IOUSBHost",
        "com.apple.InputMethodKit",
        "com.apple.Kerberos",
        "com.apple.LDAP",
        "com.apple.LaunchServices",
        "com.apple.LoginUIKit",
        "com.apple.Metadata",
        "com.apple.NetAuth",
        "com.apple.NetFS",
        "com.apple.OSAKit",
        "com.apple.OSServices",
        "com.apple.OpenDirectory",
        "com.apple.PackageKit",
        "com.apple.ParavirtualizedGraphics",
        "com.apple.PreferencePanes",
        "com.apple.PreferencePanesSupport",
        "com.apple.Quartz",
        "com.apple.QuickLookUIFramework",
        "com.apple.ScreenSaver",
        "com.apple.ScriptingBridge",
        "com.apple.SearchKit",
        "com.apple.SecurityInterface",
        "com.apple.ServiceManagement",
        "com.apple.SharedFileList",
        "com.apple.SkyLight",
        "com.apple.SystemAdministration",
        "com.apple.UIKitMacHelper",
        "com.apple.ViewBridge",
        "com.apple.Virtualization",
        "com.apple.opencl",
        "com.apple.opengl",
        "com.apple.securityfoundation",
    };
    if (pt_sorted_cstr_contains(kMacOSHiddenBundleIDs, sizeof(kMacOSHiddenBundleIDs) / sizeof(kMacOSHiddenBundleIDs[0]),
                                bid)) {
        return true;
    }
    if (compat13_7) {
        static const char *const kPost137BundleIDs[] = {
            "com.apple.AccessorySetupKit",
            "com.apple.ActivityKit",
            "com.apple.AppClip",
            "com.apple.AppIntents",
            "com.apple.AppTrackingTransparency",
            "com.apple.BackgroundAssets",
            "com.apple.BrowserEngineKit",
            "com.apple.Charts",
            "com.apple.Cinematic",
            "com.apple.CoreTransferable",
            "com.apple.DeviceActivity",
            "com.apple.DeviceDiscoveryExtension",
            "com.apple.DockKit",
            "com.apple.ExtensionFoundation",
            "com.apple.ExtensionKit",
            "com.apple.FamilyControls",
            "com.apple.FinanceKit",
            "com.apple.GroupActivities",
            "com.apple.JournalingSuggestions",
            "com.apple.LiveCommunicationKit",
            "com.apple.LockedCameraCapture",
            "com.apple.MLCompute",
            "com.apple.ManagedSettings",
            "com.apple.MarketplaceKit",
            "com.apple.Matter",
            "com.apple.MusicKit",
            "com.apple.NearbyInteraction",
            "com.apple.OSLog",
            "com.apple.Observation",
            "com.apple.RoomPlan",
            "com.apple.ScreenTime",
            "com.apple.SensitiveContentAnalysis",
            "com.apple.SensorKit",
            "com.apple.ShazamKit",
            "com.apple.Spatial",
            "com.apple.SwiftData",
            "com.apple.Symbols",
            "com.apple.ThreadNetwork",
            "com.apple.TipKit",
            "com.apple.Translation",
            "com.apple.UniformTypeIdentifiers",
            "com.apple.WeatherKit",
            "com.apple.WidgetKit",
            "com.apple.WorkoutKit",
            "com.apple.WritingTools",
        };
        if (pt_sorted_cstr_contains(kPost137BundleIDs, sizeof(kPost137BundleIDs) / sizeof(kPost137BundleIDs[0]), bid)) {
            return true;
        }
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_macos_pref_key_cstr(const char *key) {
    if (key == NULL || key[0] == '\0') {
        return false;
    }
    if (strncmp(key, "NSWindow Frame", 14) == 0 || strncmp(key, "NSToolbar Configuration", 23) == 0 ||
        strncmp(key, "NSNav", 5) == 0 || strncmp(key, "NSStatusItem", 12) == 0 ||
        strncmp(key, "NSTableView", 11) == 0 || strncmp(key, "NSSplitView", 11) == 0 ||
        strncmp(key, "NSSpellChecker", 14) == 0 || strncmp(key, "NSGlass", 7) == 0 ||
        strncmp(key, "com.apple.trackpad.", 19) == 0 || strncmp(key, "com.apple.mouse.", 16) == 0 ||
        strncmp(key, "com.apple.springing.", 20) == 0 || strncmp(key, "com.apple.sound.beep.", 21) == 0 ||
        strncmp(key, "com.apple.finder.", 17) == 0 || strcasestr(key, "PlayCover") != NULL ||
        strcasestr(key, "PlayTools") != NULL || strcasestr(key, "MacOver") != NULL ||
        strcasestr(key, "AKInterface") != NULL) {
        return true;
    }
    static const char *const kHiddenPrefKeys[] = {
        "NSQuitAlwaysKeepsWindows",
        "AppleActionOnDoubleClick",
        "AppleMiniaturizeOnDoubleClick",
        "AppleShowScrollBars",
        "AppleScrollerPagingBehavior",
        "AppleMenuBarVisibleInFullscreen",
        "AppleEnableSwipeNavigateWithScrolls",
        "AppleEnableMouseSwipeNavigateWithScrolls",
        "ApplePressAndHoldEnabled",
        "AppleAntiAliasingThreshold",
        "AppleKeyboardUIMode",
        "AppleIconAppearanceTheme",
        "com.apple.swipescrolldirection",
        "com.apple.sound.uiaudio.enabled",
        "NSDocumentRevisionsDebugMode",
        "ApplePersistenceIgnoreState",
        "NSFullScreenMenuItemEverywhere",
        "NSPreferredWebServices",
        "WebKitDeveloperExtras",
        "NSUserKeyEquivalents",
        "NSTreatUnknownArgumentsAsOpen",
        "AppleLanguagesDidMigrate",
        "NSNavLastRootDirectory",
        "NSWindowTabbingMode",
        "NSInterfaceStyle",
        "WebAutomaticSpellingCorrectionEnabled",
    };
    for (size_t i = 0; i < sizeof(kHiddenPrefKeys) / sizeof(kHiddenPrefKeys[0]); i++) {
        if (strcmp(key, kHiddenPrefKeys[i]) == 0) {
            return true;
        }
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_macos_mach_service_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    if (strcmp(name, "com.apple.dock.server") == 0 || strncmp(name, "com.apple.dock.", 15) == 0 ||
        strncmp(name, "com.apple.windowserver.", 23) == 0 || strncmp(name, "com.apple.finder.", 17) == 0 ||
        strcmp(name, "com.apple.Finder") == 0 || strncmp(name, "com.apple.coreservices.launchservicesd", 38) == 0 ||
        strncmp(name, "com.apple.coreservices.appleevents", 34) == 0 ||
        strncmp(name, "com.apple.coreservices.quarantine-resolver", 42) == 0 ||
        strncmp(name, "com.apple.coreservices.sharedfilelistd", 38) == 0 ||
        strcmp(name, "com.apple.CoreServices.coreservicesd") == 0 || strncmp(name, "com.apple.loginwindow", 21) == 0 ||
        strncmp(name, "com.apple.systemuiserver", 24) == 0 || strcmp(name, "com.apple.pasteboard.1") == 0 ||
        strcmp(name, "com.apple.CoreDisplay.master") == 0 || strncmp(name, "com.apple.SkyLight.", 19) == 0 ||
        strncmp(name, "com.apple.ControlCenter", 23) == 0 || strncmp(name, "com.apple.tsm.uiserver", 22) == 0 ||
        strcmp(name, "com.apple.DesktopServicesHelper") == 0 || strncmp(name, "com.apple.endpointsecurity.", 27) == 0 ||
        strcmp(name, "com.apple.DiskArbitration.diskarbitrationd") == 0 || strcmp(name, "com.apple.FSEvents") == 0 ||
        strncmp(name, "com.apple.metadata.mds", 22) == 0 || strcmp(name, "com.apple.PowerManagement.control") == 0 ||
        strcmp(name, "com.apple.ocspd") == 0 || strncmp(name, "com.apple.cmio.", 15) == 0 ||
        strcmp(name, "com.apple.touchbarserver") == 0 || strcmp(name, "com.apple.SecurityServer") == 0) {
        return true;
    }
    if (strcasestr(name, "playcover") != NULL || strcasestr(name, "macover") != NULL ||
        strcasestr(name, "app.makedie") != NULL || strcasestr(name, "playtools") != NULL ||
        strcasestr(name, "akinterface") != NULL) {
        return true;
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_xattr_name_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    if (strncmp(name, "com.apple.metadata:", 19) == 0) {
        return true;
    }
    return (strcmp(name, "com.apple.quarantine") == 0 || strcmp(name, "com.apple.provenance") == 0 ||
            strcmp(name, "com.apple.macl") == 0 || strcmp(name, "com.apple.FinderInfo") == 0 ||
            strcmp(name, "com.apple.ResourceFork") == 0 || strcmp(name, "com.apple.TextEncoding") == 0 ||
            strcmp(name, "com.apple.lastuseddate#PS") == 0 || strcmp(name, "com.apple.LaunchServices.OpenWith") == 0 ||
            strcmp(name, "com.apple.rootless") == 0);
}

__attribute__((visibility("hidden"))) ssize_t pt_filter_xattr_list_buffer(char *buf, ssize_t raw_len) {
    if (buf == NULL || raw_len <= 0) {
        return raw_len;
    }
    char *read_ptr = buf;
    char *write_ptr = buf;
    char *end = buf + raw_len;
    while (read_ptr < end) {
        size_t len = strnlen(read_ptr, (size_t)(end - read_ptr));
        if (len == (size_t)(end - read_ptr)) {
            size_t rem = (size_t)(end - read_ptr);
            if (write_ptr != read_ptr) {
                memmove(write_ptr, read_ptr, rem);
            }
            write_ptr += rem;
            break;
        }
        size_t entry_sz = len + 1U;
        if (!pt_is_hidden_xattr_name_cstr(read_ptr)) {
            if (write_ptr != read_ptr) {
                memmove(write_ptr, read_ptr, entry_sz);
            }
            write_ptr += entry_sz;
        }
        read_ptr += entry_sz;
    }
    return (ssize_t)(write_ptr - buf);
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_network_ifname_prefix_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    return (strncmp(name, "vmenet", 6) == 0 || strncmp(name, "vmnet", 5) == 0 || strncmp(name, "bridge", 6) == 0 ||
            strncmp(name, "anpi", 4) == 0 || strncmp(name, "feth", 4) == 0 || strncmp(name, "XHC", 3) == 0 ||
            strncmp(name, "gif", 3) == 0 || strncmp(name, "stf", 3) == 0 || strncmp(name, "pktap", 5) == 0 ||
            strncmp(name, "iptap", 5) == 0 || strncmp(name, "vlan", 4) == 0 || strncmp(name, "bond", 4) == 0 ||
            strncmp(name, "fw", 2) == 0 || strncmp(name, "usb", 3) == 0);
}

__attribute__((visibility("hidden"))) bool pt_is_secondary_en_ifname_cstr(const char *name) {
    if (name == NULL) {
        return false;
    }
    if (name[0] == 'e' && name[1] == 'n' && name[2] >= '1' && name[2] <= '9') {
        return (name[3] == '\0' || (name[3] >= '0' && name[3] <= '9' && name[4] == '\0'));
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_desktop_font_name_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    while (*name != '\0' && isspace((unsigned char)*name)) {
        name++;
    }
    if (*name == '\0') {
        return false;
    }
    unsigned char raw0 = (unsigned char)name[0];
    int c0 = (raw0 >= 'A' && raw0 <= 'Z') ? (int)(raw0 - 'A' + 'a') : (int)raw0;
    if (c0 < 'a' || c0 > 'z') {
        return false;
    }
    typedef struct {
        const char *prefix;
        uint8_t len;
    } pt_font_prefix_t;
#define PT_FONT_LIT(lit)                                                                                               \
    {                                                                                                                  \
        (lit), (uint8_t)(sizeof(lit) - 1U)                                                                             \
    }
    // Grouped and sorted by first letter (a..z) with precomputed length.
    static const pt_font_prefix_t kHiddenFontPrefixes[] = {
        /* 0..8: 'a' */
        PT_FONT_LIT("andale mono"),
        PT_FONT_LIT("andalemono"),
        PT_FONT_LIT("apple braille"),
        PT_FONT_LIT("apple chancery"),
        PT_FONT_LIT("applebraille"),
        PT_FONT_LIT("applechancery"),
        PT_FONT_LIT("applegothic"),
        PT_FONT_LIT("applemyungjo"),
        PT_FONT_LIT("ayuthaya"),
        /* 9..16: 'b' */
        PT_FONT_LIT("baghdad"),
        PT_FONT_LIT("baoli"),
        PT_FONT_LIT("biaukai"),
        PT_FONT_LIT("big caslon"),
        PT_FONT_LIT("bigcaslon"),
        PT_FONT_LIT("brush script mt"),
        PT_FONT_LIT("brushscriptmt"),
        /* 16..20: 'c' */
        PT_FONT_LIT("comic sans ms"),
        PT_FONT_LIT("comicsansms"),
        PT_FONT_LIT("corsiva hebrew"),
        PT_FONT_LIT("corsivahebrew"),
        /* 20..22: 'd' */
        PT_FONT_LIT("decotype naskh"),
        PT_FONT_LIT("decotypenaskh"),
        /* 22..27: 'g' */
        PT_FONT_LIT("gb18030 bitmap"),
        PT_FONT_LIT("geneva"),
        PT_FONT_LIT("gungseo"),
        PT_FONT_LIT("gurmukhi mt"),
        PT_FONT_LIT("gurmukhimt"),
        /* 27..31: 'h' */
        PT_FONT_LIT("hannotate"),
        PT_FONT_LIT("hanzipen"),
        PT_FONT_LIT("headlinea"),
        PT_FONT_LIT("herculanum"),
        /* 31..33: 'i' */
        PT_FONT_LIT("impact"),
        PT_FONT_LIT("inaimathi"),
        /* 33..36: 'k' */
        PT_FONT_LIT("klee"),
        PT_FONT_LIT("krungthep"),
        PT_FONT_LIT("kufistandardgk"),
        /* 36..43: 'l' */
        PT_FONT_LIT("lantinghei"),
        PT_FONT_LIT("libian"),
        PT_FONT_LIT("lihei pro"),
        PT_FONT_LIT("lisong pro"),
        PT_FONT_LIT("lucida grande"),
        PT_FONT_LIT("lucidagrande"),
        PT_FONT_LIT("luminari"),
        /* 43..48: 'm' */
        PT_FONT_LIT("microsoft sans serif"),
        PT_FONT_LIT("microsoftsansserif"),
        PT_FONT_LIT("monaco"),
        PT_FONT_LIT("mshtakan"),
        PT_FONT_LIT("muna"),
        /* 48..50: 'n' */
        PT_FONT_LIT("new peninim mt"),
        PT_FONT_LIT("newpeninimmt"),
        /* 50..51: 'o' */
        PT_FONT_LIT("osaka"),
        /* 51..61: 'p' */
        PT_FONT_LIT("pcmyungjo"),
        PT_FONT_LIT("pilgi"),
        PT_FONT_LIT("plantagenet cherokee"),
        PT_FONT_LIT("plantagenetcherokee"),
        PT_FONT_LIT("pt mono"),
        PT_FONT_LIT("pt sans"),
        PT_FONT_LIT("pt serif"),
        PT_FONT_LIT("ptmono"),
        PT_FONT_LIT("ptsans"),
        PT_FONT_LIT("ptserif"),
        /* 61..62: 'r' */
        PT_FONT_LIT("raanana"),
        /* 62..67: 's' */
        PT_FONT_LIT("sathu"),
        PT_FONT_LIT("sf mono"),
        PT_FONT_LIT("sfmono"),
        PT_FONT_LIT("silom"),
        PT_FONT_LIT("skia"),
        /* 67..71: 't' */
        PT_FONT_LIT("tahoma"),
        PT_FONT_LIT("toppan bunkyu"),
        PT_FONT_LIT("trattatello"),
        PT_FONT_LIT("tsukushi"),
        /* 71..75: 'w' */
        PT_FONT_LIT("wawati"),
        PT_FONT_LIT("webdings"),
        PT_FONT_LIT("weibei"),
        PT_FONT_LIT("wingdings"),
        /* 75..76: 'x', 76..80: 'y' */
        PT_FONT_LIT("xingkai"),
        PT_FONT_LIT("yuanti"),
        PT_FONT_LIT("yugothic"),
        PT_FONT_LIT("yumincho"),
        PT_FONT_LIT("yuppy"),
    };
#undef PT_FONT_LIT
    static const struct {
        uint8_t start;
        uint8_t end;
    } kFontBuckets[26] = {
        [0] = {0U, 9U},    // 'a'
        [1] = {9U, 16U},   // 'b'
        [2] = {16U, 20U},  // 'c'
        [3] = {20U, 22U},  // 'd'
        [6] = {22U, 27U},  // 'g'
        [7] = {27U, 31U},  // 'h'
        [8] = {31U, 33U},  // 'i'
        [10] = {33U, 36U}, // 'k'
        [11] = {36U, 43U}, // 'l'
        [12] = {43U, 48U}, // 'm'
        [13] = {48U, 50U}, // 'n'
        [14] = {50U, 51U}, // 'o'
        [15] = {51U, 61U}, // 'p'
        [17] = {61U, 62U}, // 'r'
        [18] = {62U, 67U}, // 's'
        [19] = {67U, 71U}, // 't'
        [22] = {71U, 75U}, // 'w'
        [23] = {75U, 76U}, // 'x'
        [24] = {76U, 80U}, // 'y'
    };
    if (c0 == 'c' && (strcasecmp(name, "chalkboard") == 0 || strncasecmp(name, "chalkboard-", 11) == 0)) {
        return true;
    }
    uint8_t s = kFontBuckets[c0 - 'a'].start;
    uint8_t e = kFontBuckets[c0 - 'a'].end;
    for (uint8_t i = s; i < e; i++) {
        if (strncasecmp(name, kHiddenFontPrefixes[i].prefix, kHiddenFontPrefixes[i].len) == 0) {
            return true;
        }
    }
    return false;
}

static const char *pt_font_basename(const char *filename) {
    if (filename == NULL || filename[0] == '\0') {
        return NULL;
    }
    const char *slash = strrchr(filename, '/');
    const char *base = (slash != NULL) ? (slash + 1) : filename;
    return (base[0] != '\0') ? base : NULL;
}

static bool pt_cstr_in_sorted_case_list(const char *needle, const char *const *items, size_t count) {
    size_t lo = 0U;
    size_t hi = count;
    while (lo < hi) {
        size_t mid = lo + ((hi - lo) >> 1U);
        int cmp = strcasecmp(needle, items[mid]);
        if (cmp == 0) {
            return true;
        }
        if (cmp < 0) {
            hi = mid;
        } else {
            lo = mid + 1U;
        }
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_ios_present_supplemental_font_filename_cstr(const char *filename) {
    const char *base = pt_font_basename(filename);
    if (base == NULL) {
        return false;
    }
    // Lexicographically sorted ASCII case-insensitive list of iOS-present /System/Library/Fonts/Supplemental/ files.
    static const char *const kAllowed[] = {
        "Academy Engraved LET Fonts.ttf",
        "Al Nile.ttc",
        "AmericanTypewriter.ttc",
        "Arial Bold Italic.ttf",
        "Arial Bold.ttf",
        "Arial Italic.ttf",
        "Arial Rounded Bold.ttf",
        "Arial.ttf",
        "Baskerville.ttc",
        "Bodoni 72 OS.ttc",
        "Bodoni 72 Smallcaps Book.ttf",
        "Bodoni 72.ttc",
        "Bodoni Ornaments.ttf",
        "Bradley Hand Bold.ttf",
        "ChalkboardSE.ttc",
        "Chalkduster.ttf",
        "Charter.ttc",
        "Cochin.ttc",
        "Copperplate.ttc",
        "Courier New Bold Italic.ttf",
        "Courier New Bold.ttf",
        "Courier New Italic.ttf",
        "Courier New.ttf",
        "Damascus.ttc",
        "Devanagari Sangam MN.ttc",
        "Didot.ttc",
        "DIN Alternate Bold.ttf",
        "DIN Condensed Bold.ttf",
        "EuphemiaCAS.ttc",
        "Farah.ttc",
        "Futura.ttc",
        "Galvji.ttc",
        "Georgia Bold Italic.ttf",
        "Georgia Bold.ttf",
        "Georgia Italic.ttf",
        "Georgia.ttf",
        "GillSans.ttc",
        "Gujarati Sangam MN.ttc",
        "Gurmukhi.ttf",
        "Hoefler Text.ttc",
        "Iowan Old Style.ttc",
        "Kailasa.ttc",
        "Kannada Sangam MN.ttc",
        "KefaIII.ttf",
        "Khmer Sangam MN.ttc",
        "Lao Sangam MN.ttc",
        "Malayalam Sangam MN.ttc",
        "Mishafi.ttf",
        "Myanmar Sangam MN.ttc",
        "Oriya Sangam MN.ttc",
        "Papyrus.ttc",
        "PartyLET-plain.ttf",
        "Rockwell.ttc",
        "Savoye LET.ttc",
        "Sinhala Sangam MN.ttc",
        "SnellRoundhand.ttc",
        "Tamil Sangam MN.ttc",
        "Telugu Sangam MN.ttc",
        "Thonburi.ttc",
        "Times New Roman Bold Italic.ttf",
        "Times New Roman Bold.ttf",
        "Times New Roman Italic.ttf",
        "Times New Roman.ttf",
        "Trebuchet MS Bold Italic.ttf",
        "Trebuchet MS Bold.ttf",
        "Trebuchet MS Italic.ttf",
        "Trebuchet MS.ttf",
        "Verdana Bold Italic.ttf",
        "Verdana Bold.ttf",
        "Verdana Italic.ttf",
        "Verdana.ttf",
        "Zapfino.ttf",
    };
    return pt_cstr_in_sorted_case_list(base, kAllowed, sizeof(kAllowed) / sizeof(kAllowed[0]));
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_macos_system_font_filename_cstr(const char *filename) {
    const char *base = pt_font_basename(filename);
    if (base == NULL) {
        return false;
    }
    if (strncasecmp(base, "Apple Braille", 13) == 0) {
        size_t len = strlen(base);
        return (len >= 4U && strcasecmp(base + len - 4U, ".ttf") == 0);
    }
    static const char *const kHiddenSystem[] = {
        "AquaKana.ttc",      "Geneva.ttf",         "HelveLTMM", "LucidaGrande.ttc", "Monaco.ttf",
        "STHeiti Light.ttc", "STHeiti Medium.ttc", "Times.ttc", "TimesLTMM",
    };
    return pt_cstr_in_sorted_case_list(base, kHiddenSystem, sizeof(kHiddenSystem) / sizeof(kHiddenSystem[0]));
}

static bool pt_fnv1a_hash_set_contains(const char *s, const uint64_t *hashes, size_t count) {
    if (s == NULL || s[0] == '\0' || hashes == NULL || count == 0U) {
        return false;
    }
    uint64_t h = UINT64_C(0xcbf29ce484222325);
    for (const unsigned char *p = (const unsigned char *)s; *p != 0U; p++) {
        h ^= (uint64_t)*p;
        h *= UINT64_C(0x100000001b3);
    }
    size_t lo = 0U;
    size_t hi = count;
    while (lo < hi) {
        size_t mid = lo + ((hi - lo) >> 1U);
        uint64_t v = hashes[mid];
        if (v == h) {
            return true;
        }
        if (v < h) {
            lo = mid + 1U;
        } else {
            hi = mid;
        }
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_post13_7_sf_symbol_name_cstr(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return false;
    }
    if (pt_sf13_allowlist_contains(s)) {
        return false;
    }
    static const char *const kLocaleSuffixes[] = {".rtl", ".ar"};
    size_t len = strlen(s);
    if (len < 128U) {
        char base[128];
        memcpy(base, s, len + 1U);
        for (size_t i = 0; i < sizeof(kLocaleSuffixes) / sizeof(kLocaleSuffixes[0]); i++) {
            size_t slen = strlen(kLocaleSuffixes[i]);
            if (len > slen && strcmp(base + len - slen, kLocaleSuffixes[i]) == 0) {
                base[len - slen] = '\0';
                if (pt_sf13_allowlist_contains(base)) {
                    return false;
                }
                break;
            }
        }
    }
    return true;
}

__attribute__((visibility("hidden"))) bool pt_is_post18_3_sf_symbol_name_cstr(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return false;
    }
    const size_t count = sizeof(kPTSFSymbolsPost18_3DenylistHashes) / sizeof(kPTSFSymbolsPost18_3DenylistHashes[0]);
    if (pt_fnv1a_hash_set_contains(s, kPTSFSymbolsPost18_3DenylistHashes, count)) {
        return true;
    }
    static const char *const kLocaleSuffixes[] = {".rtl", ".ar", ".he", ".hi", ".ja", ".ko", ".th", ".zh"};
    size_t len = strlen(s);
    if (len < 128U) {
        char base[128];
        memcpy(base, s, len + 1U);
        for (size_t i = 0; i < sizeof(kLocaleSuffixes) / sizeof(kLocaleSuffixes[0]); i++) {
            size_t slen = strlen(kLocaleSuffixes[i]);
            if (len > slen && strcmp(base + len - slen, kLocaleSuffixes[i]) == 0) {
                base[len - slen] = '\0';
                if (pt_fnv1a_hash_set_contains(base, kPTSFSymbolsPost18_3DenylistHashes, count)) {
                    return true;
                }
                break;
            }
        }
    }
    return false;
}

static bool pt_is_swift_type_delimiter(unsigned char ch) {
    switch (ch) {
    case '<':
    case '>':
    case ',':
    case '(':
    case ')':
    case '[':
    case ']':
    case ':':
    case '?':
    case '!':
    case '&':
    case ' ':
        return true;
    default:
        return false;
    }
}

#define PT_MEMCMP_LIT(p, rem, lit) ((rem) >= (sizeof(lit) - 1U) && memcmp((p), (lit), sizeof(lit) - 1U) == 0)

static bool pt_match_qualified_type_lit(const char *buf, size_t scan_len, size_t pos, const char *lit, size_t lit_len) {
    if (scan_len - pos < lit_len || memcmp(buf + pos, lit, lit_len) != 0) {
        return false;
    }
    size_t end = pos + lit_len;
    return (end == scan_len || pt_is_swift_type_delimiter((unsigned char)buf[end]) || buf[end] == '.');
}

#define PT_QTYPE_LIT(buf, scan_len, pos, lit)                                                                          \
    pt_match_qualified_type_lit((buf), (scan_len), (pos), (lit), sizeof(lit) - 1U)

__attribute__((visibility("hidden"))) bool
pt_is_hidden_swift_mangled_type_name_cstr(const char *typeNameStart, size_t typeNameLength, bool compat13_7) {
    if (typeNameStart == NULL || typeNameLength == 0) {
        return false;
    }
    size_t scan_len = (typeNameLength > 4096U) ? 4096U : typeNameLength;
    if (compat13_7 && scan_len >= 3U && memcmp(typeNameStart, "ScT", 3U) == 0) {
        return true;
    }

    for (size_t i = 0U; i < scan_len; i++) {
        unsigned char ch = (unsigned char)typeNameStart[i];
        size_t rem = scan_len - i;

        // Branch A: length-prefixed mangled module/type tokens (e.g. 9PlayTools, 7SwiftUI10LazyVStack)
        if (ch >= '1' && ch <= '9' && (i == 0U || !isdigit((unsigned char)typeNameStart[i - 1U]))) {
            unsigned int len_val = (unsigned int)(ch - '0');
            size_t adv = 1U;
            if (rem >= 2U && typeNameStart[i + 1U] >= '0' && typeNameStart[i + 1U] <= '9') {
                len_val = len_val * 10U + (unsigned int)(typeNameStart[i + 1U] - '0');
                adv = 2U;
            }
            const char *p = typeNameStart + i + adv;
            size_t rrem = rem - adv;
            if (adv == 1U) {
                switch (len_val) {
                case 5U:
                    if (PT_MEMCMP_LIT(p, rrem, "Cocoa") || (compat13_7 && PT_MEMCMP_LIT(p, rrem, "OSLog6Logger"))) {
                        return true;
                    }
                    break;
                case 6U:
                    if (PT_MEMCMP_LIT(p, rrem, "AppKit") || PT_MEMCMP_LIT(p, rrem, "Carbon")) {
                        return true;
                    }
                    break;
                case 7U:
                    if (compat13_7 && PT_MEMCMP_LIT(p, rrem, "SwiftUI")) {
                        const char *s = p + 7U;
                        size_t srem = rrem - 7U;
                        if (PT_MEMCMP_LIT(s, srem, "10LazyVStack") || PT_MEMCMP_LIT(s, srem, "12ProgressView") ||
                            PT_MEMCMP_LIT(s, srem, "10LazyHStack") || PT_MEMCMP_LIT(s, srem, "9LazyVGrid") ||
                            PT_MEMCMP_LIT(s, srem, "9LazyHGrid") || PT_MEMCMP_LIT(s, srem, "10TextEditor") ||
                            PT_MEMCMP_LIT(s, srem, "11ColorPicker") || PT_MEMCMP_LIT(s, srem, "10AsyncImage") ||
                            PT_MEMCMP_LIT(s, srem, "15NavigationStack") ||
                            PT_MEMCMP_LIT(s, srem, "19NavigationSplitViewV") || PT_MEMCMP_LIT(s, srem, "4GridV") ||
                            PT_MEMCMP_LIT(s, srem, "7GridRowV") || PT_MEMCMP_LIT(s, srem, "10AppStorage") ||
                            PT_MEMCMP_LIT(s, srem, "11StateObject") || PT_MEMCMP_LIT(s, srem, "12SceneStorage") ||
                            PT_MEMCMP_LIT(s, srem, "12ScaledMetric") || PT_MEMCMP_LIT(s, srem, "3AppP") ||
                            PT_MEMCMP_LIT(s, srem, "5SceneP") || PT_MEMCMP_LIT(s, srem, "11WindowGroupV") ||
                            PT_MEMCMP_LIT(s, srem, "6CanvasV") || PT_MEMCMP_LIT(s, srem, "12TimelineViewV") ||
                            PT_MEMCMP_LIT(s, srem, "5LabelV") || PT_MEMCMP_LIT(s, srem, "4LinkV")) {
                            return true;
                        }
                    }
                    break;
                case 8U:
                    if (PT_MEMCMP_LIT(p, rrem, "AKPlugin") || PT_MEMCMP_LIT(p, rrem, "SkyLight") ||
                        (compat13_7 && (PT_MEMCMP_LIT(p, rrem, "StoreKit7Product") ||
                                        PT_MEMCMP_LIT(p, rrem, "StoreKit11Transaction")))) {
                        return true;
                    }
                    break;
                case 9U:
                    if (PT_MEMCMP_LIT(p, rrem, "PlayTools") || PT_MEMCMP_LIT(p, rrem, "PlayCover") ||
                        PT_MEMCMP_LIT(p, rrem, "HIToolbox")) {
                        return true;
                    }
                    break;
                default:
                    break;
                }
            } else {
                switch (len_val) {
                case 10U:
                    if (PT_MEMCMP_LIT(p, rrem, "ViewBridge") ||
                        (compat13_7 && (PT_MEMCMP_LIT(p, rrem, "Foundation16AttributedString") ||
                                        PT_MEMCMP_LIT(p, rrem, "Foundation11FormatStyle") ||
                                        PT_MEMCMP_LIT(p, rrem, "Foundation10Morphology")))) {
                        return true;
                    }
                    break;
                case 11U:
                    if (PT_MEMCMP_LIT(p, rrem, "AKInterface") ||
                        (compat13_7 && PT_MEMCMP_LIT(p, rrem, "Observation"))) {
                        return true;
                    }
                    break;
                case 12U:
                    if (compat13_7 && PT_MEMCMP_LIT(p, rrem, "_Concurrency")) {
                        return true;
                    }
                    break;
                case 14U:
                    if (PT_MEMCMP_LIT(p, rrem, "UIKitMacHelper")) {
                        return true;
                    }
                    break;
                case 16U:
                    if (PT_MEMCMP_LIT(p, rrem, "ScreenCaptureKit")) {
                        return true;
                    }
                    break;
                case 17U:
                    if (compat13_7 && PT_MEMCMP_LIT(p, rrem, "_StringProcessing")) {
                        return true;
                    }
                    break;
                case 22U:
                    if (compat13_7 && PT_MEMCMP_LIT(p, rrem, "UniformTypeIdentifiers6UTType")) {
                        return true;
                    }
                    break;
                default:
                    break;
                }
            }
            continue;
        }

        // Branch B: compat13 stdlib tokens (substring anywhere)
        if (compat13_7 && ch == 's' && rem >= 11U) {
            if (PT_MEMCMP_LIT(typeNameStart + i, rem, "s8DurationV") ||
                PT_MEMCMP_LIT(typeNameStart + i, rem, "s8SendableP") ||
                PT_MEMCMP_LIT(typeNameStart + i, rem, "s15ContinuousClockV") ||
                PT_MEMCMP_LIT(typeNameStart + i, rem, "s15SuspendingClockV")) {
                return true;
            }
        }

        // Branch C: qualified dotted modules & compat13 qualified types (at start or after delimiter)
        if (i == 0U || pt_is_swift_type_delimiter((unsigned char)typeNameStart[i - 1U])) {
            const char *cur = typeNameStart + i;
            switch (ch) {
            case 'P':
                if (PT_MEMCMP_LIT(cur, rem, "PlayTools.") || PT_MEMCMP_LIT(cur, rem, "PlayCover.")) {
                    return true;
                }
                break;
            case 'A':
                if (PT_MEMCMP_LIT(cur, rem, "AKInterface.") || PT_MEMCMP_LIT(cur, rem, "AppKit.")) {
                    return true;
                }
                break;
            case 'U':
                if (PT_MEMCMP_LIT(cur, rem, "UIKitMacHelper.")) {
                    return true;
                }
                break;
            case 'V':
                if (PT_MEMCMP_LIT(cur, rem, "ViewBridge.")) {
                    return true;
                }
                break;
            case 'S':
                if (PT_MEMCMP_LIT(cur, rem, "SkyLight.") || PT_MEMCMP_LIT(cur, rem, "ScreenCaptureKit.")) {
                    return true;
                }
                if (compat13_7 && (PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.LazyVStack") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.ProgressView") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.App") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.WindowGroup") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.Canvas") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.TimelineView") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.Label") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.Link") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.GridRow") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "SwiftUI.NavigationSplitView") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "StoreKit.Product") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "StoreKit.Transaction") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Swift.Duration") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Swift.ContinuousClock") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Swift.SuspendingClock") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Swift.Sendable"))) {
                    return true;
                }
                break;
            case 'C':
                if (PT_MEMCMP_LIT(cur, rem, "Carbon.") || PT_MEMCMP_LIT(cur, rem, "Cocoa.")) {
                    return true;
                }
                break;
            case 'H':
                if (PT_MEMCMP_LIT(cur, rem, "HIToolbox.")) {
                    return true;
                }
                break;
            case 'I':
                if (PT_MEMCMP_LIT(cur, rem, "IOBluetooth.")) {
                    return true;
                }
                break;
            case 'F':
                if (compat13_7 && (PT_QTYPE_LIT(typeNameStart, scan_len, i, "Foundation.AttributedString") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Foundation.FormatStyle") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "Foundation.Morphology"))) {
                    return true;
                }
                break;
            case '_':
                if (compat13_7 && (PT_QTYPE_LIT(typeNameStart, scan_len, i, "_StringProcessing.Regex") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "_Concurrency.Task"))) {
                    return true;
                }
                break;
            case 'O':
                if (compat13_7 && (PT_QTYPE_LIT(typeNameStart, scan_len, i, "Observation.Observable") ||
                                   PT_QTYPE_LIT(typeNameStart, scan_len, i, "OSLog.Logger"))) {
                    return true;
                }
                break;
            default:
                break;
            }
        }
    }
    return false;
}

static bool pt_tok_equals_or_dotted(const char *tok, size_t len, const char *qtype, size_t qlen) {
    return len >= qlen && memcmp(tok, qtype, qlen) == 0 && (len == qlen || tok[qlen] == '.');
}

#define PT_TOK_QTYPE_LIT(tok, len, lit) pt_tok_equals_or_dotted((tok), (len), (lit), sizeof(lit) - 1U)

__attribute__((visibility("hidden"))) bool pt_is_hidden_swift_qualified_token_cstr(const char *tok, size_t len,
                                                                                   bool compat13_7) {
    if (tok == NULL || len == 0) {
        return false;
    }
    switch (tok[0]) {
    case 'P':
        return PT_MEMCMP_LIT(tok, len, "PlayTools.") || PT_MEMCMP_LIT(tok, len, "PlayCover.");
    case 'A':
        return PT_MEMCMP_LIT(tok, len, "AKInterface.") || PT_MEMCMP_LIT(tok, len, "AppKit.");
    case 'U':
        return PT_MEMCMP_LIT(tok, len, "UIKitMacHelper.") ||
               (compat13_7 && PT_MEMCMP_LIT(tok, len, "UniformTypeIdentifiers."));
    case 'V':
        return PT_MEMCMP_LIT(tok, len, "ViewBridge.");
    case 'S':
        if (PT_MEMCMP_LIT(tok, len, "SkyLight.") || PT_MEMCMP_LIT(tok, len, "ScreenCaptureKit.")) {
            return true;
        }
        if (compat13_7) {
            return PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.LazyVStack") ||
                   PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.ProgressView") || PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.App") ||
                   PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.WindowGroup") || PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.Canvas") ||
                   PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.TimelineView") || PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.Label") ||
                   PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.Link") || PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.GridRow") ||
                   PT_TOK_QTYPE_LIT(tok, len, "SwiftUI.NavigationSplitView") ||
                   PT_TOK_QTYPE_LIT(tok, len, "StoreKit.Product") ||
                   PT_TOK_QTYPE_LIT(tok, len, "StoreKit.Transaction") || PT_TOK_QTYPE_LIT(tok, len, "Swift.Duration") ||
                   PT_TOK_QTYPE_LIT(tok, len, "Swift.ContinuousClock") ||
                   PT_TOK_QTYPE_LIT(tok, len, "Swift.SuspendingClock") || PT_TOK_QTYPE_LIT(tok, len, "Swift.Sendable");
        }
        return false;
    case 'C':
        return PT_MEMCMP_LIT(tok, len, "Carbon.") || PT_MEMCMP_LIT(tok, len, "Cocoa.");
    case 'H':
        return PT_MEMCMP_LIT(tok, len, "HIToolbox.");
    case 'I':
        return PT_MEMCMP_LIT(tok, len, "IOBluetooth.");
    case 'F':
        if (compat13_7) {
            return PT_TOK_QTYPE_LIT(tok, len, "Foundation.AttributedString") ||
                   PT_TOK_QTYPE_LIT(tok, len, "Foundation.FormatStyle") ||
                   PT_TOK_QTYPE_LIT(tok, len, "Foundation.Morphology");
        }
        return false;
    case '_':
        if (compat13_7) {
            return PT_MEMCMP_LIT(tok, len, "_Concurrency.") || PT_MEMCMP_LIT(tok, len, "_StringProcessing.") ||
                   PT_TOK_QTYPE_LIT(tok, len, "_StringProcessing.Regex") ||
                   PT_TOK_QTYPE_LIT(tok, len, "_Concurrency.Task");
        }
        return false;
    case 'O':
        if (compat13_7) {
            return PT_MEMCMP_LIT(tok, len, "Observation.") || PT_TOK_QTYPE_LIT(tok, len, "Observation.Observable") ||
                   PT_TOK_QTYPE_LIT(tok, len, "OSLog.Logger");
        }
        return false;
    default:
        return false;
    }
}

#undef PT_QTYPE_LIT
#undef PT_TOK_QTYPE_LIT
#undef PT_MEMCMP_LIT

__attribute__((visibility("hidden"))) bool pt_is_carboncore_framework_path_cstr(const char *path) {
    if (path == NULL || path[0] == '\0' || strstr(path, "..") != NULL) {
        return false;
    }
    static const char kCoreServicesPrefix[] = "/System/Library/Frameworks/CoreServices.framework/";
    const size_t prefix_len = sizeof(kCoreServicesPrefix) - 1U;
    if (strncmp(path, kCoreServicesPrefix, prefix_len) != 0) {
        return false;
    }
    const char *hit = strstr(path + prefix_len, "CarbonCore.framework/");
    return (hit != NULL && (hit == path + prefix_len || hit[-1] == '/'));
}

__attribute__((visibility("hidden"))) bool pt_is_cf_internal_carboncore_bridge_caller_cstr(const char *caller_fname,
                                                                                           const char *caller_sname) {
    if (caller_fname == NULL || caller_fname[0] == '\0' || strstr(caller_fname, "..") != NULL) {
        return false;
    }
    static const char kCFPrefix[] = "/System/Library/Frameworks/CoreFoundation.framework/";
    if (strncmp(caller_fname, kCFPrefix, sizeof(kCFPrefix) - 1U) != 0) {
        return false;
    }
    if (caller_sname != NULL && strstr(caller_sname, "CFBundle") != NULL) {
        return false;
    }
    return true;
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_sysctl_name_cstr(const char *name, bool compat13_7,
                                                                         uint32_t e_cores) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    switch (name[0]) {
    case 's':
        if (PT_HAS_PREFIX_LIT(name, "sysctl.proc_")) {
            const char *sub = name + 12;
            return strcmp(sub, "translated") == 0 || strcmp(sub, "native") == 0 || strcmp(sub, "cputype") == 0;
        }
        if (PT_HAS_PREFIX_LIT(name, "security.mac.")) {
            const char *sub = name + 13;
            return strncmp(sub, "sandbox.", 8) == 0 || strncmp(sub, "asp.", 4) == 0 ||
                   strncmp(sub, "endpointsecurity.", 17) == 0 || strncmp(sub, "qtn.", 4) == 0 ||
                   (strncmp(sub, "amfi.", 5) == 0 && strcmp(sub + 5, "developer_mode_status") != 0);
        }
        return false;
    case 'k': {
        if (!PT_HAS_PREFIX_LIT(name, "kern.")) {
            return false;
        }
        const char *sub = name + 5;
        return strcmp(sub, "iossupportversion") == 0 || strncmp(sub, "hibernate", 9) == 0 ||
               strncmp(sub, "hv.", 3) == 0 || strncmp(sub, "dtrace.", 7) == 0 || strcmp(sub, "singleuser") == 0 ||
               strcmp(sub, "safeboot") == 0 || strcmp(sub, "willshutdown") == 0 || strcmp(sub, "waketime") == 0 ||
               strcmp(sub, "sleeptime") == 0 || strcmp(sub, "darkboot") == 0 || strcmp(sub, "minimalboot") == 0 ||
               strcmp(sub, "aotmode") == 0 || strcmp(sub, "aotmodebits") == 0 || strcmp(sub, "lowpowerwake") == 0 ||
               strcmp(sub, "bootsignature") == 0 || strcmp(sub, "system_version_compat") == 0 ||
               strcmp(sub, "osproductversioncompat") == 0 || strcmp(sub, "drivercorefile") == 0 ||
               strcmp(sub, "kdp_corefile") == 0;
    }
    case 'h': {
        if (!PT_HAS_PREFIX_LIT(name, "hw.")) {
            return false;
        }
        const char *sub = name + 3;
        if (strcmp(sub, "use_kernelmanagerd") == 0 || strcmp(sub, "features.allows_security_research") == 0 ||
            strcmp(sub, "ephemeral_storage") == 0 || strcmp(sub, "use_recovery_securityd") == 0) {
            return true;
        }
        if ((e_cores == 0U || compat13_7) && strncmp(sub, "perflevel1.", 11) == 0) {
            return true;
        }
        if (compat13_7) {
            return strncmp(sub, "optional.arm.", 13) == 0 || strcmp(sub, "nperflevels") == 0 ||
                   strncmp(sub, "perflevel0.", 11) == 0;
        }
        return false;
    }
    case 'm': {
        if (!PT_HAS_PREFIX_LIT(name, "machdep.cpu.")) {
            return false;
        }
        const char *sub = name + 12;
        return !(strcmp(sub, "brand_string") == 0 || strcmp(sub, "core_count") == 0 ||
                 strcmp(sub, "cores_per_package") == 0 || strcmp(sub, "thread_count") == 0 ||
                 strcmp(sub, "logical_per_package") == 0 || strcmp(sub, "vendor") == 0);
    }
    case 'v': {
        if (!PT_HAS_PREFIX_LIT(name, "vm.")) {
            return false;
        }
        const char *sub = name + 3;
        return strcmp(sub, "swapusage") == 0 || strcmp(sub, "darkwake_mode") == 0 ||
               strncmp(sub, "compressor.swapper.", 19) == 0 || strncmp(sub, "compressor_swapout", 18) == 0 ||
               strncmp(sub, "compressor_swapper_", 19) == 0;
    }
    default:
        return false;
    }
}

__attribute__((visibility("hidden"))) uint64_t pt_sanitize_osvariant_status_u64(uint64_t raw_status) {
    return raw_status & ~0x0000000005555555ULL;
}

__attribute__((visibility("hidden"))) uint64_t pt_spoofed_l1d_cache_size_u64(uint32_t max_apple_gpu_family,
                                                                             bool is_e_core) {
    if (is_e_core) {
        if (max_apple_gpu_family <= 1006U) {
            return 32768ULL;
        }
        return 65536ULL;
    }
    if (max_apple_gpu_family <= 1003U) {
        return 32768ULL;
    }
    if (max_apple_gpu_family <= 1006U) {
        return 65536ULL;
    }
    return 131072ULL;
}

__attribute__((visibility("hidden"))) uint64_t pt_spoofed_l1i_cache_size_u64(uint32_t max_apple_gpu_family,
                                                                             bool is_e_core) {
    if (is_e_core) {
        if (max_apple_gpu_family <= 1006U) {
            return 65536ULL;
        }
        return 131072ULL;
    }
    if (max_apple_gpu_family <= 1003U) {
        return 65536ULL;
    }
    if (max_apple_gpu_family <= 1006U) {
        return 131072ULL;
    }
    return 196608ULL;
}

__attribute__((visibility("hidden"))) void pt_spoofed_l2_cache_sizes_u64(uint32_t max_apple_gpu_family,
                                                                         const char *model, uint64_t *out_p_l2,
                                                                         uint64_t *out_e_l2) {
    uint64_t p_l2 = 16ULL << 20;
    uint64_t e_l2 = 4ULL << 20;
    if (max_apple_gpu_family <= 1003U) {
        p_l2 = 3ULL << 20;
        e_l2 = 0ULL;
    } else if (max_apple_gpu_family <= 1006U) {
        p_l2 = 8ULL << 20;
        e_l2 = 4ULL << 20;
    } else if (max_apple_gpu_family == 1007U || (model != NULL && strcmp(model, "iPhone14,3") == 0)) {
        p_l2 = 12ULL << 20;
        e_l2 = 4ULL << 20;
    }
    if (out_p_l2 != NULL) {
        *out_p_l2 = p_l2;
    }
    if (out_e_l2 != NULL) {
        *out_e_l2 = e_l2;
    }
}

static void pt_replace_substr_in_buf(char *buf, size_t cap, const char *needle, const char *repl) {
    if (buf == NULL || cap == 0 || needle == NULL || repl == NULL) {
        return;
    }
    size_t nlen = strlen(needle);
    size_t rlen = strlen(repl);
    if (nlen == 0 || strcmp(needle, repl) == 0) {
        return;
    }
    size_t pos = 0;
    for (int guard = 0; guard < 16; guard++) {
        char *hit = strstr(buf + pos, needle);
        if (hit == NULL) {
            break;
        }
        size_t off = (size_t)(hit - buf);
        size_t cur_len = strlen(buf);
        if (cur_len - nlen + rlen >= cap) {
            break;
        }
        if (rlen != nlen) {
            memmove(hit + rlen, hit + nlen, cur_len - off - nlen + 1U);
        }
        memcpy(hit, repl, rlen);
        pos = off + rlen;
    }
}

static void pt_replace_agx_gen_tokens(char *buf, size_t cap, const char *prefix_with_g, const char *prefix_no_g,
                                      const char *gpu_gen, unsigned long target_gen, bool compat13_7) {
    if (buf == NULL || cap == 0 || prefix_with_g == NULL || prefix_no_g == NULL || gpu_gen == NULL) {
        return;
    }
    size_t plen = strlen(prefix_with_g);
    size_t target_len = strlen(gpu_gen);
    char repl[64];
    int rn = snprintf(repl, sizeof(repl), "%s%s", prefix_no_g, gpu_gen);
    if (rn <= 0 || (size_t)rn >= sizeof(repl)) {
        return;
    }
    size_t rlen = (size_t)rn;
    size_t pos = 0;
    for (int guard = 0; guard < 16; guard++) {
        char *hit = strstr(buf + pos, prefix_with_g);
        if (hit == NULL) {
            break;
        }
        if (hit[plen] < '0' || hit[plen] > '9') {
            pos = (size_t)(hit - buf) + plen;
            continue;
        }
        char *endp = NULL;
        unsigned long gen = strtoul(hit + plen, &endp, 10);
        if (endp == NULL || endp == hit + plen) {
            pos = (size_t)(hit - buf) + plen;
            continue;
        }
        if (*endp != '\0' && strchr("GPSXCDgpsxcd", *endp) != NULL) {
            endp++;
        }
        size_t tok_gen_len = (size_t)(endp - (hit + plen - 1U));
        bool mismatch = (gen != target_gen) || (compat13_7 && gen >= 13UL) || (tok_gen_len != target_len) ||
                        (strncmp(hit + plen - 1U, gpu_gen, target_len) != 0);
        size_t span_len = (size_t)(endp - hit);
        size_t off = (size_t)(hit - buf);
        if (mismatch) {
            size_t cur_len = strlen(buf);
            if (cur_len - span_len + rlen >= cap) {
                break;
            }
            if (rlen != span_len) {
                memmove(hit + rlen, endp, cur_len - off - span_len + 1U);
            }
            memcpy(hit, repl, rlen);
            pos = off + rlen;
        } else {
            pos = off + span_len;
        }
    }
}

__attribute__((visibility("hidden"))) void pt_sanitize_io_hardware_name_cstr(char *buf, size_t cap,
                                                                             const char *lower_soc, const char *gpu_gen,
                                                                             const char *oem_id, const char *gpu_arch,
                                                                             bool compat13_7) {
    if (buf == NULL || cap == 0 || buf[0] == '\0') {
        return;
    }
    bool has_upper_soc = false;
    bool has_lower_soc = false;
    bool has_agx = false;
    bool has_cam = false;
    bool has_upper_board = false;
    bool has_lower_board = false;
    bool has_applegpu = false;
    for (const char *p = buf; *p != '\0'; p++) {
        char c = p[0];
        char next = p[1];
        if ((c == 'S' && next == '8') || (c == 'T' && (next == '6' || next == '8'))) {
            has_upper_soc = true;
        } else if ((c == 's' && next == '8') || (c == 't' && (next == '6' || next == '8'))) {
            has_lower_soc = true;
        } else if (c == 'A' && next == 'G' && p[2] == 'X') {
            has_agx = true;
        } else if (c == 'C' && next == 'a' && strncmp(p, "CamIn", 5) == 0) {
            has_cam = true;
        } else if (c == 'J' && next >= '1' && next <= '7') {
            has_upper_board = true;
        } else if (c == 'j' && next >= '1' && next <= '7') {
            has_lower_board = true;
        } else if (c == 'a' && next == 'p' && strncmp(p, "applegpu_g", 10) == 0) {
            has_applegpu = true;
        }
    }
    if (!has_upper_soc && !has_lower_soc && !has_agx && !has_cam && !has_upper_board && !has_lower_board &&
        !has_applegpu) {
        return;
    }

    const char *eff_lower_soc = (lower_soc != NULL && lower_soc[0] != '\0') ? lower_soc : "t8103";
    char upper_soc[16] = {0};
    for (size_t i = 0; i + 1U < sizeof(upper_soc) && eff_lower_soc[i] != '\0'; i++) {
        char c = eff_lower_soc[i];
        upper_soc[i] = (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c;
    }
    const char *eff_gpu_gen = (gpu_gen != NULL && gpu_gen[0] != '\0') ? gpu_gen : "G13G";
    char gpu_short[8] = "G13";
    if (eff_gpu_gen[0] == 'G' && eff_gpu_gen[1] >= '0' && eff_gpu_gen[1] <= '9') {
        size_t gl = 2U;
        while (gl + 1U < sizeof(gpu_short) && eff_gpu_gen[gl] >= '0' && eff_gpu_gen[gl] <= '9') {
            gl++;
        }
        memcpy(gpu_short, eff_gpu_gen, gl);
        gpu_short[gl] = '\0';
    }

    if (has_upper_soc || has_lower_soc) {
        static const char *const kHostSocs[] = {"S8001", "T8000", "T8010", "T8015", "T8020", "T8027", "T8100", "T8110",
                                                "T8120", "T8130", "T8140", "T8103", "T8101", "T8102", "T810x", "T8112",
                                                "T8122", "T8132", "T8142", "T6000", "T6001", "T6002", "T6020", "T6021",
                                                "T6022", "T6030", "T6031", "T6032", "T6034", "T6040", "T6041", "T6042"};
        static const char *const kHostSocsLower[] = {
            "s8001", "t8000", "t8010", "t8015", "t8020", "t8027", "t8100", "t8110", "t8120", "t8130", "t8140",
            "t8103", "t8101", "t8102", "t810x", "t8112", "t8122", "t8132", "t8142", "t6000", "t6001", "t6002",
            "t6020", "t6021", "t6022", "t6030", "t6031", "t6032", "t6034", "t6040", "t6041", "t6042"};
        for (size_t i = 0; i < sizeof(kHostSocs) / sizeof(kHostSocs[0]); i++) {
            if (strcmp(kHostSocs[i], upper_soc) != 0) {
                if (has_upper_soc) {
                    pt_replace_substr_in_buf(buf, cap, kHostSocs[i], upper_soc);
                }
                if (has_lower_soc) {
                    pt_replace_substr_in_buf(buf, cap, kHostSocsLower[i], eff_lower_soc);
                }
            }
        }
    }

    if (has_agx) {
        unsigned long target_gen = strtoul(gpu_short + 1, NULL, 10);
        pt_replace_agx_gen_tokens(buf, cap, "AGXAcceleratorG", "AGXAccelerator", eff_gpu_gen, target_gen, compat13_7);
        pt_replace_agx_gen_tokens(buf, cap, "AGXMetalG", "AGXMetal", eff_gpu_gen, target_gen, compat13_7);
        pt_replace_agx_gen_tokens(buf, cap, "AGXFirmwareKextG", "AGXFirmwareKext", eff_gpu_gen, target_gen, compat13_7);
        if (strstr(buf, "AGX") != NULL && strstr(buf, "AGXAccelerator") == NULL && strstr(buf, "AGXMetal") == NULL &&
            strstr(buf, "AGXFirmwareKext") == NULL) {
            pt_replace_agx_gen_tokens(buf, cap, "G", "", eff_gpu_gen, target_gen, compat13_7);
        }
    }

    if (has_cam && (compat13_7 || strcmp(upper_soc, "T8103") != 0 || strstr(buf, "AGXFirmwareKext") != NULL)) {
        const char *isp_gen = (strcmp(upper_soc, "S8001") == 0)
                                  ? "H8"
                                  : ((strcmp(upper_soc, "T8027") == 0 || strcmp(upper_soc, "T8000") == 0)
                                         ? "H11"
                                         : (strcmp(upper_soc, "T8030") == 0 ? "H12" : "H13"));
        static const char *const kIspGens[] = {"H13", "H14", "H15", "H16"};
        if (strstr(buf, "CamIn") != NULL) {
            for (size_t i = 0; i < sizeof(kIspGens) / sizeof(kIspGens[0]); i++) {
                if (strcmp(kIspGens[i], isp_gen) != 0) {
                    pt_replace_substr_in_buf(buf, cap, kIspGens[i], isp_gen);
                }
            }
        }
    }

    if (has_upper_board || has_lower_board) {
        static const char *const kMacBoardIDsUpper[] = {
            "J180", "J274", "J275", "J293", "J313", "J314", "J316", "J323", "J375", "J413", "J414", "J415", "J416",
            "J433", "J434", "J456", "J457", "J473", "J474", "J475", "J493", "J504", "J514", "J516", "J575", "J604",
            "J613", "J614", "J615", "J616", "J623", "J624", "J673", "J713", "J715", "J773", "J775"};
        static const char *const kMacBoardIDsLower[] = {
            "j180", "j274", "j275", "j293", "j313", "j314", "j316", "j323", "j375", "j413", "j414", "j415", "j416",
            "j433", "j434", "j456", "j457", "j473", "j474", "j475", "j493", "j504", "j514", "j516", "j575", "j604",
            "j613", "j614", "j615", "j616", "j623", "j624", "j673", "j713", "j715", "j773", "j775"};
        const char *oem = (oem_id != NULL && oem_id[0] != '\0') ? oem_id : "J522AP";
        char board_repl[16] = {0};
        strlcpy(board_repl, oem, sizeof(board_repl));
        size_t blen = strlen(board_repl);
        if (blen > 2U && strcasecmp(board_repl + blen - 2U, "AP") == 0) {
            board_repl[blen - 2U] = '\0';
        }
        if (has_upper_board) {
            for (size_t i = 0; i < sizeof(kMacBoardIDsUpper) / sizeof(kMacBoardIDsUpper[0]); i++) {
                if (strcasecmp(kMacBoardIDsUpper[i], board_repl) != 0 && strstr(buf, kMacBoardIDsUpper[i]) != NULL) {
                    pt_replace_substr_in_buf(buf, cap, kMacBoardIDsUpper[i], board_repl);
                }
            }
        }
        if (has_lower_board) {
            char board_repl_lower[16] = {0};
            for (size_t i = 0; i + 1U < sizeof(board_repl_lower) && board_repl[i] != '\0'; i++) {
                char c = board_repl[i];
                board_repl_lower[i] = (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
            }
            for (size_t i = 0; i < sizeof(kMacBoardIDsLower) / sizeof(kMacBoardIDsLower[0]); i++) {
                if (strcasecmp(kMacBoardIDsLower[i], board_repl_lower) != 0 &&
                    strstr(buf, kMacBoardIDsLower[i]) != NULL) {
                    pt_replace_substr_in_buf(buf, cap, kMacBoardIDsLower[i], board_repl_lower);
                }
            }
        }
    }

    if (has_applegpu) {
        const char *target_gpu_arch = (gpu_arch != NULL && gpu_arch[0] != '\0') ? gpu_arch : "applegpu_g13g";
        size_t target_gpu_len = strlen(target_gpu_arch);
        size_t gpu_pos = 0;
        for (int guard = 0; guard < 16; guard++) {
            char *hit = strstr(buf + gpu_pos, "applegpu_g");
            if (hit == NULL) {
                break;
            }
            if (hit[10] < '0' || hit[10] > '9') {
                gpu_pos = (size_t)(hit - buf) + 10U;
                continue;
            }
            char *endp = hit + 10U;
            while (*endp >= '0' && *endp <= '9') {
                endp++;
            }
            if (*endp >= 'a' && *endp <= 'z') {
                endp++;
            }
            size_t span = (size_t)(endp - hit);
            size_t off = (size_t)(hit - buf);
            if (span != target_gpu_len || strncmp(hit, target_gpu_arch, span) != 0) {
                size_t cur_len = strlen(buf);
                if (cur_len - span + target_gpu_len >= cap) {
                    break;
                }
                if (target_gpu_len != span) {
                    memmove(hit + target_gpu_len, endp, cur_len - off - span + 1U);
                }
                memcpy(hit, target_gpu_arch, target_gpu_len);
                gpu_pos = off + target_gpu_len;
            } else {
                gpu_pos = off + span;
            }
        }
    }
}

__attribute__((visibility("hidden"))) bool pt_is_app_embedded_bundle_path_cstr(const char *path) {
    if (path == NULL || path[0] != '/') {
        return false;
    }
    return (strcasestr(path, ".app/Frameworks/") != NULL || strcasestr(path, ".app/PlugIns/") != NULL ||
            strcasestr(path, ".app/Contents/Frameworks/") != NULL ||
            strcasestr(path, ".app/Contents/PlugIns/") != NULL || strcasestr(path, ".appex/Frameworks/") != NULL);
}

__attribute__((visibility("hidden"))) bool pt_is_post13_7_framework_path_cstr(const char *path) {
    if (path == NULL || path[0] == '\0' || pt_is_app_embedded_bundle_path_cstr(path)) {
        return false;
    }
    // Sorted strictly in ASCII byte order (strcmp).
    static const char *const kPost13_7Components[] = {
        "ActivityKit.framework",
        "AppIntents.framework",
        "AppTrackingTransparency.framework",
        "Charts.framework",
        "Cinematic.framework",
        "CoreTransferable.framework",
        "DeviceActivity.framework",
        "DockKit.framework",
        "ExtensionFoundation.framework",
        "ExtensionKit.framework",
        "FamilyControls.framework",
        "FinanceKit.framework",
        "GroupActivities.framework",
        "JournalingSuggestions.framework",
        "LockedCameraCapture.framework",
        "ManagedSettings.framework",
        "MarketplaceKit.framework",
        "MusicKit.framework",
        "NearbyInteraction.framework",
        "OSLog.framework",
        "Observation.framework",
        "RoomPlan.framework",
        "SensitiveContentAnalysis.framework",
        "Spatial.framework",
        "SwiftData.framework",
        "TipKit.framework",
        "Translation.framework",
        "UniformTypeIdentifiers.framework",
        "WeatherKit.framework",
        "WidgetKit.framework",
        "WorkoutKit.framework",
        "libswift_Concurrency.dylib",
        "libswift_StringProcessing.dylib",
    };
    const size_t n = sizeof(kPost13_7Components) / sizeof(kPost13_7Components[0]);
    return pt_path_has_sorted_bundle_component(path, kPost13_7Components, n);
}

__attribute__((visibility("hidden"))) bool pt_collapse_macos_framework_versions_in_place_cstr(char *work, size_t cap) {
    if (work == NULL || cap == 0) {
        return false;
    }
    bool changed = false;
    for (int iter = 0; iter < 8; iter++) {
        const char *fw_ver = strcasestr(work, ".framework/Versions/");
        const char *bdl_ver = strcasestr(work, ".bundle/Versions/");
        const char *bdl_mac = strcasestr(work, ".bundle/Contents/MacOS/");
        const char *hit = fw_ver;
        size_t keep_ext_len = 10U;
        size_t skip_prefix_len = 20U;
        if (bdl_ver != NULL && (hit == NULL || bdl_ver < hit)) {
            hit = bdl_ver;
            keep_ext_len = 7U;
            skip_prefix_len = 17U;
        }
        if (bdl_mac != NULL && (hit == NULL || bdl_mac < hit)) {
            hit = bdl_mac;
            keep_ext_len = 7U;
            skip_prefix_len = 22U;
        }
        if (hit == NULL) {
            break;
        }
        const char *rest = NULL;
        if (hit == bdl_mac) {
            rest = hit + skip_prefix_len;
        } else {
            const char *after_versions = hit + skip_prefix_len;
            rest = strchr(after_versions, '/');
        }
        if (rest == NULL) {
            break;
        }
        size_t prefix_len = (size_t)(hit - work) + keep_ext_len;
        size_t rest_len = strlen(rest);
        if (prefix_len + rest_len >= cap) {
            break;
        }
        memmove(work + prefix_len, rest, rest_len + 1U);
        changed = true;
    }
    return changed;
}

__attribute__((visibility("hidden"))) bool pt_is_dirty_code_resources_key_cstr(const char *key) {
    if (key == NULL || key[0] == '\0') {
        return false;
    }
    return (strcasestr(key, "PlayTools") != NULL || strcasestr(key, "PlayCover") != NULL ||
            strcasestr(key, "MacOver") != NULL || strcasestr(key, "AKInterface") != NULL ||
            strcasestr(key, "SVCPatches") != NULL || strcasestr(key, "Playtools.strings") != NULL ||
            strcasestr(key, "UserPlugins") != NULL || strcasestr(key, "pm_keymapping_state") != NULL ||
            strcasestr(key, "toucher.log") != NULL);
}

__attribute__((visibility("hidden"))) bool pt_is_hidden_runtime_artifact_name_cstr(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return false;
    }
    if (strcasecmp(name, "toucher.log") == 0 || strcasecmp(name, "pm_keymapping_state.plist") == 0 ||
        strcasecmp(name, "PTCompatUbiquitousKVS.plist") == 0 ||
        strcasecmp(name, ".com.apple.ubiquity.kvs.plist") == 0 || strcasecmp(name, ".pt_metallib_cache") == 0 ||
        strcasecmp(name, "app.makedie.PlayTools") == 0 || strncasecmp(name, ".pt_metallib_", 13) == 0 ||
        strncasecmp(name, "CoverUseBridge", 14) == 0) {
        return true;
    }
    if (strncasecmp(name, "PlayTools-", 10) == 0) {
        size_t len = strlen(name);
        if (len >= 14U && strcasecmp(name + len - 4U, ".log") == 0) {
            return true;
        }
    }
    if (strncasecmp(name, "pm_keymapping_state_", 20) == 0) {
        size_t len = strlen(name);
        if (len >= 26U && strcasecmp(name + len - 6U, ".plist") == 0) {
            return true;
        }
    }
    if (strncasecmp(name, ".com.apple.ubiquity.kvs.", 24) == 0) {
        size_t len = strlen(name);
        if (len >= 29U && strcasecmp(name + len - 6U, ".plist") == 0) {
            return true;
        }
    }
    return false;
}

static bool pt_path_has_dir_segment_before(const char *path, const char *limit, const char *dir, size_t dir_len) {
    if (path == NULL || limit == NULL || dir == NULL) {
        return false;
    }
    const char *cursor = path;
    while (cursor < limit) {
        while (cursor < limit && *cursor == '/') {
            cursor++;
        }
        if (cursor >= limit) {
            break;
        }
        const char *seg_end = cursor;
        while (seg_end < limit && *seg_end != '/') {
            seg_end++;
        }
        if ((size_t)(seg_end - cursor) == dir_len && strncasecmp(cursor, dir, dir_len) == 0) {
            return true;
        }
        cursor = seg_end;
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_path_has_hidden_runtime_artifact_cstr(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return false;
    }
    const char *p = path;
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *end = p;
        while (*end != '\0' && *end != '/') {
            end++;
        }
        size_t len = (size_t)(end - p);
        if (len > 0U && len < 256U) {
            char comp[256];
            memcpy(comp, p, len);
            comp[len] = '\0';
            if (pt_is_hidden_runtime_artifact_name_cstr(comp)) {
                if (pt_path_has_dir_segment_before(path, p, "Documents", 9U)) {
                    p = end;
                    continue;
                }
                if (pt_path_has_dir_segment_before(path, p, "tmp", 3U)) {
                    bool is_tmp_log = (strcasecmp(comp, "toucher.log") == 0) ||
                                      (len >= 14U && strncasecmp(comp, "PlayTools-", 10U) == 0 &&
                                       strcasecmp(comp + len - 4U, ".log") == 0);
                    if (!is_tmp_log) {
                        p = end;
                        continue;
                    }
                }
                return true;
            }
        }
        p = end;
    }
    return false;
}

__attribute__((visibility("hidden"))) bool pt_is_sensitive_unix_socket_token_cstr(const char *sun_path) {
    if (sun_path == NULL || sun_path[0] == '\0') {
        return false;
    }
    return (strstr(sun_path, "/var/folders/") != NULL || strstr(sun_path, "com.apple.launchd") != NULL ||
            strstr(sun_path, "discord-ipc") != NULL || strcasestr(sun_path, "PlayCover") != NULL ||
            strcasestr(sun_path, "PlayTools") != NULL || strcasestr(sun_path, "MacOver") != NULL ||
            strcasestr(sun_path, "app.makedie") != NULL);
}

__attribute__((visibility("hidden"))) bool pt_is_icu_age_post_13_7_c(uint8_t major, uint8_t minor) {
    return (major > 12U) || (major == 12U && minor > 1U);
}
