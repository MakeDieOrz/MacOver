//
//  UITouch-KIFAdditions.m
//  KIF
//
//  Created by Eric Firestone on 5/20/11.
//  Licensed to Square, Inc. under one or more contributor license agreements.
//  See the LICENSE file distributed with this work for the terms under
//  which Square, Inc. licenses this file to you.

#import "UITouch-KIFAdditions.h"
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "PTFakeMetaTouch.h"

static void (*s_kif_setMajorRadiusIMP)(id, SEL, CGFloat) = NULL;
static SEL s_kif_setMajorRadiusSel = NULL;
static void (*s_kif_setMajorToleranceIMP)(id, SEL, CGFloat) = NULL;
static SEL s_kif_setMajorToleranceSel = NULL;
static void (*s_kif_setTypeIMP)(id, SEL, NSInteger) = NULL;
static SEL s_kif_setTypeSel = NULL;
static void (*s_kif_setPathIndexIMP)(id, SEL, uint8_t) = NULL;
static SEL s_kif_setPathIndexSel = NULL;
static void (*s_kif_setPathIdentityIMP)(id, SEL, uint8_t) = NULL;
static SEL s_kif_setPathIdentitySel = NULL;

static void kif_init_cached_touch_setters(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UITouch class];
        SEL privMajorSel = sel_registerName("_setMajorRadius:");
        SEL pubMajorSel = sel_registerName("setMajorRadius:");
        if (class_respondsToSelector(cls, privMajorSel)) {
            s_kif_setMajorRadiusSel = privMajorSel;
            s_kif_setMajorRadiusIMP = (void (*)(id, SEL, CGFloat))class_getMethodImplementation(cls, privMajorSel);
        } else if (class_respondsToSelector(cls, pubMajorSel)) {
            s_kif_setMajorRadiusSel = pubMajorSel;
            s_kif_setMajorRadiusIMP = (void (*)(id, SEL, CGFloat))class_getMethodImplementation(cls, pubMajorSel);
        }
        SEL tolSel = sel_registerName("_setMajorRadiusTolerance:");
        if (class_respondsToSelector(cls, tolSel)) {
            s_kif_setMajorToleranceSel = tolSel;
            s_kif_setMajorToleranceIMP = (void (*)(id, SEL, CGFloat))class_getMethodImplementation(cls, tolSel);
        }
        SEL typeSel = sel_registerName("_setType:");
        if (class_respondsToSelector(cls, typeSel)) {
            s_kif_setTypeSel = typeSel;
            s_kif_setTypeIMP = (void (*)(id, SEL, NSInteger))class_getMethodImplementation(cls, typeSel);
        }
        SEL pathIdxSel = sel_registerName("_setPathIndex:");
        if (class_respondsToSelector(cls, pathIdxSel)) {
            s_kif_setPathIndexSel = pathIdxSel;
            s_kif_setPathIndexIMP = (void (*)(id, SEL, uint8_t))class_getMethodImplementation(cls, pathIdxSel);
        }
        SEL pathIdSel = sel_registerName("_setPathIdentity:");
        if (class_respondsToSelector(cls, pathIdSel)) {
            s_kif_setPathIdentitySel = pathIdSel;
            s_kif_setPathIdentityIMP = (void (*)(id, SEL, uint8_t))class_getMethodImplementation(cls, pathIdSel);
        }
    });
}

static void kif_applyFakeFingerRadius(UITouch *self, uint32_t fingerIndex, BOOL isMoved) {
    kif_init_cached_touch_setters();
    uint32_t r = arc4random_uniform(1000U);
    CGFloat radius;
    if (isMoved) {
        CGFloat prev = self.majorRadius;
        if (!(prev >= 18.0 && prev <= 30.0)) {
            prev = 23.0 + (CGFloat)(fingerIndex % 3U) * 0.7;
        }
        CGFloat delta = ((CGFloat)r / 999.0 - 0.5) * 0.8; // +/-0.4 pt drift
        radius = prev + delta;
        if (radius < 18.0) radius = 18.0;
        if (radius > 30.0) radius = 30.0;
    } else {
        radius = 20.0 + ((CGFloat)r / 999.0) * 5.6 + (CGFloat)(fingerIndex % 3U) * 0.5;
        if (radius > 27.0) radius = 27.0;
    }
    CGFloat tolerance = 2.5 + ((CGFloat)arc4random_uniform(201U) / 100.0); // 2.5..4.5 pt
    if (s_kif_setMajorRadiusIMP != NULL && s_kif_setMajorRadiusSel != NULL) {
        s_kif_setMajorRadiusIMP(self, s_kif_setMajorRadiusSel, radius);
    }
    if (s_kif_setMajorToleranceIMP != NULL && s_kif_setMajorToleranceSel != NULL) {
        s_kif_setMajorToleranceIMP(self, s_kif_setMajorToleranceSel, tolerance);
    }
}

@implementation UITouch (KIFAdditions)

- (void)pm_kif_applyFakeRadiusForFingerIndex:(uint32_t)fingerIndex isMoved:(BOOL)isMoved {
    kif_applyFakeFingerRadius(self, fingerIndex, isMoved);
}

- (id)pm_kif_initAtPoint:(CGPoint)point inWindow:(UIWindow *)window onView:(UIView*)view
{
    return [self pm_kif_initAtPoint:point
                           inWindow:window
                             onView:view
                        fingerIndex:0
                isFirstTouchForView:YES
                           tapCount:1];
}

- (id)pm_kif_initAtPoint:(CGPoint)point inWindow:(UIWindow *)window onView:(UIView*)view fingerIndex:(uint32_t)fingerIndex
{
    return [self pm_kif_initAtPoint:point
                           inWindow:window
                             onView:view
                        fingerIndex:fingerIndex
                isFirstTouchForView:YES
                           tapCount:1];
}

- (id)pm_kif_initAtPoint:(CGPoint)point
                inWindow:(UIWindow *)window
                  onView:(UIView *)view
             fingerIndex:(uint32_t)fingerIndex
     isFirstTouchForView:(BOOL)isFirstTouchForView
                tapCount:(NSUInteger)tapCount
{
    self = [super init];
    if (self == nil) {
        return nil;
    }

    kif_init_cached_touch_setters();
    [self setWindow:window]; // Wipes out some values. Needs to be first.
    [self _setLocationInWindow:point resetPrevious:YES];

    UIView *hitTestView = view;
    [self setView:hitTestView];
    [self setPhase:UITouchPhaseBegan];
    if ([self respondsToSelector:@selector(setTapCount:)]) {
        [self setTapCount:(tapCount > 0 ? tapCount : 1)];
    }
    if ([self respondsToSelector:@selector(setIsTap:)]) {
        [self setIsTap:YES];
    }
    if ([self respondsToSelector:@selector(_setIsTapToClick:)]) {
        [self _setIsTapToClick:NO];
    }
    if ([self respondsToSelector:@selector(_setIsFirstTouchForView:)]) {
        [self _setIsFirstTouchForView:isFirstTouchForView];
    }
    if (s_kif_setTypeIMP != NULL && s_kif_setTypeSel != NULL) {
        s_kif_setTypeIMP(self, s_kif_setTypeSel, 0); // UITouchTypeDirect
    }
    if (s_kif_setPathIndexIMP != NULL && s_kif_setPathIndexSel != NULL) {
        s_kif_setPathIndexIMP(self, s_kif_setPathIndexSel, (uint8_t)((fingerIndex % 250U) + 1U));
    }
    if (s_kif_setPathIdentityIMP != NULL && s_kif_setPathIdentitySel != NULL) {
        s_kif_setPathIdentityIMP(self, s_kif_setPathIdentitySel, (uint8_t)((fingerIndex % 250U) + 2U));
    }
    [self setTimestamp:[[NSProcessInfo processInfo] systemUptime]];
    if ([self respondsToSelector:@selector(setGestureView:)]) {
        [self setGestureView:hitTestView];
    }

    kif_applyFakeFingerRadius(self, fingerIndex, NO);
    return self;
}

- (id)pm_kif_initTouch;
{
    self = [super init];
    if (self == nil) {
        return nil;
    }
    kif_init_cached_touch_setters();
    UIWindow *window = nil;
    for (UIScene *scene in [[UIApplication sharedApplication] connectedScenes]) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *winScene = (UIWindowScene *)scene;
            if (winScene.windows.count > 0) {
                window = [winScene.windows lastObject];
                break;
            }
        }
    }
    CGPoint point = CGPointMake(0, 0);
    [self setWindow:window]; // Wipes out some values.  Needs to be first.
    [self _setLocationInWindow:point resetPrevious:YES];

    UIView *hitTestView = [window hitTest:point withEvent:nil];
    [self setView:hitTestView];
    [self setPhase:UITouchPhaseEnded];
    if ([self respondsToSelector:@selector(_setIsTapToClick:)]) {
        [self _setIsTapToClick:NO];
    }
    if ([self respondsToSelector:@selector(_setIsFirstTouchForView:)]) {
        [self _setIsFirstTouchForView:YES];
    }
    if ([self respondsToSelector:@selector(setIsTap:)]) {
        [self setIsTap:NO];
    }
    [self setTimestamp: [[NSProcessInfo processInfo] systemUptime]];
    if ([self respondsToSelector:@selector(setGestureView:)]) {
        [self setGestureView:hitTestView];
    }

    [self kif_setHidEventWithFingerIndex:0];
    return self;
}

//
// pm_kif_setLocationInWindow:
//
// Setter to allow access to the _locationInWindow member.
//
- (void)pm_kif_setLocationInWindow:(CGPoint)location
{
    [self setTimestamp: [[NSProcessInfo processInfo] systemUptime]];
    [self _setLocationInWindow:location resetPrevious:NO];
}

- (void)pm_kif_setPhaseAndUpdateTimestamp:(UITouchPhase)phase
{
    [self pm_kif_setPhaseAndUpdateTimestamp:phase fingerIndex:0];
}

- (void)pm_kif_setPhaseAndUpdateTimestamp:(UITouchPhase)phase fingerIndex:(uint32_t)fingerIndex
{
    (void)fingerIndex;
    [self setTimestamp: [[NSProcessInfo processInfo] systemUptime]];
    [self setPhase:phase];
}

- (void)kif_setHidEventWithFingerIndex:(uint32_t)fingerIndex {
    IOHIDEventRef event = kif_IOHIDEventWithTouch(self, fingerIndex);
    if (event != NULL) {
        [self _setHidEvent:event];
        CFRelease(event);
    }
    kif_applyFakeFingerRadius(self, fingerIndex, NO);
}

@end
