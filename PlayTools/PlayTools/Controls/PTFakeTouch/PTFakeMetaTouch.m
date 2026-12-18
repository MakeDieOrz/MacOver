//
//  PTFakeMetaTouch.m
//  PTFakeTouch
//
//  Created by PugaTang on 16/4/20.
//  Copyright © 2016年 PugaTang. All rights reserved.
//

#import "PTFakeMetaTouch.h"
#import "UITouch-KIFAdditions.h"
#import "UIApplication+Private.h"
#import "UIEvent+Private.h"
#import "CoreFoundation/CFRunLoop.h"
#import "../../Subsystems/PTTelemetryShm.h"
#import <PlayTools/PlayTools-Swift.h>
#import <mach/mach_time.h>
#import <math.h>
#import <os/lock.h>
#include <string.h>

extern __attribute__((visibility("hidden"))) void pt_register_swizzled_imp(const void *hook_imp, const void *orig_imp);

#define PT_MAX_FAKE_TOUCHES 64U
#define PT_MAX_PENDING_OPS 128U
#define PT_MOVE_DEADZONE_PT 0.25
#define PT_MOVE_DEADZONE_SQ (PT_MOVE_DEADZONE_PT * PT_MOVE_DEADZONE_PT)

typedef struct {
    uint32_t slotId;
    uint64_t generation;
    UITouchPhase phase;
    CGPoint point;
    uint64_t enqueueContinuousNs;
} pt_pending_touch_op_t;

static os_unfair_lock s_touchLock = OS_UNFAIR_LOCK_INIT;
static uint64_t s_producerActiveMask = 0;
static uint64_t s_mainBusyMask = 0;
static uint64_t s_slotGenerations[PT_MAX_FAKE_TOUCHES] = {0};
static pt_pending_touch_op_t s_pendingOps[PT_MAX_PENDING_OPS];
static void *s_pendingWindowRefs[PT_MAX_PENDING_OPS] = {NULL};
static void *s_pendingViewRefs[PT_MAX_PENDING_OPS] = {NULL};
static uint32_t s_pendingCount = 0U;
static BOOL s_runloopSignaled = NO;
static uint64_t s_pendingForcedEndMask = 0ULL;
static uint64_t s_pendingForcedEndGen[PT_MAX_FAKE_TOUCHES] = {0};

static void pt_release_ui_refs_on_main(void * const *refs, size_t count) {
    if (count == 0U) {
        return;
    }
    if ([NSThread isMainThread]) {
        for (size_t i = 0; i < count; i++) {
            if (refs[i] != NULL) {
                id obj = (__bridge_transfer id)refs[i];
                (void)obj;
            }
        }
        return;
    }
    CFMutableArrayRef box = CFArrayCreateMutable(NULL, (CFIndex)count, NULL);
    for (size_t i = 0; i < count; i++) {
        if (refs[i] != NULL) {
            if (box != NULL) {
                CFArrayAppendValue(box, refs[i]);
            } else {
                // Best-effort fallback if CFArray allocation fails.
                id obj = (__bridge_transfer id)refs[i];
                (void)obj;
            }
        }
    }
    if (box != NULL) {
        if (CFArrayGetCount(box) == 0) {
            CFRelease(box);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            CFIndex n = CFArrayGetCount(box);
            for (CFIndex i = 0; i < n; i++) {
                id obj = (__bridge_transfer id)CFArrayGetValueAtIndex(box, i);
                (void)obj;
            }
            CFRelease(box);
        });
    }
}

static void pt_collect_release_ref(void *ref, void **releaseRefs, uint32_t *releaseCount, uint32_t releaseCap) {
    if (ref == NULL || releaseRefs == NULL || releaseCount == NULL) {
        return;
    }
    if (*releaseCount < releaseCap) {
        releaseRefs[(*releaseCount)++] = ref;
    }
}

static void pt_remove_pending_op_at_locked(uint32_t idx,
                                            void **releaseRefs,
                                            uint32_t *releaseCount,
                                            uint32_t releaseCap) {
    if (idx >= s_pendingCount) {
        return;
    }
    pt_collect_release_ref(s_pendingWindowRefs[idx], releaseRefs, releaseCount, releaseCap);
    pt_collect_release_ref(s_pendingViewRefs[idx], releaseRefs, releaseCount, releaseCap);
    uint32_t last = s_pendingCount - 1U;
    if (idx < last) {
        memmove(&s_pendingOps[idx], &s_pendingOps[idx + 1U], (size_t)(last - idx) * sizeof(pt_pending_touch_op_t));
        memmove(&s_pendingWindowRefs[idx], &s_pendingWindowRefs[idx + 1U], (size_t)(last - idx) * sizeof(void *));
        memmove(&s_pendingViewRefs[idx], &s_pendingViewRefs[idx + 1U], (size_t)(last - idx) * sizeof(void *));
    }
    s_pendingWindowRefs[last] = NULL;
    s_pendingViewRefs[last] = NULL;
    s_pendingCount = last;
}

// Accessed strictly on the main thread inside eventSendCallback.
static UITouch *s_mainTouches[PT_MAX_FAKE_TOUCHES] = {nil};
static uint64_t s_mainGenerations[PT_MAX_FAKE_TOUCHES] = {0};
static CGPoint s_mainLastPoint[PT_MAX_FAKE_TOUCHES];
static CGPoint s_slotBeganPoint[PT_MAX_FAKE_TOUCHES];
static BOOL s_slotDraggedBeyondTap[PT_MAX_FAKE_TOUCHES] = {NO};
static uint64_t s_mainUnflushedMask = 0ULL;

static __weak UIWindow *s_lastTapWindow = nil;
static CGPoint s_lastTapPoint;
static uint64_t s_lastTapMachTime = 0ULL;
static NSUInteger s_lastTapCount = 0U;

static CFRunLoopSourceRef s_source = NULL;
static CFRunLoopRef s_mainLoop = NULL;

static mach_timebase_info_data_t pt_cached_timebase(void) {
    static mach_timebase_info_data_t s_tb;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&s_tb);
        if (s_tb.denom == 0U) {
            s_tb.numer = 1U;
            s_tb.denom = 1U;
        }
    });
    return s_tb;
}

static NSTimeInterval pt_mach_time_to_uptime_seconds(uint64_t machTime) {
    mach_timebase_info_data_t tb = pt_cached_timebase();
    return ((double)machTime * (double)tb.numer / (double)tb.denom) * 1e-9;
}

static void pt_set_uievent_hid_and_ts(UIEvent *event, IOHIDEventRef handEvent, NSTimeInterval ts) {
    static dispatch_once_t onceToken;
    static SEL s_hidSel = NULL;
    static SEL s_tsSel = NULL;
    dispatch_once(&onceToken, ^{
        Class cls = [UIEvent class];
        if ([cls instancesRespondToSelector:@selector(_setHIDEvent:)] ||
            class_respondsToSelector(cls, @selector(_setHIDEvent:))) {
            s_hidSel = @selector(_setHIDEvent:);
        } else if (class_respondsToSelector(cls, sel_registerName("_setHidEvent:"))) {
            s_hidSel = sel_registerName("_setHidEvent:");
        }
        if ([cls instancesRespondToSelector:@selector(_setTimestamp:)] ||
            class_respondsToSelector(cls, @selector(_setTimestamp:))) {
            s_tsSel = @selector(_setTimestamp:);
        }
    });
    if (handEvent != NULL && s_hidSel != NULL && [event respondsToSelector:s_hidSel]) {
        ((void (*)(id, SEL, void *))objc_msgSend)(event, s_hidSel, handEvent);
    }
    if (s_tsSel != NULL && [event respondsToSelector:s_tsSel]) {
        ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(event, s_tsSel, ts);
    }
}

static void pt_release_abandoned_slot(uint32_t slot, uint64_t generation) {
    if (slot >= PT_MAX_FAKE_TOUCHES) {
        return;
    }
    os_unfair_lock_lock(&s_touchLock);
    if (s_slotGenerations[slot] == generation) {
        s_mainBusyMask &= ~(1ULL << slot);
        s_producerActiveMask &= ~(1ULL << slot);
    }
    os_unfair_lock_unlock(&s_touchLock);
}

static void pt_flush_main_touches(void) {
    // Transition active touches that were NOT modified in this batch to Stationary
    // without bumping their timestamps or creating throwaway HID events.
    for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
        UITouch *t = s_mainTouches[i];
        if (t == nil || (s_mainUnflushedMask & (1ULL << i)) != 0ULL) {
            continue;
        }
        UITouchPhase p = t.phase;
        if (p == UITouchPhaseBegan || p == UITouchPhaseMoved) {
            [t setPhase:UITouchPhaseStationary];
        }
    }

    uint64_t nowMach = mach_absolute_time();
    NSTimeInterval eventTs = pt_mach_time_to_uptime_seconds(nowMach);

    UITouch * __strong activeTouches[PT_MAX_FAKE_TOUCHES];
    uint32_t activeSlots[PT_MAX_FAKE_TOUCHES];
    uint32_t activeCount = 0U;
    for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
        UITouch *t = s_mainTouches[i];
        if (t != nil) {
            if ((s_mainUnflushedMask & (1ULL << i)) != 0ULL) {
                [t setTimestamp:eventTs];
            }
            activeTouches[activeCount] = t;
            activeSlots[activeCount] = i;
            activeCount++;
        }
    }

    UIApplication *app = [UIApplication sharedApplication];
    UIEvent *event = [app _touchesEvent];
    if (event != nil && activeCount > 0U) {
        IOHIDEventRef handEvent = kif_IOHIDEventWithTouchesAndSlots(activeTouches, activeSlots, activeCount, nowMach);
        [event _clearTouches];
        pt_set_uievent_hid_and_ts(event, handEvent, eventTs);
        for (uint32_t k = 0U; k < activeCount; k++) {
            if (handEvent != NULL) {
                [activeTouches[k] _setHidEvent:handEvent];
            }
            [event _addTouch:activeTouches[k] forDelayedDelivery:NO];
        }
        [app sendEvent:event];
        if (handEvent != NULL) {
            CFRelease(handEvent);
        }
    }
    for (uint32_t k = 0U; k < activeCount; k++) {
        activeTouches[k] = nil;
    }

    uint64_t finishedSlots[PT_MAX_FAKE_TOUCHES];
    uint64_t finishedMask = 0;
    for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
        UITouch *t = s_mainTouches[i];
        if (t == nil) {
            continue;
        }
        UITouchPhase p = t.phase;
        if (p == UITouchPhaseEnded || p == UITouchPhaseCancelled) {
            if (p == UITouchPhaseEnded && !s_slotDraggedBeyondTap[i]) {
                s_lastTapWindow = t.window;
                s_lastTapPoint = s_mainLastPoint[i];
                s_lastTapMachTime = nowMach;
                s_lastTapCount = t.tapCount;
            }
            finishedSlots[i] = s_mainGenerations[i];
            finishedMask |= (1ULL << i);
            s_mainTouches[i] = nil;
            s_mainGenerations[i] = 0;
            s_mainLastPoint[i] = CGPointZero;
            s_slotBeganPoint[i] = CGPointZero;
            s_slotDraggedBeyondTap[i] = NO;
        }
    }
    s_mainUnflushedMask = 0ULL;

    if (finishedMask != 0) {
        os_unfair_lock_lock(&s_touchLock);
        for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
            if ((finishedMask & (1ULL << i)) != 0 &&
                s_slotGenerations[i] == finishedSlots[i] &&
                (s_producerActiveMask & (1ULL << i)) == 0) {
                s_mainBusyMask &= ~(1ULL << i);
            }
        }
        os_unfair_lock_unlock(&s_touchLock);
    }
}

static void eventSendCallback(void *info) {
    (void)info;
    pt_pending_touch_op_t ops[PT_MAX_PENDING_OPS];
    void *opWindowRefs[PT_MAX_PENDING_OPS] = {NULL};
    void *opViewRefs[PT_MAX_PENDING_OPS] = {NULL};
    uint32_t count = 0U;

    uint64_t forcedEndMask = 0ULL;
    uint64_t forcedEndGens[PT_MAX_FAKE_TOUCHES] = {0};

    os_unfair_lock_lock(&s_touchLock);
    s_runloopSignaled = NO;
    forcedEndMask = s_pendingForcedEndMask;
    if (forcedEndMask != 0ULL) {
        memcpy(forcedEndGens, s_pendingForcedEndGen, sizeof(forcedEndGens));
        s_pendingForcedEndMask = 0ULL;
    }
    count = s_pendingCount;
    if (count > 0U) {
        memcpy(ops, s_pendingOps, count * sizeof(pt_pending_touch_op_t));
        memcpy(opWindowRefs, s_pendingWindowRefs, count * sizeof(void *));
        memcpy(opViewRefs, s_pendingViewRefs, count * sizeof(void *));
        memset(s_pendingWindowRefs, 0, count * sizeof(void *));
        memset(s_pendingViewRefs, 0, count * sizeof(void *));
        s_pendingCount = 0U;
    }
    os_unfair_lock_unlock(&s_touchLock);

    if (count == 0U && forcedEndMask == 0ULL) {
        return;
    }

    BOOL dirty = NO;
    uint64_t maxProcessedEnqueueNs = 0ULL;
    uint32_t processedCount = 0U;
    for (uint32_t i = 0; i < count; i++) {
        pt_pending_touch_op_t op = ops[i];
        UIWindow *opWindow = (__bridge_transfer UIWindow *)opWindowRefs[i];
        UIView *opView = (__bridge_transfer UIView *)opViewRefs[i];
        opWindowRefs[i] = NULL;
        opViewRefs[i] = NULL;
        uint32_t slot = op.slotId;
        if (slot >= PT_MAX_FAKE_TOUCHES) {
            continue;
        }
        if (op.phase == UITouchPhaseBegan) {
            if (s_mainTouches[slot] != nil) {
                UITouch *prev = s_mainTouches[slot];
                if (prev.phase != UITouchPhaseEnded && prev.phase != UITouchPhaseCancelled) {
                    [prev setPhase:UITouchPhaseCancelled];
                    s_mainUnflushedMask |= (1ULL << slot);
                }
                pt_flush_main_touches();
                dirty = NO;
            }
            UIWindow *targetWindow = opWindow ?: [[PlayScreen shared] activeTouchWindowAtPoint:op.point];
            if (targetWindow == nil) {
                pt_release_abandoned_slot(slot, op.generation);
                continue;
            }
            CGPoint pointInWindow = [targetWindow convertPoint:op.point fromWindow:nil];
            UIView *targetView = opView ?: [targetWindow hitTest:pointInWindow withEvent:nil];
            BOOL isFirstForView = YES;
            if (targetView != nil) {
                for (uint32_t j = 0U; j < PT_MAX_FAKE_TOUCHES; j++) {
                    UITouch *active = s_mainTouches[j];
                    if (active != nil && active.view == targetView) {
                        isFirstForView = NO;
                        break;
                    }
                }
            }
            NSUInteger tapCount = 1U;
            if (s_lastTapWindow == targetWindow && s_lastTapMachTime > 0ULL) {
                uint64_t nowMach = mach_absolute_time();
                NSTimeInterval dt = pt_mach_time_to_uptime_seconds(nowMach - s_lastTapMachTime);
                if (dt >= 0.0 && dt <= 0.30 &&
                    hypot(op.point.x - s_lastTapPoint.x, op.point.y - s_lastTapPoint.y) <= 45.0) {
                    tapCount = (s_lastTapCount < 10U) ? (s_lastTapCount + 1U) : 10U;
                }
            }
            UITouch *touch = [[UITouch alloc] pm_kif_initAtPoint:pointInWindow
                                                        inWindow:targetWindow
                                                          onView:targetView
                                                     fingerIndex:slot
                                             isFirstTouchForView:isFirstForView
                                                        tapCount:tapCount];
            if (touch != nil) {
                s_mainTouches[slot] = touch;
                s_mainGenerations[slot] = op.generation;
                s_mainLastPoint[slot] = op.point;
                s_slotBeganPoint[slot] = pointInWindow;
                s_slotDraggedBeyondTap[slot] = NO;
                s_mainUnflushedMask |= (1ULL << slot);
                if (op.enqueueContinuousNs > maxProcessedEnqueueNs) {
                    maxProcessedEnqueueNs = op.enqueueContinuousNs;
                }
                processedCount++;
                dirty = YES;
            } else {
                pt_release_abandoned_slot(slot, op.generation);
            }
            continue;
        }

        UITouch *touch = (s_mainGenerations[slot] == op.generation) ? s_mainTouches[slot] : nil;
        if (touch == nil) {
            continue;
        }

        // Apply coordinate dead-zone filtering on consecutive moves so micro-jitter
        // does not flood UIKit without dropping terminal events.
        if (op.phase == UITouchPhaseMoved) {
            CGFloat dx = op.point.x - s_mainLastPoint[slot].x;
            CGFloat dy = op.point.y - s_mainLastPoint[slot].y;
            if (isfinite(dx) && isfinite(dy) && (dx * dx + dy * dy) <= PT_MOVE_DEADZONE_SQ) {
                continue;
            }
        }

        // Preserve strict phase progression by flushing unflushed state for this slot
        // before overwriting location or phase on the same touch.
        if ((s_mainUnflushedMask & (1ULL << slot)) != 0ULL) {
            pt_flush_main_touches();
            dirty = NO;
            touch = (s_mainGenerations[slot] == op.generation) ? s_mainTouches[slot] : nil;
            if (touch == nil) {
                continue;
            }
        }

        UIWindow *touchWindow = touch.window;
        CGPoint pointInWindow = touchWindow != nil
            ? [touchWindow convertPoint:op.point fromWindow:nil]
            : op.point;
        [touch pm_kif_setLocationInWindow:pointInWindow];
        [touch setPhase:op.phase];
        if (op.phase == UITouchPhaseMoved) {
            [touch pm_kif_applyFakeRadiusForFingerIndex:slot isMoved:YES];
            double dist = hypot(pointInWindow.x - s_slotBeganPoint[slot].x,
                                pointInWindow.y - s_slotBeganPoint[slot].y);
            if (dist > 10.0) {
                [touch setIsTap:NO];
            }
            if (dist > 45.0) {
                s_slotDraggedBeyondTap[slot] = YES;
            }
        }
        s_mainUnflushedMask |= (1ULL << slot);
        s_mainLastPoint[slot] = op.point;
        if (op.enqueueContinuousNs > maxProcessedEnqueueNs) {
            maxProcessedEnqueueNs = op.enqueueContinuousNs;
        }
        processedCount++;
        dirty = YES;

        if (op.phase == UITouchPhaseEnded || op.phase == UITouchPhaseCancelled) {
            pt_flush_main_touches();
            dirty = NO;
        }
    }

    if (forcedEndMask != 0ULL) {
        for (uint32_t slot = 0; slot < PT_MAX_FAKE_TOUCHES; slot++) {
            if ((forcedEndMask & (1ULL << slot)) == 0ULL) {
                continue;
            }
            UITouch *t = s_mainTouches[slot];
            if (t != nil && s_mainGenerations[slot] == forcedEndGens[slot]) {
                if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) {
                    [t setPhase:UITouchPhaseCancelled];
                    s_mainUnflushedMask |= (1ULL << slot);
                }
                dirty = YES;
            }
        }
    }
    if (dirty) {
        pt_flush_main_touches();
    }
    if (processedCount > 0U && maxProcessedEnqueueNs > 0ULL) {
        uint64_t flushNowNs = pt_telemetry_continuous_ns_now();
        for (uint32_t i = 0; i < count; i++) {
            uint64_t eqNs = ops[i].enqueueContinuousNs;
            if (eqNs > 0ULL && flushNowNs >= eqNs) {
                uint64_t dtUs = (flushNowNs - eqNs) / 1000ULL;
                if (dtUs < 10000000ULL) {
                    pt_telemetry_record_input_latency_us((uint32_t)dtUs);
                }
            }
        }
    }
}

@implementation PTFakeMetaTouch

+ (void)load {
    memset(s_mainLastPoint, 0, sizeof(s_mainLastPoint));
    CFRunLoopSourceContext context;
    memset(&context, 0, sizeof(CFRunLoopSourceContext));
    context.perform = eventSendCallback;
    s_source = CFRunLoopSourceCreate(NULL, -2, &context);
    s_mainLoop = CFRunLoopGetMain();
    if (s_mainLoop != NULL && s_source != NULL) {
        CFRetain(s_mainLoop);
        CFRunLoopAddSource(s_mainLoop, s_source, kCFRunLoopCommonModes);
    }
}

+ (NSInteger)fakeTouchId:(NSInteger)pointId
                 AtPoint:(CGPoint)point
          withTouchPhase:(UITouchPhase)phase
                inWindow:(UIWindow * _Nullable)window
                  onView:(UIView * _Nullable)view {
    if (s_source == NULL || s_mainLoop == NULL) {
        return -1;
    }

    if (phase == UITouchPhaseBegan) {
        uint32_t chosenSlot = PT_MAX_FAKE_TOUCHES;
        os_unfair_lock_lock(&s_touchLock);
        uint64_t combinedBusy = s_producerActiveMask | s_mainBusyMask;
        for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
            if ((combinedBusy & (1ULL << i)) == 0) {
                chosenSlot = i;
                break;
            }
        }
        if (chosenSlot == PT_MAX_FAKE_TOUCHES) {
            for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
                if ((s_producerActiveMask & (1ULL << i)) == 0) {
                    chosenSlot = i;
                    break;
                }
            }
        }
        if (chosenSlot == PT_MAX_FAKE_TOUCHES) {
            os_unfair_lock_unlock(&s_touchLock);
            return -1;
        }

        s_producerActiveMask |= (1ULL << chosenSlot);
        s_mainBusyMask |= (1ULL << chosenSlot);
        uint64_t gen = ++s_slotGenerations[chosenSlot];

        void *winRef = window != nil ? (__bridge_retained void *)window : NULL;
        void *viewRef = view != nil ? (__bridge_retained void *)view : NULL;
        void *releaseRefs[PT_MAX_PENDING_OPS * 2U];
        uint32_t releaseCount = 0U;
        if (s_pendingCount >= PT_MAX_PENDING_OPS) {
            BOOL freedSlot = NO;
            for (uint32_t k = 0; k < s_pendingCount; k++) {
                if (s_pendingOps[k].phase == UITouchPhaseMoved) {
                    pt_remove_pending_op_at_locked(k, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U);
                    freedSlot = YES;
                    break;
                }
            }
            if (!freedSlot) {
                s_producerActiveMask &= ~(1ULL << chosenSlot);
                s_mainBusyMask &= ~(1ULL << chosenSlot);
                os_unfair_lock_unlock(&s_touchLock);
                pt_collect_release_ref(winRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U);
                pt_collect_release_ref(viewRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U);
                pt_release_ui_refs_on_main(releaseRefs, releaseCount);
                return -1;
            }
        }
        uint32_t dstIdx = s_pendingCount++;
        s_pendingOps[dstIdx] = (pt_pending_touch_op_t){
            .slotId = chosenSlot,
            .generation = gen,
            .phase = UITouchPhaseBegan,
            .point = point,
            .enqueueContinuousNs = pt_telemetry_continuous_ns_now(),
        };
        s_pendingWindowRefs[dstIdx] = winRef;
        s_pendingViewRefs[dstIdx] = viewRef;
        BOOL shouldWake = !s_runloopSignaled;
        s_runloopSignaled = YES;
        os_unfair_lock_unlock(&s_touchLock);
        pt_release_ui_refs_on_main(releaseRefs, releaseCount);

        if (shouldWake) {
            CFRunLoopSourceSignal(s_source);
            CFRunLoopWakeUp(s_mainLoop);
        }
        return (NSInteger)chosenSlot;
    }

    if (pointId < 0 || pointId >= (NSInteger)PT_MAX_FAKE_TOUCHES) {
        return -1;
    }
    uint32_t slot = (uint32_t)pointId;

    void *winRef = window != nil ? (__bridge_retained void *)window : NULL;
    void *viewRef = view != nil ? (__bridge_retained void *)view : NULL;
    void *releaseRefs[PT_MAX_PENDING_OPS * 2U + 2U];
    uint32_t releaseCount = 0U;

    os_unfair_lock_lock(&s_touchLock);
    if ((s_producerActiveMask & (1ULL << slot)) == 0) {
        os_unfair_lock_unlock(&s_touchLock);
        pt_collect_release_ref(winRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
        pt_collect_release_ref(viewRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
        pt_release_ui_refs_on_main(releaseRefs, releaseCount);
        return -1;
    }
    uint64_t gen = s_slotGenerations[slot];

    BOOL coalesced = NO;
    if (phase == UITouchPhaseMoved && s_pendingCount > 0U) {
        uint32_t slotMoveCount = 0U;
        uint32_t lastMoveIdx = UINT32_MAX;
        for (uint32_t idx = s_pendingCount; idx > 0U; idx--) {
            uint32_t i = idx - 1U;
            if (s_pendingOps[i].slotId == slot && s_pendingOps[i].generation == gen) {
                if (s_pendingOps[i].phase == UITouchPhaseMoved) {
                    slotMoveCount++;
                    if (lastMoveIdx == UINT32_MAX) {
                        lastMoveIdx = i;
                    }
                } else {
                    break;
                }
            }
        }
        if (lastMoveIdx != UINT32_MAX &&
            (s_pendingCount >= (PT_MAX_PENDING_OPS / 2U) || slotMoveCount >= 4U)) {
            s_pendingOps[lastMoveIdx].point = point;
            s_pendingOps[lastMoveIdx].enqueueContinuousNs = pt_telemetry_continuous_ns_now();
            if (winRef != NULL) {
                pt_collect_release_ref(s_pendingWindowRefs[lastMoveIdx], releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
                s_pendingWindowRefs[lastMoveIdx] = winRef;
                winRef = NULL;
            }
            if (viewRef != NULL) {
                pt_collect_release_ref(s_pendingViewRefs[lastMoveIdx], releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
                s_pendingViewRefs[lastMoveIdx] = viewRef;
                viewRef = NULL;
            }
            coalesced = YES;
        }
    }

    BOOL isTerminal = (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled);
    if (!coalesced) {
        if (s_pendingCount < PT_MAX_PENDING_OPS) {
            uint32_t dstIdx = s_pendingCount++;
            s_pendingOps[dstIdx] = (pt_pending_touch_op_t){
                .slotId = slot,
                .generation = gen,
                .phase = phase,
                .point = point,
                .enqueueContinuousNs = pt_telemetry_continuous_ns_now(),
            };
            s_pendingWindowRefs[dstIdx] = winRef;
            s_pendingViewRefs[dstIdx] = viewRef;
            winRef = NULL;
            viewRef = NULL;
        } else if (isTerminal) {
            BOOL freedSlot = NO;
            for (uint32_t k = 0; k < s_pendingCount; k++) {
                if (s_pendingOps[k].phase == UITouchPhaseMoved) {
                    pt_remove_pending_op_at_locked(k, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
                    freedSlot = YES;
                    break;
                }
            }
            if (freedSlot) {
                uint32_t dstIdx = s_pendingCount++;
                s_pendingOps[dstIdx] = (pt_pending_touch_op_t){
                    .slotId = slot,
                    .generation = gen,
                    .phase = phase,
                    .point = point,
                    .enqueueContinuousNs = pt_telemetry_continuous_ns_now(),
                };
                s_pendingWindowRefs[dstIdx] = winRef;
                s_pendingViewRefs[dstIdx] = viewRef;
                winRef = NULL;
                viewRef = NULL;
            } else {
                // Cancel an un-flushed Began in-place instead of clobbering another slot.
                BOOL cancelledQueuedBegan = NO;
                for (uint32_t k = s_pendingCount; k > 0U; k--) {
                    uint32_t idx = k - 1U;
                    if (s_pendingOps[idx].slotId == slot && s_pendingOps[idx].generation == gen) {
                        if (s_pendingOps[idx].phase == UITouchPhaseBegan) {
                            cancelledQueuedBegan = YES;
                        }
                        pt_remove_pending_op_at_locked(idx, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
                    }
                }
                if (cancelledQueuedBegan) {
                    if (s_slotGenerations[slot] == gen) {
                        s_mainBusyMask &= ~(1ULL << slot);
                    }
                } else {
                    s_pendingForcedEndGen[slot] = gen;
                    s_pendingForcedEndMask |= (1ULL << slot);
                }
            }
        }
    }
    pt_collect_release_ref(winRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);
    pt_collect_release_ref(viewRef, releaseRefs, &releaseCount, PT_MAX_PENDING_OPS * 2U + 2U);

    if (isTerminal) {
        s_producerActiveMask &= ~(1ULL << slot);
    }
    BOOL shouldWake = !s_runloopSignaled;
    s_runloopSignaled = YES;
    os_unfair_lock_unlock(&s_touchLock);
    pt_release_ui_refs_on_main(releaseRefs, releaseCount);

    if (shouldWake) {
        CFRunLoopSourceSignal(s_source);
        CFRunLoopWakeUp(s_mainLoop);
    }
    return isTerminal ? -1 : pointId;
}

+ (void)registerSwizzledIMP:(uintptr_t)hookIMP originalIMP:(uintptr_t)origIMP {
    pt_register_swizzled_imp((const void *)hookIMP, (const void *)origIMP);
}

@end
