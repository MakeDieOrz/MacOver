//
//  PTSystemSpooferIOKitMG.m
//  PlayTools
//

#import "PTSystemSpooferInternal.h"
#import "PTFSInternal.h"
#import "PTDyldInternal.h"
#include <CommonCrypto/CommonDigest.h>
@import AudioToolbox;
@import CoreServices;
@import IOKit;


static inline BOOL pt_is_app_bypass_caller(const void *caller) {
    return (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
}

static uint32_t pt_mg_chip_id(const pt_device_profile_t *profile) {
    if (profile != NULL && profile->soc_code != NULL &&
        (profile->soc_code[0] == 't' || profile->soc_code[0] == 's')) {
        return (uint32_t)strtoul(profile->soc_code + 1, NULL, 16);
    }
    return 0x8103U;
}

static int32_t pt_get_clamped_battery_percent(void) {
    int32_t cap = (int32_t)lroundf(pt_get_shared_spoofed_battery_level() * 100.0f);
    if (cap < 68) cap = 68;
    if (cap > 87) cap = 87;
    return cap;
}

#define PT_DEF_IOREG_KEYSET(list_fn, check_fn, ...)                                \
static NSArray<NSString *> *list_fn(void) {                                        \
    static NSArray<NSString *> *s_keys = nil;                                      \
    static dispatch_once_t onceToken;                                              \
    dispatch_once(&onceToken, ^{ s_keys = @[ __VA_ARGS__ ]; });                    \
    return s_keys;                                                                 \
}                                                                                  \
static BOOL check_fn(CFStringRef key) {                                            \
    if (key == NULL) return NO;                                                    \
    static NSSet<NSString *> *s_keySet = nil;                                      \
    static dispatch_once_t onceToken;                                              \
    dispatch_once(&onceToken, ^{ s_keySet = [NSSet setWithArray:list_fn()]; });    \
    return [s_keySet containsObject:(__bridge NSString *)key];                     \
}

PT_DEF_IOREG_KEYSET(
    pt_blocked_ioreg_keys_list,
    pt_is_blocked_ioreg_key,
    @"serial-number", @"IOPlatformSerialNumber", @"SystemSerialNumber",
    @"IOPlatformUUID", @"mlb-serial-number", @"board-id",
    @"CompatibleDeviceFallback", @"has-boot-chime", @"boot-args",
    @"IONVRAM", @"efi-boot-device",
    @"AppleClamshellState", @"AppleClamshellCausesSleep",
    @"HibernateMode", @"HibernateFile",
    @"AppleRawAdapterDetails", @"AdapterDetails",
    @"Supported Features", @"SystemPowerProfileOverrideDict",
    @"fmm-computer-name", @"SystemAudioVolume", @"StartupMute",
    @"backlight-nits", @"prev-lang:kbd", @"auto-boot"
)

PT_DEF_IOREG_KEYSET(
    pt_spoofed_ioreg_keys_list,
    pt_is_spoofed_ioreg_key,
    @"model", @"target-type", @"target-sub-type", @"compatible", @"chip-id",
    @"model-number", @"regulatory-model-number", @"region-info", @"platform-name",
    @"product-name", @"product-description", @"product-soc-name", @"manufacturer",
    @"gpu-core-count", @"metal-plugin-name", @"MetalPluginName", @"MetalPluginClassName",
    @"name", @"IOClass", @"CFBundleIdentifier"
)

PT_DEF_IOREG_KEYSET(
    pt_string_list_ioreg_keys_list,
    pt_ioreg_key_is_string_list_data,
    @"compatible", @"model", @"name", @"IOName",
    @"device_type", @"device-type",
    @"product-name", @"product-description",
    @"target-type", @"target-sub-type",
    @"platform-name", @"manufacturer",
    @"model-number", @"regulatory-model-number", @"region-info"
)

PT_DEF_IOREG_KEYSET(
    pt_blocked_battery_ioreg_keys_list,
    pt_is_blocked_battery_ioreg_key,
    @"Serial", @"BatterySerialNumber", @"FirmwareSerialNumber",
    @"AdapterInfo", @"AdapterDetails", @"AppleRawAdapterDetails",
    @"PowerTelemetryData", @"ChargerData", @"ChargerConfiguration",
    @"BestAdapterIndex", @"FedDetails", @"ManufacturerData",
    @"PermanentFailureStatus", @"BatteryData"
)

static CFTypeRef pt_create_sanitized_ioreg_cfvalue_if_changed(CFTypeRef val, CFStringRef key, CFAllocatorRef allocator, int depth) CF_RETURNS_RETAINED;

static BOOL pt_cstr_contains_macos_token(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return NO;
    }
    static const char *const kMacSuffixes[] = {
        "Book", "mini", "Pro", "Studio", "intosh", "OS",
        "Catalyst", "Host", "Platform", "HAL", "IO"
    };
    for (const char *p = s; *p != '\0'; p++) {
        if (*p == 'M' && strncmp(p, "Mac", 3) == 0) {
            unsigned char next = (unsigned char)p[3];
            if (next == '-') {
                return YES;
            }
            if ((next == '\0' || isdigit(next) || next == '@' || next == ',' || next == '/' || next == ':') &&
                (p == s || !isalnum((unsigned char)p[-1]))) {
                return YES;
            }
            for (size_t i = 0; i < sizeof(kMacSuffixes) / sizeof(kMacSuffixes[0]); i++) {
                if (strncmp(p + 3, kMacSuffixes[i], strlen(kMacSuffixes[i])) == 0) {
                    return YES;
                }
            }
        } else if ((*p == 'm' && strncmp(p, "macOS", 5) == 0) ||
                   (*p == 'i' && strncmp(p, "iMac", 4) == 0) ||
                   (*p == 'V' && strncmp(p, "VirtualMac", 10) == 0) ||
                   (*p == 'A' && strncmp(p, "AppleMac", 8) == 0)) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_is_smart_battery_entry(io_registry_entry_t entry) {
    return (entry != MACH_PORT_NULL &&
            (IOObjectConformsTo(entry, "IOPMPowerSource") ||
             IOObjectConformsTo(entry, "AppleSmartBattery")));
}

static CFTypeRef pt_spoof_smart_battery_property(CFStringRef key, CFAllocatorRef allocator) CF_RETURNS_RETAINED {
    if (key == NULL) {
        return NULL;
    }
    if (CFEqual(key, CFSTR("CurrentCapacity"))) {
        int32_t cur_cap = pt_get_clamped_battery_percent();
        return CFNumberCreate(allocator, kCFNumberSInt32Type, &cur_cap);
    }
    if (CFEqual(key, CFSTR("MaxCapacity"))) {
        int32_t max_cap = 100;
        return CFNumberCreate(allocator, kCFNumberSInt32Type, &max_cap);
    }
    if (CFEqual(key, CFSTR("ExternalConnected")) ||
        CFEqual(key, CFSTR("ExternalChargeCapable")) ||
        CFEqual(key, CFSTR("IsCharging")) ||
        CFEqual(key, CFSTR("FullyCharged"))) {
        return CFRetain(kCFBooleanFalse);
    }
    if (CFEqual(key, CFSTR("BatteryInstalled"))) {
        return CFRetain(kCFBooleanTrue);
    }
    if (CFEqual(key, CFSTR("TimeRemaining")) ||
        CFEqual(key, CFSTR("AvgTimeToEmpty")) ||
        CFEqual(key, CFSTR("InstantTimeToEmpty"))) {
        int32_t mins = 300;
        return CFNumberCreate(allocator, kCFNumberSInt32Type, &mins);
    }
    if (CFEqual(key, CFSTR("AvgTimeToFull"))) {
        int32_t not_charging = 65535;
        return CFNumberCreate(allocator, kCFNumberSInt32Type, &not_charging);
    }
    return NULL;
}

static void pt_sanitize_smart_battery_cfproperties_dict(NSMutableDictionary *dict, CFAllocatorRef allocator) {
    if (dict == nil) {
        return;
    }
    for (NSString *k in pt_blocked_battery_ioreg_keys_list()) {
        [dict removeObjectForKey:k];
    }
    static NSString *const kBatterySpoofKeys[] = {
        @"CurrentCapacity", @"MaxCapacity", @"ExternalConnected",
        @"ExternalChargeCapable", @"IsCharging", @"FullyCharged",
        @"BatteryInstalled", @"TimeRemaining", @"AvgTimeToEmpty",
        @"InstantTimeToEmpty", @"AvgTimeToFull"
    };
    for (size_t i = 0; i < sizeof(kBatterySpoofKeys) / sizeof(kBatterySpoofKeys[0]); i++) {
        NSString *k = kBatterySpoofKeys[i];
        CFTypeRef val = pt_spoof_smart_battery_property((__bridge CFStringRef)k, allocator);
        if (val != NULL) {
            dict[k] = (__bridge_transfer id)val;
        }
    }
}

static CFTypeRef pt_create_ioreg_cstr_like(const char *cstr, CFTypeRef orig_val, CFAllocatorRef allocator) CF_RETURNS_RETAINED {
    if (cstr == NULL) {
        return NULL;
    }
    if (orig_val != NULL && CFGetTypeID(orig_val) == CFStringGetTypeID()) {
        return CFStringCreateWithCString(allocator, cstr, kCFStringEncodingUTF8);
    }
    return CFDataCreate(allocator, (const UInt8 *)cstr, (CFIndex)(strlen(cstr) + 1));
}

static void pt_sanitize_io_class_cstr(char *buf, size_t cap) {
    if (strncmp(buf, "AppleACPI", 9) == 0) {
        strlcpy(buf, "AppleARMPE", cap);
    } else if (pt_is_hidden_io_class_or_name(buf, NULL)) {
        strlcpy(buf, "IOService", cap);
    } else {
        pt_sanitize_io_hardware_name(buf, cap);
    }
}

static void pt_sanitize_io_bundle_id_cstr(char *buf, size_t cap) {
    if (pt_cstr_contains_macos_token(buf) ||
        strstr(buf, "AppleACPI") != NULL ||
        strstr(buf, "AppleSMC") != NULL ||
        strstr(buf, "Thunderbolt") != NULL ||
        strcasestr(buf, "PlayCover") != NULL ||
        strcasestr(buf, "MacOver") != NULL ||
        strcasestr(buf, "PlayTools") != NULL) {
        strlcpy(buf, "com.apple.driver.AppleARMPlatform", cap);
    } else {
        pt_sanitize_io_hardware_name(buf, cap);
    }
}

static void pt_sanitize_io_entry_name_cstr(char *buf, size_t cap) {
    if (pt_is_hidden_io_class_or_name(NULL, buf)) {
        strlcpy(buf, "IOService", cap);
    } else {
        pt_sanitize_io_hardware_name(buf, cap);
    }
}

static CFTypeRef pt_spoof_ioreg_value_for_key(CFStringRef key, CFTypeRef orig_val, CFAllocatorRef allocator) CF_RETURNS_RETAINED {
    if (key == NULL || orig_val == NULL) {
        return NULL;
    }
    const pt_device_profile_t *profile = pt_get_active_device_profile();
    const struct { CFStringRef k; const char *v; } kStrMap[] = {
        { CFSTR("model"), profile->model },
        { CFSTR("target-type"), profile->oem_id },
        { CFSTR("target-sub-type"), profile->oem_id },
        { CFSTR("model-number"), profile->model_number },
        { CFSTR("regulatory-model-number"), profile->regulatory_model },
        { CFSTR("region-info"), "LL/A" },
        { CFSTR("platform-name"), "iphoneos" },
        { CFSTR("product-name"), profile->marketing_name },
        { CFSTR("product-description"), profile->marketing_name },
        { CFSTR("product-soc-name"), profile->cpu_brand },
        { CFSTR("manufacturer"), "Apple Inc." },
    };
    for (size_t i = 0; i < sizeof(kStrMap) / sizeof(kStrMap[0]); i++) {
        if (CFEqual(key, kStrMap[i].k)) {
            return pt_create_ioreg_cstr_like(kStrMap[i].v, orig_val, allocator);
        }
    }
    if (CFEqual(key, CFSTR("compatible"))) {
        return (CFGetTypeID(orig_val) == CFStringGetTypeID())
            ? CFStringCreateWithCString(allocator, profile->oem_id, kCFStringEncodingUTF8)
            : pt_create_compatible_cfdata(allocator);
    }
    if (CFEqual(key, CFSTR("chip-id"))) {
        uint32_t chip = pt_mg_chip_id(profile);
        if (CFGetTypeID(orig_val) == CFNumberGetTypeID()) {
            int32_t s32 = (int32_t)chip;
            return CFNumberCreate(allocator, kCFNumberSInt32Type, &s32);
        }
        if (CFGetTypeID(orig_val) == CFDataGetTypeID()) {
            if (CFDataGetLength((CFDataRef)orig_val) == 8) {
                uint64_t chip64 = OSSwapHostToLittleInt64((uint64_t)chip);
                return CFDataCreate(allocator, (const UInt8 *)&chip64, sizeof(chip64));
            }
            uint32_t chip32 = OSSwapHostToLittleInt32(chip);
            return CFDataCreate(allocator, (const UInt8 *)&chip32, sizeof(chip32));
        }
        return NULL;
    }
    if (CFEqual(key, CFSTR("gpu-core-count"))) {
        uint32_t eff_cores = pt_get_effective_gpu_cores();
        if (CFGetTypeID(orig_val) == CFNumberGetTypeID()) {
            int32_t cores = (int32_t)eff_cores;
            return CFNumberCreate(allocator, kCFNumberSInt32Type, &cores);
        }
        if (CFGetTypeID(orig_val) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)orig_val) == sizeof(uint32_t)) {
            return CFDataCreate(allocator, (const UInt8 *)&eff_cores, sizeof(eff_cores));
        }
        return NULL;
    }
    if (CFEqual(key, CFSTR("metal-plugin-name")) || CFEqual(key, CFSTR("MetalPluginName"))) {
        char plugin[64];
        snprintf(plugin, sizeof(plugin), "AGXMetal%s", pt_get_effective_gpu_gen_cstr());
        return pt_create_ioreg_cstr_like(plugin, orig_val, allocator);
    }
    if (CFEqual(key, CFSTR("MetalPluginClassName"))) {
        char orig_buf[128] = {0};
        if (CFGetTypeID(orig_val) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)orig_val, orig_buf, (CFIndex)sizeof(orig_buf), kCFStringEncodingUTF8);
        } else if (CFGetTypeID(orig_val) == CFDataGetTypeID()) {
            CFIndex dlen = CFDataGetLength((CFDataRef)orig_val);
            if (dlen > 0 && dlen < (CFIndex)sizeof(orig_buf)) {
                memcpy(orig_buf, CFDataGetBytePtr((CFDataRef)orig_val), (size_t)dlen);
                orig_buf[dlen] = '\0';
            }
        }
        char plugin[96];
        snprintf(plugin, sizeof(plugin), (strstr(orig_buf, "Device") != NULL) ? "AGXMetal%sDevice" : "AGXMetal%s",
                 pt_get_effective_gpu_gen_cstr());
        return pt_create_ioreg_cstr_like(plugin, orig_val, allocator);
    }
    if (CFEqual(key, CFSTR("name")) || CFEqual(key, CFSTR("IOClass")) || CFEqual(key, CFSTR("CFBundleIdentifier"))) {
        if (CFGetTypeID(orig_val) == CFDataGetTypeID()) {
            if (!pt_ioreg_key_is_string_list_data(key)) {
                return NULL;
            }
            return pt_sanitize_io_nul_delimited_bytes(
                CFDataGetBytePtr((CFDataRef)orig_val),
                (size_t)CFDataGetLength((CFDataRef)orig_val),
                allocator);
        }
        char buf[256] = {0};
        if (CFGetTypeID(orig_val) == CFStringGetTypeID() &&
            CFStringGetCString((CFStringRef)orig_val, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8) &&
            buf[0] != '\0') {
            char orig_copy[256];
            strlcpy(orig_copy, buf, sizeof(orig_copy));
            if (CFEqual(key, CFSTR("IOClass"))) {
                pt_sanitize_io_class_cstr(buf, sizeof(buf));
            } else if (CFEqual(key, CFSTR("CFBundleIdentifier"))) {
                pt_sanitize_io_bundle_id_cstr(buf, sizeof(buf));
            } else if (pt_cstr_contains_macos_token(buf)) {
                strlcpy(buf, profile->model, sizeof(buf));
            } else {
                pt_sanitize_io_entry_name_cstr(buf, sizeof(buf));
            }
            if (strcmp(buf, orig_copy) != 0) {
                return pt_create_ioreg_cstr_like(buf, orig_val, allocator);
            }
        }
        return NULL;
    }
    return NULL;
}

CFTypeRef IORegistryEntryCreateCFProperty(mach_port_t entry, CFStringRef key, CFAllocatorRef allocator, uint32_t options) CF_RETURNS_RETAINED;
CFTypeRef IORegistryEntrySearchCFProperty(mach_port_t entry, const char *plane, CFStringRef key, CFAllocatorRef allocator, uint32_t options) CF_RETURNS_RETAINED;

static CFTypeRef pt_ioreg_property_common(mach_port_t entry,
                                          const char *plane,
                                          BOOL is_search,
                                          CFStringRef key,
                                          CFAllocatorRef allocator,
                                          uint32_t options,
                                          const void *caller) CF_RETURNS_RETAINED {
    if (entry == MACH_PORT_NULL) {
        return NULL;
    }
    BOOL app_caller = pt_is_app_bypass_caller(caller);
    if (key != NULL && app_caller) {
        if (pt_is_blocked_ioreg_key(key)) {
            return NULL;
        }
        if (pt_is_smart_battery_entry(entry)) {
            if (pt_is_blocked_battery_ioreg_key(key)) {
                return NULL;
            }
            CFTypeRef batt_val = pt_spoof_smart_battery_property(key, allocator);
            if (batt_val != NULL) {
                return batt_val;
            }
        }
    }
    CFTypeRef orig = is_search
        ? IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options)
        : IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    if (orig != NULL && app_caller) {
        if (key != NULL && pt_is_spoofed_ioreg_key(key)) {
            CFTypeRef spoofed = pt_spoof_ioreg_value_for_key(key, orig, allocator);
            if (spoofed != NULL) {
                CFRelease(orig);
                return spoofed;
            }
        }
        CFTypeRef sanitized = pt_create_sanitized_ioreg_cfvalue_if_changed(orig, key, allocator, 0);
        if (sanitized != NULL) {
            CFRelease(orig);
            return sanitized;
        }
    }
    return orig;
}

static CFTypeRef pt_IORegistryEntryCreateCFProperty(mach_port_t entry, CFStringRef key, CFAllocatorRef allocator, uint32_t options) CF_RETURNS_RETAINED {
    return pt_ioreg_property_common(entry, NULL, NO, key, allocator, options, __builtin_return_address(0));
}

static CFTypeRef pt_IORegistryEntrySearchCFProperty(mach_port_t entry, const char *plane, CFStringRef key, CFAllocatorRef allocator, uint32_t options) CF_RETURNS_RETAINED {
    return pt_ioreg_property_common(entry, plane, YES, key, allocator, options, __builtin_return_address(0));
}

static void pt_sanitize_ioreg_cfproperties_dict(NSMutableDictionary *dict, CFAllocatorRef allocator) {
    if (dict == nil) {
        return;
    }
    for (NSString *k in pt_blocked_ioreg_keys_list()) {
        [dict removeObjectForKey:k];
    }
    for (NSString *k in pt_spoofed_ioreg_keys_list()) {
        id cur = dict[k];
        if (cur != nil) {
            CFTypeRef repl = pt_spoof_ioreg_value_for_key((__bridge CFStringRef)k, (__bridge CFTypeRef)cur, allocator);
            if (repl != NULL) {
                dict[k] = (__bridge_transfer id)repl;
            }
        }
    }
    NSArray *remainingKeys = [dict allKeys];
    for (id keyObj in remainingKeys) {
        if (![keyObj isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *keyStr = (NSString *)keyObj;
        id cur = dict[keyStr];
        CFTypeRef repl = pt_create_sanitized_ioreg_cfvalue_if_changed(
            (__bridge CFTypeRef)cur, (__bridge CFStringRef)keyStr, allocator, 1);
        if (repl != NULL) {
            dict[keyStr] = (__bridge_transfer id)repl;
        }
    }
}

kern_return_t IORegistryEntryCreateCFProperties(mach_port_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, uint32_t options);
static kern_return_t pt_IORegistryEntryCreateCFProperties(mach_port_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, uint32_t options) {
    if (entry == MACH_PORT_NULL) {
        return KERN_INVALID_ARGUMENT;
    }
    kern_return_t kr = IORegistryEntryCreateCFProperties(entry, properties, allocator, options);
    if (kr == KERN_SUCCESS && properties != NULL && *properties != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSMutableDictionary *propsDict = (__bridge NSMutableDictionary *)(*properties);
        pt_sanitize_ioreg_cfproperties_dict(propsDict, allocator);
        if (pt_is_smart_battery_entry(entry)) {
            pt_sanitize_smart_battery_cfproperties_dict(propsDict, allocator);
        }
    }
    return kr;
}

static BOOL pt_is_hidden_io_path(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return NO;
    }
    if (strstr(path, "AppleACPIPlatformExpert") != NULL ||
        strstr(path, "AppleSMC") != NULL ||
        pt_cstr_contains_macos_token(path)) {
        return YES;
    }
    const char *p = path;
    while (*p != '\0') {
        while (*p == '/' || *p == ':') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *seg_start = p;
        while (*p != '\0' && *p != '/' && *p != ':') {
            p++;
        }
        const char *seg_end = p;
        const char *at = memchr(seg_start, '@', (size_t)(seg_end - seg_start));
        if (at != NULL) {
            seg_end = at;
        }
        size_t seg_len = (size_t)(seg_end - seg_start);
        if (seg_len > 0 && seg_len < 128U) {
            char comp[128];
            memcpy(comp, seg_start, seg_len);
            comp[seg_len] = '\0';
            if (pt_is_hidden_io_class_or_name(comp, comp)) {
                return YES;
            }
        }
    }
    return NO;
}

static void pt_format_hidden_io_plane_path(const char *plane, char *out_buf, size_t out_size) {
    if (out_buf == NULL || out_size == 0) {
        return;
    }
    if (plane != NULL && strcmp(plane, "IODeviceTree") == 0) {
        strlcpy(out_buf, "IODeviceTree:/arm-io", out_size);
    } else if (plane != NULL && plane[0] != '\0') {
        snprintf(out_buf, out_size, "%s:/AppleARMPE", plane);
    } else {
        strlcpy(out_buf, "IOService:/AppleARMPE", out_size);
    }
}

static void pt_sanitize_io_path_cstr(const char *plane, char *buf, size_t cap) {
    if (pt_is_hidden_io_path(buf)) {
        pt_format_hidden_io_plane_path(plane, buf, cap);
    } else {
        pt_sanitize_io_hardware_name(buf, cap);
    }
}

extern kern_return_t IORegistryEntryGetPath(mach_port_t entry, const char *plane, char *path);
static kern_return_t pt_IORegistryEntryGetPath(mach_port_t entry, const char *plane, char *path) {
    kern_return_t kr = IORegistryEntryGetPath(entry, plane, path);
    if (kr == KERN_SUCCESS && path != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_sanitize_io_path_cstr(plane, path, 512U);
    }
    return kr;
}

static BOOL pt_nsstring_is_hidden_io(id obj) {
    if (![obj isKindOfClass:[NSString class]]) {
        return NO;
    }
    const char *s = [(NSString *)obj UTF8String];
    return (s != NULL && pt_is_hidden_io_class_or_name(s, s));
}

static BOOL pt_is_blocked_ioservice_matching(CFDictionaryRef matching) {
    if (matching == NULL || CFGetTypeID(matching) != CFDictionaryGetTypeID()) {
        return NO;
    }
    NSDictionary *dict = (__bridge NSDictionary *)matching;
    if (pt_nsstring_is_hidden_io(dict[@"IOProviderClass"])) {
        return YES;
    }
    id nameMatch = dict[@"IONameMatch"];
    if (pt_nsstring_is_hidden_io(nameMatch)) {
        return YES;
    }
    if ([nameMatch isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)nameMatch) {
            if (pt_nsstring_is_hidden_io(item)) {
                return YES;
            }
        }
    }
    return NO;
}

static BOOL pt_io_entry_is_hidden(io_registry_entry_t entry) {
    if (entry == MACH_PORT_NULL) {
        return NO;
    }
    io_name_t cls = {0};
    io_name_t name = {0};
    (void)IOObjectGetClass(entry, cls);
    (void)IORegistryEntryGetName(entry, name);
    return pt_is_hidden_io_class_or_name(cls, name);
}

extern mach_port_t IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching);
static mach_port_t pt_IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching) {
    BOOL app_caller = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (matching != NULL && app_caller && pt_is_blocked_ioservice_matching(matching)) {
        CFRelease(matching);
        return MACH_PORT_NULL;
    }
    mach_port_t entry = IOServiceGetMatchingService(mainPort, matching);
    if (app_caller && entry != MACH_PORT_NULL) {
        BOOL hide = pt_io_entry_is_hidden(entry);
        if (!hide) {
            io_string_t path = {0};
            if (IORegistryEntryGetPath(entry, "IOService", path) == KERN_SUCCESS && pt_is_hidden_io_path(path)) {
                hide = YES;
            }
        }
        if (hide) {
            IOObjectRelease(entry);
            return MACH_PORT_NULL;
        }
    }
    return entry;
}

extern kern_return_t IOServiceGetMatchingServices(mach_port_t mainPort, CFDictionaryRef matching, uint32_t *existing);
static kern_return_t pt_IOServiceGetMatchingServices(mach_port_t mainPort, CFDictionaryRef matching, uint32_t *existing) {
    if (matching != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0)) &&
        pt_is_blocked_ioservice_matching(matching)) {
        CFRelease(matching);
        if (existing != NULL) {
            *existing = MACH_PORT_NULL;
        }
        return KERN_SUCCESS;
    }
    return IOServiceGetMatchingServices(mainPort, matching, existing);
}

__attribute__((visibility("hidden"))) BOOL pt_is_hidden_io_class_or_name(const char *cls_name, const char *entry_name) {
    static const char *const kPrefixes[] = {
        "AppleSMC", "AppleACPI", "AppleSMBus", "IOThunderbolt", "AppleThunderbolt",
        "AppleUSB4", "IOPortTransport", "AppleHPM", "AppleHIDTransport",
        "AppleAuthCPDock", "AppleExternalSecondaryAudio"
    };
    static const char *const kSubstr[] = {
        "USB4", "TCON", "DisplayConnection", "EndpointSecurity",
        "ATCDPXBAR", "AppleParadeDP855TCON", "AppleATCDPAltModePort",
        "AppleATCDPINAdapterPort", "AppleDisplayCrossbar"
    };
    static const char *const kExact[] = {
        "IOBluetoothACPIMethods", "AppleMultitouchTrackpadHIDEventDriver",
        "AppleActuatorHIDEventDriver", "AppleHIDKeyboardEventDriverV2",
        "IOHIDSystem", "AppleBacklightDisplay", "IODisplayWrangler", "AGPM"
    };
    const char *names[2] = { cls_name, entry_name };
    for (int i = 0; i < 2; i++) {
        const char *s = names[i];
        if (s == NULL || s[0] == '\0') {
            continue;
        }
        if (pt_cstr_contains_macos_token(s)) {
            return YES;
        }
        for (size_t k = 0; k < sizeof(kPrefixes) / sizeof(kPrefixes[0]); k++) {
            if (strncmp(s, kPrefixes[k], strlen(kPrefixes[k])) == 0) return YES;
        }
        for (size_t k = 0; k < sizeof(kSubstr) / sizeof(kSubstr[0]); k++) {
            if (strstr(s, kSubstr[k]) != NULL) return YES;
        }
        for (size_t k = 0; k < sizeof(kExact) / sizeof(kExact[0]); k++) {
            if (strcmp(s, kExact[k]) == 0) return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden"))) void pt_sanitize_io_hardware_name(char *buf, size_t cap) {
    if (buf == NULL || cap == 0 || buf[0] == '\0') {
        return;
    }
    const pt_device_profile_t *profile = pt_get_active_device_profile();
    pt_sanitize_io_hardware_name_cstr(
        buf,
        cap,
        (profile != NULL) ? profile->soc_code : NULL,
        pt_get_effective_gpu_gen_cstr(),
        (profile != NULL) ? profile->oem_id : NULL,
        pt_get_effective_gpu_arch_cstr(),
        pt_is_compat13_7_active() ? true : false
    );
}

static BOOL pt_sanitize_io_cstr_token_inplace(char *tok, size_t cap) {
    if (tok == NULL || cap == 0 || tok[0] == '\0') {
        return NO;
    }
    char orig[512];
    strlcpy(orig, tok, sizeof(orig));
    if (strncmp(tok, "AppleACPI", 9) == 0) {
        strlcpy(tok, "AppleARMPE", cap);
    } else if (pt_cstr_contains_macos_token(tok) || strstr(tok, "AppleSMC") != NULL ||
               strstr(tok, "Thunderbolt") != NULL || strcasestr(tok, "PlayTools") != NULL ||
               strcasestr(tok, "PlayCover") != NULL || strcasestr(tok, "MacOver") != NULL) {
        strlcpy(tok, pt_get_active_device_profile()->model, cap);
    } else if (pt_is_hidden_io_class_or_name(tok, tok)) {
        strlcpy(tok, "IOService", cap);
    } else {
        pt_sanitize_io_hardware_name(tok, cap);
    }
    return (strcmp(tok, orig) != 0);
}

__attribute__((visibility("hidden"))) CFDataRef pt_sanitize_io_nul_delimited_bytes(const uint8_t *src, size_t src_len, CFAllocatorRef allocator) CF_RETURNS_RETAINED {
    if (src == NULL || src_len == 0 || src_len > 8192U) {
        return NULL;
    }
    size_t printable_cnt = 0;
    for (size_t i = 0; i < src_len; i++) {
        uint8_t c = src[i];
        if (c == '\0' || (c >= 0x20 && c < 0x7F)) {
            printable_cnt++;
        } else {
            return NULL;
        }
    }
    if (printable_cnt != src_len) {
        return NULL;
    }
    CFMutableDataRef out = CFDataCreateMutable(allocator, (CFIndex)src_len);
    if (out == NULL) {
        return NULL;
    }
    BOOL modified = NO;
    size_t pos = 0;
    while (pos < src_len) {
        if (src[pos] == '\0') {
            uint8_t zero = 0;
            CFDataAppendBytes(out, &zero, 1);
            pos++;
            continue;
        }
        size_t end = pos;
        while (end < src_len && src[end] != '\0') {
            end++;
        }
        size_t tlen = end - pos;
        char tok[512];
        size_t cpy = (tlen < sizeof(tok) - 1U) ? tlen : (sizeof(tok) - 1U);
        memcpy(tok, src + pos, cpy);
        tok[cpy] = '\0';
        if (pt_sanitize_io_cstr_token_inplace(tok, sizeof(tok))) {
            modified = YES;
        }
        CFDataAppendBytes(out, (const UInt8 *)tok, (CFIndex)strlen(tok));
        if (end < src_len && src[end] == '\0') {
            uint8_t zero = 0;
            CFDataAppendBytes(out, &zero, 1);
            pos = end + 1U;
        } else {
            pos = end;
        }
    }
    if (!modified) {
        CFRelease(out);
        return NULL;
    }
    return out;
}

static CFTypeRef pt_create_sanitized_ioreg_cfvalue_if_changed(CFTypeRef val, CFStringRef key, CFAllocatorRef allocator, int depth) CF_RETURNS_RETAINED {
    if (val == NULL || depth > 8) {
        return NULL;
    }
    CFTypeID tid = CFGetTypeID(val);
    if (tid == CFStringGetTypeID()) {
        const char *raw = [(__bridge NSString *)val UTF8String];
        if (raw == NULL || raw[0] == '\0') {
            return NULL;
        }
        char buf[512];
        strlcpy(buf, raw, sizeof(buf));
        char orig[512];
        strlcpy(orig, buf, sizeof(orig));
        if (strcmp(buf, "macOS") == 0) {
            strlcpy(buf, "iPhone OS", sizeof(buf));
        } else if (pt_cstr_contains_macos_token(buf) ||
                   strstr(buf, "AppleACPI") != NULL ||
                   strstr(buf, "AppleSMC") != NULL ||
                   strstr(buf, "Thunderbolt") != NULL) {
            strlcpy(buf, pt_get_active_device_profile()->model, sizeof(buf));
        } else {
            pt_sanitize_io_hardware_name(buf, sizeof(buf));
        }
        if (strcmp(buf, orig) != 0) {
            return CFStringCreateWithCString(allocator, buf, kCFStringEncodingUTF8);
        }
        return NULL;
    }
    if (tid == CFDataGetTypeID()) {
        if (!pt_ioreg_key_is_string_list_data(key)) {
            return NULL;
        }
        CFIndex dlen = CFDataGetLength((CFDataRef)val);
        if (dlen > 0 && dlen <= 8192) {
            return pt_sanitize_io_nul_delimited_bytes(
                CFDataGetBytePtr((CFDataRef)val), (size_t)dlen, allocator);
        }
        return NULL;
    }
    if (tid == CFDictionaryGetTypeID()) {
        NSDictionary *dict = (__bridge NSDictionary *)val;
        NSMutableDictionary *mut = nil;
        NSArray *keys = [dict allKeys];
        for (id keyObj in keys) {
            if (![keyObj isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *keyStr = (NSString *)keyObj;
            CFStringRef kcf = (__bridge CFStringRef)keyStr;
            if (pt_is_blocked_ioreg_key(kcf)) {
                if (mut == nil) mut = [dict mutableCopy];
                [mut removeObjectForKey:keyStr];
                continue;
            }
            id curVal = dict[keyStr];
            if (curVal == nil) {
                continue;
            }
            if (pt_is_spoofed_ioreg_key(kcf)) {
                CFTypeRef sp = pt_spoof_ioreg_value_for_key(kcf, (__bridge CFTypeRef)curVal, allocator);
                if (sp != NULL) {
                    if (mut == nil) mut = [dict mutableCopy];
                    mut[keyStr] = (__bridge_transfer id)sp;
                    continue;
                }
            }
            CFTypeRef childRepl = pt_create_sanitized_ioreg_cfvalue_if_changed(
                (__bridge CFTypeRef)curVal, kcf, allocator, depth + 1);
            if (childRepl != NULL) {
                if (mut == nil) mut = [dict mutableCopy];
                mut[keyStr] = (__bridge_transfer id)childRepl;
            }
        }
        return (mut != nil) ? CFBridgingRetain([mut copy]) : NULL;
    }
    if (tid == CFArrayGetTypeID()) {
        NSArray *arr = (__bridge NSArray *)val;
        NSMutableArray *mut = nil;
        for (NSUInteger i = 0; i < arr.count; i++) {
            CFTypeRef childRepl = pt_create_sanitized_ioreg_cfvalue_if_changed(
                (__bridge CFTypeRef)arr[i], NULL, allocator, depth + 1);
            if (childRepl != NULL) {
                if (mut == nil) mut = [arr mutableCopy];
                mut[i] = (__bridge_transfer id)childRepl;
            }
        }
        return (mut != nil) ? CFBridgingRetain([mut copy]) : NULL;
    }
    return NULL;
}

static kern_return_t pt_IOObjectGetClass(io_object_t object, io_name_t className) {
    kern_return_t kr = IOObjectGetClass(object, className);
    if (kr == KERN_SUCCESS && className != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_sanitize_io_class_cstr(className, sizeof(io_name_t));
    }
    return kr;
}

static boolean_t pt_IOObjectConformsTo(io_object_t object, const io_name_t className) {
    if (className != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0)) &&
        pt_is_hidden_io_class_or_name(className, NULL)) {
        return FALSE;
    }
    return IOObjectConformsTo(object, className);
}

static kern_return_t pt_IORegistryEntryGetName(io_registry_entry_t entry, io_name_t name) {
    kern_return_t kr = IORegistryEntryGetName(entry, name);
    if (kr == KERN_SUCCESS && name != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_sanitize_io_entry_name_cstr(name, sizeof(io_name_t));
    }
    return kr;
}

static kern_return_t pt_IORegistryEntryGetNameInPlane(io_registry_entry_t entry,
                                                     const io_name_t plane,
                                                     io_name_t name) {
    kern_return_t kr = IORegistryEntryGetNameInPlane(entry, plane, name);
    if (kr == KERN_SUCCESS && name != NULL &&
        pt_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_sanitize_io_entry_name_cstr(name, sizeof(io_name_t));
    }
    return kr;
}

static CFStringRef pt_replace_cfstring_with_sanitizer(CFStringRef CF_CONSUMED orig,
                                                      CFAllocatorRef allocator,
                                                      void (*fn)(char *, size_t)) CF_RETURNS_RETAINED {
    if (orig == NULL) {
        return NULL;
    }
    char buf[256] = {0};
    if (!CFStringGetCString(orig, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        return orig;
    }
    char orig_copy[256];
    strlcpy(orig_copy, buf, sizeof(orig_copy));
    fn(buf, sizeof(buf));
    if (strcmp(buf, orig_copy) != 0) {
        CFStringRef repl = CFStringCreateWithCString(allocator, buf, kCFStringEncodingUTF8);
        if (repl != NULL) {
            CFRelease(orig);
            return repl;
        }
    }
    return orig;
}

static BOOL pt_cfstring_is_hidden_io_class(CFStringRef classname) {
    char req[256] = {0};
    return (classname != NULL &&
            CFStringGetCString(classname, req, (CFIndex)sizeof(req), kCFStringEncodingUTF8) &&
            pt_is_hidden_io_class_or_name(req, NULL));
}

static CFStringRef pt_IOObjectCopyClass(io_object_t object) CF_RETURNS_RETAINED {
    CFStringRef cls = IOObjectCopyClass(object);
    if (cls != NULL && pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return pt_replace_cfstring_with_sanitizer(cls, kCFAllocatorDefault, pt_sanitize_io_class_cstr);
    }
    return cls;
}

static CFStringRef pt_IOObjectCopySuperclassForClass(CFStringRef classname) CF_RETURNS_RETAINED {
    BOOL filter = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (filter && pt_cfstring_is_hidden_io_class(classname)) {
        return NULL;
    }
    CFStringRef sup = IOObjectCopySuperclassForClass(classname);
    if (filter && sup != NULL) {
        return pt_replace_cfstring_with_sanitizer(sup, kCFAllocatorDefault, pt_sanitize_io_class_cstr);
    }
    return sup;
}

static CFStringRef pt_IOObjectCopyBundleIdentifierForClass(CFStringRef classname) CF_RETURNS_RETAINED {
    BOOL filter = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (filter && pt_cfstring_is_hidden_io_class(classname)) {
        return NULL;
    }
    CFStringRef bid = IOObjectCopyBundleIdentifierForClass(classname);
    if (filter && bid != NULL) {
        return pt_replace_cfstring_with_sanitizer(bid, kCFAllocatorDefault, pt_sanitize_io_bundle_id_cstr);
    }
    return bid;
}

extern kern_return_t pt_orig_IORegistryEntryGetProperty(io_registry_entry_t entry,
                                                       const io_name_t propertyName,
                                                       io_struct_inband_t buffer,
                                                       uint32_t *size)
    __asm("_IORegistryEntryGetProperty") __attribute__((weak_import));

static kern_return_t pt_IORegistryEntryGetProperty(io_registry_entry_t entry,
                                                   const io_name_t propertyName,
                                                   io_struct_inband_t buffer,
                                                   uint32_t *size) {
    if (&pt_orig_IORegistryEntryGetProperty == NULL) {
        return kIOReturnUnsupported;
    }
    BOOL filter = (pt_is_bypass_enabled() &&
                   !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    CFStringRef key = NULL;
    if (filter && propertyName != NULL) {
        key = CFStringCreateWithCString(kCFAllocatorDefault, propertyName, kCFStringEncodingUTF8);
        if (key != NULL && pt_is_blocked_ioreg_key(key)) {
            pt_shield_hit(PT_SHIELD_IOREG_MAC_BLOCKED);
            CFRelease(key);
            return kIOReturnNotFound;
        }
    }
    uint32_t cap = (size != NULL) ? *size : 0U;
    kern_return_t kr = pt_orig_IORegistryEntryGetProperty(entry, propertyName, buffer, size);
    if (filter && kr == KERN_SUCCESS && buffer != NULL && size != NULL && *size > 0U && cap > 0U) {
        uint32_t cur_len = (*size <= cap) ? *size : cap;
        CFDataRef replData = NULL;
        if (key != NULL && pt_is_spoofed_ioreg_key(key)) {
            CFDataRef raw = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault,
                                                        (const UInt8 *)buffer,
                                                        (CFIndex)cur_len,
                                                        kCFAllocatorNull);
            if (raw != NULL) {
                CFTypeRef spoofed = pt_spoof_ioreg_value_for_key(key, raw, kCFAllocatorDefault);
                CFRelease(raw);
                if (spoofed != NULL) {
                    if (CFGetTypeID(spoofed) == CFDataGetTypeID()) {
                        replData = (CFDataRef)spoofed;
                    } else if (CFGetTypeID(spoofed) == CFStringGetTypeID()) {
                        char sbuf[512] = {0};
                        if (CFStringGetCString((CFStringRef)spoofed, sbuf, (CFIndex)sizeof(sbuf), kCFStringEncodingUTF8)) {
                            replData = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)sbuf, (CFIndex)(strlen(sbuf) + 1U));
                        }
                        CFRelease(spoofed);
                    } else {
                        CFRelease(spoofed);
                    }
                }
            }
        } else if (key != NULL && pt_ioreg_key_is_string_list_data(key)) {
            replData = pt_sanitize_io_nul_delimited_bytes((const uint8_t *)buffer, (size_t)cur_len, kCFAllocatorDefault);
        }
        if (replData != NULL) {
            pt_shield_hit(PT_SHIELD_IOREG_SPOOFED);
            CFIndex rlen = CFDataGetLength(replData);
            if (rlen > 0 && (uint32_t)rlen <= cap) {
                memcpy(buffer, CFDataGetBytePtr(replData), (size_t)rlen);
                *size = (uint32_t)rlen;
            } else if ((uint32_t)rlen > cap) {
                memset(buffer, 0, cap);
                *size = (uint32_t)rlen;
                CFRelease(replData);
                if (key != NULL) {
                    CFRelease(key);
                }
                return kIOReturnNoSpace;
            }
            CFRelease(replData);
        }
    }
    if (key != NULL) {
        CFRelease(key);
    }
    return kr;
}

static CFStringRef pt_IORegistryEntryCopyPath(io_registry_entry_t entry, const io_name_t plane) CF_RETURNS_RETAINED {
    CFStringRef path = IORegistryEntryCopyPath(entry, plane);
    if (path != NULL && pt_is_app_bypass_caller(__builtin_return_address(0))) {
        char buf[512] = {0};
        if (CFStringGetCString(path, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
            char orig[512];
            strlcpy(orig, buf, sizeof(orig));
            pt_sanitize_io_path_cstr(plane, buf, sizeof(buf));
            if (strcmp(buf, orig) != 0) {
                CFStringRef repl = CFStringCreateWithCString(kCFAllocatorDefault, buf, kCFStringEncodingUTF8);
                if (repl != NULL) {
                    CFRelease(path);
                    return repl;
                }
            }
        }
    }
    return path;
}

static io_registry_entry_t pt_IORegistryEntryCopyFromPath(mach_port_t mainPort, CFStringRef path) {
    BOOL filter = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (filter && path != NULL) {
        char cpath[512] = {0};
        if (CFStringGetCString(path, cpath, (CFIndex)sizeof(cpath), kCFStringEncodingUTF8) &&
            pt_is_hidden_io_path(cpath)) {
            return MACH_PORT_NULL;
        }
    }
    io_registry_entry_t entry = IORegistryEntryCopyFromPath(mainPort, path);
    if (filter && entry != MACH_PORT_NULL && pt_io_entry_is_hidden(entry)) {
        IOObjectRelease(entry);
        return MACH_PORT_NULL;
    }
    return entry;
}

static io_object_t pt_IOIteratorNext(io_iterator_t iterator) {
    if (!pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return IOIteratorNext(iterator);
    }
    for (int guard = 0; guard < 16384; guard++) {
        io_object_t obj = IOIteratorNext(iterator);
        if (obj == MACH_PORT_NULL) {
            return MACH_PORT_NULL;
        }
        if (pt_io_entry_is_hidden(obj)) {
            IOObjectRelease(obj);
            continue;
        }
        return obj;
    }
    return MACH_PORT_NULL;
}

static io_registry_entry_t pt_IORegistryEntryFromPath(mach_port_t mainPort, const io_string_t path) {
    BOOL filter = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (filter && path != NULL && pt_is_hidden_io_path(path)) {
        return MACH_PORT_NULL;
    }
    io_registry_entry_t entry = IORegistryEntryFromPath(mainPort, path);
    if (filter && entry != MACH_PORT_NULL && pt_io_entry_is_hidden(entry)) {
        IOObjectRelease(entry);
        return MACH_PORT_NULL;
    }
    return entry;
}

static kern_return_t pt_IORegistryEntryGetChildEntry(io_registry_entry_t entry,
                                                     const io_name_t plane,
                                                     io_registry_entry_t *child) {
    kern_return_t kr = IORegistryEntryGetChildEntry(entry, plane, child);
    if (kr == KERN_SUCCESS && child != NULL && *child != MACH_PORT_NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_io_entry_is_hidden(*child)) {
        IOObjectRelease(*child);
        *child = MACH_PORT_NULL;
        io_iterator_t iter = MACH_PORT_NULL;
        if (IORegistryEntryGetChildIterator(entry, plane, &iter) == KERN_SUCCESS && iter != MACH_PORT_NULL) {
            for (int guard = 0; guard < 1024; guard++) {
                io_object_t next = IOIteratorNext(iter);
                if (next == MACH_PORT_NULL) {
                    break;
                }
                if (!pt_io_entry_is_hidden(next)) {
                    *child = next;
                    IOObjectRelease(iter);
                    return KERN_SUCCESS;
                }
                IOObjectRelease(next);
            }
            IOObjectRelease(iter);
        }
        return kIOReturnNoDevice;
    }
    return kr;
}

static kern_return_t pt_IORegistryEntryGetParentEntry(io_registry_entry_t entry,
                                                      const io_name_t plane,
                                                      io_registry_entry_t *parent) {
    kern_return_t kr = IORegistryEntryGetParentEntry(entry, plane, parent);
    if (kr == KERN_SUCCESS && parent != NULL && *parent != MACH_PORT_NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_io_entry_is_hidden(*parent)) {
        io_registry_entry_t cur = *parent;
        *parent = MACH_PORT_NULL;
        for (int guard = 0; guard < 32; guard++) {
            io_registry_entry_t up = MACH_PORT_NULL;
            kern_return_t ukr = IORegistryEntryGetParentEntry(cur, plane, &up);
            IOObjectRelease(cur);
            if (ukr != KERN_SUCCESS || up == MACH_PORT_NULL) {
                return kIOReturnNoDevice;
            }
            if (!pt_io_entry_is_hidden(up)) {
                *parent = up;
                return KERN_SUCCESS;
            }
            cur = up;
        }
        IOObjectRelease(cur);
        return kIOReturnNoDevice;
    }
    return kr;
}

__attribute__((visibility("hidden"))) BOOL pt_is_hidden_audio_component(AudioComponent comp) {
    if (comp == NULL) {
        return NO;
    }
    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    if (AudioComponentGetDescription(comp, &desc) != noErr) {
        return NO;
    }
    if (desc.componentManufacturer != 'appl') {
        return YES;
    }
    switch (desc.componentType) {
        case 'auou':
            return (desc.componentSubType == 'ahal' ||
                    desc.componentSubType == 'def ' ||
                    desc.componentSubType == 'sys ' ||
                    desc.componentSubType == 'atap');
        case 'aumu':
            return (desc.componentSubType == 'dls ');
        case 'augn':
            return (desc.componentSubType == 'nrcv' ||
                    desc.componentSubType == 'ttsp');
        case 'aufx':
            return (desc.componentSubType == 'nsnd' ||
                    desc.componentSubType == 'sdly');
        case 'ausp':
            return (desc.componentSubType == 'mctk');
        case 'aupn':
            return YES;
        case 'aumx':
            return (desc.componentSubType == 'smxr' ||
                    desc.componentSubType == '3dmx');
        default:
            return NO;
    }
}

static AudioComponent _Nullable pt_AudioComponentFindNext(
    AudioComponent _Nullable inComponent,
    const AudioComponentDescription * _Nullable inDesc) {
    if (inDesc == NULL) {
        return NULL;
    }
    if (!pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return AudioComponentFindNext(inComponent, inDesc);
    }
    AudioComponent cur = inComponent;
    for (int guard = 0; guard < 4096; guard++) {
        cur = AudioComponentFindNext(cur, inDesc);
        if (cur == NULL) {
            return NULL;
        }
        if (!pt_is_hidden_audio_component(cur)) {
            return cur;
        }
    }
    return NULL;
}

static UInt32 pt_AudioComponentCount(const AudioComponentDescription * _Nullable inDesc) {
    if (inDesc == NULL) {
        return 0;
    }
    if (!pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return AudioComponentCount(inDesc);
    }
    UInt32 count = 0;
    AudioComponent cur = NULL;
    for (UInt32 guard = 0; guard < 4096U; guard++) {
        cur = AudioComponentFindNext(cur, inDesc);
        if (cur == NULL) {
            break;
        }
        if (!pt_is_hidden_audio_component(cur)) {
            count++;
        }
    }
    return count;
}

extern OSStatus pt_orig_AudioComponentInstanceNew(AudioComponent inComponent, AudioComponentInstance _Nullable *outInstance)
    __asm__("_AudioComponentInstanceNew") __attribute__((weak_import));
extern void pt_orig_AudioComponentInstantiate(AudioComponent inComponent,
                                              AudioComponentInstantiationOptions inOptions,
                                              void (^inCompletionHandler)(AudioComponentInstance _Nullable, OSStatus))
    __asm__("_AudioComponentInstantiate") __attribute__((weak_import));

static OSStatus pt_AudioComponentInstanceNew(AudioComponent inComponent, AudioComponentInstance _Nullable *outInstance) {
    if (&pt_orig_AudioComponentInstanceNew == NULL) {
        if (outInstance != NULL) {
            *outInstance = NULL;
        }
        return -3000; // kAudio_ParamError / component not found
    }
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_is_hidden_audio_component(inComponent)) {
        if (outInstance != NULL) {
            *outInstance = NULL;
        }
        return -3000;
    }
    return pt_orig_AudioComponentInstanceNew(inComponent, outInstance);
}

static void pt_AudioComponentInstantiate(AudioComponent inComponent,
                                         AudioComponentInstantiationOptions inOptions,
                                         void (^inCompletionHandler)(AudioComponentInstance _Nullable, OSStatus)) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_is_hidden_audio_component(inComponent)) {
        if (inCompletionHandler != nil) {
            inCompletionHandler(NULL, -3000);
        }
        return;
    }
    if (&pt_orig_AudioComponentInstantiate != NULL) {
        pt_orig_AudioComponentInstantiate(inComponent, inOptions, inCompletionHandler);
    } else if (inCompletionHandler != nil) {
        inCompletionHandler(NULL, -3000);
    }
}

static OSStatus pt_AudioUnitGetProperty(AudioUnit inUnit,
                                        AudioUnitPropertyID inID,
                                        AudioUnitScope inScope,
                                        AudioUnitElement inElement,
                                        void *outData,
                                        UInt32 *ioDataSize) {
    if (inID == 2000U &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (OSStatus)-10879; // kAudioUnitErr_InvalidProperty
    }
    return AudioUnitGetProperty(inUnit, inID, inScope, inElement, outData, ioDataSize);
}

static OSStatus pt_AudioUnitGetPropertyInfo(AudioUnit inUnit,
                                            AudioUnitPropertyID inID,
                                            AudioUnitScope inScope,
                                            AudioUnitElement inElement,
                                            UInt32 *outDataSize,
                                            Boolean *outWritable) {
    if (inID == 2000U &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (OSStatus)-10879; // kAudioUnitErr_InvalidProperty
    }
    return AudioUnitGetPropertyInfo(inUnit, inID, inScope, inElement, outDataSize, outWritable);
}

typedef NS_ENUM(NSInteger, pt_uttype_bundle_action_t) {
    PT_UTTYPE_BUNDLE_KEEP = 0,
    PT_UTTYPE_BUNDLE_REWRITE_MOBILECORETYPES = 1,
    PT_UTTYPE_BUNDLE_HIDE = 2,
};

static pt_uttype_bundle_action_t pt_classify_uttype_declaring_bundle(CFURLRef url, const void *caller) {
    if (url == NULL) {
        return PT_UTTYPE_BUNDLE_KEEP;
    }
    UInt8 raw[PATH_MAX];
    if (!CFURLGetFileSystemRepresentation(url, true, raw, sizeof(raw))) {
        return PT_UTTYPE_BUNDLE_KEEP;
    }
    const char *p = (const char *)raw;
    if (strncmp(p, "/System/Volumes/Data/", 21) == 0) {
        p += 20;
    }
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    if ((s_real_app_bundle_len > 0 &&
         pt_match_prefix_modulo_private(p, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) ||
        (s_real_data_container_len > 0 &&
         pt_match_prefix_modulo_private(p, s_real_data_container_dir, s_real_data_container_len) != NULL)) {
        return PT_UTTYPE_BUNDLE_KEEP;
    }
    if (strcasecmp(p, "/System/Library/CoreServices/CoreTypes.bundle") == 0 ||
        strncasecmp(p, "/System/Library/CoreServices/CoreTypes.bundle/", 46) == 0) {
        return PT_UTTYPE_BUNDLE_REWRITE_MOBILECORETYPES;
    }
    if (strstr(p, "DiskImageMounter.app") != NULL ||
        strstr(p, "Finder.app") != NULL ||
        strncmp(p, "/Applications/", 14) == 0 ||
        strncmp(p, "/System/Applications/", 21) == 0 ||
        strstr(p, "/Applications/") != NULL ||
        (strncmp(p, "/System/Library/CoreServices/", 29) == 0 && strstr(p, ".app") != NULL) ||
        pt_is_hidden_path(p, caller) ||
        pt_is_hidden_dyld_image_name(p)) {
        return PT_UTTYPE_BUNDLE_HIDE;
    }
    return PT_UTTYPE_BUNDLE_KEEP;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static CFURLRef _Nullable pt_UTTypeCopyDeclaringBundleURL(CFStringRef inUTI) CF_RETURNS_RETAINED {
    if (inUTI == NULL) {
        return NULL;
    }
    CFURLRef url = UTTypeCopyDeclaringBundleURL(inUTI);
    const void *caller = __builtin_return_address(0);
    if (url == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return url;
    }
    switch (pt_classify_uttype_declaring_bundle(url, caller)) {
        case PT_UTTYPE_BUNDLE_HIDE:
            CFRelease(url);
            return NULL;
        case PT_UTTYPE_BUNDLE_REWRITE_MOBILECORETYPES: {
            static const char kMobileCoreTypes[] = "/System/Library/CoreServices/MobileCoreTypes.bundle";
            CFURLRef mobile = CFURLCreateFromFileSystemRepresentation(
                kCFAllocatorDefault,
                (const UInt8 *)kMobileCoreTypes,
                (CFIndex)(sizeof(kMobileCoreTypes) - 1U),
                true);
            CFRelease(url);
            return mobile;
        }
        case PT_UTTYPE_BUNDLE_KEEP:
        default:
            return pt_sanitize_cfbundle_returned_url(url, caller);
    }
}

static CFDictionaryRef _Nullable pt_UTTypeCopyDeclaration(CFStringRef inUTI) CF_RETURNS_RETAINED {
    if (inUTI == NULL) {
        return NULL;
    }
    CFDictionaryRef decl = UTTypeCopyDeclaration(inUTI);
    const void *caller = __builtin_return_address(0);
    if (decl == NULL ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return decl;
    }
    CFURLRef bundleURL = UTTypeCopyDeclaringBundleURL(inUTI);
    if (bundleURL != NULL) {
        pt_uttype_bundle_action_t act = pt_classify_uttype_declaring_bundle(bundleURL, caller);
        CFRelease(bundleURL);
        if (act == PT_UTTYPE_BUNDLE_HIDE) {
            CFRelease(decl);
            return NULL;
        }
    }
    return decl;
}

#pragma clang diagnostic pop

__attribute__((visibility("hidden")))
float pt_get_shared_spoofed_battery_level(void) {
    static uint64_t s_start_sec = 0;
    static uint32_t s_seed_pct = 82U;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        struct timespec ts;
        if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0 && ts.tv_sec > 0) {
            s_start_sec = (uint64_t)ts.tv_sec;
        }
        pt_ensure_bundle_path_map();
        const char *seed = (s_real_app_bundle_len > 0) ? s_real_app_bundle_dir : "playtools";
        uint32_t h = 2166136261U;
        for (const unsigned char *p = (const unsigned char *)seed; *p != '\0'; p++) {
            h ^= (uint32_t)(*p);
            h *= 16777619U;
        }
        s_seed_pct = 76U + (h % 12U);
    });
    uint64_t elapsed_sec = 0;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &now) == 0 &&
        now.tv_sec > 0 && (uint64_t)now.tv_sec >= s_start_sec) {
        elapsed_sec = (uint64_t)now.tv_sec - s_start_sec;
    }
    uint64_t steps = elapsed_sec / 420ULL;
    const int32_t span = 20; // [68..87] inclusive
    int32_t base_off = (int32_t)(s_seed_pct - 68U);
    int32_t cycle = (int32_t)(steps % (uint64_t)(2 * (span - 1)));
    int32_t pos = base_off - cycle;
    while (pos < 0 || pos >= span) {
        if (pos < 0) {
            pos = -pos;
        }
        if (pos >= span) {
            pos = 2 * (span - 1) - pos;
        }
    }
    int32_t pct = 68 + pos;
    if (pct < 68) pct = 68;
    if (pct > 87) pct = 87;
    return (float)pct / 100.0f;
}

static CFDictionaryRef pt_get_spoofed_iops_battery_dict(void) {
    static os_unfair_lock s_iops_lock = OS_UNFAIR_LOCK_INIT;
    static CFDictionaryRef s_dicts[20] = {0};
    int32_t cur_cap = pt_get_clamped_battery_percent();
    size_t idx = (size_t)(cur_cap - 68);
    os_unfair_lock_lock(&s_iops_lock);
    CFDictionaryRef cached = s_dicts[idx];
    os_unfair_lock_unlock(&s_iops_lock);
    if (cached != NULL) {
        return cached;
    }

    int32_t max_cap = 100, time_to_empty = 300, neg_one = -1;
    CFNumberRef curNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &cur_cap);
    CFNumberRef maxNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &max_cap);
    CFNumberRef emptyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &time_to_empty);
    CFNumberRef negNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &neg_one);
    const void *keys[] = {
        CFSTR("Name"), CFSTR("Type"), CFSTR("Transport Type"), CFSTR("Is Present"),
        CFSTR("Power Source State"), CFSTR("Current Capacity"), CFSTR("Max Capacity"),
        CFSTR("Is Charging"), CFSTR("Is Charged"), CFSTR("Time to Empty"), CFSTR("Time to Full Charge"),
    };
    const void *vals[] = {
        CFSTR("InternalBattery-0"), CFSTR("InternalBattery"), CFSTR("Internal"), kCFBooleanTrue,
        CFSTR("Battery Power"), curNum, maxNum,
        kCFBooleanFalse, kCFBooleanFalse, emptyNum, negNum,
    };
    CFDictionaryRef built = CFDictionaryCreate(kCFAllocatorDefault, keys, vals,
                                               (CFIndex)(sizeof(keys) / sizeof(keys[0])),
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    if (curNum != NULL) CFRelease(curNum);
    if (maxNum != NULL) CFRelease(maxNum);
    if (emptyNum != NULL) CFRelease(emptyNum);
    if (negNum != NULL) CFRelease(negNum);
    if (built == NULL) {
        return NULL;
    }
    CFDictionaryRef to_release = NULL;
    os_unfair_lock_lock(&s_iops_lock);
    if (s_dicts[idx] == NULL) {
        s_dicts[idx] = built;
        cached = built;
    } else {
        cached = s_dicts[idx];
        to_release = built;
    }
    os_unfair_lock_unlock(&s_iops_lock);
    if (to_release != NULL) {
        CFRelease(to_release);
    }
    return cached;
}

static CFArrayRef pt_create_spoofed_iops_array(void) CF_RETURNS_RETAINED {
    CFDictionaryRef batt = pt_get_spoofed_iops_battery_dict();
    if (batt != NULL) {
        const void *items[1] = { batt };
        return CFArrayCreate(kCFAllocatorDefault, items, 1, &kCFTypeArrayCallBacks);
    }
    return CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
}

extern CFTypeRef IOPSCopyPowerSourcesInfo(void);
extern CFArrayRef IOPSCopyPowerSourcesList(CFTypeRef blob);
extern CFDictionaryRef IOPSGetPowerSourceDescription(CFTypeRef blob, CFTypeRef ps);
extern CFStringRef IOPSGetProvidingPowerSourceType(CFTypeRef snapshot);
extern CFTimeInterval IOPSGetTimeRemainingEstimate(void);
extern Boolean IOPSDrawingUnlimitedPower(void);
extern CFDictionaryRef IOPSCopyExternalPowerAdapterDetails(void);
extern CFArrayRef IOPSCopyPowerSourcesByType(int type);
extern IOReturn pt_orig_IOPSGetPercentRemaining(int *percent, bool *isCharging, bool *isFinisher)
    __asm__("_IOPSGetPercentRemaining") __attribute__((weak_import));

static CFTypeRef pt_IOPSCopyPowerSourcesInfo(void) CF_RETURNS_RETAINED {
    return pt_is_app_bypass_caller(__builtin_return_address(0))
        ? pt_create_spoofed_iops_array()
        : IOPSCopyPowerSourcesInfo();
}

static CFArrayRef pt_IOPSCopyPowerSourcesList(CFTypeRef blob) CF_RETURNS_RETAINED {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        if (blob != NULL && CFGetTypeID(blob) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)blob) > 0) {
            return CFArrayCreateCopy(kCFAllocatorDefault, (CFArrayRef)blob);
        }
        return pt_create_spoofed_iops_array();
    }
    return IOPSCopyPowerSourcesList(blob);
}

static CFDictionaryRef pt_IOPSGetPowerSourceDescription(CFTypeRef blob, CFTypeRef ps) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return (ps != NULL && CFGetTypeID(ps) == CFDictionaryGetTypeID())
            ? (CFDictionaryRef)ps
            : pt_get_spoofed_iops_battery_dict();
    }
    return IOPSGetPowerSourceDescription(blob, ps);
}

static CFStringRef pt_IOPSGetProvidingPowerSourceType(CFTypeRef snapshot) {
    return pt_is_app_bypass_caller(__builtin_return_address(0)) ? CFSTR("Battery Power") : IOPSGetProvidingPowerSourceType(snapshot);
}

static CFTimeInterval pt_IOPSGetTimeRemainingEstimate(void) {
    return pt_is_app_bypass_caller(__builtin_return_address(0)) ? 18000.0 : IOPSGetTimeRemainingEstimate();
}

static Boolean pt_IOPSDrawingUnlimitedPower(void) {
    return pt_is_app_bypass_caller(__builtin_return_address(0)) ? false : IOPSDrawingUnlimitedPower();
}

static CFDictionaryRef pt_IOPSCopyExternalPowerAdapterDetails(void) CF_RETURNS_RETAINED {
    return pt_is_app_bypass_caller(__builtin_return_address(0)) ? NULL : IOPSCopyExternalPowerAdapterDetails();
}

static CFArrayRef pt_IOPSCopyPowerSourcesByType(int type) CF_RETURNS_RETAINED {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return (type != 0)
            ? CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks)
            : pt_create_spoofed_iops_array();
    }
    return IOPSCopyPowerSourcesByType(type);
}

static IOReturn pt_IOPSGetPercentRemaining(int *percent, bool *isCharging, bool *isFinisher) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        if (percent != NULL) *percent = (int)pt_get_clamped_battery_percent();
        if (isCharging != NULL) *isCharging = false;
        if (isFinisher != NULL) *isFinisher = false;
        return kIOReturnSuccess;
    }
    return (&pt_orig_IOPSGetPercentRemaining != NULL) ? pt_orig_IOPSGetPercentRemaining(percent, isCharging, isFinisher) : kIOReturnUnsupported;
}

extern CFTypeRef MGCopyAnswer(CFStringRef question, CFDictionaryRef options) __attribute__((weak_import));
extern CFTypeRef MGCopyAnswerWithError(CFStringRef question, CFDictionaryRef options, int *outError) __attribute__((weak_import));
extern CFDictionaryRef MGCopyMultipleAnswers(CFArrayRef questions, CFDictionaryRef options) __attribute__((weak_import));
extern bool MGGetBoolAnswer(CFStringRef question) __attribute__((weak_import));
extern int32_t MGGetSInt32Answer(CFStringRef question, int32_t defaultVal) __attribute__((weak_import));
extern int64_t MGGetSInt64Answer(CFStringRef question, int64_t defaultVal) __attribute__((weak_import));
extern float MGGetFloat32Answer(CFStringRef question, float defaultVal) __attribute__((weak_import));
extern CFStringRef MGGetStringAnswer(CFStringRef question) __attribute__((weak_import)) CF_RETURNS_RETAINED;
extern int32_t MGGetProductType(void) __attribute__((weak_import));
extern bool MGIsQuestionValid(CFStringRef question) __attribute__((weak_import));

static void pt_mg_format_deterministic_ids(char *out_serial, size_t ser_sz, char *out_udid, size_t udid_sz) {
    pt_ensure_bundle_path_map();
    pt_ensure_data_container_map();
    const char *seed = (s_real_data_container_len > 0) ? s_real_data_container_dir :
                       ((s_real_app_bundle_len > 0) ? s_real_app_bundle_dir : "playcover");
    uint64_t h1 = 14695981039346656037ULL;
    uint64_t h2 = 0x9e3779b97f4a7c15ULL;
    for (const unsigned char *p = (const unsigned char *)seed; *p != '\0'; p++) {
        h1 = (h1 ^ (uint64_t)(*p)) * 1099511628211ULL;
        h2 = (h2 * 6364136223846793005ULL) ^ ((uint64_t)(*p) + 0x517cc1b727220a95ULL);
    }
    if (out_serial != NULL && ser_sz > 0) {
        static const char kAlphaNum[] = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ";
        char tmp[13];
        uint64_t v = h1;
        for (int i = 0; i < 12; i++) {
            tmp[i] = kAlphaNum[v % (sizeof(kAlphaNum) - 1)];
            v = (v >> 5) ^ (v * 2654435761ULL);
        }
        tmp[12] = '\0';
        strlcpy(out_serial, tmp, ser_sz);
    }
    if (out_udid != NULL && udid_sz > 0) {
        snprintf(out_udid, udid_sz, "0000%04X-%016llX",
                 (unsigned int)pt_mg_chip_id(pt_get_active_device_profile()),
                 (unsigned long long)h2);
    }
}

#define PT_MG_FAST_CACHE_SLOTS 64U

typedef struct {
    char key[64];
    CFStringRef val;
} pt_mg_fast_str_entry_t;

static os_unfair_lock s_mg_str_cache_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_mg_str_cache = NULL;
static pt_mg_fast_str_entry_t s_mg_fast_str_cache[PT_MG_FAST_CACHE_SLOTS];

static CFStringRef pt_mg_cached_cfstring(const char *key_tag, const char *cstr) {
    if (key_tag == NULL) {
        return NULL;
    }
    size_t klen = strnlen(key_tag, 64U);
    if (klen > 0U && klen < 64U) {
        uint32_t h = 2166136261U;
        for (size_t i = 0; i < klen; i++) {
            h = (h ^ (uint8_t)key_tag[i]) * 16777619U;
        }
        uint32_t base = h & (PT_MG_FAST_CACHE_SLOTS - 1U);
        os_unfair_lock_lock(&s_mg_str_cache_lock);
        for (uint32_t p = 0; p < 8U; p++) {
            pt_mg_fast_str_entry_t *e = &s_mg_fast_str_cache[(base + p) & (PT_MG_FAST_CACHE_SLOTS - 1U)];
            if (e->val == NULL) {
                CFStringRef created = (cstr != NULL) ? CFStringCreateWithCString(kCFAllocatorDefault, cstr, kCFStringEncodingUTF8) : NULL;
                if (created != NULL) {
                    memcpy(e->key, key_tag, klen + 1U);
                    e->val = created;
                }
                os_unfair_lock_unlock(&s_mg_str_cache_lock);
                return created;
            }
            if (strcmp(e->key, key_tag) == 0) {
                CFStringRef hit = e->val;
                os_unfair_lock_unlock(&s_mg_str_cache_lock);
                return hit;
            }
        }
        os_unfair_lock_unlock(&s_mg_str_cache_lock);
    }
    if (cstr == NULL) {
        return NULL;
    }
    os_unfair_lock_lock(&s_mg_str_cache_lock);
    if (s_mg_str_cache == NULL) {
        s_mg_str_cache = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    CFStringRef val = NULL;
    if (s_mg_str_cache != NULL) {
        CFStringRef kref = CFStringCreateWithCString(kCFAllocatorDefault, key_tag, kCFStringEncodingUTF8);
        if (kref != NULL) {
            val = (CFStringRef)CFDictionaryGetValue(s_mg_str_cache, kref);
            if (val == NULL) {
                val = CFStringCreateWithCString(kCFAllocatorDefault, cstr, kCFStringEncodingUTF8);
                if (val != NULL) {
                    CFDictionarySetValue(s_mg_str_cache, kref, val);
                    CFRelease(val);
                }
            }
            CFRelease(kref);
        }
    }
    os_unfair_lock_unlock(&s_mg_str_cache_lock);
    return val;
}

typedef enum {
    PT_MG_UNKNOWN = 0,
    PT_MG_PRODUCT_TYPE,
    PT_MG_HW_MODEL_STR,
    PT_MG_HARDWARE_PLATFORM,
    PT_MG_DEVICE_CLASS_NAME,
    PT_MG_PRODUCT_NAME,
    PT_MG_PRODUCT_VERSION,
    PT_MG_BUILD_VERSION,
    PT_MG_MODEL_NUMBER,
    PT_MG_REGULATORY_MODEL,
    PT_MG_MARKETING_NAME,
    PT_MG_SERIAL_NUMBER,
    PT_MG_UNIQUE_DEVICE_ID,
    PT_MG_CHIP_ID,
    PT_MG_BOARD_ID,
    PT_MG_DEVICE_FAMILY,
    PT_MG_DEVICE_CLASS_NUMBER,
    PT_MG_UI_IDIOM,
    PT_MG_IS_IPAD,
    PT_MG_IS_IPHONE,
    PT_MG_TRUE,
    PT_MG_FALSE,
    PT_MG_BATTERY_CAP,
    PT_MG_TOUCH_ID,
    PT_MG_PEARL_ID,
    PT_MG_NOT_IPAD,
    PT_MG_SCREEN_W,
    PT_MG_SCREEN_H,
    PT_MG_SCREEN_SCALE,
    PT_MG_SCREEN_DIMS,
    PT_MG_CPU_ARCH,
    PT_MG_ARTWORK_TRAITS,
    PT_MG_NULL_INVALID,
    PT_MG_NULL_VALID,
} pt_mg_key_kind_t;

static NSDictionary<NSString *, NSNumber *> *pt_mg_key_kind_map(void) {
    static NSDictionary<NSString *, NSNumber *> *s_map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        static const struct { const char *name; pt_mg_key_kind_t kind; } kSpecs[] = {
            { "ProductType", PT_MG_PRODUCT_TYPE }, { "ThinningProductType", PT_MG_PRODUCT_TYPE },
            { "HWModelStr", PT_MG_HW_MODEL_STR }, { "HardwarePlatform", PT_MG_HARDWARE_PLATFORM },
            { "DeviceClass", PT_MG_DEVICE_CLASS_NAME }, { "DeviceName", PT_MG_DEVICE_CLASS_NAME },
            { "UserAssignedDeviceName", PT_MG_DEVICE_CLASS_NAME }, { "ComputerName", PT_MG_DEVICE_CLASS_NAME },
            { "ProductName", PT_MG_PRODUCT_NAME }, { "ProductVersion", PT_MG_PRODUCT_VERSION },
            { "BuildVersion", PT_MG_BUILD_VERSION }, { "ProductBuildVersion", PT_MG_BUILD_VERSION },
            { "ModelNumber", PT_MG_MODEL_NUMBER }, { "RegulatoryModelNumber", PT_MG_REGULATORY_MODEL },
            { "marketing-name", PT_MG_MARKETING_NAME }, { "SerialNumber", PT_MG_SERIAL_NUMBER },
            { "UniqueDeviceID", PT_MG_UNIQUE_DEVICE_ID }, { "ChipID", PT_MG_CHIP_ID },
            { "BoardId", PT_MG_BOARD_ID }, { "DeviceFamily", PT_MG_DEVICE_FAMILY },
            { "SupportedDeviceFamilies", PT_MG_DEVICE_FAMILY }, { "DeviceClassNumber", PT_MG_DEVICE_CLASS_NUMBER },
            { "UserInterfaceIdiom", PT_MG_UI_IDIOM }, { "ipad", PT_MG_IS_IPAD }, { "iphone", PT_MG_IS_IPHONE },
            { "HasBattery", PT_MG_TRUE }, { "BatteryCurrentCapacity", PT_MG_BATTERY_CAP },
            { "BatteryIsCharging", PT_MG_FALSE }, { "ExternalPowerSourceConnected", PT_MG_FALSE },
            { "TouchIDCapability", PT_MG_TOUCH_ID }, { "HasMesa", PT_MG_TOUCH_ID },
            { "PearlIDCapability", PT_MG_PEARL_ID }, { "HasPearl", PT_MG_PEARL_ID },
            { "main-screen-width", PT_MG_SCREEN_W }, { "main-screen-height", PT_MG_SCREEN_H },
            { "main-screen-scale", PT_MG_SCREEN_SCALE }, { "ScreenDimensions", PT_MG_SCREEN_DIMS },
            { "HasBaseband", PT_MG_NOT_IPAD }, { "VibratorCapability", PT_MG_NOT_IPAD },
            { "CPUArchitecture", PT_MG_CPU_ARCH }, { "apple-internal-install", PT_MG_FALSE },
            { "has-si-dev-tree", PT_MG_FALSE }, { "InternalBuild", PT_MG_FALSE },
            { "ArtworkTraits", PT_MG_ARTWORK_TRAITS }, { "CompatibleDeviceFallback", PT_MG_NULL_INVALID },
            { "DieId", PT_MG_NULL_VALID }, { "UniqueChipID", PT_MG_NULL_VALID }, { "SysCfgDict", PT_MG_NULL_VALID },
        };
        NSMutableDictionary<NSString *, NSNumber *> *map =
            [NSMutableDictionary dictionaryWithCapacity:(sizeof(kSpecs) / sizeof(kSpecs[0])) * 2];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        for (size_t i = 0; i < sizeof(kSpecs) / sizeof(kSpecs[0]); i++) {
            NSString *canonical = [NSString stringWithUTF8String:kSpecs[i].name];
            NSNumber *kindNum = @(kSpecs[i].kind);
            map[canonical] = kindNum;
            NSString *prefixed = [@"MGCopyAnswer" stringByAppendingString:canonical];
            const char *utf8 = [prefixed UTF8String];
            if (utf8 == NULL) {
                continue;
            }
            uint8_t digest[CC_MD5_DIGEST_LENGTH];
            CC_MD5(utf8, (CC_LONG)strlen(utf8), digest);
            NSString *b64 = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
            while ([b64 hasSuffix:@"="]) {
                b64 = [b64 substringToIndex:b64.length - 1];
            }
            if (b64.length == 22) {
                map[b64] = kindNum;
            }
        }
#pragma clang diagnostic pop
        s_map = [map copy];
    });
    return s_map;
}

static pt_mg_key_kind_t pt_mg_resolve_key_kind(CFStringRef question) {
    if (question == NULL) {
        return PT_MG_UNKNOWN;
    }
    NSNumber *n = pt_mg_key_kind_map()[(__bridge NSString *)question];
    return (n != nil) ? (pt_mg_key_kind_t)[n integerValue] : PT_MG_UNKNOWN;
}

static BOOL pt_mg_lookup_spoofed(CFStringRef question, CFTypeRef *out_retained) {
    if (question == NULL || out_retained == NULL) {
        return NO;
    }
    *out_retained = NULL;
    pt_mg_key_kind_t kind = pt_mg_resolve_key_kind(question);
    if (kind == PT_MG_UNKNOWN) {
        return NO;
    }
    const pt_device_profile_t *profile = pt_get_active_device_profile();
    #define PT_MG_RET_CSTR(cstr) do { CFStringRef s = pt_mg_cached_cfstring((cstr), (cstr)); *out_retained = (s != NULL) ? CFRetain(s) : NULL; return YES; } while (0)
    #define PT_MG_RET_CFSTR(s)   do { *out_retained = CFRetain(s); return YES; } while (0)
    #define PT_MG_RET_BOOL(cond) do { *out_retained = CFRetain((cond) ? kCFBooleanTrue : kCFBooleanFalse); return YES; } while (0)
    #define PT_MG_RET_S32(val)   do { int32_t v = (int32_t)(val); *out_retained = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v); return YES; } while (0)

    switch (kind) {
        case PT_MG_PRODUCT_TYPE:      PT_MG_RET_CSTR(profile->model);
        case PT_MG_HW_MODEL_STR:      PT_MG_RET_CSTR(profile->oem_id);
        case PT_MG_HARDWARE_PLATFORM: PT_MG_RET_CSTR((profile->soc_code != NULL) ? profile->soc_code : "t8103");
        case PT_MG_DEVICE_CLASS_NAME: PT_MG_RET_CFSTR(profile->is_ipad ? CFSTR("iPad") : CFSTR("iPhone"));
        case PT_MG_PRODUCT_NAME:      PT_MG_RET_CFSTR(CFSTR("iPhone OS"));
        case PT_MG_PRODUCT_VERSION: {
            const char *ver = NULL;
            pt_get_effective_ios_version_and_build(&ver, NULL);
            PT_MG_RET_CSTR(ver);
        }
        case PT_MG_BUILD_VERSION: {
            const char *bld = NULL;
            pt_get_effective_ios_version_and_build(NULL, &bld);
            PT_MG_RET_CSTR(bld);
        }
        case PT_MG_MODEL_NUMBER:      PT_MG_RET_CSTR(profile->model_number);
        case PT_MG_REGULATORY_MODEL:  PT_MG_RET_CSTR(profile->regulatory_model);
        case PT_MG_MARKETING_NAME:    PT_MG_RET_CSTR(profile->marketing_name);
        case PT_MG_CPU_ARCH:          PT_MG_RET_CSTR((strcmp(profile->model, "iPad6,7") == 0) ? "arm64" : "arm64e");
        case PT_MG_SERIAL_NUMBER: {
            CFStringRef s = pt_mg_cached_cfstring("SerialNumber", NULL);
            if (s == NULL) {
                char ser[32];
                pt_mg_format_deterministic_ids(ser, sizeof(ser), NULL, 0);
                s = pt_mg_cached_cfstring("SerialNumber", ser);
            }
            *out_retained = (s != NULL) ? CFRetain(s) : NULL;
            return YES;
        }
        case PT_MG_UNIQUE_DEVICE_ID: {
            char tag[96];
            snprintf(tag, sizeof(tag), "UDID:%s", profile->model);
            CFStringRef s = pt_mg_cached_cfstring(tag, NULL);
            if (s == NULL) {
                char udid[64];
                pt_mg_format_deterministic_ids(NULL, 0, udid, sizeof(udid));
                s = pt_mg_cached_cfstring(tag, udid);
            }
            *out_retained = (s != NULL) ? CFRetain(s) : NULL;
            return YES;
        }
        case PT_MG_CHIP_ID:           PT_MG_RET_S32(pt_mg_chip_id(profile));
        case PT_MG_BOARD_ID:          PT_MG_RET_S32(profile->board_id);
        case PT_MG_DEVICE_CLASS_NUMBER: PT_MG_RET_S32(profile->is_ipad ? 3 : 1);
        case PT_MG_UI_IDIOM:          PT_MG_RET_S32(profile->is_ipad ? 1 : 0);
        case PT_MG_BATTERY_CAP:       PT_MG_RET_S32(pt_get_clamped_battery_percent());
        case PT_MG_SCREEN_W:          PT_MG_RET_S32(profile->native_width);
        case PT_MG_SCREEN_H:          PT_MG_RET_S32(profile->native_height);
        case PT_MG_SCREEN_SCALE: {
            double sc = profile->native_scale;
            *out_retained = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &sc);
            return YES;
        }
        case PT_MG_IS_IPAD:           PT_MG_RET_BOOL(profile->is_ipad);
        case PT_MG_IS_IPHONE:
        case PT_MG_NOT_IPAD:          PT_MG_RET_BOOL(!profile->is_ipad);
        case PT_MG_TRUE:              PT_MG_RET_BOOL(YES);
        case PT_MG_FALSE:             PT_MG_RET_BOOL(NO);
        case PT_MG_TOUCH_ID:          PT_MG_RET_BOOL(!profile->has_face_id);
        case PT_MG_PEARL_ID:          PT_MG_RET_BOOL(profile->has_face_id);
        case PT_MG_DEVICE_FAMILY:
            *out_retained = CFBridgingRetain(@[ @(profile->is_ipad ? 2 : 1) ]);
            return YES;
        case PT_MG_SCREEN_DIMS:
            *out_retained = CFBridgingRetain(@{
                @"Width": @((int32_t)profile->native_width),
                @"Height": @((int32_t)profile->native_height),
            });
            return YES;
        case PT_MG_ARTWORK_TRAITS:
            *out_retained = CFBridgingRetain(@{
                @"ArtworkDeviceIdiom": profile->is_ipad ? @"ipad" : @"iphone",
                @"ArtworkDeviceProductDescription": [NSString stringWithUTF8String:profile->marketing_name],
                @"ArtworkDisplayGamut": (strcmp(profile->model, "iPad6,7") == 0) ? @"sRGB" : @"P3",
                @"ArtworkScaleFactor": @((int)profile->native_scale),
            });
            return YES;
        case PT_MG_NULL_INVALID:
        case PT_MG_NULL_VALID:
            *out_retained = NULL;
            return YES;
        case PT_MG_UNKNOWN:
        default:
            return NO;
    }
    #undef PT_MG_RET_CSTR
    #undef PT_MG_RET_CFSTR
    #undef PT_MG_RET_BOOL
    #undef PT_MG_RET_S32
}

static CFTypeRef pt_mg_copy_answer_common(CFStringRef question,
                                          CFDictionaryRef options,
                                          BOOL with_error,
                                          int *outError,
                                          const void *caller) CF_RETURNS_RETAINED {
    BOOL app_caller = pt_is_app_bypass_caller(caller);
    if (app_caller) {
        CFTypeRef spoofed = NULL;
        if (pt_mg_lookup_spoofed(question, &spoofed)) {
            if (with_error && outError != NULL) {
                *outError = (spoofed != NULL) ? 0 : -1;
            }
            return spoofed;
        }
    }
    CFTypeRef orig = NULL;
    if (with_error) {
        if (MGCopyAnswerWithError != NULL) {
            orig = MGCopyAnswerWithError(question, options, outError);
        } else {
            if (outError != NULL) {
                *outError = -1;
            }
            return NULL;
        }
    } else if (MGCopyAnswer != NULL) {
        orig = MGCopyAnswer(question, options);
    }
    if (app_caller && orig != NULL) {
        CFTypeRef san = pt_create_sanitized_ioreg_cfvalue_if_changed(orig, question, kCFAllocatorDefault, 0);
        if (san != NULL) {
            CFRelease(orig);
            return san;
        }
    }
    return orig;
}

__attribute__((visibility("hidden"))) CFTypeRef pt_MGCopyAnswer(CFStringRef question, CFDictionaryRef options) {
    return pt_mg_copy_answer_common(question, options, NO, NULL, __builtin_return_address(0));
}

__attribute__((visibility("hidden"))) CFTypeRef pt_MGCopyAnswerWithError(CFStringRef question, CFDictionaryRef options, int *outError) {
    return pt_mg_copy_answer_common(question, options, YES, outError, __builtin_return_address(0));
}

__attribute__((visibility("hidden"))) CFDictionaryRef pt_MGCopyMultipleAnswers(CFArrayRef questions, CFDictionaryRef options) {
    if (!pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return (MGCopyMultipleAnswers != NULL) ? MGCopyMultipleAnswers(questions, options) : NULL;
    }
    if (questions == NULL) {
        return NULL;
    }
    CFDictionaryRef orig = (MGCopyMultipleAnswers != NULL) ? MGCopyMultipleAnswers(questions, options) : NULL;
    NSMutableDictionary *result = (orig != NULL) ? [(__bridge NSDictionary *)orig mutableCopy] : [NSMutableDictionary dictionary];
    if (orig != NULL) {
        CFRelease(orig);
    }
    for (id q in (__bridge NSArray *)questions) {
        if (![q isKindOfClass:[NSString class]]) {
            continue;
        }
        CFTypeRef spoofed = NULL;
        if (pt_mg_lookup_spoofed((__bridge CFStringRef)q, &spoofed)) {
            if (spoofed != NULL) {
                result[q] = (__bridge_transfer id)spoofed;
            } else {
                [result removeObjectForKey:q];
            }
        } else if (result[q] != nil) {
            CFTypeRef san = pt_create_sanitized_ioreg_cfvalue_if_changed(
                (__bridge CFTypeRef)result[q], (__bridge CFStringRef)q, kCFAllocatorDefault, 0);
            if (san != NULL) {
                result[q] = (__bridge_transfer id)san;
            }
        }
    }
    return (__bridge_retained CFDictionaryRef)[result copy];
}

__attribute__((visibility("hidden"))) bool pt_MGGetBoolAnswer(CFStringRef question) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        CFTypeRef spoofed = NULL;
        if (pt_mg_lookup_spoofed(question, &spoofed)) {
            pt_shield_hit(PT_SHIELD_MOBILEGESTALT_SPOOFED);
            bool res = (spoofed != NULL && CFGetTypeID(spoofed) == CFBooleanGetTypeID())
                ? CFBooleanGetValue((CFBooleanRef)spoofed)
                : false;
            if (spoofed != NULL) CFRelease(spoofed);
            return res;
        }
    }
    return (MGGetBoolAnswer != NULL) ? MGGetBoolAnswer(question) : false;
}

#define PT_DEF_MG_NUM_HOOK(fn_name, orig_fn, ctype, cf_num_type)                          \
__attribute__((visibility("hidden"))) ctype fn_name(CFStringRef question, ctype defaultVal) { \
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {                           \
        CFTypeRef spoofed = NULL;                                                         \
        if (pt_mg_lookup_spoofed(question, &spoofed)) {                                   \
            pt_shield_hit(PT_SHIELD_MOBILEGESTALT_SPOOFED);                               \
            ctype res = defaultVal;                                                       \
            if (spoofed != NULL) {                                                        \
                if (CFGetTypeID(spoofed) == CFNumberGetTypeID()) {                        \
                    CFNumberGetValue((CFNumberRef)spoofed, cf_num_type, &res);            \
                }                                                                         \
                CFRelease(spoofed);                                                       \
            }                                                                             \
            return res;                                                                   \
        }                                                                                 \
    }                                                                                     \
    return (orig_fn != NULL) ? orig_fn(question, defaultVal) : defaultVal;                \
}

PT_DEF_MG_NUM_HOOK(pt_MGGetSInt32Answer, MGGetSInt32Answer, int32_t, kCFNumberSInt32Type)
PT_DEF_MG_NUM_HOOK(pt_MGGetSInt64Answer, MGGetSInt64Answer, int64_t, kCFNumberSInt64Type)
PT_DEF_MG_NUM_HOOK(pt_MGGetFloat32Answer, MGGetFloat32Answer, float, kCFNumberFloat32Type)

__attribute__((visibility("hidden"))) CFStringRef pt_MGGetStringAnswer(CFStringRef question) CF_RETURNS_RETAINED {
    BOOL app_caller = pt_is_app_bypass_caller(__builtin_return_address(0));
    if (app_caller) {
        CFTypeRef spoofed = NULL;
        if (pt_mg_lookup_spoofed(question, &spoofed)) {
            pt_shield_hit(PT_SHIELD_MOBILEGESTALT_SPOOFED);
            if (spoofed != NULL && CFGetTypeID(spoofed) != CFStringGetTypeID()) {
                CFRelease(spoofed);
                return NULL;
            }
            return (CFStringRef)spoofed;
        }
    }
    CFStringRef orig = (MGGetStringAnswer != NULL) ? MGGetStringAnswer(question) : NULL;
    if (app_caller && orig != NULL) {
        CFTypeRef san = pt_create_sanitized_ioreg_cfvalue_if_changed(orig, question, kCFAllocatorDefault, 0);
        if (san != NULL) {
            CFRelease(orig);
            if (CFGetTypeID(san) == CFStringGetTypeID()) {
                return (CFStringRef)san;
            }
            CFRelease(san);
            return NULL;
        }
    }
    return orig;
}

__attribute__((visibility("hidden"))) int32_t pt_MGGetProductType(void) {
    if (pt_is_app_bypass_caller(__builtin_return_address(0))) {
        return (int32_t)pt_get_active_device_profile()->mg_product_type;
    }
    return (MGGetProductType != NULL) ? MGGetProductType() : 0;
}

__attribute__((visibility("hidden"))) bool pt_MGIsQuestionValid(CFStringRef question) {
    if (question != NULL && pt_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_mg_key_kind_t kind = pt_mg_resolve_key_kind(question);
        if (kind == PT_MG_NULL_VALID) return true;
        if (kind == PT_MG_NULL_INVALID) return false;
        if (kind != PT_MG_UNKNOWN) return true;
    }
    return (MGIsQuestionValid != NULL) ? MGIsQuestionValid(question) : false;
}

PT_INTERPOSE(pt_IORegistryEntryCreateCFProperty, IORegistryEntryCreateCFProperty)
PT_INTERPOSE(pt_IORegistryEntrySearchCFProperty, IORegistryEntrySearchCFProperty)
PT_INTERPOSE(pt_IORegistryEntryCreateCFProperties, IORegistryEntryCreateCFProperties)
PT_INTERPOSE_WEAK_NAMED(pt_IORegistryEntryGetProperty, pt_orig_IORegistryEntryGetProperty, "IORegistryEntryGetProperty")
PT_INTERPOSE(pt_IORegistryEntryGetPath, IORegistryEntryGetPath)
PT_INTERPOSE(pt_IORegistryEntryCopyPath, IORegistryEntryCopyPath)
PT_INTERPOSE(pt_IOServiceGetMatchingService, IOServiceGetMatchingService)
PT_INTERPOSE(pt_IOServiceGetMatchingServices, IOServiceGetMatchingServices)
PT_INTERPOSE(pt_IOObjectGetClass, IOObjectGetClass)
PT_INTERPOSE(pt_IOObjectCopyClass, IOObjectCopyClass)
PT_INTERPOSE(pt_IOObjectCopySuperclassForClass, IOObjectCopySuperclassForClass)
PT_INTERPOSE(pt_IOObjectCopyBundleIdentifierForClass, IOObjectCopyBundleIdentifierForClass)
PT_INTERPOSE(pt_IOIteratorNext, IOIteratorNext)
PT_INTERPOSE(pt_AudioComponentFindNext, AudioComponentFindNext)
PT_INTERPOSE(pt_AudioComponentCount, AudioComponentCount)
PT_INTERPOSE_WEAK_NAMED(pt_AudioComponentInstanceNew, pt_orig_AudioComponentInstanceNew, "AudioComponentInstanceNew")
PT_INTERPOSE_WEAK_NAMED(pt_AudioComponentInstantiate, pt_orig_AudioComponentInstantiate, "AudioComponentInstantiate")
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_UTTypeCopyDeclaringBundleURL, UTTypeCopyDeclaringBundleURL)
PT_INTERPOSE(pt_UTTypeCopyDeclaration, UTTypeCopyDeclaration)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_IOPSCopyPowerSourcesInfo, IOPSCopyPowerSourcesInfo)
PT_INTERPOSE(pt_IOPSCopyPowerSourcesList, IOPSCopyPowerSourcesList)
PT_INTERPOSE(pt_IOPSGetPowerSourceDescription, IOPSGetPowerSourceDescription)
PT_INTERPOSE(pt_IOPSGetProvidingPowerSourceType, IOPSGetProvidingPowerSourceType)
PT_INTERPOSE(pt_IOPSGetTimeRemainingEstimate, IOPSGetTimeRemainingEstimate)
PT_INTERPOSE(pt_IOPSDrawingUnlimitedPower, IOPSDrawingUnlimitedPower)
PT_INTERPOSE(pt_IOPSCopyExternalPowerAdapterDetails, IOPSCopyExternalPowerAdapterDetails)
PT_INTERPOSE(pt_IOPSCopyPowerSourcesByType, IOPSCopyPowerSourcesByType)
PT_INTERPOSE_WEAK_NAMED(pt_IOPSGetPercentRemaining, pt_orig_IOPSGetPercentRemaining, "IOPSGetPercentRemaining")
PT_INTERPOSE(pt_MGCopyAnswer, MGCopyAnswer)
PT_INTERPOSE(pt_MGCopyAnswerWithError, MGCopyAnswerWithError)
PT_INTERPOSE(pt_MGCopyMultipleAnswers, MGCopyMultipleAnswers)
PT_INTERPOSE(pt_MGGetBoolAnswer, MGGetBoolAnswer)
PT_INTERPOSE(pt_MGGetSInt32Answer, MGGetSInt32Answer)
PT_INTERPOSE(pt_MGGetSInt64Answer, MGGetSInt64Answer)
PT_INTERPOSE(pt_MGGetFloat32Answer, MGGetFloat32Answer)
PT_INTERPOSE(pt_MGGetStringAnswer, MGGetStringAnswer)
PT_INTERPOSE(pt_MGGetProductType, MGGetProductType)
PT_INTERPOSE(pt_MGIsQuestionValid, MGIsQuestionValid)
PT_INTERPOSE(pt_IORegistryEntryGetName, IORegistryEntryGetName)
PT_INTERPOSE(pt_IORegistryEntryGetNameInPlane, IORegistryEntryGetNameInPlane)
PT_INTERPOSE(pt_IOObjectConformsTo, IOObjectConformsTo)
PT_INTERPOSE(pt_IORegistryEntryFromPath, IORegistryEntryFromPath)
PT_INTERPOSE(pt_IORegistryEntryCopyFromPath, IORegistryEntryCopyFromPath)
PT_INTERPOSE(pt_IORegistryEntryGetChildEntry, IORegistryEntryGetChildEntry)
PT_INTERPOSE(pt_IORegistryEntryGetParentEntry, IORegistryEntryGetParentEntry)
PT_INTERPOSE(pt_AudioUnitGetProperty, AudioUnitGetProperty)
PT_INTERPOSE(pt_AudioUnitGetPropertyInfo, AudioUnitGetPropertyInfo)
