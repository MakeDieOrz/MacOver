//
//  IOHIDEvent+KIF.m
//  testAnything
//
//  Created by PugaTang on 16/4/1.
//  Copyright © 2016年 PugaTang. All rights reserved.
//

#import <UIKit/UIKit.h>
#import "IOHIDEvent+KIF.h"
#import <mach/mach_time.h>
#define IOHIDEventFieldBase(type) (type << 16)
#ifdef __LP64__
typedef double IOHIDFloat;
#else
typedef float IOHIDFloat;
#endif
typedef UInt32 IOOptionBits;
typedef uint32_t IOHIDDigitizerTransducerType;
typedef uint32_t IOHIDEventField;
typedef uint32_t IOHIDEventType;

void IOHIDEventAppendEvent(IOHIDEventRef event, IOHIDEventRef childEvent);
void IOHIDEventSetIntegerValue(IOHIDEventRef event, IOHIDEventField field, int value);
void IOHIDEventSetSenderID(IOHIDEventRef event, uint64_t sender);

// Derived from https://opensource.apple.com/source/IOHIDFamily/IOHIDFamily-606.1.7/IOHIDFamily/IOHIDEventTypes.h

enum {
    kIOHIDDigitizerTransducerTypeStylus = 0,
    kIOHIDDigitizerTransducerTypePuck,
    kIOHIDDigitizerTransducerTypeFinger,
    kIOHIDDigitizerTransducerTypeHand
};

enum {
    kIOHIDEventTypeNULL,                    // 0
    kIOHIDEventTypeVendorDefined,
    kIOHIDEventTypeButton,
    kIOHIDEventTypeKeyboard,
    kIOHIDEventTypeTranslation,
    kIOHIDEventTypeRotation,                // 5
    kIOHIDEventTypeScroll,
    kIOHIDEventTypeScale,
    kIOHIDEventTypeZoom,
    kIOHIDEventTypeVelocity,
    kIOHIDEventTypeOrientation,             // 10
    kIOHIDEventTypeDigitizer,
    kIOHIDEventTypeAmbientLightSensor,
    kIOHIDEventTypeAccelerometer,
    kIOHIDEventTypeProximity,
    kIOHIDEventTypeTemperature,             // 15
    kIOHIDEventTypeNavigationSwipe,
    kIOHIDEventTypePointer,
    kIOHIDEventTypeProgress,
    kIOHIDEventTypeMultiAxisPointer,
    kIOHIDEventTypeGyro,                    // 20
    kIOHIDEventTypeCompass,
    kIOHIDEventTypeZoomToggle,
    kIOHIDEventTypeDockSwipe,               // Just like kIOHIDEventTypeNavigationSwipe, but intended for consumption by Dock
    kIOHIDEventTypeSymbolicHotKey,
    kIOHIDEventTypePower,                   // 25
    kIOHIDEventTypeLED,
    kIOHIDEventTypeFluidTouchGesture,       // This will eventually superseed Navagation and Dock swipes
    kIOHIDEventTypeBoundaryScroll,
    kIOHIDEventTypeBiometric,
    kIOHIDEventTypeUnicode,                 // 30
    kIOHIDEventTypeAtmosphericPressure,
    kIOHIDEventTypeUndefined,
    kIOHIDEventTypeCount, // This should always be last

    // DEPRECATED:
    kIOHIDEventTypeSwipe = kIOHIDEventTypeNavigationSwipe,
    kIOHIDEventTypeMouse = kIOHIDEventTypePointer
};

enum {
    kIOHIDDigitizerEventRange                               = 1<<0,
    kIOHIDDigitizerEventTouch                               = 1<<1,
    kIOHIDDigitizerEventPosition                            = 1<<2,
    kIOHIDDigitizerEventStop                                = 1<<3,
    kIOHIDDigitizerEventPeak                                = 1<<4,
    kIOHIDDigitizerEventIdentity                            = 1<<5,
    kIOHIDDigitizerEventAttribute                           = 1<<6,
    kIOHIDDigitizerEventCancel                              = 1<<7,
    kIOHIDDigitizerEventStart                               = 1<<8,
    kIOHIDDigitizerEventResting                             = 1<<9,
    kIOHIDDigitizerEventFromEdgeFlat                        = 1<<10,
    kIOHIDDigitizerEventFromEdgeTip                         = 1<<11,
    kIOHIDDigitizerEventFromCorner                          = 1<<12,
    kIOHIDDigitizerEventSwipePending                        = 1<<13,
    kIOHIDDigitizerEventSwipeUp                             = 1<<24,
    kIOHIDDigitizerEventSwipeDown                           = 1<<25,
    kIOHIDDigitizerEventSwipeLeft                           = 1<<26,
    kIOHIDDigitizerEventSwipeRight                          = 1<<27,
    kIOHIDDigitizerEventSwipeMask                           = 0xFF<<24,
};

enum {
    kIOHIDEventFieldDigitizerX = IOHIDEventFieldBase(kIOHIDEventTypeDigitizer),
    kIOHIDEventFieldDigitizerY,
    kIOHIDEventFieldDigitizerZ,
    kIOHIDEventFieldDigitizerButtonMask,
    kIOHIDEventFieldDigitizerType,
    kIOHIDEventFieldDigitizerIndex,
    kIOHIDEventFieldDigitizerIdentity,
    kIOHIDEventFieldDigitizerEventMask,
    kIOHIDEventFieldDigitizerRange,
    kIOHIDEventFieldDigitizerTouch,
    kIOHIDEventFieldDigitizerPressure,
    kIOHIDEventFieldDigitizerAuxiliaryPressure, // BarrelPressure
    kIOHIDEventFieldDigitizerTwist,
    kIOHIDEventFieldDigitizerTiltX,
    kIOHIDEventFieldDigitizerTiltY,
    kIOHIDEventFieldDigitizerAltitude,
    kIOHIDEventFieldDigitizerAzimuth,
    kIOHIDEventFieldDigitizerQuality,
    kIOHIDEventFieldDigitizerDensity,
    kIOHIDEventFieldDigitizerIrregularity,
    kIOHIDEventFieldDigitizerMajorRadius,
    kIOHIDEventFieldDigitizerMinorRadius,
    kIOHIDEventFieldDigitizerCollection,
    kIOHIDEventFieldDigitizerCollectionChord,
    kIOHIDEventFieldDigitizerChildEventMask,
    kIOHIDEventFieldDigitizerIsDisplayIntegrated,
    kIOHIDEventFieldDigitizerQualityRadiiAccuracy,
};

IOHIDEventRef IOHIDEventCreateDigitizerEvent(CFAllocatorRef allocator, AbsoluteTime timeStamp, IOHIDDigitizerTransducerType type,
                                             uint32_t index, uint32_t identity, uint32_t eventMask, uint32_t buttonMask,
                                             IOHIDFloat x, IOHIDFloat y, IOHIDFloat z, IOHIDFloat tipPressure, IOHIDFloat barrelPressure,
                                             Boolean range, Boolean touch, IOOptionBits options);

IOHIDEventRef IOHIDEventCreateDigitizerFingerEventWithQuality(CFAllocatorRef allocator, AbsoluteTime timeStamp,
                                                              uint32_t index, uint32_t identity, uint32_t eventMask,
                                                              IOHIDFloat x, IOHIDFloat y, IOHIDFloat z, IOHIDFloat tipPressure, IOHIDFloat twist,
                                                              IOHIDFloat minorRadius, IOHIDFloat majorRadius, IOHIDFloat quality, IOHIDFloat density, IOHIDFloat irregularity,
                                                              Boolean range, Boolean touch, IOOptionBits options);

static uint64_t kif_apple_multitouch_sender_id(void) {
    static uint64_t s_sender_id = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Use a randomized per-process multitouch sender ID instead of the 0x27F constant fingerprint.
        uint32_t low = 0x400U + arc4random_uniform(0x7000U);
        s_sender_id = 0x0000000100000000ULL | (uint64_t)low;
    });
    return s_sender_id;
}

static uint32_t kif_finger_mask_for_phase(UITouchPhase phase, Boolean *outTouching) {
    switch (phase) {
        case UITouchPhaseMoved:
            if (outTouching) *outTouching = true;
            return kIOHIDDigitizerEventPosition;
        case UITouchPhaseStationary:
            if (outTouching) *outTouching = true;
            return 0;
        case UITouchPhaseEnded:
            if (outTouching) *outTouching = false;
            return kIOHIDDigitizerEventRange | kIOHIDDigitizerEventTouch;
        case UITouchPhaseCancelled:
            if (outTouching) *outTouching = false;
            return kIOHIDDigitizerEventCancel | kIOHIDDigitizerEventRange | kIOHIDDigitizerEventTouch;
        default: // Began
            if (outTouching) *outTouching = true;
            return kIOHIDDigitizerEventRange | kIOHIDDigitizerEventTouch;
    }
}

static CGPoint kif_normalized_point_for_touch(UITouch *touch) {
    UIWindow *win = touch.window;
    if (win == nil) {
        return CGPointZero;
    }
    CGPoint touchLocation = [touch locationInView:win];
    CGPoint screenPt = [win convertPoint:touchLocation toWindow:nil];
    CGSize refSize = CGSizeZero;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *ws = win.windowScene;
        if (ws != nil) {
            CGSize csSize = ws.coordinateSpace.bounds.size;
            if (csSize.width > 0.0 && csSize.height > 0.0) {
                refSize = csSize;
            }
        }
    }
    if (refSize.width <= 0.0 || refSize.height <= 0.0) {
        refSize = (win.screen != nil && win.screen.bounds.size.width > 0.0 && win.screen.bounds.size.height > 0.0)
            ? win.screen.bounds.size
            : win.bounds.size;
    }
    if (refSize.width <= 0.0 || refSize.height <= 0.0) {
        return CGPointZero;
    }
    double nx = screenPt.x / refSize.width;
    double ny = screenPt.y / refSize.height;
    if (!isfinite(nx)) nx = 0.0;
    if (!isfinite(ny)) ny = 0.0;
    nx = fmin(fmax(nx, 0.0), 1.0);
    ny = fmin(fmax(ny, 0.0), 1.0);
    return CGPointMake(nx, ny);
}

static void kif_append_finger_event(IOHIDEventRef handEvent,
                                    UITouch *touch,
                                    uint32_t touchSlot,
                                    AbsoluteTime baseTime,
                                    uint64_t machTime) {
    if (handEvent == NULL || touch == nil) {
        return;
    }
    Boolean isTouching = false;
    uint32_t eventMask = kif_finger_mask_for_phase(touch.phase, &isTouching);
    CGPoint normPt = kif_normalized_point_for_touch(touch);

    uint64_t mix = machTime ^ ((uint64_t)(touchSlot + 1U) * 0x9E3779B97F4A7C15ULL);
    double u0 = (double)(mix & 0xFFFFU) / 65535.0;
    double u1 = (double)((mix >> 16) & 0xFFFFU) / 65535.0;
    double u2 = (double)((mix >> 32) & 0xFFFFU) / 65535.0;

    IOHIDFloat majorR = 0.0;
    IOHIDFloat minorR = 0.0;
    IOHIDFloat quality = 0.0;
    IOHIDFloat density = 0.0;
    IOHIDFloat irregularity = 0.0;
    if (isTouching) {
        double baseMajor = 4.5 + (double)(touchSlot % 3U) * 0.35 + (u0 - 0.5) * 0.5;
        majorR = (IOHIDFloat)fmin(fmax(baseMajor, 4.2), 5.8);
        double aspect = 0.82 + 0.10 * u1;
        minorR = (IOHIDFloat)fmin(fmax(majorR * aspect + (u2 - 0.5) * 0.2, 3.3), majorR);
        quality = (IOHIDFloat)(0.85 + 0.13 * u0);
        density = (IOHIDFloat)(0.75 + 0.20 * u1);
        irregularity = (IOHIDFloat)(0.10 + 0.25 * u2);
    }

    uint32_t stableIndex = (touchSlot % 250U) + 1U;
    uint32_t stableIdentity = (touchSlot % 250U) + 2U;
    IOHIDEventRef fingerEvent = IOHIDEventCreateDigitizerFingerEventWithQuality(kCFAllocatorDefault,
                                                                                baseTime,
                                                                                stableIndex,
                                                                                stableIdentity,
                                                                                eventMask,
                                                                                (IOHIDFloat)normPt.x,
                                                                                (IOHIDFloat)normPt.y,
                                                                                0.0,
                                                                                0,
                                                                                0,
                                                                                minorR,
                                                                                majorR,
                                                                                quality,
                                                                                density,
                                                                                irregularity,
                                                                                isTouching,
                                                                                isTouching,
                                                                                0);
    if (fingerEvent == NULL) {
        return;
    }
    IOHIDEventSetIntegerValue(fingerEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
    IOHIDEventSetSenderID(fingerEvent, kif_apple_multitouch_sender_id());
    IOHIDEventAppendEvent(handEvent, fingerEvent);
    CFRelease(fingerEvent);
}

static IOHIDEventRef kif_create_hand_event(AbsoluteTime timeStamp,
                                           uint32_t childEventMask,
                                           Boolean anyTouching) CF_RETURNS_RETAINED {
    IOHIDEventRef handEvent = IOHIDEventCreateDigitizerEvent(kCFAllocatorDefault,
                                                             timeStamp,
                                                             kIOHIDDigitizerTransducerTypeHand,
                                                             0,
                                                             0,
                                                             childEventMask ?: kIOHIDDigitizerEventTouch,
                                                             0,
                                                             0,
                                                             0,
                                                             0,
                                                             0,
                                                             0,
                                                             anyTouching,
                                                             anyTouching,
                                                             0);
    if (handEvent == NULL) {
        return NULL;
    }
    IOHIDEventSetIntegerValue(handEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
    IOHIDEventSetIntegerValue(handEvent, kIOHIDEventFieldDigitizerCollection, 1);
    IOHIDEventSetIntegerValue(handEvent, kIOHIDEventFieldDigitizerChildEventMask, (int)childEventMask);
    IOHIDEventSetSenderID(handEvent, kif_apple_multitouch_sender_id());
    return handEvent;
}

IOHIDEventRef kif_IOHIDEventWithTouchesAndSlots(UITouch * const *touches,
                                                const uint32_t *slots,
                                                uint32_t count,
                                                uint64_t machTime) {
    if (touches == NULL || slots == NULL || count == 0U) {
        return NULL;
    }
    uint64_t abTime = (machTime != 0ULL) ? machTime : mach_absolute_time();
    AbsoluteTime timeStamp;
    timeStamp.hi = (UInt32)(abTime >> 32);
    timeStamp.lo = (UInt32)(abTime);

    uint32_t childEventMask = 0U;
    Boolean anyTouching = false;
    for (uint32_t i = 0U; i < count; i++) {
        UITouch *t = touches[i];
        if (t == nil) {
            continue;
        }
        Boolean touching = false;
        childEventMask |= kif_finger_mask_for_phase(t.phase, &touching);
        if (touching) {
            anyTouching = true;
        }
    }

    IOHIDEventRef handEvent = kif_create_hand_event(timeStamp, childEventMask, anyTouching);
    if (handEvent == NULL) {
        return NULL;
    }
    for (uint32_t i = 0U; i < count; i++) {
        if (touches[i] != nil) {
            kif_append_finger_event(handEvent, touches[i], slots[i], timeStamp, abTime);
        }
    }
    return handEvent;
}

IOHIDEventRef kif_IOHIDEventWithTouch(UITouch *touch, uint32_t fingerIndex) {
    if (touch == nil) {
        return NULL;
    }
    return kif_IOHIDEventWithTouchesAndSlots(&touch, &fingerIndex, 1U, mach_absolute_time());
}

IOHIDEventRef kif_IOHIDEventWithTouches(NSArray *touches) {
    NSUInteger n = touches.count;
    if (n == 0) {
        return NULL;
    }
    uint32_t count = (uint32_t)(n > 64U ? 64U : n);
    UITouch * __strong buf[64];
    uint32_t slots[64];
    for (uint32_t i = 0U; i < count; i++) {
        buf[i] = touches[i];
        slots[i] = i;
    }
    IOHIDEventRef ev = kif_IOHIDEventWithTouchesAndSlots(buf, slots, count, mach_absolute_time());
    for (uint32_t i = 0U; i < count; i++) {
        buf[i] = nil;
    }
    return ev;
}
