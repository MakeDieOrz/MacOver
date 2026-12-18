//
//  PTMediaInputSpooferObjC.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTDetectionRules.h"
#import "PTFrameworkCompatInternal.h"
#import "PTSystemSpooferInternal.h"
@import CoreGraphics;
@import CoreText;
@import JavaScriptCore;
#include <math.h>

static inline BOOL ps_mi_is_app_bypass_caller(const void *caller) {
    return pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller);
}

static NSArray *ps_filter_nsarray_lazy(NSArray *arr, BOOL (*shouldHide)(id)) {
    if (![arr isKindOfClass:[NSArray class]] || arr.count == 0 || shouldHide == NULL) {
        return arr;
    }
    NSMutableArray *filtered = nil;
    for (NSUInteger i = 0; i < arr.count; i++) {
        id entry = arr[i];
        if (shouldHide(entry)) {
            if (filtered == nil) {
                filtered = [NSMutableArray arrayWithCapacity:arr.count - 1];
                for (NSUInteger j = 0; j < i; j++) {
                    [filtered addObject:arr[j]];
                }
            }
        } else if (filtered != nil) {
            [filtered addObject:entry];
        }
    }
    return (filtered != nil) ? [filtered copy] : arr;
}

static BOOL ps_is_hidden_desktop_font_url(NSURL *url);
static _Thread_local BOOL s_tls_building_hidden_font_families = NO;

static NSSet<NSString *> *ps_hidden_url_only_font_families(void) {
    static NSSet<NSString *> *s_hiddenFamilies = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_tls_building_hidden_font_families = YES;
        NSMutableSet<NSString *> *visibleNames = [[NSMutableSet alloc] init];
        NSMutableSet<NSString *> *candidateHidden = [[NSMutableSet alloc] init];
        @autoreleasepool {
            CTFontCollectionRef col = CTFontCollectionCreateFromAvailableFonts(NULL);
            if (col != NULL) {
                CFArrayRef descs = CTFontCollectionCreateMatchingFontDescriptors(col);
                if (descs != NULL) {
                    CFIndex n = CFArrayGetCount(descs);
                    CFTypeID strTypeID = CFStringGetTypeID();
                    CFTypeID urlTypeID = CFURLGetTypeID();
                    const CFStringRef kAttrKeys[3] = {
                        kCTFontFamilyNameAttribute,
                        kCTFontNameAttribute,
                        kCTFontDisplayNameAttribute,
                    };
                    for (CFIndex i = 0; i < n; i++) {
                        CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
                        if (d == NULL) {
                            continue;
                        }
                        CFTypeRef urlRef = CTFontDescriptorCopyAttribute(d, kCTFontURLAttribute);
                        NSURL *url = (urlRef != NULL && CFGetTypeID(urlRef) == urlTypeID)
                            ? [(__bridge NSURL *)urlRef copy]
                            : nil;
                        if (urlRef != NULL) {
                            CFRelease(urlRef);
                        }
                        NSMutableSet<NSString *> *dst = (url == nil || !ps_is_hidden_desktop_font_url(url))
                            ? visibleNames
                            : candidateHidden;
                        for (size_t k = 0; k < 3; k++) {
                            CFTypeRef attrRef = CTFontDescriptorCopyAttribute(d, kAttrKeys[k]);
                            if (attrRef != NULL) {
                                if (CFGetTypeID(attrRef) == strTypeID) {
                                    NSString *name = [(__bridge NSString *)attrRef copy];
                                    if (name.length > 0) {
                                        [dst addObject:name];
                                    }
                                }
                                CFRelease(attrRef);
                            }
                        }
                    }
                    CFRelease(descs);
                }
                CFRelease(col);
            }
        }
        [candidateHidden minusSet:visibleNames];
        s_hiddenFamilies = [candidateHidden copy];
        s_tls_building_hidden_font_families = NO;
    });
    return s_hiddenFamilies;
}

static BOOL ps_is_hidden_desktop_font_name(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        return NO;
    }
    NSString *trimmed = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        return NO;
    }
    if (pt_is_hidden_desktop_font_name_cstr([trimmed UTF8String])) {
        return YES;
    }
    if (!s_tls_building_hidden_font_families) {
        NSSet<NSString *> *urlHidden = ps_hidden_url_only_font_families();
        if (urlHidden != nil && [urlHidden containsObject:trimmed]) {
            return YES;
        }
    }
    return NO;
}

static BOOL ps_font_name_entry_is_hidden(id entry) {
    return ps_is_hidden_desktop_font_name(entry);
}

static NSArray<NSString *> *ps_filter_desktop_font_names(NSArray<NSString *> *names) {
    return ps_filter_nsarray_lazy(names, ps_font_name_entry_is_hidden);
}

static CFArrayRef ps_filter_cfarray_if_needed(CFArrayRef CF_CONSUMED rawArray,
                                              CFTypeID itemTypeID,
                                              BOOL (*shouldHide)(CFTypeRef),
                                              const void *caller) CF_RETURNS_RETAINED {
    if (rawArray == NULL || shouldHide == NULL || !ps_mi_is_app_bypass_caller(caller)) {
        return rawArray;
    }
    CFArrayRef outArray = rawArray;
    @autoreleasepool {
        CFIndex count = CFArrayGetCount(rawArray);
        BOOL hasHidden = NO;
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef val = CFArrayGetValueAtIndex(rawArray, i);
            if (val != NULL && CFGetTypeID(val) == itemTypeID && shouldHide(val)) {
                hasHidden = YES;
                break;
            }
        }
        if (hasHidden) {
            CFMutableArrayRef filtered = CFArrayCreateMutable(kCFAllocatorDefault, count, &kCFTypeArrayCallBacks);
            if (filtered != NULL) {
                for (CFIndex i = 0; i < count; i++) {
                    CFTypeRef val = CFArrayGetValueAtIndex(rawArray, i);
                    if (val != NULL && !(CFGetTypeID(val) == itemTypeID && shouldHide(val))) {
                        CFArrayAppendValue(filtered, val);
                    }
                }
                CFArrayRef copy = CFArrayCreateCopy(kCFAllocatorDefault, filtered);
                CFRelease(filtered);
                if (copy != NULL) {
                    CFRelease(rawArray);
                    outArray = copy;
                }
            }
        }
    }
    return outArray;
}

static BOOL ps_cf_font_name_is_hidden(CFTypeRef val) {
    return ps_is_hidden_desktop_font_name((__bridge NSString *)val);
}

static CFStringRef ps_sanitize_ctfont_requested_name(CFStringRef name, const void *caller) {
    if (name != NULL && ps_mi_is_app_bypass_caller(caller)) {
        @autoreleasepool {
            if (ps_is_hidden_desktop_font_name((__bridge NSString *)name)) {
                return CFSTR("Helvetica");
            }
        }
    }
    return name;
}

static CTFontRef pt_CTFontCreateWithName(CFStringRef name,
                                         CGFloat size,
                                         const CGAffineTransform * _Nullable matrix) CF_RETURNS_RETAINED {
    CFStringRef effectiveName = ps_sanitize_ctfont_requested_name(name, __builtin_return_address(0));
    return CTFontCreateWithName(effectiveName, size, matrix);
}

static CTFontRef pt_CTFontCreateWithNameAndOptions(CFStringRef name,
                                                   CGFloat size,
                                                   const CGAffineTransform * _Nullable matrix,
                                                   CTFontOptions options) CF_RETURNS_RETAINED {
    CFStringRef effectiveName = ps_sanitize_ctfont_requested_name(name, __builtin_return_address(0));
    return CTFontCreateWithNameAndOptions(effectiveName, size, matrix, options);
}

static CFArrayRef pt_CTFontManagerCopyAvailableFontFamilyNames(void) CF_RETURNS_RETAINED {
    return ps_filter_cfarray_if_needed(CTFontManagerCopyAvailableFontFamilyNames(),
                                       CFStringGetTypeID(), ps_cf_font_name_is_hidden,
                                       __builtin_return_address(0));
}

static CFArrayRef pt_CTFontManagerCopyAvailablePostScriptNames(void) CF_RETURNS_RETAINED {
    return ps_filter_cfarray_if_needed(CTFontManagerCopyAvailablePostScriptNames(),
                                       CFStringGetTypeID(), ps_cf_font_name_is_hidden,
                                       __builtin_return_address(0));
}

static BOOL ps_is_app_owned_font_url(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]] || ![url isFileURL]) {
        return NO;
    }
    NSString *path = url.path;
    if (path.length == 0) {
        return NO;
    }
    static NSString *s_bundlePath = nil;
    static NSString *s_dataPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_bundlePath = [[[NSBundle mainBundle] bundlePath] copy];
        if (pt_ensure_data_container_map() && s_real_data_container_dir[0] != '\0') {
            s_dataPath = [[NSString stringWithUTF8String:s_real_data_container_dir] copy];
        }
    });
    if (s_bundlePath.length > 0 && [path hasPrefix:s_bundlePath]) {
        return YES;
    }
    if (s_dataPath.length > 0 && [path hasPrefix:s_dataPath]) {
        return YES;
    }
    if ([path hasPrefix:@"/var/mobile/Containers/"] || [path hasPrefix:@"/private/var/mobile/Containers/"]) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_hidden_desktop_font_url(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) {
        return NO;
    }
    if (ps_is_app_owned_font_url(url)) {
        return NO;
    }
    NSString *path = url.path;
    if (path.length > 0) {
        if ([path hasPrefix:@"/Library/Fonts/"] ||
            [path isEqualToString:@"/Library/Fonts"] ||
            ([path hasPrefix:@"/Users/"] && [path rangeOfString:@"/Library/Fonts/"].location != NSNotFound)) {
            return YES;
        }
        if ([path hasPrefix:@"/System/Library/Fonts/Supplemental/"]) {
            NSString *file = [path substringFromIndex:35];
            return !pt_is_ios_present_supplemental_font_filename_cstr([file UTF8String]);
        }
        if ([path isEqualToString:@"/System/Library/Fonts/Supplemental"]) {
            return YES;
        }
        if ([path hasPrefix:@"/System/Library/Fonts/"] &&
            ![path hasPrefix:@"/System/Library/Fonts/Core/"] &&
            ![path hasPrefix:@"/System/Library/Fonts/CoreUI/"] &&
            ![path hasPrefix:@"/System/Library/Fonts/CoreAddition/"] &&
            ![path hasPrefix:@"/System/Library/Fonts/Cache/"] &&
            ![path hasPrefix:@"/System/Library/Fonts/Watch/"]) {
            NSString *file = [path substringFromIndex:22];
            if (file.length > 0 && [file rangeOfString:@"/"].location == NSNotFound) {
                return pt_is_hidden_macos_system_font_filename_cstr([file UTF8String]) ? YES : NO;
            }
        }
    }
    NSString *stem = url.URLByDeletingPathExtension.lastPathComponent;
    return ps_is_hidden_desktop_font_name(stem);
}

static BOOL ps_is_hidden_desktop_font_descriptor(CTFontDescriptorRef desc) {
    if (desc == NULL) {
        return NO;
    }
    const CFStringRef kNameAttrs[3] = {
        kCTFontFamilyNameAttribute, kCTFontNameAttribute, kCTFontDisplayNameAttribute
    };
    CFTypeID strTypeID = CFStringGetTypeID();
    for (size_t i = 0; i < 3; i++) {
        CFTypeRef val = CTFontDescriptorCopyAttribute(desc, kNameAttrs[i]);
        if (val != NULL) {
            BOOL hidden = (CFGetTypeID(val) == strTypeID &&
                           ps_is_hidden_desktop_font_name((__bridge NSString *)val));
            CFRelease(val);
            if (hidden) {
                return YES;
            }
        }
    }
    CFTypeRef fontURL = CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute);
    if (fontURL != NULL) {
        BOOL hidden = (CFGetTypeID(fontURL) == CFURLGetTypeID() &&
                       ps_is_hidden_desktop_font_url((__bridge NSURL *)fontURL));
        CFRelease(fontURL);
        if (hidden) {
            return YES;
        }
    }
    return NO;
}

static BOOL ps_cf_font_desc_is_hidden(CFTypeRef val) {
    return ps_is_hidden_desktop_font_descriptor((CTFontDescriptorRef)val);
}

static BOOL ps_cf_font_url_is_hidden(CFTypeRef val) {
    return ps_is_hidden_desktop_font_url((__bridge NSURL *)val);
}

static CFArrayRef ps_filter_desktop_font_descriptor_cfarray(CFArrayRef CF_CONSUMED rawArray,
                                                            const void *caller) CF_RETURNS_RETAINED {
    return ps_filter_cfarray_if_needed(rawArray, CTFontDescriptorGetTypeID(), ps_cf_font_desc_is_hidden, caller);
}

static CFArrayRef _Nullable pt_CTFontCollectionCreateMatchingFontDescriptors(CTFontCollectionRef collection) CF_RETURNS_RETAINED {
    if (collection == NULL) {
        return NULL;
    }
    return ps_filter_desktop_font_descriptor_cfarray(
        CTFontCollectionCreateMatchingFontDescriptors(collection),
        __builtin_return_address(0));
}

static CFArrayRef _Nullable pt_CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback(
    CTFontCollectionRef collection,
    CTFontCollectionSortDescriptorsCallback _Nullable sortCallback,
    void * _Nullable refCon) CF_RETURNS_RETAINED {
    if (collection == NULL) {
        return NULL;
    }
    return ps_filter_desktop_font_descriptor_cfarray(
        CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback(collection, sortCallback, refCon),
        __builtin_return_address(0));
}

static CFArrayRef _Nullable pt_CTFontDescriptorCreateMatchingFontDescriptors(
    CTFontDescriptorRef descriptor,
    CFSetRef _Nullable mandatoryAttributes) CF_RETURNS_RETAINED {
    if (descriptor == NULL) {
        return NULL;
    }
    return ps_filter_desktop_font_descriptor_cfarray(
        CTFontDescriptorCreateMatchingFontDescriptors(descriptor, mandatoryAttributes),
        __builtin_return_address(0));
}

static CTFontDescriptorRef _Nullable pt_CTFontDescriptorCreateMatchingFontDescriptor(
    CTFontDescriptorRef descriptor,
    CFSetRef _Nullable mandatoryAttributes) CF_RETURNS_RETAINED {
    if (descriptor == NULL) {
        return NULL;
    }
    CTFontDescriptorRef res = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, mandatoryAttributes);
    if (res != NULL &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        BOOL hide = NO;
        @autoreleasepool {
            hide = ps_is_hidden_desktop_font_descriptor(res);
        }
        if (hide) {
            CFRelease(res);
            return NULL;
        }
    }
    return res;
}

static CTFontDescriptorRef ps_sanitize_ctfont_descriptor(CTFontDescriptorRef descriptor,
                                                         CGFloat size,
                                                         const void *caller,
                                                         BOOL *outAllocated) {
    if (outAllocated != NULL) {
        *outAllocated = NO;
    }
    if (descriptor != NULL &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        BOOL hide = NO;
        @autoreleasepool {
            hide = ps_is_hidden_desktop_font_descriptor(descriptor);
        }
        if (hide) {
            CTFontDescriptorRef fallback = CTFontDescriptorCreateWithNameAndSize(CFSTR("Helvetica"), size);
            if (fallback != NULL) {
                if (outAllocated != NULL) {
                    *outAllocated = YES;
                }
                return fallback;
            }
        }
    }
    return descriptor;
}

static CTFontRef pt_CTFontCreateWithFontDescriptor(
    CTFontDescriptorRef descriptor,
    CGFloat size,
    const CGAffineTransform * _Nullable matrix) CF_RETURNS_RETAINED {
    BOOL allocated = NO;
    CTFontDescriptorRef effectiveDesc = ps_sanitize_ctfont_descriptor(
        descriptor, size, __builtin_return_address(0), &allocated);
    CTFontRef font = CTFontCreateWithFontDescriptor(effectiveDesc, size, matrix);
    if (allocated && effectiveDesc != NULL) {
        CFRelease(effectiveDesc);
    }
    return font;
}

static CTFontRef pt_CTFontCreateWithFontDescriptorAndOptions(
    CTFontDescriptorRef descriptor,
    CGFloat size,
    const CGAffineTransform * _Nullable matrix,
    CTFontOptions options) CF_RETURNS_RETAINED {
    BOOL allocated = NO;
    CTFontDescriptorRef effectiveDesc = ps_sanitize_ctfont_descriptor(
        descriptor, size, __builtin_return_address(0), &allocated);
    CTFontRef font = CTFontCreateWithFontDescriptorAndOptions(effectiveDesc, size, matrix, options);
    if (allocated && effectiveDesc != NULL) {
        CFRelease(effectiveDesc);
    }
    return font;
}

static CGFontRef _Nullable pt_CGFontCreateWithFontName(CFStringRef _Nullable name) CF_RETURNS_RETAINED {
    if (name != NULL &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        BOOL hide = NO;
        @autoreleasepool {
            hide = ps_is_hidden_desktop_font_name((__bridge NSString *)name);
        }
        if (hide) {
            return NULL;
        }
    }
    return CGFontCreateWithFontName(name);
}

extern CFArrayRef _Nullable pt_orig_CTFontManagerCopyAvailableFontURLs(void)
    __asm("_CTFontManagerCopyAvailableFontURLs") __attribute__((weak_import)) CF_RETURNS_RETAINED;

static BOOL ps_is_hidden_desktop_ctfont(CTFontRef font) {
    if (font == NULL) {
        return NO;
    }
    BOOL hidden = NO;
    CFStringRef fam = CTFontCopyFamilyName(font);
    if (fam != NULL) {
        hidden = ps_is_hidden_desktop_font_name((__bridge NSString *)fam);
        CFRelease(fam);
    }
    if (!hidden) {
        CFStringRef psName = CTFontCopyPostScriptName(font);
        if (psName != NULL) {
            hidden = ps_is_hidden_desktop_font_name((__bridge NSString *)psName);
            CFRelease(psName);
        }
    }
    return hidden;
}

static CFArrayRef _Nullable pt_CTFontCollectionCreateMatchingFontDescriptorsWithOptions(
    CTFontCollectionRef collection,
    CFDictionaryRef _Nullable options) CF_RETURNS_RETAINED {
    if (collection == NULL) {
        return NULL;
    }
    return ps_filter_desktop_font_descriptor_cfarray(
        CTFontCollectionCreateMatchingFontDescriptorsWithOptions(collection, options),
        __builtin_return_address(0));
}

static CTFontRef ps_sanitize_ctfont_base(CTFontRef font,
                                         CGFloat size,
                                         const CGAffineTransform * _Nullable matrix,
                                         const void *caller,
                                         BOOL *outAllocated) {
    if (outAllocated != NULL) {
        *outAllocated = NO;
    }
    if (font != NULL && ps_mi_is_app_bypass_caller(caller)) {
        @autoreleasepool {
            if (ps_is_hidden_desktop_ctfont(font)) {
                CTFontRef fb = CTFontCreateWithName(CFSTR("Helvetica"),
                                                    (size > 0.0) ? size : CTFontGetSize(font),
                                                    matrix);
                if (fb != NULL) {
                    if (outAllocated != NULL) {
                        *outAllocated = YES;
                    }
                    return fb;
                }
            }
        }
    }
    return font;
}

static CTFontRef _Nullable pt_CTFontCreateCopyWithAttributes(
    CTFontRef font,
    CGFloat size,
    const CGAffineTransform * _Nullable matrix,
    CTFontDescriptorRef _Nullable attributes) CF_RETURNS_RETAINED {
    if (font == NULL) {
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    BOOL releasedBase = NO;
    CTFontRef baseFont = ps_sanitize_ctfont_base(font, size, matrix, caller, &releasedBase);
    BOOL allocDesc = NO;
    CTFontDescriptorRef effAttr = ps_mi_is_app_bypass_caller(caller)
        ? ps_sanitize_ctfont_descriptor(attributes, size, caller, &allocDesc)
        : attributes;
    CTFontRef res = CTFontCreateCopyWithAttributes(baseFont, size, matrix, effAttr);
    if (allocDesc && effAttr != NULL) {
        CFRelease(effAttr);
    }
    if (releasedBase && baseFont != NULL) {
        CFRelease(baseFont);
    }
    return res;
}

static CTFontRef _Nullable pt_CTFontCreateCopyWithSymbolicTraits(
    CTFontRef font,
    CGFloat size,
    const CGAffineTransform * _Nullable matrix,
    CTFontSymbolicTraits symTraitValue,
    CTFontSymbolicTraits symTraitMask) CF_RETURNS_RETAINED {
    if (font == NULL) {
        return NULL;
    }
    BOOL releasedBase = NO;
    CTFontRef baseFont = ps_sanitize_ctfont_base(font, size, matrix, __builtin_return_address(0), &releasedBase);
    CTFontRef res = CTFontCreateCopyWithSymbolicTraits(baseFont, size, matrix, symTraitValue, symTraitMask);
    if (releasedBase && baseFont != NULL) {
        CFRelease(baseFont);
    }
    return res;
}

static NSURL * _Nullable ps_rewrite_font_url_to_ios(NSURL * _Nullable url);

static CFArrayRef _Nullable pt_CTFontManagerCopyAvailableFontURLs(void) CF_RETURNS_RETAINED {
    if (&pt_orig_CTFontManagerCopyAvailableFontURLs == NULL) {
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    CFArrayRef arr = ps_filter_cfarray_if_needed(pt_orig_CTFontManagerCopyAvailableFontURLs(),
                                                 CFURLGetTypeID(), ps_cf_font_url_is_hidden, caller);
    if (arr != NULL && ps_mi_is_app_bypass_caller(caller)) {
        @autoreleasepool {
            CFIndex count = CFArrayGetCount(arr);
            CFTypeID urlTypeID = CFURLGetTypeID();
            CFMutableArrayRef rewrittenArr = NULL;
            for (CFIndex i = 0; i < count; i++) {
                CFTypeRef item = CFArrayGetValueAtIndex(arr, i);
                if (item != NULL && CFGetTypeID(item) == urlTypeID) {
                    NSURL *origURL = (__bridge NSURL *)item;
                    NSURL *sanURL = ps_rewrite_font_url_to_ios(origURL);
                    if (sanURL != nil && sanURL != origURL && ![sanURL isEqual:origURL]) {
                        if (rewrittenArr == NULL) {
                            rewrittenArr = CFArrayCreateMutableCopy(kCFAllocatorDefault, count, arr);
                        }
                        if (rewrittenArr != NULL) {
                            CFArraySetValueAtIndex(rewrittenArr, i, (__bridge CFURLRef)sanURL);
                        }
                    }
                }
            }
            if (rewrittenArr != NULL) {
                CFArrayRef copy = CFArrayCreateCopy(kCFAllocatorDefault, rewrittenArr);
                CFRelease(rewrittenArr);
                if (copy != NULL) {
                    CFRelease(arr);
                    arr = copy;
                }
            }
        }
    }
    return arr;
}

static BOOL ps_font_path_is_allowed_system_subdir(NSString *path) {
    static NSString * const kAllowedPrefixes[5] = {
        @"/System/Library/Fonts/Core/",
        @"/System/Library/Fonts/CoreUI/",
        @"/System/Library/Fonts/CoreAddition/",
        @"/System/Library/Fonts/Cache/",
        @"/System/Library/Fonts/Watch/"
    };
    for (size_t i = 0; i < 5; i++) {
        if ([path hasPrefix:kAllowedPrefixes[i]]) {
            return YES;
        }
    }
    return NO;
}

static NSURL *ps_rewrite_font_url_to_ios(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]] || ![url isFileURL]) {
        return url;
    }
    NSString *path = url.path;
    if (path.length == 0) {
        return url;
    }
    if ([path hasPrefix:@"/System/Library/Fonts/Supplemental/"]) {
        NSString *suffix = [path substringFromIndex:35];
        if (suffix.length > 0 && [suffix rangeOfString:@"/"].location == NSNotFound &&
            pt_is_ios_present_supplemental_font_filename_cstr([suffix UTF8String])) {
            NSURL *rewritten = [NSURL fileURLWithPath:[@"/System/Library/Fonts/Core/" stringByAppendingString:suffix]];
            if (rewritten != nil) {
                return rewritten;
            }
        }
    } else if ([path hasPrefix:@"/System/Library/Fonts/"] && !ps_font_path_is_allowed_system_subdir(path)) {
        NSString *suffix = [path substringFromIndex:22]; // len("/System/Library/Fonts/")
        if (suffix.length > 0 && [suffix rangeOfString:@"/"].location == NSNotFound) {
            NSURL *rewritten = [NSURL fileURLWithPath:[@"/System/Library/Fonts/Core/" stringByAppendingString:suffix]];
            if (rewritten != nil) {
                return rewritten;
            }
        }
    }
    NSURL *virt = ps_virtualize_nsurl_for_app(url, YES);
    return (virt != nil) ? virt : url;
}

static CFURLRef _Nullable ps_sanitize_cf_font_url(CFURLRef cfUrl, BOOL *outChanged) CF_RETURNS_RETAINED {
    if (outChanged != NULL) {
        *outChanged = NO;
    }
    if (cfUrl == NULL || CFGetTypeID(cfUrl) != CFURLGetTypeID()) {
        return cfUrl ? (CFURLRef)CFRetain(cfUrl) : NULL;
    }
    @autoreleasepool {
        NSURL *url = (__bridge NSURL *)cfUrl;
        if (ps_is_hidden_desktop_font_url(url)) {
            if (outChanged != NULL) {
                *outChanged = YES;
            }
            return NULL;
        }
        NSURL *rewritten = ps_rewrite_font_url_to_ios(url);
        if (rewritten != nil && rewritten != url && ![rewritten isEqual:url]) {
            if (outChanged != NULL) {
                *outChanged = YES;
            }
            return (__bridge_retained CFURLRef)rewritten;
        }
    }
    return (CFURLRef)CFRetain(cfUrl);
}

static CFTypeRef _Nullable pt_CTFontDescriptorCopyAttribute(
    CTFontDescriptorRef descriptor,
    CFStringRef attribute) CF_RETURNS_RETAINED {
    CFTypeRef res = CTFontDescriptorCopyAttribute(descriptor, attribute);
    if (res == NULL || attribute == NULL || !ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return res;
    }
    if (CFEqual(attribute, kCTFontURLAttribute) && CFGetTypeID(res) == CFURLGetTypeID()) {
        BOOL changed = NO;
        CFURLRef replacement = ps_sanitize_cf_font_url((CFURLRef)res, &changed);
        CFRelease(res);
        return replacement;
    }
    return res;
}

static CFDictionaryRef _Nullable pt_CTFontDescriptorCopyAttributes(CTFontDescriptorRef descriptor) CF_RETURNS_RETAINED {
    CFDictionaryRef attrs = CTFontDescriptorCopyAttributes(descriptor);
    if (attrs == NULL || !ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return attrs;
    }
    CFTypeRef urlVal = CFDictionaryGetValue(attrs, kCTFontURLAttribute);
    if (urlVal != NULL && CFGetTypeID(urlVal) == CFURLGetTypeID()) {
        BOOL changed = NO;
        CFURLRef replacement = ps_sanitize_cf_font_url((CFURLRef)urlVal, &changed);
        if (changed) {
            CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, attrs);
            if (m != NULL) {
                if (replacement != NULL) {
                    CFDictionarySetValue(m, kCTFontURLAttribute, replacement);
                } else {
                    CFDictionaryRemoveValue(m, kCTFontURLAttribute);
                }
                if (replacement != NULL) {
                    CFRelease(replacement);
                }
                CFRelease(attrs);
                return m;
            }
        }
        if (replacement != NULL) {
            CFRelease(replacement);
        }
    }
    return attrs;
}

static CFTypeRef _Nullable pt_CTFontCopyAttribute(CTFontRef font, CFStringRef attribute) CF_RETURNS_RETAINED {
    CFTypeRef res = CTFontCopyAttribute(font, attribute);
    if (res == NULL || attribute == NULL || !ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return res;
    }
    if (CFEqual(attribute, kCTFontURLAttribute) && CFGetTypeID(res) == CFURLGetTypeID()) {
        BOOL changed = NO;
        CFURLRef replacement = ps_sanitize_cf_font_url((CFURLRef)res, &changed);
        CFRelease(res);
        return replacement;
    }
    return res;
}

static CFArrayRef _Nullable pt_CTFontCopyDefaultCascadeListForLanguages(
    CTFontRef font,
    CFArrayRef _Nullable languagePrefList) CF_RETURNS_RETAINED {
    CFArrayRef raw = CTFontCopyDefaultCascadeListForLanguages(font, languagePrefList);
    return ps_filter_desktop_font_descriptor_cfarray(raw, __builtin_return_address(0));
}

PT_INTERPOSE(pt_CTFontCreateWithName, CTFontCreateWithName)
PT_INTERPOSE(pt_CTFontCreateWithNameAndOptions, CTFontCreateWithNameAndOptions)
PT_INTERPOSE(pt_CTFontCreateWithFontDescriptor, CTFontCreateWithFontDescriptor)
PT_INTERPOSE(pt_CTFontCreateWithFontDescriptorAndOptions, CTFontCreateWithFontDescriptorAndOptions)
PT_INTERPOSE(pt_CGFontCreateWithFontName, CGFontCreateWithFontName)
PT_INTERPOSE_WEAK_NAMED(pt_CTFontManagerCopyAvailableFontURLs, pt_orig_CTFontManagerCopyAvailableFontURLs, "CTFontManagerCopyAvailableFontURLs")
PT_INTERPOSE(pt_CTFontManagerCopyAvailableFontFamilyNames, CTFontManagerCopyAvailableFontFamilyNames)
PT_INTERPOSE(pt_CTFontManagerCopyAvailablePostScriptNames, CTFontManagerCopyAvailablePostScriptNames)
PT_INTERPOSE(pt_CTFontCollectionCreateMatchingFontDescriptors, CTFontCollectionCreateMatchingFontDescriptors)
PT_INTERPOSE(pt_CTFontCollectionCreateMatchingFontDescriptorsWithOptions, CTFontCollectionCreateMatchingFontDescriptorsWithOptions)
PT_INTERPOSE(pt_CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback, CTFontCollectionCreateMatchingFontDescriptorsSortedWithCallback)
PT_INTERPOSE(pt_CTFontDescriptorCreateMatchingFontDescriptors, CTFontDescriptorCreateMatchingFontDescriptors)
PT_INTERPOSE(pt_CTFontDescriptorCreateMatchingFontDescriptor, CTFontDescriptorCreateMatchingFontDescriptor)
PT_INTERPOSE(pt_CTFontDescriptorCopyAttribute, CTFontDescriptorCopyAttribute)
PT_INTERPOSE(pt_CTFontDescriptorCopyAttributes, CTFontDescriptorCopyAttributes)
PT_INTERPOSE(pt_CTFontCopyAttribute, CTFontCopyAttribute)
PT_INTERPOSE(pt_CTFontCopyDefaultCascadeListForLanguages, CTFontCopyDefaultCascadeListForLanguages)
PT_INTERPOSE(pt_CTFontCreateCopyWithAttributes, CTFontCreateCopyWithAttributes)
PT_INTERPOSE(pt_CTFontCreateCopyWithSymbolicTraits, CTFontCreateCopyWithSymbolicTraits)

static const char kPSCompat13JSCCleanupJS[] =
    "(function(){try{"
    "delete globalThis.WeakRef;"
    "delete globalThis.FinalizationRegistry;"
    "delete globalThis.BigInt;"
    "delete globalThis.BigInt64Array;"
    "delete globalThis.BigUint64Array;"
    "delete globalThis.AggregateError;"
    "delete globalThis.structuredClone;"
    "delete globalThis.Float16Array;"
    "delete globalThis.Iterator;"
    "delete globalThis.Temporal;"
    "delete globalThis.DisposableStack;"
    "delete globalThis.AsyncDisposableStack;"
    "delete globalThis.SuppressedError;"
    "if(typeof Promise==='function'){delete Promise.any;delete Promise.withResolvers;delete Promise.try;}"
    "if(typeof Math==='object'&&Math){delete Math.sumPrecise;}"
    "if(typeof Object==='function'){delete Object.hasOwn;delete Object.groupBy;}"
    "if(typeof Map==='function'){delete Map.groupBy;}"
    "if(typeof RegExp==='function'){delete RegExp.escape;if(RegExp.prototype)delete RegExp.prototype.hasIndices;}"
    "if(typeof Error==='function'){delete Error.isError;}"
    "if(typeof Array==='function'){"
    "delete Array.fromAsync;"
    "if(Array.prototype){"
    "delete Array.prototype.at;"
    "delete Array.prototype.findLast;"
    "delete Array.prototype.findLastIndex;"
    "delete Array.prototype.toSorted;"
    "delete Array.prototype.toReversed;"
    "delete Array.prototype.toSpliced;"
    "delete Array.prototype.with;"
    "}"
    "}"
    "if(typeof Int8Array==='function'&&Int8Array.prototype){"
    "var _ta=Object.getPrototypeOf(Int8Array.prototype);"
    "if(_ta){"
    "delete _ta.at;"
    "delete _ta.findLast;"
    "delete _ta.findLastIndex;"
    "delete _ta.toReversed;"
    "delete _ta.toSorted;"
    "delete _ta.with;"
    "}"
    "}"
    "if(typeof ArrayBuffer==='function'&&ArrayBuffer.prototype){"
    "delete ArrayBuffer.prototype.resize;"
    "delete ArrayBuffer.prototype.transfer;"
    "delete ArrayBuffer.prototype.transferToFixedLength;"
    "delete ArrayBuffer.prototype.resizable;"
    "delete ArrayBuffer.prototype.maxByteLength;"
    "delete ArrayBuffer.prototype.detached;"
    "}"
    "if(typeof SharedArrayBuffer==='function'&&SharedArrayBuffer.prototype){"
    "delete SharedArrayBuffer.prototype.grow;"
    "delete SharedArrayBuffer.prototype.growable;"
    "delete SharedArrayBuffer.prototype.maxByteLength;"
    "}"
    "if(typeof Uint8Array==='function'){"
    "delete Uint8Array.fromBase64;"
    "delete Uint8Array.fromHex;"
    "if(Uint8Array.prototype){"
    "delete Uint8Array.prototype.toBase64;"
    "delete Uint8Array.prototype.toHex;"
    "}"
    "}"
    "if(typeof String==='function'&&String.prototype){"
    "delete String.prototype.at;"
    "delete String.prototype.isWellFormed;"
    "delete String.prototype.toWellFormed;"
    "}"
    "if(typeof Set==='function'&&Set.prototype){"
    "delete Set.prototype.union;"
    "delete Set.prototype.intersection;"
    "delete Set.prototype.difference;"
    "delete Set.prototype.symmetricDifference;"
    "delete Set.prototype.isSubsetOf;"
    "delete Set.prototype.isSupersetOf;"
    "delete Set.prototype.isDisjointFrom;"
    "}"
    "if(typeof Intl==='object'&&Intl){"
    "delete Intl.Segmenter;"
    "delete Intl.DisplayNames;"
    "delete Intl.ListFormat;"
    "delete Intl.DurationFormat;"
    "delete Intl.Locale;"
    "delete Intl.supportedValuesOf;"
    "if(typeof Intl.DateTimeFormat==='function'&&Intl.DateTimeFormat.prototype){"
    "delete Intl.DateTimeFormat.prototype.formatRange;"
    "delete Intl.DateTimeFormat.prototype.formatRangeToParts;"
    "}"
    "}"
    "if(typeof WebAssembly==='object'&&WebAssembly){"
    "delete WebAssembly.Exception;"
    "delete WebAssembly.Tag;"
    "}"
    "if(typeof URL==='function'){delete URL.canParse;delete URL.parse;}"
    "if(typeof crypto==='object'&&crypto){delete crypto.randomUUID;}"
    "if(typeof Crypto==='function'&&Crypto.prototype){delete Crypto.prototype.randomUUID;}"
    "if(typeof AbortSignal==='function'){delete AbortSignal.timeout;delete AbortSignal.any;}"
    "var _tsMap=new WeakMap();"
    "var _fnP=Function.prototype;"
    "if(_fnP&&typeof _fnP.toString==='function'){"
    "var _origTS=_fnP.toString;"
    "var _wrapTS=({toString(){if(_tsMap.has(this))return _tsMap.get(this);return _origTS.call(this);}}).toString;"
    "_tsMap.set(_wrapTS,'function toString() {\\n    [native code]\\n}');"
    "try{Object.defineProperty(_wrapTS,'name',{value:'toString',configurable:true});}catch(_){}"
    "try{Object.defineProperty(_fnP,'toString',{value:_wrapTS,configurable:true,writable:true,enumerable:false});}catch(_){}"
    "}"
    "var _errNames=['Error','TypeError','RangeError','SyntaxError','ReferenceError','URIError','EvalError'];"
    "for(var _ei=0;_ei<_errNames.length;_ei++){"
    "(function(_en){"
    "var _OrigE=globalThis[_en];"
    "if(typeof _OrigE==='function'){"
    "var _WrapE=function(message){"
    "var _hasCause=(arguments.length>=2&&arguments[1]!==null&&typeof arguments[1]==='object'&&('cause' in arguments[1]));"
    "var _a=_hasCause?[message]:Array.prototype.slice.call(arguments);"
    "if(new.target){"
    "if(typeof Reflect==='object'&&Reflect.construct){return Reflect.construct(_OrigE,_a,new.target);}"
    "if(_a.length===0)return new _OrigE();"
    "if(_a.length===1)return new _OrigE(_a[0]);"
    "if(_a.length===2)return new _OrigE(_a[0],_a[1]);"
    "return new _OrigE(_a[0],_a[1],_a[2]);"
    "}"
    "return(typeof Reflect==='object'&&Reflect.apply)?Reflect.apply(_OrigE,this,_a):_OrigE.apply(this,_a);"
    "};"
    "_WrapE.prototype=_OrigE.prototype;"
    "try{Object.setPrototypeOf(_WrapE,_OrigE);}catch(_){}"
    "try{Object.defineProperty(_OrigE.prototype,'constructor',{value:_WrapE,configurable:true,writable:true,enumerable:false});}catch(_){}"
    "_tsMap.set(_WrapE,'function '+_en+'() {\\n    [native code]\\n}');"
    "try{Object.defineProperty(_WrapE,'name',{value:_en,configurable:true});}catch(_){}"
    "try{Object.defineProperty(globalThis,_en,{value:_WrapE,configurable:true,writable:true,enumerable:false});}catch(_){}"
    "}"
    "})(_errNames[_ei]);"
    "}"
    "}catch(e){}})();";

static void ps_sanitize_jsc_global_context_ref(JSGlobalContextRef ctx, const void *caller) {
    static _Thread_local BOOL s_tls_in_jsc_c_sanitize = NO;
    if (ctx == NULL || s_tls_in_jsc_c_sanitize ||
        !pt_is_bypass_enabled() ||
        !pt_is_compat13_7_active() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    s_tls_in_jsc_c_sanitize = YES;
    JSStringRef jsStr = JSStringCreateWithUTF8CString(kPSCompat13JSCCleanupJS);
    if (jsStr != NULL) {
        JSValueRef exc = NULL;
        (void)JSEvaluateScript(ctx, jsStr, NULL, NULL, 1, &exc);
        JSStringRelease(jsStr);
    }
    s_tls_in_jsc_c_sanitize = NO;
}

static JSGlobalContextRef pt_JSGlobalContextCreate(JSClassRef globalObjectClass) {
    JSGlobalContextRef ctx = JSGlobalContextCreate(globalObjectClass);
    if (ctx != NULL) {
        ps_sanitize_jsc_global_context_ref(ctx, __builtin_return_address(0));
    }
    return ctx;
}

static JSGlobalContextRef pt_JSGlobalContextCreateInGroup(JSContextGroupRef group, JSClassRef globalObjectClass) {
    JSGlobalContextRef ctx = JSGlobalContextCreateInGroup(group, globalObjectClass);
    if (ctx != NULL) {
        ps_sanitize_jsc_global_context_ref(ctx, __builtin_return_address(0));
    }
    return ctx;
}

PT_INTERPOSE(pt_JSGlobalContextCreate, JSGlobalContextCreate)
PT_INTERPOSE(pt_JSGlobalContextCreateInGroup, JSGlobalContextCreateInGroup)


@interface PSSwizzleHooks (PlayShadowMediaInputInternal)
- (NSString *) pm_ps_portType;
+ (id) pm_ps_av_discoverySessionWithDeviceTypes:(NSArray<NSString *> *)deviceTypes
                                      mediaType:(NSString *)mediaType
                                       position:(NSInteger)position;
+ (id) pm_ps_av_deviceInputWithDevice:(id)device error:(NSError **)outError;
- (id) pm_ps_av_initWithDevice:(id)device error:(NSError **)outError __attribute__((objc_method_family(init)));
- (id) pm_ps_ch_initAndReturnError:(NSError **)error __attribute__((objc_method_family(init)));
- (id) pm_ps_ch_initWithAudioSession:(id)audioSession error:(NSError **)error __attribute__((objc_method_family(init)));
+ (id) pm_ps_gc_currentController;
@end

typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} ps_mi_cm_time_t;

typedef struct {
    int32_t width;
    int32_t height;
} ps_mi_cm_dims_t;

__attribute__((visibility("hidden")))
@interface PSVirtualCaptureDeviceState : NSObject {
@public
    os_unfair_lock _lock;
    id _activeFormat;
    NSInteger _torchMode;
    float _torchLevel;
    NSInteger _flashMode;
    NSInteger _focusMode;
    CGPoint _focusPOI;
    NSInteger _autoFocusRangeRestriction;
    BOOL _smoothAutoFocusEnabled;
    NSInteger _exposureMode;
    CGPoint _exposurePOI;
    NSInteger _whiteBalanceMode;
    CGFloat _videoZoomFactor;
    ps_mi_cm_time_t _activeMinDur;
    ps_mi_cm_time_t _activeMaxDur;
    BOOL _lowLightBoost;
    BOOL _subjectAreaChangeMonitoringEnabled;
}
@end

@implementation PSVirtualCaptureDeviceState
+ (void)load {
    pt_register_hidden_class("PSVirtualCaptureDeviceState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _focusMode = 2;
        _focusPOI = CGPointMake(0.5, 0.5);
        _exposureMode = 2;
        _exposurePOI = CGPointMake(0.5, 0.5);
        _whiteBalanceMode = 2;
        _videoZoomFactor = 1.0;
        _activeMinDur = (ps_mi_cm_time_t){ 1, 30, 1, 0 };
        _activeMaxDur = (ps_mi_cm_time_t){ 1, 30, 1, 0 };
    }
    return self;
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualHapticPlayer : NSObject
@property (nonatomic, assign) BOOL isMuted;
@property (nonatomic, assign) BOOL loopEnabled;
@property (nonatomic, assign) NSTimeInterval loopEnd;
@property (nonatomic, assign) float playbackRate;
@property (nonatomic, copy) void (^completionHandler)(NSError * _Nullable error);
@end

@implementation PSVirtualHapticPlayer
+ (void)load {
    pt_register_hidden_class("PSVirtualHapticPlayer");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _playbackRate = 1.0f;
    }
    return self;
}
- (BOOL)startAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError != NULL) *outError = nil;
    void (^h)(NSError *) = self.completionHandler;
    if (h != nil && !self.loopEnabled) {
        void (^hc)(NSError *) = [h copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            hc(nil);
        });
    }
    return YES;
}
- (BOOL)stopAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)cancelAndReturnError:(NSError **)outError {
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)sendParameters:(id)parameters atTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)parameters; (void)time;
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)scheduleParameterCurve:(id)parameterCurve atTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)parameterCurve; (void)time;
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)pauseAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)resumeAtTime:(NSTimeInterval)time error:(NSError **)outError {
    (void)time;
    if (outError != NULL) *outError = nil;
    return YES;
}
- (BOOL)seekToOffset:(NSTimeInterval)offsetTime error:(NSError **)outError {
    (void)offsetTime;
    if (outError != NULL) *outError = nil;
    return YES;
}
@end

static const char kPSCHEngineStateKey = 0;
__attribute__((visibility("hidden")))
@interface PSVirtualHapticEngineState : NSObject {
@public
    os_unfair_lock _lock;
    BOOL _running;
    BOOL _playsHapticsOnly;
    BOOL _playsAudioOnly;
    BOOL _isMutedForAudio;
    BOOL _isMutedForHaptics;
    BOOL _isAutoShutdownEnabled;
    void (^_stoppedHandler)(NSInteger reason);
    void (^_resetHandler)(void);
    NSUInteger _nextResourceID;
}
@end

@implementation PSVirtualHapticEngineState
+ (void)load {
    pt_register_hidden_class("PSVirtualHapticEngineState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _nextResourceID = 1U;
    }
    return self;
}
@end

@implementation PSSwizzleHooks (PlayShadowMediaInput)

static void ps_virtual_root_dealloc(__unsafe_unretained id self, SEL _cmd) {
    struct objc_super sup = { self, [NSObject class] };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
}

static NSString *ps_mi_virtual_description(id self, SEL _cmd) {
    (void)_cmd;
    Class realCls = [self class];
    return [NSString stringWithFormat:@"<%@: %p>",
            NSStringFromClass(realCls != Nil ? realCls : [self superclass]),
            (__bridge const void *)self];
}

static BOOL ps_should_degrade_devicecheck_for_compat(BOOL checkAppAttestEntitlement) {
    if (!pt_compat_is_enabled()) {
        return NO;
    }
    BOOL hasAppAndTeam =
        pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.team-identifier")) &&
        pt_compat_process_has_live_entitlement(CFSTR("application-identifier"));
    if (checkAppAttestEntitlement) {
        return !(hasAppAndTeam &&
                 pt_compat_process_has_live_entitlement(CFSTR("com.apple.developer.devicecheck.appattest-environment")));
    }
    return !hasAppAndTeam;
}

static NSError *ps_make_devicecheck_error(NSInteger code) {
    NSString *domain = @"com.apple.devicecheck.error";
    NSString * __unsafe_unretained const *sym =
        (NSString * __unsafe_unretained const *)dlsym(RTLD_DEFAULT, "DCErrorDomain");
    if (sym != NULL && *sym != nil && [*sym isKindOfClass:[NSString class]]) {
        domain = *sym;
    }
    return [NSError errorWithDomain:domain code:code userInfo:nil];
}

static BOOL ps_app_attest_reports_supported_for_app(void) {
    return (!pt_is_compat13_7_active() && pt_is_bypass_enabled());
}

static BOOL ps_dc_should_reject_caller(BOOL checkAppAttestEntitlement, const void *caller) {
    return (pt_is_bypass_enabled() || ps_should_degrade_devicecheck_for_compat(checkAppAttestEntitlement)) &&
           !ps_is_effective_system_or_playtools_caller(caller);
}

#define PS_DC_ASYNC_REJECT_IF_NEEDED(isAppAttest, errCodeExpr, handler, caller)             \
    if (ps_dc_should_reject_caller((isAppAttest), (caller))) {                              \
        if ((handler) != nil) {                                                             \
            NSError *err = ps_make_devicecheck_error((errCodeExpr));                        \
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{              \
                (handler)(nil, err);                                                        \
            });                                                                             \
        }                                                                                   \
        return;                                                                             \
    }

- (BOOL) pm_ps_appAttest_isSupported {
    const void *caller = __builtin_return_address(0);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_compat13_7_active()) {
            return NO;
        }
        if (pt_is_bypass_enabled()) {
            return YES;
        }
        if (ps_should_degrade_devicecheck_for_compat(YES)) {
            return NO;
        }
    }
    return [self pm_ps_appAttest_isSupported];
}

- (void) pm_ps_appAttest_generateKeyWithCompletionHandler:(void (^)(NSString * _Nullable keyId, NSError * _Nullable error))completionHandler {
    // DCErrorUnknownSystemFailure (0) when isSupported == YES; DCErrorFeatureUnsupported (1) when NO.
    NSInteger errCode = ps_app_attest_reports_supported_for_app() ? 0 : 1;
    PS_DC_ASYNC_REJECT_IF_NEEDED(YES, errCode, completionHandler, __builtin_return_address(0));
    [self pm_ps_appAttest_generateKeyWithCompletionHandler:completionHandler];
}

- (void) pm_ps_appAttest_attestKey:(NSString *)keyId
                    clientDataHash:(NSData *)clientDataHash
                 completionHandler:(void (^)(NSData * _Nullable attestationObject, NSError * _Nullable error))completionHandler {
    NSInteger errCode = 1;
    if (ps_app_attest_reports_supported_for_app()) {
        BOOL validInput = ([keyId isKindOfClass:[NSString class]] &&
                           keyId.length > 0 &&
                           [clientDataHash isKindOfClass:[NSData class]] &&
                           clientDataHash.length == 32U);
        // DCErrorInvalidInput (2) or DCErrorServerUnavailable (4)
        errCode = validInput ? 4 : 2;
    }
    PS_DC_ASYNC_REJECT_IF_NEEDED(YES, errCode, completionHandler, __builtin_return_address(0));
    [self pm_ps_appAttest_attestKey:keyId clientDataHash:clientDataHash completionHandler:completionHandler];
}

- (void) pm_ps_appAttest_generateAssertion:(NSString *)keyId
                            clientDataHash:(NSData *)clientDataHash
                         completionHandler:(void (^)(NSData * _Nullable assertionObject, NSError * _Nullable error))completionHandler {
    NSInteger errCode = 1;
    if (ps_app_attest_reports_supported_for_app()) {
        BOOL validInput = ([keyId isKindOfClass:[NSString class]] &&
                           keyId.length > 0 &&
                           [clientDataHash isKindOfClass:[NSData class]] &&
                           clientDataHash.length == 32U);
        // DCErrorInvalidInput (2) or DCErrorInvalidKey (3)
        errCode = validInput ? 3 : 2;
    }
    PS_DC_ASYNC_REJECT_IF_NEEDED(YES, errCode, completionHandler, __builtin_return_address(0));
    [self pm_ps_appAttest_generateAssertion:keyId clientDataHash:clientDataHash completionHandler:completionHandler];
}

- (BOOL) pm_ps_dcDevice_isSupported {
    if (ps_dc_should_reject_caller(NO, __builtin_return_address(0))) {
        return NO;
    }
    return [self pm_ps_dcDevice_isSupported];
}

- (void) pm_ps_dcDevice_generateTokenWithCompletionHandler:(void (^)(NSData * _Nullable data, NSError * _Nullable error))completion {
    PS_DC_ASYNC_REJECT_IF_NEEDED(NO, 1, completion, __builtin_return_address(0));
    [self pm_ps_dcDevice_generateTokenWithCompletionHandler:completion];
}


static atomic_bool s_audio_port_name_swizzled = false;
static atomic_bool s_audio_port_uid_swizzled = false;
static atomic_bool s_audio_port_type_swizzled = false;

static BOOL ps_av_string_is_virtual_desktop_audio(NSString *s);

static BOOL ps_str_contains_any_ci(NSString *s, NSArray<NSString *> *keywords) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) {
        return NO;
    }
    for (NSString *kw in keywords) {
        if ([s rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static NSArray<NSString *> *ps_virtual_desktop_audio_tokens(void) {
    static NSArray<NSString *> *s_tokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_tokens = @[
            @"BlackHole", @"Loopback", @"ZoomAudioDevice", @"TeamsAudioDevice",
            @"CADefaultDeviceAggregate", @"Soundflower", @"VB-Cable", @"OBS Virtual", @"Krisp"
        ];
    });
    return s_tokens;
}

static NSString *ps_replace_ci_if_found(NSString *res, NSString *target, NSString *repl, BOOL *changed) {
    if ([res rangeOfString:target options:NSCaseInsensitiveSearch].location != NSNotFound) {
        if (changed != NULL) {
            *changed = YES;
        }
        return [res stringByReplacingOccurrencesOfString:target
                                             withString:repl
                                                options:NSCaseInsensitiveSearch
                                                  range:NSMakeRange(0, res.length)];
    }
    return res;
}

static NSString *ps_replace_if_changed(NSString *res, NSString *raw, NSString *clean) {
    if (raw.length > 0 && clean.length > 0 && ![clean isEqualToString:raw]) {
        return [res stringByReplacingOccurrencesOfString:raw withString:clean];
    }
    return res;
}

static BOOL ps_audio_port_type_is_desktop(NSString *portType) {
    static NSArray<NSString *> *s_desktopTypes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_desktopTypes = @[
            @"DisplayPort", @"HDMI", @"Thunderbolt", @"PCI",
            @"Virtual", @"AVB", @"FireWire", @"Continuity", @"Aggregate"
        ];
    });
    return ps_str_contains_any_ci(portType, s_desktopTypes);
}

static BOOL ps_audio_string_looks_like_input(NSString *s, NSString *portType) {
    if (ps_str_contains_any_ci(portType, @[@"Mic", @"Input"])) {
        return YES;
    }
    return ps_str_contains_any_ci(s, @[@"Microphone", @"Mic", @"Input"]) &&
           !ps_str_contains_any_ci(s, @[@"Speaker", @"Output"]);
}

static NSString *ps_sanitize_audio_port_string(NSString *orig, NSString *portType, BOOL isUID) {
    if (orig.length == 0) {
        return orig;
    }
    NSString *devWord = pt_get_spoofed_device_is_ipad() ? @"iPad" : @"iPhone";
    NSString *micName = isUID ? @"Built-In Microphone" : [NSString stringWithFormat:@"%@ Microphone", devWord];
    if ([portType isEqualToString:@"Speaker"]) {
        if (!isUID && [orig rangeOfString:@"扬声器"].location != NSNotFound) {
            return @"扬声器";
        }
        return @"Speaker";
    }
    if ([portType isEqualToString:@"MicrophoneBuiltIn"]) {
        if (!isUID && [orig rangeOfString:@"麦克风"].location != NSNotFound) {
            return [NSString stringWithFormat:@"%@ 麦克风", devWord];
        }
        return micName;
    }
    if (ps_av_string_is_virtual_desktop_audio(orig) || ps_audio_port_type_is_desktop(portType) ||
        (ps_audio_port_type_is_desktop(orig) &&
         !ps_str_contains_any_ci(orig, @[@"Headphone", @"Headset", @"AirPods", @"Bluetooth"]))) {
        return ps_audio_string_looks_like_input(orig, portType) ? micName : @"Speaker";
    }

    static NSArray<NSString *> *s_macModels = nil;
    static NSArray<NSString *> *s_macDisplays = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_macModels = @[@"MacBook Air", @"MacBook Pro", @"MacBook", @"Mac mini", @"Mac Studio", @"Mac Pro", @"iMac"];
        s_macDisplays = @[@"Studio Display", @"Pro Display XDR", @"Pro Display", @"Apple Display", @"LG UltraFine"];
    });

    NSString *res = orig;
    BOOL changed = NO;
    if ([res rangeOfString:@"BuiltInSpeakerDevice"].location != NSNotFound) {
        res = [res stringByReplacingOccurrencesOfString:@"BuiltInSpeakerDevice" withString:@"Speaker"];
        changed = YES;
    }
    if ([res rangeOfString:@"BuiltInMicrophoneDevice"].location != NSNotFound) {
        res = [res stringByReplacingOccurrencesOfString:@"BuiltInMicrophoneDevice" withString:@"Built-In Microphone"];
        changed = YES;
    }
    if ([res caseInsensitiveCompare:@"Built-in Output"] == NSOrderedSame) {
        return @"Speaker";
    }
    if ([res caseInsensitiveCompare:@"Built-in Input"] == NSOrderedSame ||
        [res caseInsensitiveCompare:@"Built-in Microphone"] == NSOrderedSame) {
        return micName;
    }
    res = ps_replace_ci_if_found(res, @"Built-in Output", @"Speaker", &changed);
    res = ps_replace_ci_if_found(res, @"Built-in Input", micName, &changed);
    if (!isUID) {
        res = ps_replace_ci_if_found(res, @"Built-in Microphone", micName, &changed);
    }
    for (NSString *disp in s_macDisplays) {
        if ([res rangeOfString:disp options:NSCaseInsensitiveSearch].location != NSNotFound) {
            if (ps_str_contains_any_ci(res, @[@"Microphone", @"Mic"])) {
                return micName;
            }
            if (ps_str_contains_any_ci(res, @[@"Speaker", @"Audio"]) ||
                [res caseInsensitiveCompare:disp] == NSOrderedSame) {
                return @"Speaker";
            }
            res = ps_replace_ci_if_found(res, disp, devWord, &changed);
        }
    }
    for (NSString *macModel in s_macModels) {
        res = ps_replace_ci_if_found(res, macModel, devWord, &changed);
    }
    if (changed) {
        NSString *pluralSpeakers = [NSString stringWithFormat:@"%@ Speakers", devWord];
        if ([res caseInsensitiveCompare:pluralSpeakers] == NSOrderedSame) {
            return @"Speaker";
        }
        NSString *zhSpeakers = [NSString stringWithFormat:@"%@ 扬声器", devWord];
        NSString *compactSpeaker = [NSString stringWithFormat:@"%@扬声器", devWord];
        if ([res caseInsensitiveCompare:zhSpeakers] == NSOrderedSame ||
            [res caseInsensitiveCompare:compactSpeaker] == NSOrderedSame) {
            return @"扬声器";
        }
        res = [res stringByReplacingOccurrencesOfString:zhSpeakers withString:@"扬声器"];
        res = [res stringByReplacingOccurrencesOfString:compactSpeaker withString:@"扬声器"];
        NSString *compactMic = [NSString stringWithFormat:@"%@麦克风", devWord];
        res = [res stringByReplacingOccurrencesOfString:compactMic
                                             withString:[NSString stringWithFormat:@"%@ 麦克风", devWord]];
    }
    return res;
}

static NSString *ps_audio_port_read_raw_string(id port, atomic_bool *swzFlag, SEL hookSel, const char *rawSelName) {
    if (port == nil) {
        return nil;
    }
    if (swzFlag != NULL && atomic_load_explicit(swzFlag, memory_order_acquire) && [port respondsToSelector:hookSel]) {
        return ((NSString *(*)(id, SEL))objc_msgSend)(port, hookSel);
    }
    if (rawSelName != NULL) {
        SEL rawSel = sel_registerName(rawSelName);
        if ([port respondsToSelector:rawSel]) {
            return ((NSString *(*)(id, SEL))objc_msgSend)(port, rawSel);
        }
    }
    return nil;
}

static NSString *ps_audio_port_type_raw(id portDesc) {
    return ps_audio_port_read_raw_string(portDesc, &s_audio_port_type_swizzled, @selector(pm_ps_portType), "portType");
}

static BOOL ps_audio_port_is_virtual_desktop(id port) {
    if (port == nil) {
        return NO;
    }
    NSString *rawName = ps_audio_port_read_raw_string(port, &s_audio_port_name_swizzled, @selector(pm_ps_portName), "portName");
    if (ps_av_string_is_virtual_desktop_audio(rawName)) {
        return YES;
    }
    NSString *rawUID = ps_audio_port_read_raw_string(port, &s_audio_port_uid_swizzled, @selector(pm_ps_UID), "UID");
    return ps_av_string_is_virtual_desktop_audio(rawUID);
}

static NSString *ps_sanitize_audio_port_type(id portDesc, NSString *rawType) {
    if (![rawType isKindOfClass:[NSString class]] || rawType.length == 0) {
        return rawType;
    }
    if (ps_audio_port_type_is_desktop(rawType) || ps_audio_port_is_virtual_desktop(portDesc)) {
        NSString *rawName = ps_audio_port_read_raw_string(portDesc, &s_audio_port_name_swizzled, @selector(pm_ps_portName), NULL);
        return ps_audio_string_looks_like_input(rawName, rawType) ? @"MicrophoneBuiltIn" : @"Speaker";
    }
    return rawType;
}

static NSString *ps_audio_port_type(id portDesc) {
    return ps_sanitize_audio_port_type(portDesc, ps_audio_port_type_raw(portDesc));
}

static NSArray *ps_filter_audio_ports_array(NSArray *ports, BOOL keepOneFallback) {
    if (![ports isKindOfClass:[NSArray class]] || ports.count == 0) {
        return ports;
    }
    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:ports.count];
    for (id port in ports) {
        if (!ps_audio_port_is_virtual_desktop(port)) {
            [filtered addObject:port];
        }
    }
    if (keepOneFallback && filtered.count == 0 && ports.count > 0) {
        [filtered addObject:ports.firstObject];
    }
    if (filtered.count < ports.count) {
        pt_shield_hit(PT_SHIELD_AUDIO_ROUTE_SPOOF);
    }
    return [filtered copy];
}

#define PS_DEFINE_AUDIO_PORTS_HOOK(methodName, keepFallback)                         \
- (NSArray *) methodName {                                                           \
    NSArray *orig = [self methodName];                                               \
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {                   \
        return ps_filter_audio_ports_array(orig, (keepFallback));                    \
    }                                                                                \
    return orig;                                                                     \
}

PS_DEFINE_AUDIO_PORTS_HOOK(pm_ps_avsession_availableInputs, NO)
PS_DEFINE_AUDIO_PORTS_HOOK(pm_ps_audio_route_inputs, NO)
PS_DEFINE_AUDIO_PORTS_HOOK(pm_ps_audio_route_outputs, YES)
#undef PS_DEFINE_AUDIO_PORTS_HOOK

typedef struct {
    uint32_t componentType;
    uint32_t componentSubType;
    uint32_t componentManufacturer;
    uint32_t componentFlags;
    uint32_t componentFlagsMask;
} PSAudioComponentDescABI;

static BOOL ps_avau_component_is_hidden(id comp) {
    SEL acSel = sel_registerName("audioComponent");
    if (comp != nil && [comp respondsToSelector:acSel]) {
        struct OpaqueAudioComponent *ac =
            ((struct OpaqueAudioComponent *(*)(id, SEL))objc_msgSend)(comp, acSel);
        return (ac != NULL && pt_is_hidden_audio_component(ac));
    }
    return NO;
}

- (NSArray *) pm_ps_avau_componentsMatchingDescription:(PSAudioComponentDescABI)description {
    NSArray *orig = [self pm_ps_avau_componentsMatchingDescription:description];
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_filter_nsarray_lazy(orig, ps_avau_component_is_hidden);
    }
    return orig;
}

- (NSArray *) pm_ps_avau_componentsPassingTest:(BOOL (^)(id component, BOOL *stop))testHandler {
    if (testHandler != nil && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        BOOL (^userTest)(id, BOOL *) = [testHandler copy];
        return [self pm_ps_avau_componentsPassingTest:^BOOL(id component, BOOL *stop) {
            return !ps_avau_component_is_hidden(component) && userTest(component, stop);
        }];
    }
    return [self pm_ps_avau_componentsPassingTest:testHandler];
}

static _Atomic BOOL s_audio_speaker_override = NO;

static BOOL ps_audio_session_uses_receiver_profile(void) {
    if (!ps_is_iphone_device_model() ||
        atomic_load_explicit(&s_audio_speaker_override, memory_order_acquire)) {
        return NO;
    }
    Class avCls = objc_getClass("AVAudioSession");
    if (avCls == Nil) {
        return NO;
    }
    id session = [avCls sharedInstance];
    if (session == nil) {
        return NO;
    }
    SEL catSel = sel_registerName("category");
    if (![session respondsToSelector:catSel]) {
        return NO;
    }
    NSString *cat = ((NSString *(*)(id, SEL))objc_msgSend)(session, catSel);
    if (![cat isKindOfClass:[NSString class]] ||
        [cat rangeOfString:@"PlayAndRecord"].location == NSNotFound) {
        return NO;
    }
    SEL optsSel = sel_registerName("categoryOptions");
    if ([session respondsToSelector:optsSel]) {
        NSUInteger opts = ((NSUInteger (*)(id, SEL))objc_msgSend)(session, optsSel);
        if ((opts & 0x8U) != 0U) { // AVAudioSessionCategoryOptionDefaultToSpeaker
            return NO;
        }
    }
    SEL modeSel = sel_registerName("mode");
    if ([session respondsToSelector:modeSel]) {
        NSString *mode = ((NSString *(*)(id, SEL))objc_msgSend)(session, modeSel);
        if ([mode isKindOfClass:[NSString class]] &&
            ([mode rangeOfString:@"VideoChat"].location != NSNotFound ||
             [mode rangeOfString:@"VideoRecording"].location != NSNotFound ||
             [mode rangeOfString:@"GameChat"].location != NSNotFound)) {
            return NO;
        }
    }
    return YES;
}

- (NSString *) pm_ps_portType {
    NSString *orig = [self pm_ps_portType];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *san = ps_sanitize_audio_port_type(self, orig);
        if ([san isEqualToString:@"Speaker"] && ps_audio_session_uses_receiver_profile()) {
            return @"Receiver";
        }
        return san;
    }
    return orig;
}

- (NSString *) pm_ps_portName {
    NSString *orig = [self pm_ps_portName];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *sanType = ps_audio_port_type(self);
        if ([sanType isEqualToString:@"Speaker"] && ps_audio_session_uses_receiver_profile()) {
            return @"Receiver";
        }
        return ps_sanitize_audio_port_string(orig, sanType, NO);
    }
    return orig;
}

- (NSString *) pm_ps_UID {
    NSString *orig = [self pm_ps_UID];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *sanType = ps_audio_port_type(self);
        if ([sanType isEqualToString:@"Speaker"] && ps_audio_session_uses_receiver_profile()) {
            return @"Built-In Receiver";
        }
        return ps_sanitize_audio_port_string(orig, sanType, YES);
    }
    return orig;
}

static NSString *ps_sanitize_audio_description_text(NSString *desc) {
    if (![desc isKindOfClass:[NSString class]] || desc.length == 0) {
        return desc;
    }
    NSString *res = desc;
    static NSArray<NSString *> *s_extraBadTokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_extraBadTokens = @[@"DisplayPort", @"Thunderbolt", @"HDMI", @"ContinuityMicrophone"];
    });
    for (NSString *tok in ps_virtual_desktop_audio_tokens()) {
        res = ps_replace_ci_if_found(res, tok, @"Speaker", NULL);
    }
    for (NSString *tok in s_extraBadTokens) {
        res = ps_replace_ci_if_found(res, tok, @"Speaker", NULL);
    }
    return ps_sanitize_audio_port_string(res, nil, NO);
}

- (NSString *) pm_ps_audio_port_description {
    NSString *origDesc = [self pm_ps_audio_port_description];
    if (origDesc.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *rawType = ps_audio_port_type_raw(self);
        NSString *sanitizedType = ps_sanitize_audio_port_type(self, rawType);
        if ([sanitizedType isEqualToString:@"Speaker"] && ps_audio_session_uses_receiver_profile()) {
            sanitizedType = @"Receiver";
        }
        NSString *res = ps_replace_if_changed(origDesc, rawType, sanitizedType);
        if (atomic_load_explicit(&s_audio_port_name_swizzled, memory_order_acquire)) {
            NSString *realName = [self pm_ps_portName];
            NSString *sanName = [sanitizedType isEqualToString:@"Receiver"]
                ? @"Receiver"
                : ps_sanitize_audio_port_string(realName, sanitizedType, NO);
            res = ps_replace_if_changed(res, realName, sanName);
        }
        if (atomic_load_explicit(&s_audio_port_uid_swizzled, memory_order_acquire)) {
            NSString *realUID = [self pm_ps_UID];
            NSString *sanUID = [sanitizedType isEqualToString:@"Receiver"]
                ? @"Built-In Receiver"
                : ps_sanitize_audio_port_string(realUID, sanitizedType, YES);
            res = ps_replace_if_changed(res, realUID, sanUID);
        }
        return ps_sanitize_audio_description_text(res);
    }
    return origDesc;
}

- (NSString *) pm_ps_audio_ch_owningPortUID {
    NSString *orig = [self pm_ps_audio_ch_owningPortUID];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *san = ps_sanitize_audio_port_string(orig, nil, YES);
        if ([san isEqualToString:@"Speaker"] && ps_audio_session_uses_receiver_profile()) {
            return @"Built-In Receiver";
        }
        return san;
    }
    return orig;
}

- (NSString *) pm_ps_audio_ch_channelName {
    NSString *orig = [self pm_ps_audio_ch_channelName];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        if ([orig caseInsensitiveCompare:@"Left"] == NSOrderedSame ||
            [orig caseInsensitiveCompare:@"Right"] == NSOrderedSame) {
            return orig;
        }
        return ps_sanitize_audio_description_text(orig);
    }
    return orig;
}

- (NSString *) pm_ps_audio_ch_description {
    NSString *orig = [self pm_ps_audio_ch_description];
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_audio_description_text(orig);
    }
    return orig;
}

- (BOOL) pm_ps_avsession_overrideOutputAudioPort:(NSUInteger)portOverride error:(NSError **)outError {
    BOOL ok = [self pm_ps_avsession_overrideOutputAudioPort:portOverride error:outError];
    if (!ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ok;
    }
    if (ok) {
        atomic_store_explicit(&s_audio_speaker_override, (portOverride == 0x73706B72U /* 'spkr' */), memory_order_release);
        return YES;
    }
    if (ps_is_iphone_device_model() &&
        (portOverride == 0x73706B72U || portOverride == 0U)) {
        atomic_store_explicit(&s_audio_speaker_override, (portOverride == 0x73706B72U), memory_order_release);
        if (outError != NULL) {
            *outError = nil;
        }
        return YES;
    }
    return NO;
}

- (BOOL) pm_ps_avsession_setCategory:(NSString *)category error:(NSError **)outError {
    atomic_store_explicit(&s_audio_speaker_override, NO, memory_order_release);
    return [self pm_ps_avsession_setCategory:category error:outError];
}

- (BOOL) pm_ps_avsession_setCategory:(NSString *)category withOptions:(NSUInteger)options error:(NSError **)outError {
    atomic_store_explicit(&s_audio_speaker_override, NO, memory_order_release);
    return [self pm_ps_avsession_setCategory:category withOptions:options error:outError];
}

- (BOOL) pm_ps_avsession_setCategory:(NSString *)category
                                mode:(NSString *)mode
                             options:(NSUInteger)options
                               error:(NSError **)outError {
    atomic_store_explicit(&s_audio_speaker_override, NO, memory_order_release);
    return [self pm_ps_avsession_setCategory:category mode:mode options:options error:outError];
}

- (double) pm_ps_avsession_sampleRate {
    double orig = [self pm_ps_avsession_sampleRate];
    if (!ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return orig;
    }
    if (!isfinite(orig) || orig <= 0.0) {
        return 48000.0;
    }
    if (orig > 48000.0) {
        SEL routeSel = sel_registerName("currentRoute");
        if ([self respondsToSelector:routeSel]) {
            id route = ((id (*)(id, SEL))objc_msgSend)(self, routeSel);
            SEL outsSel = sel_registerName("outputs");
            if (route != nil && [route respondsToSelector:outsSel]) {
                NSArray *outs = ((NSArray *(*)(id, SEL))objc_msgSend)(route, outsSel);
                id firstOut = outs.firstObject;
                NSString *t = ps_audio_port_type(firstOut);
                if ([t isEqualToString:@"Speaker"] || [t isEqualToString:@"Receiver"] ||
                    [t isEqualToString:@"MicrophoneBuiltIn"]) {
                    return 48000.0;
                }
            }
        }
    }
    return orig;
}

typedef enum {
    PS_AV_SLOT_NAME = 0,
    PS_AV_SLOT_MODEL_ID,
    PS_AV_SLOT_UNIQUE_ID,
    PS_AV_SLOT_DESC,
    PS_AV_SLOT_FOV,
    PS_AV_SLOT_HAS_FLASH,
    PS_AV_SLOT_HAS_TORCH,
    PS_AV_SLOT_MFR,
    PS_AV_SLOT_TRANSPORT,
    PS_AV_SLOT_COUNT
} ps_av_orig_slot_t;

static os_unfair_lock s_av_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_av_orig_imps[PS_AV_SLOT_COUNT] = { NULL };
static os_unfair_lock s_ch_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_ch_orig_supports_haptics_imps = NULL;
static atomic_bool s_gc_app_bg_events = false;
static atomic_bool s_gc_app_bg_events_set = false;
static atomic_bool s_gc_playtools_bg_active = false;
static os_unfair_lock s_av_uid_map_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSString *> *ps_av_synth_uid_map(void) {
    static NSMutableDictionary<NSString *, NSString *> *s_map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_map = [[NSMutableDictionary alloc] initWithCapacity:16];
    });
    return s_map;
}

#define PS_AV_CALL_ORIG_INTO(outVar, slot, obj, fnType, sel) do {                              \
    BOOL _pushed = NO;                                                                         \
    IMP _origIMP = ps_lookup_orig_imp_and_push(&s_av_swizzle_lock,                             \
                                               s_av_orig_imps[(slot)], (obj), &_pushed);       \
    if (_origIMP != NULL) {                                                                    \
        @try {                                                                                 \
            (outVar) = ((fnType)_origIMP)((obj), (sel));                                       \
        } @finally {                                                                           \
            ps_pop_orig_imp_frame(_pushed);                                                    \
        }                                                                                      \
    }                                                                                          \
} while (0)

static BOOL ps_av_has_flash_or_torch(id dev, ps_av_orig_slot_t slot, const char *selName, const void *caller) {
    BOOL orig = NO;
    PS_AV_CALL_ORIG_INTO(orig, slot, dev, BOOL (*)(id, SEL), sel_registerName(selName));
    if (ps_mi_is_app_bypass_caller(caller)) {
        SEL posSel = sel_registerName("position");
        if ([dev respondsToSelector:posSel]) {
            NSInteger pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
            if (pos == 2) return NO;
            if (pos == 1) return YES;
        }
    }
    return orig;
}

- (BOOL) pm_ps_av_hasFlash {
    return ps_av_has_flash_or_torch(self, PS_AV_SLOT_HAS_FLASH, "hasFlash", __builtin_return_address(0));
}

- (BOOL) pm_ps_av_hasTorch {
    return ps_av_has_flash_or_torch(self, PS_AV_SLOT_HAS_TORCH, "hasTorch", __builtin_return_address(0));
}

- (float) pm_ps_av_videoFieldOfView {
    float orig = 0.0f;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_FOV, self, float (*)(id, SEL), sel_registerName("videoFieldOfView"));
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0)) && (!isfinite(orig) || orig <= 0.0f)) {
        return 63.0f;
    }
    return orig;
}

static void ps_swizzle_capture_format_class(Class cls) {
    if (cls == Nil) {
        return;
    }
    SEL fovSel = sel_registerName("videoFieldOfView");
    if (class_getInstanceMethod(cls, fovSel) != NULL) {
        ps_swizzle_class_sel_storing_imp(&s_av_swizzle_lock, &s_av_orig_imps[PS_AV_SLOT_FOV], cls,
                                         fovSel, @selector(pm_ps_av_videoFieldOfView));
    }
}

static const char kPSVirtualCamPosKey = 0;
static const char kPSVirtualCamStateKey = 0;
static const char kPSAVDiscoveryCriteriaKey = 0;
static Class s_virtual_capture_device_cls = Nil;
static Class s_virtual_fps_range_cls = Nil;
static Class s_virtual_device_format_cls = Nil;

static os_unfair_lock s_ps_mi_lazy_state_lock = OS_UNFAIR_LOCK_INIT;

static PSVirtualCaptureDeviceState *ps_vcam_dev_state(id self) {
    PSVirtualCaptureDeviceState *st = objc_getAssociatedObject(self, &kPSVirtualCamStateKey);
    if (st == nil && self != nil) {
        PSVirtualCaptureDeviceState *fresh = [[PSVirtualCaptureDeviceState alloc] init];
        os_unfair_lock_lock(&s_ps_mi_lazy_state_lock);
        st = objc_getAssociatedObject(self, &kPSVirtualCamStateKey);
        if (st == nil) {
            st = fresh;
            objc_setAssociatedObject(self, &kPSVirtualCamStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        os_unfair_lock_unlock(&s_ps_mi_lazy_state_lock);
    }
    return st;
}

static void *ps_vcam_shared_format_desc(void) {
    static void *s_desc = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        typedef int32_t (*pt_cm_vfmt_create_fn)(CFAllocatorRef, uint32_t, int32_t, int32_t, CFDictionaryRef, void **);
        pt_cm_vfmt_create_fn createFn = (pt_cm_vfmt_create_fn)dlsym(RTLD_DEFAULT, "CMVideoFormatDescriptionCreate");
        if (createFn != NULL) {
            void *desc = NULL;
            if (createFn(kCFAllocatorDefault, 0x34323076U /* '420v' */, 1280, 720, NULL, &desc) == 0) {
                s_desc = desc;
            }
        }
    });
    return s_desc;
}

static Class ps_vcam_fps_range_class_synth(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseCls = objc_getClass("AVFrameRateRange");
        if (baseCls == Nil) return;
        Class cls = objc_allocateClassPair(baseCls, "PSVirtualFrameRateRange", 0);
        if (cls == Nil) {
            s_virtual_fps_range_cls = objc_getClass("PSVirtualFrameRateRange");
            if (s_virtual_fps_range_cls != Nil) pt_register_hidden_runtime_class_ptr(s_virtual_fps_range_cls);
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) class_addMethod(cls, @selector(init), initIMP, "@@:");
        class_addMethod(cls, sel_registerName("dealloc"), (IMP)ps_virtual_root_dealloc, "v@:");
        double (^minFps)(id) = ^double(id _s) { (void)_s; return 5.0; };
        double (^maxFps)(id) = ^double(id _s) { (void)_s; return 30.0; };
        ps_mi_cm_time_t (^minDur)(id) = ^ps_mi_cm_time_t(id _s) { (void)_s; return (ps_mi_cm_time_t){ 1, 30, 1, 0 }; };
        ps_mi_cm_time_t (^maxDur)(id) = ^ps_mi_cm_time_t(id _s) { (void)_s; return (ps_mi_cm_time_t){ 1, 5, 1, 0 }; };
        Class (^retCls)(id) = ^Class(id _s) { (void)_s; return objc_getClass("AVFrameRateRange") ?: [NSObject class]; };
        class_addMethod(cls, sel_registerName("class"), imp_implementationWithBlock(retCls), "#@:");
        class_addMethod(cls, sel_registerName("description"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("debugDescription"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("minFrameRate"), imp_implementationWithBlock(minFps), "d@:");
        class_addMethod(cls, sel_registerName("maxFrameRate"), imp_implementationWithBlock(maxFps), "d@:");
        class_addMethod(cls, sel_registerName("minFrameDuration"), imp_implementationWithBlock(minDur), "{?=qiIq}@:");
        class_addMethod(cls, sel_registerName("maxFrameDuration"), imp_implementationWithBlock(maxDur), "{?=qiIq}@:");
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualFrameRateRange");
        pt_register_hidden_runtime_class_ptr(cls);
        s_virtual_fps_range_cls = cls;
    });
    return s_virtual_fps_range_cls;
}

static id ps_vcam_shared_fps_range(void) {
    static id s_range = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = ps_vcam_fps_range_class_synth();
        if (cls != Nil) s_range = [[cls alloc] init];
    });
    return s_range;
}

static Class ps_vcam_device_format_class_synth(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseCls = objc_getClass("AVCaptureDeviceFormat");
        if (baseCls == Nil) return;
        Class cls = objc_allocateClassPair(baseCls, "PSVirtualCaptureDeviceFormat", 0);
        if (cls == Nil) {
            s_virtual_device_format_cls = objc_getClass("PSVirtualCaptureDeviceFormat");
            if (s_virtual_device_format_cls != Nil) pt_register_hidden_runtime_class_ptr(s_virtual_device_format_cls);
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) class_addMethod(cls, @selector(init), initIMP, "@@:");
        class_addMethod(cls, sel_registerName("dealloc"), (IMP)ps_virtual_root_dealloc, "v@:");
        Class (^retCls)(id) = ^Class(id _s) { (void)_s; return objc_getClass("AVCaptureDeviceFormat") ?: [NSObject class]; };
        NSString *(^mediaType)(id) = ^NSString *(id _s) { (void)_s; return @"vide"; };
        void *(^fmtDesc)(id) = ^void *(id _s) { (void)_s; return ps_vcam_shared_format_desc(); };
        NSArray *(^fpsRanges)(id) = ^NSArray *(id _s) {
            (void)_s;
            id r = ps_vcam_shared_fps_range();
            return r ? @[r] : @[];
        };
        CGFloat (^maxZoom)(id) = ^CGFloat(id _s) { (void)_s; return 4.0; };
        CGFloat (^upscale)(id) = ^CGFloat(id _s) { (void)_s; return 1.0; };
        float (^fov)(id) = ^float(id _s) { (void)_s; return 63.0f; };
        BOOL (^retNO)(id) = ^BOOL(id _s) { (void)_s; return NO; };
        BOOL (^stabSupp)(id, NSInteger) = ^BOOL(id _s, NSInteger mode) { (void)_s; return mode == 0; };
        ps_mi_cm_dims_t (^stillDims)(id) = ^ps_mi_cm_dims_t(id _s) { (void)_s; return (ps_mi_cm_dims_t){ 1280, 720 }; };
        NSArray *(^colorSpaces)(id) = ^NSArray *(id _s) { (void)_s; return @[ @(0) ]; };
        void *(^retNullPtr)(id) = ^void *(id _s) { (void)_s; return NULL; };

        class_addMethod(cls, sel_registerName("class"), imp_implementationWithBlock(retCls), "#@:");
        class_addMethod(cls, sel_registerName("description"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("debugDescription"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("figCaptureSourceVideoFormat"), imp_implementationWithBlock(retNullPtr), "^v@:");
        class_addMethod(cls, sel_registerName("mediaType"), imp_implementationWithBlock(mediaType), "@@:");
        class_addMethod(cls, sel_registerName("formatDescription"), imp_implementationWithBlock(fmtDesc), "^{opaqueCMFormatDescription=}@:");
        class_addMethod(cls, sel_registerName("videoSupportedFrameRateRanges"), imp_implementationWithBlock(fpsRanges), "@@:");
        class_addMethod(cls, sel_registerName("videoMaxZoomFactor"), imp_implementationWithBlock(maxZoom), "d@:");
        class_addMethod(cls, sel_registerName("videoZoomFactorUpscaleThreshold"), imp_implementationWithBlock(upscale), "d@:");
        class_addMethod(cls, sel_registerName("videoFieldOfView"), imp_implementationWithBlock(fov), "f@:");
        class_addMethod(cls, sel_registerName("isVideoBinned"), imp_implementationWithBlock(retNO), "B@:");
        class_addMethod(cls, sel_registerName("isVideoStabilizationModeSupported:"), imp_implementationWithBlock(stabSupp), "B@:q");
        class_addMethod(cls, sel_registerName("isVideoHDRSupported"), imp_implementationWithBlock(retNO), "B@:");
        class_addMethod(cls, sel_registerName("highResolutionStillImageDimensions"), imp_implementationWithBlock(stillDims), "{?=ii}@:");
        class_addMethod(cls, sel_registerName("supportedColorSpaces"), imp_implementationWithBlock(colorSpaces), "@@:");
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualCaptureDeviceFormat");
        pt_register_hidden_runtime_class_ptr(cls);
        s_virtual_device_format_cls = cls;
    });
    return s_virtual_device_format_cls;
}

static id ps_vcam_shared_device_format(void) {
    static id s_fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = ps_vcam_device_format_class_synth();
        if (cls != Nil) s_fmt = [[cls alloc] init];
    });
    return s_fmt;
}

static NSInteger ps_vcam_position(id self, SEL _cmd) {
    (void)_cmd;
    NSNumber *n = objc_getAssociatedObject(self, &kPSVirtualCamPosKey);
    return (n != nil) ? [n integerValue] : 1;
}

static Class ps_vcam_class(id self, SEL _cmd) {
    (void)_cmd;
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        Class avCls = objc_getClass("AVCaptureDevice");
        if (avCls != Nil) {
            return avCls;
        }
    }
    return object_getClass(self);
}

static NSString *ps_vcam_uniqueID(id self, SEL _cmd) {
    (void)_cmd;
    return (ps_vcam_position(self, NULL) == 2)
        ? @"com.apple.avfoundation.avcapturedevice.built-in_video:1"
        : @"com.apple.avfoundation.avcapturedevice.built-in_video:0";
}

static NSString *ps_vcam_localizedName(id self, SEL _cmd) {
    (void)_cmd;
    return (ps_vcam_position(self, NULL) == 2) ? @"Front Camera" : @"Back Camera";
}

static NSString *ps_vcam_manufacturer(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @"Apple Inc.";
}

static NSString *ps_vcam_deviceType(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @"AVCaptureDeviceTypeBuiltInWideAngleCamera";
}

static BOOL ps_vcam_hasMediaType(id self, SEL _cmd, NSString *mediaType) {
    (void)self; (void)_cmd;
    return ([mediaType isKindOfClass:[NSString class]] && [mediaType isEqualToString:@"vide"]);
}

static BOOL ps_vcam_isConnected(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static BOOL ps_vcam_return_no(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static BOOL ps_vcam_hasFlashOrTorch(id self, SEL _cmd) {
    (void)_cmd;
    return (ps_vcam_position(self, NULL) == 1);
}

static int32_t ps_vcam_transportType(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 0x626C746E; // 'bltn'
}

static NSArray *ps_vcam_formats(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    id fmt = ps_vcam_shared_device_format();
    return fmt ? @[fmt] : @[];
}

static id ps_vcam_activeFormat(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    id f = st->_activeFormat;
    os_unfair_lock_unlock(&st->_lock);
    return f ?: ps_vcam_shared_device_format();
}

static void ps_vcam_setActiveFormat(id self, SEL _cmd, id fmt) {
    (void)_cmd;
    if (fmt == nil) return;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    id oldFmt = st->_activeFormat;
    st->_activeFormat = fmt;
    os_unfair_lock_unlock(&st->_lock);
    (void)oldFmt;
}

static BOOL ps_vcam_supports_preset(id self, SEL _cmd, id preset) {
    (void)_cmd; (void)preset;
    return pt_vcam_feed_is_enabled_for_position(ps_vcam_position(self, NULL));
}

static BOOL ps_vcam_lockForConfiguration(id self, SEL _cmd, NSError **outError) {
    (void)_cmd;
    if (pt_vcam_feed_is_enabled_for_position(ps_vcam_position(self, NULL))) {
        if (outError != NULL) {
            *outError = nil;
        }
        return YES;
    }
    if (outError != NULL) {
        *outError = [NSError errorWithDomain:@"AVFoundationErrorDomain"
                                        code:-11814
                                    userInfo:@{ NSLocalizedDescriptionKey : @"Cannot use capture device." }];
    }
    return NO;
}

static void ps_vcam_unlockForConfiguration(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

static CGFloat ps_vcam_zoom_one(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return (CGFloat)1.0;
}

static CGFloat ps_vcam_zoom_max(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return (CGFloat)4.0;
}

static CGFloat ps_vcam_get_zoom(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    CGFloat z = st->_videoZoomFactor;
    os_unfair_lock_unlock(&st->_lock);
    return z;
}

static void ps_vcam_set_zoom(id self, SEL _cmd, CGFloat z) {
    (void)_cmd;
    if (!isfinite(z) || z < 1.0) z = 1.0;
    if (z > 4.0) z = 4.0;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_videoZoomFactor = z;
    os_unfair_lock_unlock(&st->_lock);
}

static void ps_vcam_ramp_zoom(id self, SEL _cmd, CGFloat z, float rate) {
    (void)rate;
    ps_vcam_set_zoom(self, _cmd, z);
}

static void ps_vcam_void_noop(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

static BOOL ps_vcam_bool_yes(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static float ps_vcam_bias_min(id self, SEL _cmd) { (void)self; (void)_cmd; return -8.0f; }
static float ps_vcam_bias_max(id self, SEL _cmd) { (void)self; (void)_cmd; return 8.0f; }
static float ps_vcam_bias_zero(id self, SEL _cmd) { (void)self; (void)_cmd; return 0.0f; }

static BOOL ps_vcam_mode_0_to_2_supp(id self, SEL _cmd, NSInteger mode) {
    (void)self; (void)_cmd;
    return (mode >= 0 && mode <= 2);
}

static BOOL ps_vcam_torch_mode_supp(id self, SEL _cmd, NSInteger mode) {
    (void)_cmd;
    return (mode == 0 || (ps_vcam_position(self, NULL) == 1 && mode >= 0 && mode <= 2));
}

static NSInteger ps_vcam_get_torch_mode(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger m = st->_torchMode;
    os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_set_torch_mode(id self, SEL _cmd, NSInteger mode) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_torchMode = mode;
    st->_torchLevel = (mode == 1) ? 1.0f : 0.0f;
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_is_torch_active(id self, SEL _cmd) {
    return ps_vcam_get_torch_mode(self, _cmd) == 1;
}
static float ps_vcam_get_torch_level(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    float l = st->_torchLevel;
    os_unfair_lock_unlock(&st->_lock);
    return l;
}
static BOOL ps_vcam_set_torch_level(id self, SEL _cmd, float level, NSError **outErr) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_torchMode = (level > 0.0f) ? 1 : 0;
    st->_torchLevel = (level < 0.0f) ? 0.0f : (level > 1.0f ? 1.0f : level);
    os_unfair_lock_unlock(&st->_lock);
    if (outErr != NULL) *outErr = nil;
    return YES;
}
static NSInteger ps_vcam_get_flash_mode(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger m = st->_flashMode;
    os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_set_flash_mode(id self, SEL _cmd, NSInteger mode) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_flashMode = mode;
    os_unfair_lock_unlock(&st->_lock);
}
static NSInteger ps_vcam_get_focus_mode(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger m = st->_focusMode;
    os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_set_focus_mode(id self, SEL _cmd, NSInteger mode) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_focusMode = mode;
    os_unfair_lock_unlock(&st->_lock);
}
static CGPoint ps_vcam_get_focus_poi(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    CGPoint p = st->_focusPOI;
    os_unfair_lock_unlock(&st->_lock);
    return p;
}
static void ps_vcam_set_focus_poi(id self, SEL _cmd, CGPoint p) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_focusPOI = p;
    os_unfair_lock_unlock(&st->_lock);
}
static NSInteger ps_vcam_get_af_range(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger r = st->_autoFocusRangeRestriction;
    os_unfair_lock_unlock(&st->_lock);
    return r;
}
static void ps_vcam_set_af_range(id self, SEL _cmd, NSInteger r) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_autoFocusRangeRestriction = r;
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_get_smooth_af(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    BOOL b = st->_smoothAutoFocusEnabled;
    os_unfair_lock_unlock(&st->_lock);
    return b;
}
static void ps_vcam_set_smooth_af(id self, SEL _cmd, BOOL b) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_smoothAutoFocusEnabled = b;
    os_unfair_lock_unlock(&st->_lock);
}
static NSInteger ps_vcam_get_exp_mode(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger m = st->_exposureMode;
    os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_set_exp_mode(id self, SEL _cmd, NSInteger m) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_exposureMode = m;
    os_unfair_lock_unlock(&st->_lock);
}
static CGPoint ps_vcam_get_exp_poi(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    CGPoint p = st->_exposurePOI;
    os_unfair_lock_unlock(&st->_lock);
    return p;
}
static void ps_vcam_set_exp_poi(id self, SEL _cmd, CGPoint p) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_exposurePOI = p;
    os_unfair_lock_unlock(&st->_lock);
}
static NSInteger ps_vcam_get_wb_mode(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    NSInteger m = st->_whiteBalanceMode;
    os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_set_wb_mode(id self, SEL _cmd, NSInteger m) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_whiteBalanceMode = m;
    os_unfair_lock_unlock(&st->_lock);
}
static ps_mi_cm_time_t ps_vcam_get_min_dur(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    ps_mi_cm_time_t t = st->_activeMinDur;
    os_unfair_lock_unlock(&st->_lock);
    return t;
}
static void ps_vcam_set_min_dur(id self, SEL _cmd, ps_mi_cm_time_t t) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_activeMinDur = t;
    os_unfair_lock_unlock(&st->_lock);
}
static ps_mi_cm_time_t ps_vcam_get_max_dur(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    ps_mi_cm_time_t t = st->_activeMaxDur;
    os_unfair_lock_unlock(&st->_lock);
    return t;
}
static void ps_vcam_set_max_dur(id self, SEL _cmd, ps_mi_cm_time_t t) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_activeMaxDur = t;
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_get_low_light(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    BOOL b = st->_lowLightBoost;
    os_unfair_lock_unlock(&st->_lock);
    return b;
}
static void ps_vcam_set_low_light(id self, SEL _cmd, BOOL b) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_lowLightBoost = b;
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_get_subj_area(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    BOOL b = st->_subjectAreaChangeMonitoringEnabled;
    os_unfair_lock_unlock(&st->_lock);
    return b;
}
static void ps_vcam_set_subj_area(id self, SEL _cmd, BOOL b) {
    (void)_cmd;
    PSVirtualCaptureDeviceState *st = ps_vcam_dev_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_subjectAreaChangeMonitoringEnabled = b;
    os_unfair_lock_unlock(&st->_lock);
}

static float ps_vcam_lensAperture(id self, SEL _cmd) {
    (void)_cmd;
    return (ps_vcam_position(self, NULL) == 2) ? 2.2f : 1.8f;
}

static NSString *ps_vcam_description(id self, SEL _cmd) {
    (void)_cmd;
    return [NSString stringWithFormat:@"<AVCaptureFigVideoDevice: %p [%@][%@]>",
            self, ps_vcam_localizedName(self, NULL), ps_vcam_uniqueID(self, NULL)];
}

static void ps_vcam_add_registered_method(Class cls, Class avCls, SEL sel, IMP hookIMP, const char *types) {
    if (cls == Nil || sel == NULL || hookIMP == NULL) {
        return;
    }
    class_addMethod(cls, sel, hookIMP, types);
    Method superMethod = (avCls != Nil) ? class_getInstanceMethod(avCls, sel) : NULL;
    IMP superIMP = (superMethod != NULL)
        ? method_getImplementation(superMethod)
        : ((avCls != Nil) ? class_getMethodImplementation(avCls, @selector(description)) : NULL);
    if (superIMP != NULL && superIMP != hookIMP) {
        const void *rawOrig = pt_lookup_swizzled_raw_orig_imp((const void *)superIMP);
        if (rawOrig != NULL) {
            superIMP = (IMP)rawOrig;
        }
        pt_register_swizzled_imp((const void *)hookIMP, (const void *)superIMP);
    }
}

extern __attribute__((visibility("hidden"))) void pt_register_hidden_runtime_class_ptr(Class cls);

static Class ps_virtual_capture_device_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class avCls = objc_getClass("AVCaptureDevice");
        if (avCls == Nil) {
            return;
        }
        Class cls = objc_allocateClassPair(avCls, "PSVirtualCaptureDevice", 0);
        if (cls == Nil) {
            cls = objc_getClass("PSVirtualCaptureDevice");
            s_virtual_capture_device_cls = cls;
            if (cls != Nil) {
                pt_register_hidden_runtime_class_ptr(cls);
            }
            return;
        }
        IMP nsInitIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (nsInitIMP != NULL) {
            class_addMethod(cls, @selector(init), nsInitIMP, "@@:");
        }
        static const struct {
            const char *selName;
            IMP imp;
            const char *types;
        } kVCamMethods[] = {
            { "dealloc", (IMP)ps_virtual_root_dealloc, "v@:" },
            { "class", (IMP)ps_vcam_class, "#@:" },
            { "position", (IMP)ps_vcam_position, "q@:" },
            { "uniqueID", (IMP)ps_vcam_uniqueID, "@@:" },
            { "modelID", (IMP)ps_vcam_uniqueID, "@@:" },
            { "localizedName", (IMP)ps_vcam_localizedName, "@@:" },
            { "manufacturer", (IMP)ps_vcam_manufacturer, "@@:" },
            { "deviceType", (IMP)ps_vcam_deviceType, "@@:" },
            { "hasMediaType:", (IMP)ps_vcam_hasMediaType, "B@:@" },
            { "isConnected", (IMP)ps_vcam_isConnected, "B@:" },
            { "isSuspended", (IMP)ps_vcam_return_no, "B@:" },
            { "hasFlash", (IMP)ps_vcam_hasFlashOrTorch, "B@:" },
            { "isFlashAvailable", (IMP)ps_vcam_hasFlashOrTorch, "B@:" },
            { "flashMode", (IMP)ps_vcam_get_flash_mode, "q@:" },
            { "setFlashMode:", (IMP)ps_vcam_set_flash_mode, "v@:q" },
            { "isFlashModeSupported:", (IMP)ps_vcam_torch_mode_supp, "B@:q" },
            { "isFlashActive", (IMP)ps_vcam_return_no, "B@:" },
            { "hasTorch", (IMP)ps_vcam_hasFlashOrTorch, "B@:" },
            { "isTorchAvailable", (IMP)ps_vcam_hasFlashOrTorch, "B@:" },
            { "torchMode", (IMP)ps_vcam_get_torch_mode, "q@:" },
            { "setTorchMode:", (IMP)ps_vcam_set_torch_mode, "v@:q" },
            { "isTorchModeSupported:", (IMP)ps_vcam_torch_mode_supp, "B@:q" },
            { "isTorchActive", (IMP)ps_vcam_is_torch_active, "B@:" },
            { "torchLevel", (IMP)ps_vcam_get_torch_level, "f@:" },
            { "setTorchModeOnWithLevel:error:", (IMP)ps_vcam_set_torch_level, "B@:f^@" },
            { "transportType", (IMP)ps_vcam_transportType, "i@:" },
            { "isVirtualDevice", (IMP)ps_vcam_return_no, "B@:" },
            { "formats", (IMP)ps_vcam_formats, "@@:" },
            { "activeFormat", (IMP)ps_vcam_activeFormat, "@@:" },
            { "setActiveFormat:", (IMP)ps_vcam_setActiveFormat, "v@:@" },
            { "lockForConfiguration:", (IMP)ps_vcam_lockForConfiguration, "B@:^@" },
            { "unlockForConfiguration", (IMP)ps_vcam_unlockForConfiguration, "v@:" },
            { "minAvailableVideoZoomFactor", (IMP)ps_vcam_zoom_one, "d@:" },
            { "maxAvailableVideoZoomFactor", (IMP)ps_vcam_zoom_max, "d@:" },
            { "videoZoomFactor", (IMP)ps_vcam_get_zoom, "d@:" },
            { "setVideoZoomFactor:", (IMP)ps_vcam_set_zoom, "v@:d" },
            { "rampToVideoZoomFactor:withRate:", (IMP)ps_vcam_ramp_zoom, "v@:df" },
            { "cancelVideoZoomRamp", (IMP)ps_vcam_void_noop, "v@:" },
            { "isRampingVideoZoom", (IMP)ps_vcam_return_no, "B@:" },
            { "lensAperture", (IMP)ps_vcam_lensAperture, "f@:" },
            { "focusMode", (IMP)ps_vcam_get_focus_mode, "q@:" },
            { "setFocusMode:", (IMP)ps_vcam_set_focus_mode, "v@:q" },
            { "isFocusModeSupported:", (IMP)ps_vcam_mode_0_to_2_supp, "B@:q" },
            { "isFocusPointOfInterestSupported", (IMP)ps_vcam_bool_yes, "B@:" },
            { "focusPointOfInterest", (IMP)ps_vcam_get_focus_poi, "{CGPoint=dd}@:" },
            { "setFocusPointOfInterest:", (IMP)ps_vcam_set_focus_poi, "v@:{CGPoint=dd}" },
            { "isAdjustingFocus", (IMP)ps_vcam_return_no, "B@:" },
            { "isAutoFocusRangeRestrictionSupported", (IMP)ps_vcam_return_no, "B@:" },
            { "autoFocusRangeRestriction", (IMP)ps_vcam_get_af_range, "q@:" },
            { "setAutoFocusRangeRestriction:", (IMP)ps_vcam_set_af_range, "v@:q" },
            { "isSmoothAutoFocusSupported", (IMP)ps_vcam_return_no, "B@:" },
            { "isSmoothAutoFocusEnabled", (IMP)ps_vcam_get_smooth_af, "B@:" },
            { "setSmoothAutoFocusEnabled:", (IMP)ps_vcam_set_smooth_af, "v@:B" },
            { "exposureMode", (IMP)ps_vcam_get_exp_mode, "q@:" },
            { "setExposureMode:", (IMP)ps_vcam_set_exp_mode, "v@:q" },
            { "isExposureModeSupported:", (IMP)ps_vcam_mode_0_to_2_supp, "B@:q" },
            { "isExposurePointOfInterestSupported", (IMP)ps_vcam_bool_yes, "B@:" },
            { "exposurePointOfInterest", (IMP)ps_vcam_get_exp_poi, "{CGPoint=dd}@:" },
            { "setExposurePointOfInterest:", (IMP)ps_vcam_set_exp_poi, "v@:{CGPoint=dd}" },
            { "isAdjustingExposure", (IMP)ps_vcam_return_no, "B@:" },
            { "exposureTargetBias", (IMP)ps_vcam_bias_zero, "f@:" },
            { "minExposureTargetBias", (IMP)ps_vcam_bias_min, "f@:" },
            { "maxExposureTargetBias", (IMP)ps_vcam_bias_max, "f@:" },
            { "whiteBalanceMode", (IMP)ps_vcam_get_wb_mode, "q@:" },
            { "setWhiteBalanceMode:", (IMP)ps_vcam_set_wb_mode, "v@:q" },
            { "isWhiteBalanceModeSupported:", (IMP)ps_vcam_mode_0_to_2_supp, "B@:q" },
            { "isAdjustingWhiteBalance", (IMP)ps_vcam_return_no, "B@:" },
            { "activeVideoMinFrameDuration", (IMP)ps_vcam_get_min_dur, "{?=qiIq}@:" },
            { "setActiveVideoMinFrameDuration:", (IMP)ps_vcam_set_min_dur, "v@:{?=qiIq}" },
            { "activeVideoMaxFrameDuration", (IMP)ps_vcam_get_max_dur, "{?=qiIq}@:" },
            { "setActiveVideoMaxFrameDuration:", (IMP)ps_vcam_set_max_dur, "v@:{?=qiIq}" },
            { "isLowLightBoostSupported", (IMP)ps_vcam_return_no, "B@:" },
            { "automaticallyEnablesLowLightBoostWhenAvailable", (IMP)ps_vcam_get_low_light, "B@:" },
            { "setAutomaticallyEnablesLowLightBoostWhenAvailable:", (IMP)ps_vcam_set_low_light, "v@:B" },
            { "isSubjectAreaChangeMonitoringEnabled", (IMP)ps_vcam_get_subj_area, "B@:" },
            { "setSubjectAreaChangeMonitoringEnabled:", (IMP)ps_vcam_set_subj_area, "v@:B" },
            { "supportsAVCaptureSessionPreset:", (IMP)ps_vcam_supports_preset, "B@:@" },
            { "description", (IMP)ps_vcam_description, "@@:" },
            { "debugDescription", (IMP)ps_vcam_description, "@@:" },
        };
        for (size_t i = 0; i < sizeof(kVCamMethods) / sizeof(kVCamMethods[0]); i++) {
            ps_vcam_add_registered_method(cls, avCls, sel_registerName(kVCamMethods[i].selName),
                                          kVCamMethods[i].imp, kVCamMethods[i].types);
        }
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualCaptureDevice");
        pt_register_hidden_runtime_class_ptr(cls);
        s_virtual_capture_device_cls = cls;
    });
    return s_virtual_capture_device_cls;
}

static inline BOOL ps_is_virtual_capture_device(id dev) {
    return (dev != nil && s_virtual_capture_device_cls != Nil && object_getClass(dev) == s_virtual_capture_device_cls);
}

static id ps_virtual_camera_for_position(NSInteger position) {
    static id s_backCam = nil;
    static id s_frontCam = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = ps_virtual_capture_device_class();
        if (cls != Nil) {
            id back = [[cls alloc] init];
            if (back != nil) {
                objc_setAssociatedObject(back, &kPSVirtualCamPosKey, @(1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                s_backCam = back;
            }
            id front = [[cls alloc] init];
            if (front != nil) {
                objc_setAssociatedObject(front, &kPSVirtualCamPosKey, @(2), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                s_frontCam = front;
            }
        }
    });
    return (position == 2) ? s_frontCam : s_backCam;
}

static NSArray *ps_augment_capture_devices_with_virtual_cameras(NSArray *devices,
                                                                NSArray<NSString *> *allowedDeviceTypes,
                                                                NSString *mediaType,
                                                                NSInteger requiredPosition) {
    if (mediaType != nil && ![mediaType isEqualToString:@"vide"]) {
        return devices;
    }
    if (allowedDeviceTypes != nil) {
        BOOL allowsWide = NO;
        for (NSString *dt in allowedDeviceTypes) {
            if ([dt isKindOfClass:[NSString class]] &&
                [dt isEqualToString:@"AVCaptureDeviceTypeBuiltInWideAngleCamera"]) {
                allowsWide = YES;
                break;
            }
        }
        if (!allowsWide) {
            return devices;
        }
    }
    BOOL hasBack = NO;
    BOOL hasFront = NO;
    SEL hasMediaSel = sel_registerName("hasMediaType:");
    SEL posSel = sel_registerName("position");
    for (id dev in devices) {
        BOOL isVideo = [dev respondsToSelector:hasMediaSel]
            ? ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"vide")
            : NO;
        if (!isVideo) {
            continue;
        }
        NSInteger pos = [dev respondsToSelector:posSel]
            ? ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel)
            : 0;
        if (pos == 1) {
            hasBack = YES;
        } else {
            hasFront = YES;
        }
    }
    BOOL needBack = ((requiredPosition == 0 || requiredPosition == 1) && !hasBack);
    BOOL needFront = ((requiredPosition == 0 || requiredPosition == 2) && !hasFront);
    if (!needBack && !needFront) {
        return devices;
    }
    NSMutableArray *result = (devices != nil) ? [devices mutableCopy] : [NSMutableArray arrayWithCapacity:2];
    if (needBack) {
        id back = ps_virtual_camera_for_position(1);
        if (back != nil) {
            [result addObject:back];
        }
    }
    if (needFront) {
        id front = ps_virtual_camera_for_position(2);
        if (front != nil) {
            [result addObject:front];
        }
    }
    return [result copy];
}

static void ps_swizzle_capture_device_class(Class cls) {
    if (cls == Nil || (s_virtual_capture_device_cls != Nil && cls == s_virtual_capture_device_cls)) {
        return;
    }
    static const struct {
        const char *origSel;
        const char *hookSel;
        ps_av_orig_slot_t slot;
        BOOL checkPresent;
    } kDeviceHooks[] = {
        { "localizedName", "pm_ps_av_localizedName", PS_AV_SLOT_NAME, NO },
        { "modelID", "pm_ps_av_modelID", PS_AV_SLOT_MODEL_ID, NO },
        { "uniqueID", "pm_ps_av_uniqueID", PS_AV_SLOT_UNIQUE_ID, YES },
        { "description", "pm_ps_av_description", PS_AV_SLOT_DESC, YES },
        { "hasFlash", "pm_ps_av_hasFlash", PS_AV_SLOT_HAS_FLASH, YES },
        { "hasTorch", "pm_ps_av_hasTorch", PS_AV_SLOT_HAS_TORCH, YES },
        { "manufacturer", "pm_ps_av_manufacturer", PS_AV_SLOT_MFR, YES },
        { "transportType", "pm_ps_av_transportType", PS_AV_SLOT_TRANSPORT, YES },
    };
    for (size_t i = 0; i < sizeof(kDeviceHooks) / sizeof(kDeviceHooks[0]); i++) {
        SEL orig = sel_registerName(kDeviceHooks[i].origSel);
        if (!kDeviceHooks[i].checkPresent || class_getInstanceMethod(cls, orig) != NULL) {
            ps_swizzle_class_sel_storing_imp(&s_av_swizzle_lock,
                                             &s_av_orig_imps[kDeviceHooks[i].slot],
                                             cls,
                                             orig,
                                             sel_registerName(kDeviceHooks[i].hookSel));
        }
    }
}

static BOOL ps_av_string_is_virtual_desktop_audio(NSString *s) {
    return ps_str_contains_any_ci(s, ps_virtual_desktop_audio_tokens()) ||
           ps_str_contains_any_ci(s, @[@"Aggregate"]);
}

static NSString *ps_av_raw_string_prop(id dev, ps_av_orig_slot_t slot, SEL sel) {
    if (dev == nil || sel == NULL) {
        return nil;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_av_swizzle_lock, s_av_orig_imps[slot], dev, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSString *(*)(id, SEL))origIMP)(dev, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if ([dev respondsToSelector:sel]) {
        return ((NSString *(*)(id, SEL))objc_msgSend)(dev, sel);
    }
    return nil;
}

static BOOL ps_is_hidden_capture_device(id dev) {
    if (dev == nil) {
        return NO;
    }
    SEL dtSel = sel_registerName("deviceType");
    if ([dev respondsToSelector:dtSel]) {
        NSString *dt = ((NSString *(*)(id, SEL))objc_msgSend)(dev, dtSel);
        if ([dt isKindOfClass:[NSString class]] &&
            ([dt containsString:@"Continuity"] ||
             [dt containsString:@"External"] ||
             [dt containsString:@"DeskView"])) {
            return YES;
        }
    }
    NSString *name = ps_av_raw_string_prop(dev, PS_AV_SLOT_NAME, sel_registerName("localizedName"));
    if ([name isKindOfClass:[NSString class]] &&
        ([name containsString:@"Continuity"] ||
         [name containsString:@"Desk View"] ||
         ps_av_string_is_virtual_desktop_audio(name))) {
        return YES;
    }
    NSString *modelID = ps_av_raw_string_prop(dev, PS_AV_SLOT_MODEL_ID, sel_registerName("modelID"));
    if (ps_av_string_is_virtual_desktop_audio(modelID)) {
        return YES;
    }
    NSString *uid = ps_av_raw_string_prop(dev, PS_AV_SLOT_UNIQUE_ID, sel_registerName("uniqueID"));
    return ps_av_string_is_virtual_desktop_audio(uid);
}

static NSString *ps_sanitize_capture_device_string(id dev, NSString *orig, BOOL isModelID) {
    if (orig.length == 0) {
        return orig;
    }
    BOOL isCamera = NO;
    SEL hasMediaSel = sel_registerName("hasMediaType:");
    if ([dev respondsToSelector:hasMediaSel]) {
        isCamera = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"vide");
    }
    if (isCamera ||
        [orig rangeOfString:@"FaceTime" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [orig rangeOfString:@"Camera" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [orig rangeOfString:@"UVC" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSInteger pos = 0;
        SEL posSel = sel_registerName("position");
        if ([dev respondsToSelector:posSel]) {
            pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
        }
        if (pos == 1) {
            return isModelID
                ? @"com.apple.avfoundation.avcapturedevice.built-in_video:0"
                : @"Back Camera";
        }
        return isModelID
            ? @"com.apple.avfoundation.avcapturedevice.built-in_video:1"
            : @"Front Camera";
    }
    return ps_sanitize_audio_port_string(orig, nil, isModelID);
}

static NSString *ps_sanitize_capture_device_unique_id(id dev, NSString *orig) {
    if (orig.length == 0) {
        return orig;
    }
    NSString *sanitized = orig;
    BOOL isVideo = NO;
    BOOL isAudio = NO;
    SEL hasMediaSel = sel_registerName("hasMediaType:");
    if ([dev respondsToSelector:hasMediaSel]) {
        isVideo = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"vide");
        isAudio = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"soun");
    }
    if (isVideo) {
        NSInteger pos = 0;
        SEL posSel = sel_registerName("position");
        if ([dev respondsToSelector:posSel]) {
            pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
        }
        sanitized = (pos == 1)
            ? @"com.apple.avfoundation.avcapturedevice.built-in_video:0"
            : @"com.apple.avfoundation.avcapturedevice.built-in_video:1";
    } else if (isAudio || [orig rangeOfString:@"BuiltInMicrophoneDevice"].location != NSNotFound) {
        sanitized = @"com.apple.avfoundation.avcapturedevice.built-in_audio:0";
    } else {
        sanitized = ps_sanitize_capture_device_string(dev, orig, YES);
    }
    if (sanitized.length > 0 && ![sanitized isEqualToString:orig]) {
        NSMutableDictionary<NSString *, NSString *> *uidMap = ps_av_synth_uid_map();
        NSString *keyCopy = [sanitized copy];
        NSString *origCopy = [orig copy];
        os_unfair_lock_lock(&s_av_uid_map_lock);
        if (uidMap[keyCopy] == nil && uidMap.count < 64U) {
            uidMap[keyCopy] = origCopy;
        }
        os_unfair_lock_unlock(&s_av_uid_map_lock);
    }
    return sanitized;
}

static void ps_av_swizzle_device_active_format(id dev) {
    SEL activeFmtSel = sel_registerName("activeFormat");
    if ([dev respondsToSelector:activeFmtSel]) {
        id activeFmt = ((id (*)(id, SEL))objc_msgSend)(dev, activeFmtSel);
        if (activeFmt != nil) {
            ps_swizzle_capture_format_class(object_getClass(activeFmt));
        }
    }
}

static void ps_av_eval_caller_flags(const void *caller, NSInteger pos, BOOL *outAppCaller, BOOL *outAllowVCam) {
    BOOL nonSystemCaller = !ps_is_effective_system_or_playtools_caller(caller);
    BOOL isAppCaller = pt_is_bypass_enabled() && nonSystemCaller;
    if (outAppCaller != NULL) {
        *outAppCaller = isAppCaller;
    }
    if (outAllowVCam != NULL) {
        *outAllowVCam = isAppCaller ||
            (nonSystemCaller && ![PTSafeMode isActive] && pt_vcam_feed_is_enabled_for_position(pos));
    }
}

static NSArray *ps_filter_capture_devices(NSArray *devices, BOOL isAppCaller) {
    if (devices == nil) {
        return nil;
    }
    NSMutableArray *filtered = isAppCaller ? [NSMutableArray arrayWithCapacity:devices.count] : nil;
    NSMutableDictionary<NSString *, NSNumber *> *seenCamIdx = isAppCaller ? [NSMutableDictionary dictionary] : nil;
    SEL dtSel = sel_registerName("deviceType");
    SEL posSel = sel_registerName("position");
    SEL hasMediaSel = sel_registerName("hasMediaType:");
    SEL hasFlashSel = sel_registerName("hasFlash");
    SEL fmtsSel = sel_registerName("formats");
    for (id dev in devices) {
        if (dev != nil) {
            ps_swizzle_capture_device_class(object_getClass(dev));
            if (isAppCaller) {
                ps_av_swizzle_device_active_format(dev);
                if ([dev respondsToSelector:fmtsSel]) {
                    NSArray *fmts = ((NSArray *(*)(id, SEL))objc_msgSend)(dev, fmtsSel);
                    if ([fmts isKindOfClass:[NSArray class]] && fmts.count > 0 && fmts.firstObject != nil) {
                        ps_swizzle_capture_format_class(object_getClass(fmts.firstObject));
                    }
                }
            }
            if (isAppCaller && !ps_is_hidden_capture_device(dev)) {
                BOOL isVideo = [dev respondsToSelector:hasMediaSel]
                    ? ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"vide")
                    : NO;
                if (isVideo && [dev respondsToSelector:dtSel] && [dev respondsToSelector:posSel]) {
                    NSString *dt = ((NSString *(*)(id, SEL))objc_msgSend)(dev, dtSel) ?: @"";
                    NSInteger pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
                    NSString *dedupKey = [NSString stringWithFormat:@"%@:%ld", dt, (long)pos];
                    NSNumber *existingIdx = seenCamIdx[dedupKey];
                    if (existingIdx != nil) {
                        if (pos == 1 && [dev respondsToSelector:hasFlashSel]) {
                            BOOL newHasFlash = NO;
                            BOOL pushed = NO;
                            IMP origFlashIMP = ps_lookup_orig_imp_and_push(&s_av_swizzle_lock,
                                                                           s_av_orig_imps[PS_AV_SLOT_HAS_FLASH],
                                                                           dev, &pushed);
                            if (origFlashIMP != NULL) {
                                @try {
                                    newHasFlash = ((BOOL (*)(id, SEL))origFlashIMP)(dev, hasFlashSel);
                                } @finally {
                                    ps_pop_orig_imp_frame(pushed);
                                }
                            } else {
                                newHasFlash = ((BOOL (*)(id, SEL))objc_msgSend)(dev, hasFlashSel);
                            }
                            if (newHasFlash) {
                                NSUInteger idx = existingIdx.unsignedIntegerValue;
                                if (idx < filtered.count) {
                                    filtered[idx] = dev;
                                }
                            }
                        }
                        continue;
                    }
                    seenCamIdx[dedupKey] = @(filtered.count);
                }
                [filtered addObject:dev];
            }
        }
    }
    return isAppCaller ? [filtered copy] : devices;
}

- (NSString *) pm_ps_av_localizedName {
    NSString *orig = nil;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_NAME, self, NSString *(*)(id, SEL), sel_registerName("localizedName"));
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_capture_device_string(self, orig, NO);
    }
    return orig;
}

- (NSString *) pm_ps_av_modelID {
    NSString *orig = nil;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_MODEL_ID, self, NSString *(*)(id, SEL), sel_registerName("modelID"));
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_capture_device_string(self, orig, YES);
    }
    return orig;
}

- (NSString *) pm_ps_av_uniqueID {
    NSString *orig = nil;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_UNIQUE_ID, self, NSString *(*)(id, SEL), sel_registerName("uniqueID"));
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_capture_device_unique_id(self, orig);
    }
    return orig;
}

- (NSString *) pm_ps_av_manufacturer {
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return @"Apple Inc.";
    }
    NSString *orig = @"Apple Inc.";
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_MFR, self, NSString *(*)(id, SEL), sel_registerName("manufacturer"));
    return orig;
}

- (int32_t) pm_ps_av_transportType {
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return 0x626C746E; // 'bltn' (kIOAudioDeviceTransportTypeBuiltIn)
    }
    int32_t orig = 0x626C746E;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_TRANSPORT, self, int32_t (*)(id, SEL), sel_registerName("transportType"));
    return orig;
}

- (NSString *) pm_ps_av_description {
    NSString *orig = nil;
    PS_AV_CALL_ORIG_INTO(orig, PS_AV_SLOT_DESC, self, NSString *(*)(id, SEL), @selector(description));
    if (orig.length > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *res = orig;
        NSString *rawName = ps_av_raw_string_prop(self, PS_AV_SLOT_NAME, sel_registerName("localizedName"));
        res = ps_replace_if_changed(res, rawName, ps_sanitize_capture_device_string(self, rawName, NO));
        NSString *rawModel = ps_av_raw_string_prop(self, PS_AV_SLOT_MODEL_ID, sel_registerName("modelID"));
        res = ps_replace_if_changed(res, rawModel, ps_sanitize_capture_device_string(self, rawModel, YES));
        NSString *rawUID = ps_av_raw_string_prop(self, PS_AV_SLOT_UNIQUE_ID, sel_registerName("uniqueID"));
        res = ps_replace_if_changed(res, rawUID, ps_sanitize_capture_device_unique_id(self, rawUID));
        return ps_sanitize_audio_port_string(res, nil, NO);
    }
    return orig;
}

+ (id) pm_ps_av_deviceWithUniqueID:(NSString *)deviceUniqueID {
    NSString *lookupID = deviceUniqueID;
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), 0, &isAppCaller, &allowVirtualCam);
    if (isAppCaller && lookupID.length > 0) {
        NSMutableDictionary<NSString *, NSString *> *uidMap = ps_av_synth_uid_map();
        os_unfair_lock_lock(&s_av_uid_map_lock);
        NSString *mapped = uidMap[lookupID];
        os_unfair_lock_unlock(&s_av_uid_map_lock);
        if (mapped.length > 0) {
            lookupID = mapped;
        }
    }
    id dev = [self pm_ps_av_deviceWithUniqueID:lookupID];
    if (dev != nil) {
        ps_swizzle_capture_device_class(object_getClass(dev));
        if (isAppCaller && ps_is_hidden_capture_device(dev)) {
            dev = nil;
        }
    }
    if (dev == nil && allowVirtualCam && [deviceUniqueID isKindOfClass:[NSString class]]) {
        if ([deviceUniqueID isEqualToString:@"com.apple.avfoundation.avcapturedevice.built-in_video:0"]) {
            return ps_virtual_camera_for_position(1);
        }
        if ([deviceUniqueID isEqualToString:@"com.apple.avfoundation.avcapturedevice.built-in_video:1"]) {
            return ps_virtual_camera_for_position(2);
        }
    }
    return dev;
}

+ (NSArray *) pm_ps_av_devices {
    NSArray *devices = [self pm_ps_av_devices];
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), 0, &isAppCaller, &allowVirtualCam);
    NSArray *filtered = ps_filter_capture_devices(devices, isAppCaller);
    return allowVirtualCam
        ? ps_augment_capture_devices_with_virtual_cameras(filtered, nil, nil, 0)
        : filtered;
}

+ (NSArray *) pm_ps_av_devicesWithMediaType:(NSString *)mediaType {
    NSArray *devices = [self pm_ps_av_devicesWithMediaType:mediaType];
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), 0, &isAppCaller, &allowVirtualCam);
    NSArray *filtered = ps_filter_capture_devices(devices, isAppCaller);
    return allowVirtualCam
        ? ps_augment_capture_devices_with_virtual_cameras(filtered, nil, mediaType, 0)
        : filtered;
}

+ (NSInteger) pm_ps_av_authorizationStatusForMediaType:(NSString *)mediaType {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        [mediaType isKindOfClass:[NSString class]] &&
        [mediaType isEqualToString:@"vide"] &&
        pt_vcam_feed_is_enabled_for_position(0)) {
        return 3; // AVAuthorizationStatusAuthorized
    }
    return [self pm_ps_av_authorizationStatusForMediaType:mediaType];
}

+ (void) pm_ps_av_requestAccessForMediaType:(NSString *)mediaType completionHandler:(void (^)(BOOL granted))handler {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        [mediaType isKindOfClass:[NSString class]] &&
        [mediaType isEqualToString:@"vide"] &&
        pt_vcam_feed_is_enabled_for_position(0)) {
        if (handler != nil) {
            void (^userHandler)(BOOL) = [handler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                userHandler(YES);
            });
        }
        return;
    }
    [self pm_ps_av_requestAccessForMediaType:mediaType completionHandler:handler];
}

+ (id) pm_ps_av_defaultDeviceWithMediaType:(NSString *)mediaType {
    id dev = [self pm_ps_av_defaultDeviceWithMediaType:mediaType];
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), 0, &isAppCaller, &allowVirtualCam);
    if (dev != nil) {
        ps_swizzle_capture_device_class(object_getClass(dev));
        if (isAppCaller) {
            ps_av_swizzle_device_active_format(dev);
            if (ps_is_hidden_capture_device(dev)) {
                NSArray *fallback = ps_filter_capture_devices([self pm_ps_av_devicesWithMediaType:mediaType], YES);
                dev = fallback.firstObject;
            }
        }
    }
    if (allowVirtualCam && [mediaType isKindOfClass:[NSString class]] && [mediaType isEqualToString:@"vide"]) {
        if (pt_vcam_feed_is_enabled_for_position(1)) {
            NSInteger curPos = (dev != nil && [dev respondsToSelector:@selector(position)])
                ? ((NSInteger (*)(id, SEL))objc_msgSend)(dev, @selector(position))
                : 0;
            if (dev == nil || curPos != 1) {
                NSArray *filtered = ps_filter_capture_devices([self pm_ps_av_devicesWithMediaType:mediaType], isAppCaller);
                for (id d in filtered) {
                    if ([d respondsToSelector:@selector(position)] &&
                        ((NSInteger (*)(id, SEL))objc_msgSend)(d, @selector(position)) == 1) {
                        return d;
                    }
                }
                return ps_virtual_camera_for_position(1);
            }
        }
        if (dev == nil) {
            return ps_virtual_camera_for_position(1);
        }
    }
    return dev;
}

+ (id) pm_ps_av_defaultDeviceWithDeviceType:(NSString *)deviceType mediaType:(NSString *)mediaType position:(NSInteger)position {
    id dev = [self pm_ps_av_defaultDeviceWithDeviceType:deviceType mediaType:mediaType position:position];
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), position, &isAppCaller, &allowVirtualCam);
    if (dev != nil) {
        ps_swizzle_capture_device_class(object_getClass(dev));
        if (isAppCaller) {
            ps_av_swizzle_device_active_format(dev);
            if (ps_is_hidden_capture_device(dev)) {
                dev = nil;
            }
        }
    }
    if (dev == nil && allowVirtualCam &&
        (mediaType == nil || [mediaType isEqualToString:@"vide"]) &&
        (deviceType == nil || [deviceType isEqualToString:@"AVCaptureDeviceTypeBuiltInWideAngleCamera"])) {
        return ps_virtual_camera_for_position((position == 2) ? 2 : 1);
    }
    return dev;
}

+ (id) pm_ps_av_discoverySessionWithDeviceTypes:(NSArray<NSString *> *)deviceTypes
                                      mediaType:(NSString *)mediaType
                                       position:(NSInteger)position {
    id session = [self pm_ps_av_discoverySessionWithDeviceTypes:deviceTypes
                                                      mediaType:mediaType
                                                       position:position];
    if (session != nil) {
        NSMutableDictionary *criteria = [NSMutableDictionary dictionaryWithCapacity:3];
        if ([deviceTypes isKindOfClass:[NSArray class]]) {
            criteria[@"deviceTypes"] = [deviceTypes copy];
        }
        if ([mediaType isKindOfClass:[NSString class]]) {
            criteria[@"mediaType"] = [mediaType copy];
        }
        criteria[@"position"] = @(position);
        objc_setAssociatedObject(session, &kPSAVDiscoveryCriteriaKey, [criteria copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return session;
}

- (NSArray *) pm_ps_av_session_devices {
    NSArray *devices = [self pm_ps_av_session_devices];
    BOOL isAppCaller = NO, allowVirtualCam = NO;
    ps_av_eval_caller_flags(__builtin_return_address(0), 0, &isAppCaller, &allowVirtualCam);
    NSArray *filtered = ps_filter_capture_devices(devices, isAppCaller);
    if (!allowVirtualCam) {
        return filtered;
    }
    NSDictionary *criteria = objc_getAssociatedObject(self, &kPSAVDiscoveryCriteriaKey);
    NSArray<NSString *> *deviceTypes = criteria[@"deviceTypes"];
    NSString *mediaType = criteria[@"mediaType"];
    NSInteger pos = criteria[@"position"] ? [criteria[@"position"] integerValue] : 0;
    return ps_augment_capture_devices_with_virtual_cameras(filtered, deviceTypes, mediaType, pos);
}

static id ps_av_virtual_device_input_or_error(id device, NSError **outError) {
    if (pt_vcam_feed_is_enabled_for_position(ps_vcam_position(device, NULL))) {
        id virtInput = pt_vcam_create_virtual_device_input(device);
        if (virtInput != nil) {
            if (outError != NULL) {
                *outError = nil;
            }
            return virtInput;
        }
    }
    if (outError != NULL) {
        *outError = [NSError errorWithDomain:@"AVFoundationErrorDomain"
                                        code:-11814
                                    userInfo:@{ NSLocalizedDescriptionKey : @"Cannot use capture device." }];
    }
    return nil;
}

+ (id) pm_ps_av_deviceInputWithDevice:(id)device error:(NSError **)outError {
    if (ps_is_virtual_capture_device(device)) {
        return ps_av_virtual_device_input_or_error(device, outError);
    }
    return [self pm_ps_av_deviceInputWithDevice:device error:outError];
}

- (id) pm_ps_av_initWithDevice:(id)device error:(NSError **)outError {
    if (ps_is_virtual_capture_device(device)) {
        (void)[self pm_ps_av_initWithDevice:nil error:NULL];
        return ps_av_virtual_device_input_or_error(device, outError);
    }
    return [self pm_ps_av_initWithDevice:device error:outError];
}


static const char kPSLAContextEvaluatedKey = 0;

static BOOL ps_is_reported_ios_13_or_older(void) {
    if (pt_is_compat13_7_active()) {
        return YES;
    }
    NSOperatingSystemVersion ver = {0, 0, 0};
    if (ps_get_cached_ios_sysver(&ver, NULL) && ver.majorVersion > 0 && ver.majorVersion <= 13) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_faceid_device_model(void) {
    const char *m = pt_get_device_model_cstr();
    if (m == NULL || m[0] == '\0') {
        return NO;
    }
    const pt_device_profile_t *profile = pt_get_active_device_profile();
    if (profile != NULL && strcmp(m, profile->model) == 0) {
        return profile->has_face_id;
    }
    if (strcmp(m, "iPhone12,8") == 0 || strcmp(m, "iPhone14,6") == 0 ||
        strcmp(m, "iPad16,1") == 0 || strcmp(m, "iPad16,2") == 0) {
        return NO;
    }
    if (strncmp(m, "iPad8,", 6) == 0 || strncmp(m, "iPad16,", 7) == 0 ||
        strncmp(m, "iPad17,", 7) == 0 || strcmp(m, "iPhone10,3") == 0 ||
        strcmp(m, "iPhone10,6") == 0 || strncmp(m, "iPhone11,", 9) == 0 ||
        strncmp(m, "iPhone12,", 9) == 0 || strncmp(m, "iPhone13,", 9) == 0 ||
        strncmp(m, "iPhone14,", 9) == 0 || strncmp(m, "iPhone15,", 9) == 0 ||
        strncmp(m, "iPhone16,", 9) == 0 || strncmp(m, "iPhone17,", 9) == 0 ||
        strncmp(m, "iPhone18,", 9) == 0) {
        return YES;
    }
    static const char *const kExtraFaceIDModels[] = {
        "iPad13,4", "iPad13,5", "iPad13,6", "iPad13,7",
        "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11",
        "iPad14,3", "iPad14,4", "iPad14,5", "iPad14,6"
    };
    for (size_t i = 0; i < sizeof(kExtraFaceIDModels) / sizeof(kExtraFaceIDModels[0]); i++) {
        if (strcmp(m, kExtraFaceIDModels[i]) == 0) {
            return YES;
        }
    }
    return NO;
}


+ (UIFont *) pm_ps_uifont_fontWithName:(NSString *)fontName size:(CGFloat)fontSize {
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0)) &&
        ps_is_hidden_desktop_font_name(fontName)) {
        return nil;
    }
    return [self pm_ps_uifont_fontWithName:fontName size:fontSize];
}

+ (UIFont *) pm_ps_uifont_fontWithDescriptor:(UIFontDescriptor *)descriptor size:(CGFloat)pointSize {
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0)) &&
        descriptor != nil &&
        ps_is_hidden_desktop_font_descriptor((__bridge CTFontDescriptorRef)descriptor)) {
        CGFloat effSize = (pointSize > 0.0) ? pointSize : 12.0;
        UIFontDescriptor *fallbackDesc = [UIFontDescriptor fontDescriptorWithName:@"Helvetica" size:effSize];
        if (fallbackDesc != nil) {
            return [self pm_ps_uifont_fontWithDescriptor:fallbackDesc size:pointSize];
        }
    }
    return [self pm_ps_uifont_fontWithDescriptor:descriptor size:pointSize];
}

static BOOL ps_uifont_desc_is_hidden(id entry) {
    return (entry != nil && ps_is_hidden_desktop_font_descriptor((__bridge CTFontDescriptorRef)entry));
}

static NSArray<UIFontDescriptor *> *ps_filter_matching_uifont_descriptors(NSArray *orig, const void *caller) {
    if (orig.count == 0 || !ps_mi_is_app_bypass_caller(caller)) {
        return orig;
    }
    NSArray *res = ps_filter_nsarray_lazy(orig, ps_uifont_desc_is_hidden);
    if (res != orig) {
        pt_shield_hit(PT_SHIELD_DESKTOP_FONT_FILTERED);
    }
    return res;
}

#define PS_DEFINE_FONTDESC_MATCH_HOOK(methodName)                                         \
- (NSArray<UIFontDescriptor *> *) methodName:(NSSet *)mandatoryKeys {                     \
    return ps_filter_matching_uifont_descriptors(                                         \
        [self methodName:mandatoryKeys], __builtin_return_address(0));                    \
}

PS_DEFINE_FONTDESC_MATCH_HOOK(pm_ps_uifontdesc_matchingFontDescriptorsWithMandatoryKeys)
PS_DEFINE_FONTDESC_MATCH_HOOK(pm_ps_ctfontdesc_matchingFontDescriptorsWithMandatoryKeys)
PS_DEFINE_FONTDESC_MATCH_HOOK(pm_ps_uictfontdesc_matchingFontDescriptorsWithMandatoryKeys)
#undef PS_DEFINE_FONTDESC_MATCH_HOOK

static os_unfair_lock s_uifd_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_uifd_obj_for_key_dict = NULL;
static CFMutableDictionaryRef s_uifd_font_attrs_dict = NULL;

static id ps_sanitize_font_desc_url_attr_val(id val) {
    if (![val isKindOfClass:[NSURL class]]) {
        return val;
    }
    NSURL *url = (NSURL *)val;
    if (ps_is_hidden_desktop_font_url(url)) {
        return nil;
    }
    return ps_rewrite_font_url_to_ios(url);
}

static BOOL ps_is_font_url_attribute_key(id key) {
    if (![key isKindOfClass:[NSString class]]) {
        return NO;
    }
    NSString *k = (NSString *)key;
    return ([k isEqualToString:(__bridge NSString *)kCTFontURLAttribute] ||
            [k isEqualToString:@"NSCTFontFileURLAttribute"]);
}

- (id) pm_ps_uifd_objectForKey:(NSString *)attributeName {
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_uifd_lock, s_uifd_obj_for_key_dict, self, &pushed);
    id res = nil;
    if (origIMP != NULL) {
        @try {
            res = ((id (*)(id, SEL, id))origIMP)(self, sel_registerName("objectForKey:"), attributeName);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (res != nil &&
        ps_is_font_url_attribute_key(attributeName) &&
        ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_font_desc_url_attr_val(res);
    }
    return res;
}

- (NSDictionary<NSString *, id> *) pm_ps_uifd_fontAttributes {
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_uifd_lock, s_uifd_font_attrs_dict, self, &pushed);
    NSDictionary *res = nil;
    if (origIMP != NULL) {
        @try {
            res = ((NSDictionary * (*)(id, SEL))origIMP)(self, sel_registerName("fontAttributes"));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (res.count > 0 && ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *ctKey = (__bridge NSString *)kCTFontURLAttribute;
        id v1 = res[ctKey];
        id v2 = res[@"NSCTFontFileURLAttribute"];
        if ([v1 isKindOfClass:[NSURL class]] || [v2 isKindOfClass:[NSURL class]]) {
            NSMutableDictionary *m = [res mutableCopy];
            if ([v1 isKindOfClass:[NSURL class]]) {
                id nv = ps_sanitize_font_desc_url_attr_val(v1);
                if (nv != nil) {
                    m[ctKey] = nv;
                } else {
                    [m removeObjectForKey:ctKey];
                }
            }
            if ([v2 isKindOfClass:[NSURL class]]) {
                id nv = ps_sanitize_font_desc_url_attr_val(v2);
                if (nv != nil) {
                    m[@"NSCTFontFileURLAttribute"] = nv;
                } else {
                    [m removeObjectForKey:@"NSCTFontFileURLAttribute"];
                }
            }
            return [m copy];
        }
    }
    return res;
}

static PSVirtualHapticEngineState *ps_ch_state(id eng) {
    PSVirtualHapticEngineState *st = objc_getAssociatedObject(eng, &kPSCHEngineStateKey);
    if (st == nil && eng != nil) {
        PSVirtualHapticEngineState *fresh = [[PSVirtualHapticEngineState alloc] init];
        os_unfair_lock_lock(&s_ps_mi_lazy_state_lock);
        st = objc_getAssociatedObject(eng, &kPSCHEngineStateKey);
        if (st == nil) {
            st = fresh;
            objc_setAssociatedObject(eng, &kPSCHEngineStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        os_unfair_lock_unlock(&s_ps_mi_lazy_state_lock);
    }
    return st;
}

static Class ps_ch_virtual_engine_class(void) {
    static Class s_cls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class chCls = objc_getClass("CHHapticEngine");
        if (chCls == Nil) return;
        Protocol *pPlayer = objc_getProtocol("CHHapticPatternPlayer");
        Protocol *pAdv = objc_getProtocol("CHHapticAdvancedPatternPlayer");
        if (pPlayer != NULL) class_addProtocol([PSVirtualHapticPlayer class], pPlayer);
        if (pAdv != NULL) class_addProtocol([PSVirtualHapticPlayer class], pAdv);

        Class cls = objc_allocateClassPair(chCls, "PSVirtualHapticEngine", 0);
        if (cls == Nil) {
            s_cls = objc_getClass("PSVirtualHapticEngine");
            if (s_cls != Nil) pt_register_hidden_runtime_class_ptr(s_cls);
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) class_addMethod(cls, @selector(init), initIMP, "@@:");
        class_addMethod(cls, sel_registerName("dealloc"), (IMP)ps_virtual_root_dealloc, "v@:");

        Class (^retCls)(id) = ^Class(id _s) { (void)_s; return chCls; };
        NSTimeInterval (^curTime)(id) = ^NSTimeInterval(id _s) { (void)_s; return [[NSProcessInfo processInfo] systemUptime]; };
        id (^stoppedGet)(id) = ^id(id s) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); id b = st->_stoppedHandler; os_unfair_lock_unlock(&st->_lock); return b;
        };
        void (^stoppedSet)(id, void (^)(NSInteger)) = ^void(id s, void (^h)(NSInteger)) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            void (^copied)(NSInteger) = [h copy];
            os_unfair_lock_lock(&st->_lock);
            id oldHandler = st->_stoppedHandler;
            st->_stoppedHandler = copied;
            os_unfair_lock_unlock(&st->_lock);
            (void)oldHandler;
        };
        id (^resetGet)(id) = ^id(id s) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); id b = st->_resetHandler; os_unfair_lock_unlock(&st->_lock); return b;
        };
        void (^resetSet)(id, void (^)(void)) = ^void(id s, void (^h)(void)) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            void (^copied)(void) = [h copy];
            os_unfair_lock_lock(&st->_lock);
            id oldHandler = st->_resetHandler;
            st->_resetHandler = copied;
            os_unfair_lock_unlock(&st->_lock);
            (void)oldHandler;
        };
        BOOL (^startSync)(id, NSError **) = ^BOOL(id s, NSError **e) {
            if (e) *e = nil;
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); st->_running = YES; os_unfair_lock_unlock(&st->_lock);
            return YES;
        };
        void (^startAsync)(id, void (^)(NSError *)) = ^void(id s, void (^h)(NSError *)) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); st->_running = YES; os_unfair_lock_unlock(&st->_lock);
            if (h) {
                void (^hc)(NSError *) = [h copy];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ hc(nil); });
            }
        };
        void (^stopAsync)(id, void (^)(NSError *)) = ^void(id s, void (^h)(NSError *)) {
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); st->_running = NO; os_unfair_lock_unlock(&st->_lock);
            if (h) {
                void (^hc)(NSError *) = [h copy];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ hc(nil); });
            }
        };
        void (^notifyFin)(id, NSInteger (^)(NSError *)) = ^void(id s, NSInteger (^h)(NSError *)) {
            if (h) {
                NSInteger (^hc)(NSError *) = [h copy];
                __weak id ws = s;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                    NSInteger action = hc(nil);
                    id ss = ws;
                    if (ss != nil && action == 1) {
                        PSVirtualHapticEngineState *st = ps_ch_state(ss);
                        os_unfair_lock_lock(&st->_lock); st->_running = NO; os_unfair_lock_unlock(&st->_lock);
                    }
                });
            }
        };
        id (^mkPlayer)(id, id, NSError **) = ^id(id _s, id pat, NSError **e) {
            (void)_s; (void)pat;
            if (e) *e = nil;
            return [[PSVirtualHapticPlayer alloc] init];
        };
        BOOL (^playOk)(id, id, NSError **) = ^BOOL(id _s, id a, NSError **e) {
            (void)_s; (void)a;
            if (e) *e = nil;
            return YES;
        };
        NSUInteger (^regRes)(id, id, id, NSError **) = ^NSUInteger(id s, id url, id opts, NSError **e) {
            (void)url; (void)opts;
            if (e) *e = nil;
            PSVirtualHapticEngineState *st = ps_ch_state(s);
            os_unfair_lock_lock(&st->_lock); NSUInteger rid = st->_nextResourceID++; os_unfair_lock_unlock(&st->_lock);
            return rid;
        };
        BOOL (^unregRes)(id, NSUInteger, NSError **) = ^BOOL(id _s, NSUInteger rid, NSError **e) {
            (void)_s; (void)rid;
            if (e) *e = nil;
            return YES;
        };

#define PS_CH_BOOL_PROP(getSel, setSel, field)                                                       \
        class_addMethod(cls, sel_registerName(getSel), imp_implementationWithBlock(^BOOL(id s) {     \
            PSVirtualHapticEngineState *st = ps_ch_state(s);                                         \
            os_unfair_lock_lock(&st->_lock); BOOL v = st->field; os_unfair_lock_unlock(&st->_lock); \
            return v;                                                                                \
        }), "B@:");                                                                                  \
        class_addMethod(cls, sel_registerName(setSel), imp_implementationWithBlock(^void(id s, BOOL v) { \
            PSVirtualHapticEngineState *st = ps_ch_state(s);                                         \
            os_unfair_lock_lock(&st->_lock); st->field = v; os_unfair_lock_unlock(&st->_lock);      \
        }), "v@:B")

        class_addMethod(cls, sel_registerName("class"), imp_implementationWithBlock(retCls), "#@:");
        class_addMethod(cls, sel_registerName("description"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("debugDescription"), (IMP)ps_mi_virtual_description, "@@:");
        class_addMethod(cls, sel_registerName("currentTime"), imp_implementationWithBlock(curTime), "d@:");
        class_addMethod(cls, sel_registerName("stoppedHandler"), imp_implementationWithBlock(stoppedGet), "@?@:");
        class_addMethod(cls, sel_registerName("setStoppedHandler:"), imp_implementationWithBlock(stoppedSet), "v@:@?");
        class_addMethod(cls, sel_registerName("resetHandler"), imp_implementationWithBlock(resetGet), "@?@:");
        class_addMethod(cls, sel_registerName("setResetHandler:"), imp_implementationWithBlock(resetSet), "v@:@?");
        PS_CH_BOOL_PROP("playsHapticsOnly", "setPlaysHapticsOnly:", _playsHapticsOnly);
        PS_CH_BOOL_PROP("playsAudioOnly", "setPlaysAudioOnly:", _playsAudioOnly);
        PS_CH_BOOL_PROP("isMutedForAudio", "setIsMutedForAudio:", _isMutedForAudio);
        PS_CH_BOOL_PROP("isMutedForHaptics", "setIsMutedForHaptics:", _isMutedForHaptics);
        PS_CH_BOOL_PROP("isAutoShutdownEnabled", "setAutoShutdownEnabled:", _isAutoShutdownEnabled);
        class_addMethod(cls, sel_registerName("startAndReturnError:"), imp_implementationWithBlock(startSync), "B@:^@");
        class_addMethod(cls, sel_registerName("startWithCompletionHandler:"), imp_implementationWithBlock(startAsync), "v@:@?");
        class_addMethod(cls, sel_registerName("stopWithCompletionHandler:"), imp_implementationWithBlock(stopAsync), "v@:@?");
        class_addMethod(cls, sel_registerName("notifyWhenPlayersFinished:"), imp_implementationWithBlock(notifyFin), "v@:@?");
        class_addMethod(cls, sel_registerName("createPlayerWithPattern:error:"), imp_implementationWithBlock(mkPlayer), "@@:@^@");
        class_addMethod(cls, sel_registerName("createAdvancedPlayerWithPattern:error:"), imp_implementationWithBlock(mkPlayer), "@@:@^@");
        class_addMethod(cls, sel_registerName("playPatternFromURL:error:"), imp_implementationWithBlock(playOk), "B@:@^@");
        class_addMethod(cls, sel_registerName("playPatternFromData:error:"), imp_implementationWithBlock(playOk), "B@:@^@");
        class_addMethod(cls, sel_registerName("registerAudioResource:options:error:"), imp_implementationWithBlock(regRes), "Q@:@@^@");
        class_addMethod(cls, sel_registerName("unregisterAudioResource:error:"), imp_implementationWithBlock(unregRes), "B@:Q^@");
#undef PS_CH_BOOL_PROP

        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualHapticEngine");
        pt_register_hidden_runtime_class_ptr(cls);
        s_cls = cls;
    });
    return s_cls;
}

- (id) pm_ps_ch_initAndReturnError:(NSError **)error {
    NSError *localErr = nil;
    id orig = [self pm_ps_ch_initAndReturnError:&localErr];
    if (orig == nil && localErr != nil && localErr.code == -4809 &&
        ps_mi_is_app_bypass_caller(__builtin_return_address(0)) &&
        ps_is_iphone_device_model()) {
        Class virtCls = ps_ch_virtual_engine_class();
        id virt = virtCls ? [[virtCls alloc] init] : nil;
        if (virt != nil) {
            if (error != NULL) *error = nil;
            return virt;
        }
    }
    if (error != NULL) *error = localErr;
    return orig;
}

- (id) pm_ps_ch_initWithAudioSession:(id)audioSession error:(NSError **)error {
    NSError *localErr = nil;
    id orig = [self pm_ps_ch_initWithAudioSession:audioSession error:&localErr];
    if (orig == nil && localErr != nil && localErr.code == -4809 &&
        ps_mi_is_app_bypass_caller(__builtin_return_address(0)) &&
        ps_is_iphone_device_model()) {
        Class virtCls = ps_ch_virtual_engine_class();
        id virt = virtCls ? [[virtCls alloc] init] : nil;
        if (virt != nil) {
            if (error != NULL) *error = nil;
            return virt;
        }
    }
    if (error != NULL) *error = localErr;
    return orig;
}

- (BOOL) pm_ps_ch_supportsHaptics {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return ps_is_iphone_device_model();
    }
    SEL sel = sel_registerName("supportsHaptics");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_ch_swizzle_lock, s_ch_orig_supports_haptics_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

+ (id) pm_ps_ch_capabilitiesForHardware {
    id cap = [self pm_ps_ch_capabilitiesForHardware];
    if (cap != nil) {
        SEL shSel = sel_registerName("supportsHaptics");
        Class cls = object_getClass(cap);
        if (cls != Nil && class_getInstanceMethod(cls, shSel) != NULL) {
            ps_swizzle_class_sel_storing_imp(&s_ch_swizzle_lock,
                                             &s_ch_orig_supports_haptics_imps,
                                             cls,
                                             shSel,
                                             @selector(pm_ps_ch_supportsHaptics));
        }
    }
    return cap;
}

- (BOOL) pm_ps_ch_startAndReturnError:(NSError **)error {
    BOOL ok = [self pm_ps_ch_startAndReturnError:error];
    if (!ok &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        ps_is_iphone_device_model()) {
        if (error != NULL) {
            *error = nil;
        }
        return YES;
    }
    return ok;
}

- (void) pm_ps_ch_startWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    BOOL isAppCaller = pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        ps_is_iphone_device_model();
    if (isAppCaller && completionHandler != nil) {
        void (^userHandler)(NSError *) = [completionHandler copy];
        [self pm_ps_ch_startWithCompletionHandler:^(NSError *error) {
            (void)error;
            userHandler(nil);
        }];
        return;
    }
    [self pm_ps_ch_startWithCompletionHandler:completionHandler];
}

static NSError *ps_la_watch_unavailable_error(void) {
    return [NSError errorWithDomain:@"com.apple.LocalAuthentication"
                               code:-11
                           userInfo:@{ NSLocalizedDescriptionKey : @"Apple Watch authentication is not available." }];
}

static NSError *ps_la_rewrite_biometry_error(NSError *err) {
    if (err != nil &&
        [err.domain isEqualToString:@"com.apple.LocalAuthentication"] &&
        (err.code == -6 || err.code == -12 || err.code == -13)) {
        return [NSError errorWithDomain:@"com.apple.LocalAuthentication"
                                   code:-7
                               userInfo:@{ NSLocalizedDescriptionKey : @"No identities are enrolled." }];
    }
    return err;
}

static NSInteger ps_la_effective_policy(NSInteger policy, BOOL *outRejectWatch) {
    if (policy == 4) { // LAPolicyDeviceOwnerAuthenticationWithBiometricsOrCompanion
        NSOperatingSystemVersion ver = {0};
        if (!ps_is_reported_ios_13_or_older() && ps_get_cached_ios_sysver(&ver, NULL) && ver.majorVersion >= 18) {
            if (outRejectWatch) *outRejectWatch = NO;
            return 1; // LAPolicyDeviceOwnerAuthenticationWithBiometrics
        }
    }
    if (outRejectWatch) *outRejectWatch = (policy == 3 || policy >= 4);
    return policy;
}

- (BOOL) pm_ps_la_canEvaluatePolicy:(NSInteger)policy error:(NSError **)error {
    const void *caller = __builtin_return_address(0);
    BOOL isAppCaller = pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller);
    BOOL rejectWatch = NO;
    NSInteger effPolicy = isAppCaller ? ps_la_effective_policy(policy, &rejectWatch) : policy;
    if (isAppCaller && rejectWatch) {
        if (error != NULL) {
            *error = ps_la_watch_unavailable_error();
        }
        return NO;
    }
    BOOL ok = [self pm_ps_la_canEvaluatePolicy:effPolicy error:error];
    objc_setAssociatedObject(self,
                             &kPSLAContextEvaluatedKey,
                             @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!ok && isAppCaller && (effPolicy == 1 || effPolicy == 2) && error != NULL && *error != nil) {
        *error = ps_la_rewrite_biometry_error(*error);
    }
    return ok;
}

- (void) pm_ps_la_evaluatePolicy:(NSInteger)policy
                 localizedReason:(NSString *)localizedReason
                           reply:(void (^)(BOOL success, NSError *error))reply {
    const void *caller = __builtin_return_address(0);
    BOOL isAppCaller = pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller);
    BOOL rejectWatch = NO;
    NSInteger effPolicy = isAppCaller ? ps_la_effective_policy(policy, &rejectWatch) : policy;
    if (isAppCaller && rejectWatch) {
        if (reply != nil) {
            void (^userReply)(BOOL, NSError *) = [reply copy];
            NSError *err = ps_la_watch_unavailable_error();
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                userReply(NO, err);
            });
        }
        return;
    }
    objc_setAssociatedObject(self,
                             &kPSLAContextEvaluatedKey,
                             @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (^wrappedReply)(BOOL, NSError *) = reply;
    if (isAppCaller && reply != nil && (effPolicy == 1 || effPolicy == 2)) {
        void (^userReply)(BOOL, NSError *) = [reply copy];
        wrappedReply = ^(BOOL success, NSError *err) {
            userReply(success, success ? err : ps_la_rewrite_biometry_error(err));
        };
    }
    [self pm_ps_la_evaluatePolicy:effPolicy localizedReason:localizedReason reply:wrappedReply];
}

- (void) pm_ps_la_evaluateAccessControl:(id)accessControl
                              operation:(NSInteger)operation
                        localizedReason:(NSString *)localizedReason
                                  reply:(void (^)(BOOL success, NSError *error))reply {
    const void *caller = __builtin_return_address(0);
    BOOL isAppCaller = pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller);
    objc_setAssociatedObject(self,
                             &kPSLAContextEvaluatedKey,
                             @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (^wrappedReply)(BOOL, NSError *) = reply;
    if (isAppCaller && reply != nil) {
        void (^userReply)(BOOL, NSError *) = [reply copy];
        wrappedReply = ^(BOOL success, NSError *err) {
            userReply(success, success ? err : ps_la_rewrite_biometry_error(err));
        };
    }
    [self pm_ps_la_evaluateAccessControl:accessControl
                               operation:operation
                         localizedReason:localizedReason
                                   reply:wrappedReply];
}

static NSInteger ps_sanitize_la_biometry_type(NSInteger orig) {
    if (orig == 4) {
        return 0;
    }
    BOOL faceID = ps_is_faceid_device_model();
    if (orig == 0 || (faceID && orig == 1)) {
        return faceID ? 2 : 1;
    }
    return orig;
}

- (NSInteger) pm_ps_la_biometryType {
    NSInteger orig = [self pm_ps_la_biometryType];
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        NSNumber *eval = objc_getAssociatedObject(self, &kPSLAContextEvaluatedKey);
        if (![eval boolValue]) {
            return 0;
        }
        return ps_sanitize_la_biometry_type(orig);
    }
    return orig;
}

- (NSInteger) pm_ps_la_domain_biometryType {
    NSInteger orig = [self pm_ps_la_domain_biometryType];
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_la_biometry_type(orig);
    }
    return orig;
}

+ (void) pm_ps_gc_setShouldMonitorBackgroundEvents:(BOOL)shouldMonitor {
    const void *caller = __builtin_return_address(0);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_bypass_enabled() && pt_is_compat13_7_active()) {
            return;
        }
        atomic_store_explicit(&s_gc_app_bg_events, shouldMonitor ? true : false, memory_order_release);
        atomic_store_explicit(&s_gc_app_bg_events_set, true, memory_order_release);
        if (!shouldMonitor &&
            ![PTSafeMode isActive] &&
            [[PlaySettings shared] keymapping] &&
            atomic_load_explicit(&s_gc_playtools_bg_active, memory_order_acquire)) {
            return;
        }
    } else {
        atomic_store_explicit(&s_gc_playtools_bg_active, shouldMonitor ? true : false, memory_order_release);
    }
    [self pm_ps_gc_setShouldMonitorBackgroundEvents:shouldMonitor];
}

+ (BOOL) pm_ps_gc_shouldMonitorBackgroundEvents {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (pt_is_compat13_7_active()) {
            return NO;
        }
        return atomic_load_explicit(&s_gc_app_bg_events_set, memory_order_acquire)
            ? (atomic_load_explicit(&s_gc_app_bg_events, memory_order_acquire) ? YES : NO)
            : NO;
    }
    return [self pm_ps_gc_shouldMonitorBackgroundEvents];
}

+ (id) pm_ps_gc_currentController {
    if (pt_is_bypass_enabled() &&
        ps_is_reported_ios_13_or_older() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_gc_currentController];
}

+ (BOOL) pm_ps_gc_respondsToSelector:(SEL)aSelector {
    const void *caller = __builtin_return_address(0);
    if (aSelector != NULL &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_hidden_objc_selector_name(sel_getName(aSelector))) {
            return NO;
        }
        if ((aSelector == NSSelectorFromString(@"shouldMonitorBackgroundEvents") ||
             aSelector == NSSelectorFromString(@"setShouldMonitorBackgroundEvents:") ||
             aSelector == NSSelectorFromString(@"current")) &&
            ps_is_reported_ios_13_or_older()) {
            return NO;
        }
    }
    return [self pm_ps_gc_respondsToSelector:aSelector];
}

static inline BOOL ps_gc_should_hide_mouse(const void *caller) {
    return ![PTSafeMode isActive] &&
           !ps_is_effective_system_or_playtools_caller(caller) &&
           (pt_is_bypass_enabled() || [[PlaySettings shared] disableBuiltinMouse]);
}

+ (NSArray *) pm_ps_gc_mice {
    if (ps_gc_should_hide_mouse(__builtin_return_address(0))) {
        return @[];
    }
    return [self pm_ps_gc_mice];
}

+ (id) pm_ps_gc_currentMouse {
    if (ps_gc_should_hide_mouse(__builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_gc_currentMouse];
}

+ (id) pm_ps_gc_coalescedKeyboard {
    if (ps_mi_is_app_bypass_caller(__builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_gc_coalescedKeyboard];
}

static void ps_sanitize_jscontext_for_compat13(id ctx, const void *caller) {
    static _Thread_local BOOL s_tls_in_jsc_sanitize = NO;
    if (ctx == nil || s_tls_in_jsc_sanitize ||
        !pt_is_bypass_enabled() ||
        !pt_is_compat13_7_active() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    SEL evalSel = sel_registerName("evaluateScript:");
    if (![ctx respondsToSelector:evalSel]) {
        return;
    }
    s_tls_in_jsc_sanitize = YES;
    @try {
        static NSString *s_cleanupNS = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            s_cleanupNS = [[NSString alloc] initWithBytesNoCopy:(void *)kPSCompat13JSCCleanupJS
                                                         length:sizeof(kPSCompat13JSCCleanupJS) - 1
                                                       encoding:NSUTF8StringEncoding
                                                   freeWhenDone:NO];
        });
        if (s_cleanupNS != nil) {
            (void)((id (*)(id, SEL, NSString *))objc_msgSend)(ctx, evalSel, s_cleanupNS);
        }
        SEL setExcSel = sel_registerName("setException:");
        if ([ctx respondsToSelector:setExcSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(ctx, setExcSel, nil);
        }
    } @catch (NSException *ignored) {
        (void)ignored;
    }
    s_tls_in_jsc_sanitize = NO;
}

- (instancetype) pm_ps_jsc_init {
    const void *caller = __builtin_return_address(0);
    self = [self pm_ps_jsc_init];
    if (self != nil) {
        ps_sanitize_jscontext_for_compat13(self, caller);
    }
    return self;
}

- (instancetype) pm_ps_jsc_initWithVirtualMachine:(id)virtualMachine {
    const void *caller = __builtin_return_address(0);
    self = [self pm_ps_jsc_initWithVirtualMachine:virtualMachine];
    if (self != nil) {
        ps_sanitize_jscontext_for_compat13(self, caller);
    }
    return self;
}

+ (id) pm_ps_jsc_contextWithJSGlobalContextRef:(void *)jsGlobalContextRef {
    const void *caller = __builtin_return_address(0);
    id ctx = [self pm_ps_jsc_contextWithJSGlobalContextRef:jsGlobalContextRef];
    if (ctx != nil) {
        ps_sanitize_jscontext_for_compat13(ctx, caller);
    }
    return ctx;
}

__attribute__((visibility("hidden"))) BOOL pt_should_hide_sf_symbol_for_caller(const char *name, const void *caller) {
    if (name == NULL || name[0] == '\0' || !ps_mi_is_app_bypass_caller(caller)) {
        return NO;
    }
    if (pt_is_compat13_7_active()) {
        return pt_is_post13_7_sf_symbol_name_cstr(name) ? YES : NO;
    }
    if (pt_get_compat_version_clamp() == 0x00120300U) {
        return pt_is_post18_3_sf_symbol_name_cstr(name) ? YES : NO;
    }
    return NO;
}

static BOOL ps_should_hide_sf_symbol(NSString *name, const void *caller) {
    if (name == nil || name.length == 0) {
        return NO;
    }
    return pt_should_hide_sf_symbol_for_caller([name UTF8String], caller);
}

#define PS_DEFINE_UIIMAGE_SF_HOOK_1(methodName)                                         \
+ (UIImage *) methodName:(NSString *)name {                                             \
    if (ps_should_hide_sf_symbol(name, __builtin_return_address(0))) {                  \
        return nil;                                                                     \
    }                                                                                   \
    return [self methodName:name];                                                      \
}

#define PS_DEFINE_UIIMAGE_SF_HOOK_CFG(methodName)                                       \
+ (UIImage *) methodName:(NSString *)name withConfiguration:(UIImageConfiguration *)configuration { \
    if (ps_should_hide_sf_symbol(name, __builtin_return_address(0))) {                  \
        return nil;                                                                     \
    }                                                                                   \
    return [self methodName:name withConfiguration:configuration];                      \
}

PS_DEFINE_UIIMAGE_SF_HOOK_1(pm_ps_uiimage_systemImageNamed)
PS_DEFINE_UIIMAGE_SF_HOOK_CFG(pm_ps_uiimage_systemImageNamed)

+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name compatibleWithTraitCollection:(UITraitCollection *)traitCollection {
    if (ps_should_hide_sf_symbol(name, __builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_uiimage_systemImageNamed:name compatibleWithTraitCollection:traitCollection];
}

+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name
                               variableValue:(double)value
                           withConfiguration:(UIImageConfiguration *)configuration {
    const void *caller = __builtin_return_address(0);
    if (pt_is_compat13_7_active() && ps_mi_is_app_bypass_caller(caller)) {
        return nil;
    }
    if (ps_should_hide_sf_symbol(name, caller)) {
        return nil;
    }
    return [self pm_ps_uiimage_systemImageNamed:name variableValue:value withConfiguration:configuration];
}

PS_DEFINE_UIIMAGE_SF_HOOK_1(pm_ps_uiimage_priv_systemImageNamed)
PS_DEFINE_UIIMAGE_SF_HOOK_CFG(pm_ps_uiimage_priv_systemImageNamed)
#undef PS_DEFINE_UIIMAGE_SF_HOOK_1
#undef PS_DEFINE_UIIMAGE_SF_HOOK_CFG

+ (NSArray<NSString *> *) pm_ps_uifont_familyNames {
    NSArray<NSString *> *orig = [self pm_ps_uifont_familyNames];
    if (orig.count == 0 ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    return ps_filter_desktop_font_names(orig);
}

+ (NSArray<NSString *> *) pm_ps_uifont_fontNamesForFamilyName:(NSString *)familyName {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        ps_is_hidden_desktop_font_name(familyName)) {
        return @[];
    }
    NSArray<NSString *> *orig = [self pm_ps_uifont_fontNamesForFamilyName:familyName];
    if (orig.count == 0 ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return orig;
    }
    return ps_filter_desktop_font_names(orig);
}



- (NSString *) pm_ps_audio_route_description {
    const void *caller = __builtin_return_address(0);
    NSString *origDesc = [self pm_ps_audio_route_description];
    if (origDesc.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_sanitize_audio_description_text(origDesc);
    }
    return origDesc;
}


@end

typedef struct {
    const char *origSel;
    const char *hookSel;
    BOOL isClass;
} ps_mi_swz_pair_t;

static void ps_swizzle_methods_if_present(Class cls, const ps_mi_swz_pair_t *pairs, size_t count) {
    if (cls == Nil || pairs == NULL) {
        return;
    }
    for (size_t i = 0; i < count; i++) {
        SEL orig = sel_registerName(pairs[i].origSel);
        SEL hook = sel_registerName(pairs[i].hookSel);
        if (pairs[i].isClass) {
            if (class_getClassMethod(cls, orig) != NULL) {
                ps_swizzle_class_method(cls, orig, hook);
            }
        } else {
            if (class_getInstanceMethod(cls, orig) != NULL) {
                ps_swizzle_instance_method(cls, orig, hook);
            }
        }
    }
}

#define PS_SWIZZLE_PAIRS(cls, pairsArr) \
    ps_swizzle_methods_if_present((cls), (pairsArr), sizeof(pairsArr) / sizeof((pairsArr)[0]))

static os_unfair_lock s_audio_port_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static BOOL s_audio_port_hooks_installed = NO;
static BOOL s_audio_channel_hooks_installed = NO;
static BOOL s_audio_route_hooks_installed = NO;
static BOOL s_audio_session_avail_hooks_installed = NO;
static _Atomic bool s_audio_all_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_audio_session_port_hooks(void) {
    if (atomic_load_explicit(&s_audio_all_hooks_done, memory_order_acquire)) {
        return;
    }
    os_unfair_lock_lock(&s_audio_port_swizzle_lock);
    if (!s_audio_port_hooks_installed) {
        Class cls = objc_getClass("AVAudioSessionPortDescription");
        if (cls != Nil) {
            static const struct {
                const char *origSel;
                const char *hookSel;
                atomic_bool *flag;
            } kPortHooks[] = {
                { "portType", "pm_ps_portType", &s_audio_port_type_swizzled },
                { "portName", "pm_ps_portName", &s_audio_port_name_swizzled },
                { "UID", "pm_ps_UID", &s_audio_port_uid_swizzled },
                { "description", "pm_ps_audio_port_description", NULL },
            };
            for (size_t i = 0; i < sizeof(kPortHooks) / sizeof(kPortHooks[0]); i++) {
                SEL orig = sel_registerName(kPortHooks[i].origSel);
                if (class_getInstanceMethod(cls, orig) != NULL) {
                    ps_swizzle_instance_method(cls, orig, sel_registerName(kPortHooks[i].hookSel));
                    if (kPortHooks[i].flag != NULL) {
                        atomic_store_explicit(kPortHooks[i].flag, true, memory_order_release);
                    }
                }
            }
            s_audio_port_hooks_installed = YES;
        }
    }
    if (!s_audio_channel_hooks_installed) {
        Class chCls = objc_getClass("AVAudioSessionChannelDescription");
        if (chCls != Nil) {
            static const ps_mi_swz_pair_t kChannelHooks[] = {
                { "owningPortUID", "pm_ps_audio_ch_owningPortUID", NO },
                { "channelName", "pm_ps_audio_ch_channelName", NO },
                { "description", "pm_ps_audio_ch_description", NO },
            };
            PS_SWIZZLE_PAIRS(chCls, kChannelHooks);
            s_audio_channel_hooks_installed = YES;
        }
    }
    if (!s_audio_route_hooks_installed) {
        Class routeCls = objc_getClass("AVAudioSessionRouteDescription");
        if (routeCls != Nil) {
            static const ps_mi_swz_pair_t kRouteHooks[] = {
                { "description", "pm_ps_audio_route_description", NO },
                { "inputs", "pm_ps_audio_route_inputs", NO },
                { "outputs", "pm_ps_audio_route_outputs", NO },
            };
            PS_SWIZZLE_PAIRS(routeCls, kRouteHooks);
            s_audio_route_hooks_installed = YES;
        }
    }
    if (!s_audio_session_avail_hooks_installed) {
        Class sessCls = objc_getClass("AVAudioSession");
        if (sessCls != Nil) {
            static const ps_mi_swz_pair_t kSessHooks[] = {
                { "availableInputs", "pm_ps_avsession_availableInputs", NO },
                { "overrideOutputAudioPort:error:", "pm_ps_avsession_overrideOutputAudioPort:error:", NO },
                { "setCategory:error:", "pm_ps_avsession_setCategory:error:", NO },
                { "setCategory:withOptions:error:", "pm_ps_avsession_setCategory:withOptions:error:", NO },
                { "setCategory:mode:options:error:", "pm_ps_avsession_setCategory:mode:options:error:", NO },
                { "sampleRate", "pm_ps_avsession_sampleRate", NO },
            };
            PS_SWIZZLE_PAIRS(sessCls, kSessHooks);
            s_audio_session_avail_hooks_installed = YES;
        }
    }
    BOOL audioAllDone = (s_audio_port_hooks_installed &&
                         s_audio_channel_hooks_installed &&
                         s_audio_route_hooks_installed &&
                         s_audio_session_avail_hooks_installed);
    os_unfair_lock_unlock(&s_audio_port_swizzle_lock);
    if (audioAllDone) {
        atomic_store_explicit(&s_audio_all_hooks_done, true, memory_order_release);
    }
}

__attribute__((visibility("hidden"))) void ps_install_avfoundation_audio_unit_hooks_if_loaded(void) {
    static _Atomic bool s_avau_hooks_done = false;
    if (atomic_load_explicit(&s_avau_hooks_done, memory_order_acquire)) {
        return;
    }
    Class mgrCls = objc_getClass("AVAudioUnitComponentManager");
    if (mgrCls != Nil) {
        static dispatch_once_t avauOnce;
        dispatch_once(&avauOnce, ^{
            static const ps_mi_swz_pair_t kAvauHooks[] = {
                { "componentsMatchingDescription:", "pm_ps_avau_componentsMatchingDescription:", NO },
                { "componentsPassingTest:", "pm_ps_avau_componentsPassingTest:", NO },
            };
            PS_SWIZZLE_PAIRS(mgrCls, kAvauHooks);
            atomic_store_explicit(&s_avau_hooks_done, true, memory_order_release);
        });
    }
}

__attribute__((visibility("hidden"))) void ps_install_corehaptics_hooks_if_loaded(void) {
    static _Atomic bool s_ch_hooks_done = false;
    if (atomic_load_explicit(&s_ch_hooks_done, memory_order_acquire)) {
        return;
    }
    Class chCls = objc_getClass("CHHapticEngine");
    if (chCls != Nil) {
        static dispatch_once_t chOnce;
        dispatch_once(&chOnce, ^{
            static const ps_mi_swz_pair_t kChHooks[] = {
                { "capabilitiesForHardware", "pm_ps_ch_capabilitiesForHardware", YES },
                { "initAndReturnError:", "pm_ps_ch_initAndReturnError:", NO },
                { "initWithAudioSession:error:", "pm_ps_ch_initWithAudioSession:error:", NO },
                { "startAndReturnError:", "pm_ps_ch_startAndReturnError:", NO },
                { "startWithCompletionHandler:", "pm_ps_ch_startWithCompletionHandler:", NO },
            };
            PS_SWIZZLE_PAIRS(chCls, kChHooks);
            atomic_store_explicit(&s_ch_hooks_done, true, memory_order_release);
        });
    }
}

static os_unfair_lock s_av_hooks_lock = OS_UNFAIR_LOCK_INIT;
static BOOL s_av_device_hooks_installed = NO;
static BOOL s_av_session_hooks_installed = NO;
static _Atomic bool s_av_input_hooks_done = false;
static _Atomic bool s_av_all_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_avcapture_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_av_all_hooks_done, memory_order_acquire)) {
        return;
    }
    os_unfair_lock_lock(&s_av_hooks_lock);
    if (!s_av_device_hooks_installed) {
        Class avCls = objc_getClass("AVCaptureDevice");
        if (avCls != Nil) {
            static const ps_mi_swz_pair_t kAvDevClsHooks[] = {
                { "devices", "pm_ps_av_devices", YES },
                { "devicesWithMediaType:", "pm_ps_av_devicesWithMediaType:", YES },
                { "defaultDeviceWithMediaType:", "pm_ps_av_defaultDeviceWithMediaType:", YES },
                { "defaultDeviceWithDeviceType:mediaType:position:", "pm_ps_av_defaultDeviceWithDeviceType:mediaType:position:", YES },
                { "deviceWithUniqueID:", "pm_ps_av_deviceWithUniqueID:", YES },
                { "authorizationStatusForMediaType:", "pm_ps_av_authorizationStatusForMediaType:", YES },
                { "requestAccessForMediaType:completionHandler:", "pm_ps_av_requestAccessForMediaType:completionHandler:", YES },
            };
            PS_SWIZZLE_PAIRS(avCls, kAvDevClsHooks);
            ps_swizzle_capture_device_class(avCls);
            Class avFmtCls = objc_getClass("AVCaptureDeviceFormat");
            if (avFmtCls != Nil) {
                ps_swizzle_capture_format_class(avFmtCls);
            }
            s_av_device_hooks_installed = YES;
        }
    }
    if (!s_av_session_hooks_installed) {
        Class sessionCls = objc_getClass("AVCaptureDeviceDiscoverySession");
        if (sessionCls != Nil) {
            static const ps_mi_swz_pair_t kAvSessionHooks[] = {
                { "discoverySessionWithDeviceTypes:mediaType:position:", "pm_ps_av_discoverySessionWithDeviceTypes:mediaType:position:", YES },
                { "devices", "pm_ps_av_session_devices", NO },
            };
            PS_SWIZZLE_PAIRS(sessionCls, kAvSessionHooks);
            s_av_session_hooks_installed = YES;
        }
    }
    if (!atomic_load_explicit(&s_av_input_hooks_done, memory_order_acquire)) {
        Class inputCls = objc_getClass("AVCaptureDeviceInput");
        if (inputCls != Nil) {
            static dispatch_once_t avInputOnce;
            dispatch_once(&avInputOnce, ^{
                static const ps_mi_swz_pair_t kAvInputHooks[] = {
                    { "deviceInputWithDevice:error:", "pm_ps_av_deviceInputWithDevice:error:", YES },
                    { "initWithDevice:error:", "pm_ps_av_initWithDevice:error:", NO },
                };
                PS_SWIZZLE_PAIRS(inputCls, kAvInputHooks);
                atomic_store_explicit(&s_av_input_hooks_done, true, memory_order_release);
            });
        }
    }
    BOOL avAllDone = (s_av_device_hooks_installed &&
                      s_av_session_hooks_installed &&
                      atomic_load_explicit(&s_av_input_hooks_done, memory_order_acquire));
    os_unfair_lock_unlock(&s_av_hooks_lock);
    if (avAllDone) {
        atomic_store_explicit(&s_av_all_hooks_done, true, memory_order_release);
    }
    ps_install_vcam_feed_hooks_if_loaded();
}


__attribute__((visibility("hidden"))) void ps_install_app_attest_hooks_if_loaded(void) {
    static _Atomic bool s_app_attest_done = false;
    static _Atomic bool s_dc_device_done = false;
    if (!atomic_load_explicit(&s_app_attest_done, memory_order_acquire)) {
        Class appAttestCls = objc_getClass("DCAppAttestService");
        if (appAttestCls != Nil) {
            static dispatch_once_t appAttestOnce;
            dispatch_once(&appAttestOnce, ^{
                static const ps_mi_swz_pair_t kAppAttestHooks[] = {
                    { "isSupported", "pm_ps_appAttest_isSupported", NO },
                    { "generateKeyWithCompletionHandler:", "pm_ps_appAttest_generateKeyWithCompletionHandler:", NO },
                    { "attestKey:clientDataHash:completionHandler:", "pm_ps_appAttest_attestKey:clientDataHash:completionHandler:", NO },
                    { "generateAssertion:clientDataHash:completionHandler:", "pm_ps_appAttest_generateAssertion:clientDataHash:completionHandler:", NO },
                };
                PS_SWIZZLE_PAIRS(appAttestCls, kAppAttestHooks);
                atomic_store_explicit(&s_app_attest_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_dc_device_done, memory_order_acquire)) {
        Class dcDeviceCls = objc_getClass("DCDevice");
        if (dcDeviceCls != Nil) {
            static dispatch_once_t dcDeviceOnce;
            dispatch_once(&dcDeviceOnce, ^{
                static const ps_mi_swz_pair_t kDcDevHooks[] = {
                    { "isSupported", "pm_ps_dcDevice_isSupported", NO },
                    { "generateTokenWithCompletionHandler:", "pm_ps_dcDevice_generateTokenWithCompletionHandler:", NO },
                };
                PS_SWIZZLE_PAIRS(dcDeviceCls, kDcDevHooks);
                atomic_store_explicit(&s_dc_device_done, true, memory_order_release);
            });
        }
    }
}

static id (*s_orig_cui_vec8)(id, SEL, NSString *, double, NSInteger, NSInteger, NSInteger, NSInteger, double, NSString *) = NULL;
static id (*s_orig_cui_vec9)(id, SEL, NSString *, double, NSInteger, NSInteger, NSInteger, NSInteger, double, NSString *, id) = NULL;
static id (*s_orig_cui_vecCont)(id, SEL, NSString *, double, NSInteger, NSInteger, double, double, double, NSString *, id) = NULL;

static id ps_hook_cui_vec8(id selfObj, SEL _cmd, NSString *name, double scale, NSInteger idiom, NSInteger dir,
                           NSInteger gSize, NSInteger gWeight, double ptSize, NSString *appName) {
    if (name.length > 0 && pt_should_hide_sf_symbol_for_caller([name UTF8String], __builtin_return_address(0))) {
        return nil;
    }
    return (s_orig_cui_vec8 != NULL)
        ? s_orig_cui_vec8(selfObj, _cmd, name, scale, idiom, dir, gSize, gWeight, ptSize, appName)
        : nil;
}

static id ps_hook_cui_vec9(id selfObj, SEL _cmd, NSString *name, double scale, NSInteger idiom, NSInteger dir,
                           NSInteger gSize, NSInteger gWeight, double ptSize, NSString *appName, id locale) {
    if (name.length > 0 && pt_should_hide_sf_symbol_for_caller([name UTF8String], __builtin_return_address(0))) {
        return nil;
    }
    return (s_orig_cui_vec9 != NULL)
        ? s_orig_cui_vec9(selfObj, _cmd, name, scale, idiom, dir, gSize, gWeight, ptSize, appName, locale)
        : nil;
}

static id ps_hook_cui_vecCont(id selfObj, SEL _cmd, NSString *name, double scale, NSInteger idiom, NSInteger dir,
                              double cSize, double cWeight, double ptSize, NSString *appName, id locale) {
    if (name.length > 0 && pt_should_hide_sf_symbol_for_caller([name UTF8String], __builtin_return_address(0))) {
        return nil;
    }
    return (s_orig_cui_vecCont != NULL)
        ? s_orig_cui_vecCont(selfObj, _cmd, name, scale, idiom, dir, cSize, cWeight, ptSize, appName, locale)
        : nil;
}

__attribute__((visibility("hidden"))) void ps_install_uifont_hooks_if_loaded(void) {
    static _Atomic bool s_uifont_done = false;
    static _Atomic bool s_uifont_desc_done = false;
    if (!atomic_load_explicit(&s_uifont_done, memory_order_acquire)) {
        Class fontCls = objc_getClass("UIFont");
        if (fontCls != Nil) {
            static dispatch_once_t fontOnce;
            dispatch_once(&fontOnce, ^{
                static const ps_mi_swz_pair_t kUiFontHooks[] = {
                    { "familyNames", "pm_ps_uifont_familyNames", YES },
                    { "fontNamesForFamilyName:", "pm_ps_uifont_fontNamesForFamilyName:", YES },
                    { "fontWithName:size:", "pm_ps_uifont_fontWithName:size:", YES },
                    { "fontWithDescriptor:size:", "pm_ps_uifont_fontWithDescriptor:size:", YES },
                };
                PS_SWIZZLE_PAIRS(fontCls, kUiFontHooks);
                atomic_store_explicit(&s_uifont_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_uifont_desc_done, memory_order_acquire)) {
        Class descCls = objc_getClass("UIFontDescriptor");
        if (descCls != Nil) {
            static dispatch_once_t descOnce;
            dispatch_once(&descOnce, ^{
                SEL matchSel = sel_registerName("matchingFontDescriptorsWithMandatoryKeys:");
                if (class_getInstanceMethod(descCls, matchSel) != NULL) {
                    ps_swizzle_instance_method(descCls, matchSel, @selector(pm_ps_uifontdesc_matchingFontDescriptorsWithMandatoryKeys:));
                }
                Class ctDescCls = objc_getClass("NSCTFontDescriptor");
                if (ctDescCls != Nil && ctDescCls != descCls && ps_class_defines_instance_method(ctDescCls, matchSel)) {
                    ps_swizzle_instance_method(ctDescCls, matchSel, @selector(pm_ps_ctfontdesc_matchingFontDescriptorsWithMandatoryKeys:));
                }
                Class uiCtDescCls = objc_getClass("UICTFontDescriptor");
                if (uiCtDescCls != Nil && uiCtDescCls != descCls && uiCtDescCls != ctDescCls &&
                    ps_class_defines_instance_method(uiCtDescCls, matchSel)) {
                    ps_swizzle_instance_method(uiCtDescCls, matchSel, @selector(pm_ps_uictfontdesc_matchingFontDescriptorsWithMandatoryKeys:));
                }
                Class sampleDescCls = [[UIFontDescriptor fontDescriptorWithName:@"Helvetica" size:12.0] class];
                Class fdClasses[4] = { descCls, ctDescCls, uiCtDescCls, sampleDescCls };
                SEL objKeySel = sel_registerName("objectForKey:");
                SEL fontAttrsSel = sel_registerName("fontAttributes");
                for (size_t i = 0; i < 4; i++) {
                    Class c = fdClasses[i];
                    if (c == Nil) {
                        continue;
                    }
                    if (ps_class_defines_instance_method(c, objKeySel)) {
                        ps_swizzle_class_sel_storing_imp(&s_uifd_lock, &s_uifd_obj_for_key_dict, c,
                                                         objKeySel, @selector(pm_ps_uifd_objectForKey:));
                    }
                    if (ps_class_defines_instance_method(c, fontAttrsSel)) {
                        ps_swizzle_class_sel_storing_imp(&s_uifd_lock, &s_uifd_font_attrs_dict, c,
                                                         fontAttrsSel, @selector(pm_ps_uifd_fontAttributes));
                    }
                }
                atomic_store_explicit(&s_uifont_desc_done, true, memory_order_release);
            });
        }
    }
    static _Atomic bool s_cuicatalog_done = false;
    if (!atomic_load_explicit(&s_cuicatalog_done, memory_order_acquire)) {
        Class cuiCls = objc_getClass("CUICatalog");
        if (cuiCls != Nil) {
            static dispatch_once_t cuiOnce;
            dispatch_once(&cuiOnce, ^{
                ps_replace_imp_with_backup(
                    cuiCls,
                    sel_registerName("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:glyphSize:glyphWeight:glyphPointSize:appearanceName:"),
                    (IMP)ps_hook_cui_vec8, (IMP *)&s_orig_cui_vec8, NO);
                ps_replace_imp_with_backup(
                    cuiCls,
                    sel_registerName("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:glyphSize:glyphWeight:glyphPointSize:appearanceName:locale:"),
                    (IMP)ps_hook_cui_vec9, (IMP *)&s_orig_cui_vec9, NO);
                ps_replace_imp_with_backup(
                    cuiCls,
                    sel_registerName("namedVectorGlyphWithName:scaleFactor:deviceIdiom:layoutDirection:glyphContinuousSize:glyphContinuousWeight:glyphPointSize:appearanceName:locale:"),
                    (IMP)ps_hook_cui_vecCont, (IMP *)&s_orig_cui_vecCont, NO);
                atomic_store_explicit(&s_cuicatalog_done, true, memory_order_release);
            });
        }
    }
}


__attribute__((visibility("hidden"))) void ps_install_local_auth_hooks_if_loaded(void) {
    static _Atomic bool s_la_ctx_done = false;
    static _Atomic bool s_la_domain_done = false;
    if (!atomic_load_explicit(&s_la_ctx_done, memory_order_acquire)) {
        Class laCtxCls = objc_getClass("LAContext");
        if (laCtxCls != Nil) {
            static dispatch_once_t laOnce;
            dispatch_once(&laOnce, ^{
                static const ps_mi_swz_pair_t kLaCtxHooks[] = {
                    { "canEvaluatePolicy:error:", "pm_ps_la_canEvaluatePolicy:error:", NO },
                    { "evaluatePolicy:localizedReason:reply:", "pm_ps_la_evaluatePolicy:localizedReason:reply:", NO },
                    { "evaluateAccessControl:operation:localizedReason:reply:", "pm_ps_la_evaluateAccessControl:operation:localizedReason:reply:", NO },
                    { "biometryType", "pm_ps_la_biometryType", NO },
                };
                PS_SWIZZLE_PAIRS(laCtxCls, kLaCtxHooks);
                atomic_store_explicit(&s_la_ctx_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_la_domain_done, memory_order_acquire)) {
        Class domainBiometryCls = objc_getClass("LADomainStateBiometry");
        if (domainBiometryCls != Nil) {
            static dispatch_once_t domainBioOnce;
            dispatch_once(&domainBioOnce, ^{
                static const ps_mi_swz_pair_t kLaDomHooks[] = {
                    { "biometryType", "pm_ps_la_domain_biometryType", NO },
                };
                PS_SWIZZLE_PAIRS(domainBiometryCls, kLaDomHooks);
                atomic_store_explicit(&s_la_domain_done, true, memory_order_release);
            });
        }
    }
}

__attribute__((visibility("hidden"))) void ps_install_jscontext_hooks_if_loaded(void) {
    static _Atomic bool s_jsc_done = false;
    if (atomic_load_explicit(&s_jsc_done, memory_order_acquire)) {
        return;
    }
    Class jscCls = objc_getClass("JSContext");
    if (jscCls != Nil) {
        static dispatch_once_t jscOnce;
        dispatch_once(&jscOnce, ^{
            static const ps_mi_swz_pair_t kJscHooks[] = {
                { "init", "pm_ps_jsc_init", NO },
                { "initWithVirtualMachine:", "pm_ps_jsc_initWithVirtualMachine:", NO },
                { "contextWithJSGlobalContextRef:", "pm_ps_jsc_contextWithJSGlobalContextRef:", YES },
            };
            PS_SWIZZLE_PAIRS(jscCls, kJscHooks);
            atomic_store_explicit(&s_jsc_done, true, memory_order_release);
        });
    }
}

__attribute__((visibility("hidden"))) void ps_install_game_controller_hooks_if_loaded(void) {
    static _Atomic bool s_gc_ctrl_done = false;
    static _Atomic bool s_gc_mouse_done = false;
    static _Atomic bool s_gc_key_done = false;
    if (!atomic_load_explicit(&s_gc_ctrl_done, memory_order_acquire)) {
        Class gcCls = objc_getClass("GCController");
        if (gcCls != Nil) {
            static dispatch_once_t gcOnce;
            dispatch_once(&gcOnce, ^{
                static const ps_mi_swz_pair_t kGcCtrlHooks[] = {
                    { "current", "pm_ps_gc_currentController", YES },
                    { "shouldMonitorBackgroundEvents", "pm_ps_gc_shouldMonitorBackgroundEvents", YES },
                    { "setShouldMonitorBackgroundEvents:", "pm_ps_gc_setShouldMonitorBackgroundEvents:", YES },
                    { "respondsToSelector:", "pm_ps_gc_respondsToSelector:", YES },
                };
                PS_SWIZZLE_PAIRS(gcCls, kGcCtrlHooks);
                if ([gcCls respondsToSelector:@selector(pm_ps_gc_shouldMonitorBackgroundEvents)]) {
                    BOOL alreadyOn = ((BOOL (*)(id, SEL))objc_msgSend)(
                        (id)gcCls, @selector(pm_ps_gc_shouldMonitorBackgroundEvents));
                    if (alreadyOn) {
                        atomic_store_explicit(&s_gc_playtools_bg_active, true, memory_order_release);
                    }
                }
                atomic_store_explicit(&s_gc_ctrl_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_gc_mouse_done, memory_order_acquire)) {
        Class gcMouseCls = objc_getClass("GCMouse");
        if (gcMouseCls != Nil) {
            static dispatch_once_t gcMouseOnce;
            dispatch_once(&gcMouseOnce, ^{
                static const ps_mi_swz_pair_t kGcMouseHooks[] = {
                    { "mice", "pm_ps_gc_mice", YES },
                    { "current", "pm_ps_gc_currentMouse", YES },
                };
                PS_SWIZZLE_PAIRS(gcMouseCls, kGcMouseHooks);
                atomic_store_explicit(&s_gc_mouse_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_gc_key_done, memory_order_acquire)) {
        Class gcKeyCls = objc_getClass("GCKeyboard");
        if (gcKeyCls != Nil) {
            static dispatch_once_t gcKeyOnce;
            dispatch_once(&gcKeyOnce, ^{
                static const ps_mi_swz_pair_t kGcKeyHooks[] = {
                    { "coalescedKeyboard", "pm_ps_gc_coalescedKeyboard", YES },
                };
                PS_SWIZZLE_PAIRS(gcKeyCls, kGcKeyHooks);
                atomic_store_explicit(&s_gc_key_done, true, memory_order_release);
            });
        }
    }
}
#undef PS_SWIZZLE_PAIRS
