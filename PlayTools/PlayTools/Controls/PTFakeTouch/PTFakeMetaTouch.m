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
static UIWindow *s_pendingWindows[PT_MAX_PENDING_OPS] = {nil};
static UIView *s_pendingViews[PT_MAX_PENDING_OPS] = {nil};
static uint32_t s_pendingCount = 0U;
static BOOL s_runloopSignaled = NO;
static uint64_t s_pendingForcedEndMask = 0ULL;
static uint64_t s_pendingForcedEndGen[PT_MAX_FAKE_TOUCHES] = {0};

static void pt_remove_pending_op_at_locked(uint32_t idx) {
    if (idx >= s_pendingCount) {
        return;
    }
    uint32_t last = s_pendingCount - 1U;
    if (idx < last) {
        memmove(&s_pendingOps[idx], &s_pendingOps[idx + 1U], (size_t)(last - idx) * sizeof(pt_pending_touch_op_t));
        for (uint32_t j = idx; j < last; j++) {
            s_pendingWindows[j] = s_pendingWindows[j + 1U];
            s_pendingViews[j] = s_pendingViews[j + 1U];
        }
    }
    s_pendingWindows[last] = nil;
    s_pendingViews[last] = nil;
    s_pendingCount = last;
}

// Accessed strictly on the main thread inside eventSendCallback.
static UITouch *s_mainTouches[PT_MAX_FAKE_TOUCHES] = {nil};
static uint64_t s_mainGenerations[PT_MAX_FAKE_TOUCHES] = {0};
static CGPoint s_mainLastPoint[PT_MAX_FAKE_TOUCHES];

static CFRunLoopSourceRef s_source = NULL;
static CFRunLoopRef s_mainLoop = NULL;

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
    UIApplication *app = [UIApplication sharedApplication];
    UIEvent *event = [app _touchesEvent];
    if (event != nil) {
        [event _clearTouches];

        BOOL hasAny = NO;
        for (uint32_t i = 0; i < PT_MAX_FAKE_TOUCHES; i++) {
            UITouch *t = s_mainTouches[i];
            if (t != nil) {
                [event _addTouch:t forDelayedDelivery:NO];
                hasAny = YES;
            }
        }
        if (hasAny) {
            [app sendEvent:event];
        }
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
            finishedSlots[i] = s_mainGenerations[i];
            finishedMask |= (1ULL << i);
            s_mainTouches[i] = nil;
            s_mainGenerations[i] = 0;
            s_mainLastPoint[i] = CGPointZero;
        } else if (p == UITouchPhaseBegan || p == UITouchPhaseMoved) {
            // Transition non-ended touches to Stationary after flush so idle fingers
            // do not repeatedly emit Began or Moved on subsequent events.
            [t pm_kif_setPhaseAndUpdateTimestamp:UITouchPhaseStationary fingerIndex:i];
        }
    }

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
    UIWindow *opWindows[PT_MAX_PENDING_OPS];
    UIView *opViews[PT_MAX_PENDING_OPS];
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
        for (uint32_t i = 0; i < count; i++) {
            opWindows[i] = s_pendingWindows[i];
            opViews[i] = s_pendingViews[i];
            s_pendingWindows[i] = nil;
            s_pendingViews[i] = nil;
        }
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
        UIWindow *opWindow = opWindows[i];
        UIView *opView = opViews[i];
        opWindows[i] = nil;
        opViews[i] = nil;
        uint32_t slot = op.slotId;
        if (slot >= PT_MAX_FAKE_TOUCHES) {
            continue;
        }
        if (op.phase == UITouchPhaseBegan) {
            if (s_mainTouches[slot] != nil) {
                UITouch *prev = s_mainTouches[slot];
                if (prev.phase != UITouchPhaseEnded && prev.phase != UITouchPhaseCancelled) {
                    [prev pm_kif_setPhaseAndUpdateTimestamp:UITouchPhaseCancelled fingerIndex:slot];
                }
                pt_flush_main_touches();
                dirty = NO;
            }
            UIWindow *targetWindow = opWindow ?: [[PlayScreen shared] activeTouchWindowAtPoint:op.point];
            if (targetWindow == nil) {
                pt_release_abandoned_slot(slot, op.generation);
                continue;
            }
            CGPoint pointInWindow = CGPointMake(op.point.x - targetWindow.frame.origin.x,
                                                op.point.y - targetWindow.frame.origin.y);
            UIView *targetView = opView ?: [targetWindow hitTest:pointInWindow withEvent:nil];
            UITouch *touch = [[UITouch alloc] pm_kif_initAtPoint:pointInWindow
                                                        inWindow:targetWindow
                                                          onView:targetView
                                                     fingerIndex:slot];
            if (touch != nil) {
                s_mainTouches[slot] = touch;
                s_mainGenerations[slot] = op.generation;
                s_mainLastPoint[slot] = op.point;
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

        // Preserve strict Began -> Moved/Ended ordering even when a fast tap completes
        // between two main-runloop passes.
        if (touch.phase == UITouchPhaseBegan) {
            pt_flush_main_touches();
            dirty = NO;
            touch = (s_mainGenerations[slot] == op.generation) ? s_mainTouches[slot] : nil;
            if (touch == nil) {
                continue;
            }
        }

        UIWindow *touchWindow = touch.window;
        CGPoint pointInWindow = touchWindow != nil
            ? CGPointMake(op.point.x - touchWindow.frame.origin.x,
                          op.point.y - touchWindow.frame.origin.y)
            : op.point;
        [touch pm_kif_setLocationInWindow:pointInWindow];
        [touch pm_kif_setPhaseAndUpdateTimestamp:op.phase fingerIndex:slot];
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
                    [t pm_kif_setPhaseAndUpdateTimestamp:UITouchPhaseCancelled fingerIndex:slot];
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

        if (s_pendingCount >= PT_MAX_PENDING_OPS) {
            BOOL freedSlot = NO;
            for (uint32_t k = 0; k < s_pendingCount; k++) {
                if (s_pendingOps[k].phase == UITouchPhaseMoved) {
                    pt_remove_pending_op_at_locked(k);
                    freedSlot = YES;
                    break;
                }
            }
            if (!freedSlot) {
                s_producerActiveMask &= ~(1ULL << chosenSlot);
                s_mainBusyMask &= ~(1ULL << chosenSlot);
                os_unfair_lock_unlock(&s_touchLock);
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
        s_pendingWindows[dstIdx] = window;
        s_pendingViews[dstIdx] = view;
        BOOL shouldWake = !s_runloopSignaled;
        s_runloopSignaled = YES;
        os_unfair_lock_unlock(&s_touchLock);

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

    os_unfair_lock_lock(&s_touchLock);
    if ((s_producerActiveMask & (1ULL << slot)) == 0) {
        os_unfair_lock_unlock(&s_touchLock);
        return -1;
    }
    uint64_t gen = s_slotGenerations[slot];

    BOOL coalesced = NO;
    if (phase == UITouchPhaseMoved && s_pendingCount > 0U) {
        for (uint32_t idx = s_pendingCount; idx > 0U; idx--) {
            uint32_t i = idx - 1U;
            if (s_pendingOps[i].slotId == slot && s_pendingOps[i].generation == gen) {
                if (s_pendingOps[i].phase == UITouchPhaseMoved) {
                    s_pendingOps[i].point = point;
                    s_pendingOps[i].enqueueContinuousNs = pt_telemetry_continuous_ns_now();
                    if (window != nil) {
                        s_pendingWindows[i] = window;
                    }
                    if (view != nil) {
                        s_pendingViews[i] = view;
                    }
                    coalesced = YES;
                }
                break;
            }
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
            s_pendingWindows[dstIdx] = window;
            s_pendingViews[dstIdx] = view;
        } else if (isTerminal) {
            BOOL freedSlot = NO;
            for (uint32_t k = 0; k < s_pendingCount; k++) {
                if (s_pendingOps[k].phase == UITouchPhaseMoved) {
                    pt_remove_pending_op_at_locked(k);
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
                s_pendingWindows[dstIdx] = window;
                s_pendingViews[dstIdx] = view;
            } else {
                // Cancel an un-flushed Began in-place instead of clobbering another slot.
                BOOL cancelledQueuedBegan = NO;
                for (uint32_t k = s_pendingCount; k > 0U; k--) {
                    uint32_t idx = k - 1U;
                    if (s_pendingOps[idx].slotId == slot && s_pendingOps[idx].generation == gen) {
                        if (s_pendingOps[idx].phase == UITouchPhaseBegan) {
                            cancelledQueuedBegan = YES;
                        }
                        pt_remove_pending_op_at_locked(idx);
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

    if (isTerminal) {
        s_producerActiveMask &= ~(1ULL << slot);
    }
    BOOL shouldWake = !s_runloopSignaled;
    s_runloopSignaled = YES;
    os_unfair_lock_unlock(&s_touchLock);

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
