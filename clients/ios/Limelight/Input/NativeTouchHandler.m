//
//  NativeTouchHandler.m
//  Moonlight
//
//  Copyright © 2026 Moonlight Game Streaming Project. All rights reserved.
//

#import "NativeTouchHandler.h"

#include <math.h>

#ifndef SL_NATIVE_TOUCH_NO_LIMELIGHT
#include <Limelight.h>
#else
#ifndef LI_TOUCH_EVENT_DOWN
#define LI_TOUCH_EVENT_DOWN 0x01
#define LI_TOUCH_EVENT_UP 0x02
#define LI_TOUCH_EVENT_MOVE 0x03
#define LI_TOUCH_EVENT_CANCEL 0x04
#define LI_ROT_UNKNOWN 0xFFFF
#endif
#endif

const CGFloat kSLNativeTouchMoveDeadzonePt = 6.0;
const NSTimeInterval kSLNativeTouchDoubleTapMaxHoldSec = 0.25;
const NSTimeInterval kSLNativeTouchDoubleTapWindowSec = 0.38;
const CGFloat kSLNativeTouchDoubleTapDistancePt = 9.0;
const float kSLNativeTouchMaxNormalizedContactAxis = 0.012f;

static const uint32_t kSLNativeTouchPointerIdMask = 0x7FFFFFFFU;

static float SLClampUnitFloat(float value) {
    if (!isfinite(value)) {
        return 0.0f;
    }
    if (value < 0.0f) {
        return 0.0f;
    }
    if (value > 1.0f) {
        return 1.0f;
    }
    return value;
}

float SLNativeTouchContactArea(CGFloat majorRadius, CGSize videoSize) {
    if (!isfinite(majorRadius) || majorRadius <= 0.0) {
        return 0.0f;
    }
    if (!isfinite(videoSize.width) || !isfinite(videoSize.height) ||
        videoSize.width <= 0.0 || videoSize.height <= 0.0) {
        return 0.0f;
    }

    // Matches Sunshine's LI_ROT_UNKNOWN (45-degree) scaling: c * sqrt((W^2 + H^2) / 2).
    double rmsDim = sqrt(((double)videoSize.width * (double)videoSize.width +
                          (double)videoSize.height * (double)videoSize.height) * 0.5);
    if (!isfinite(rmsDim) || rmsDim <= 0.0) {
        return 0.0f;
    }

    double normalized = ((double)majorRadius * 2.0) / rmsDim;
    if (!isfinite(normalized) || normalized <= 0.0) {
        return 0.0f;
    }

    return MIN(kSLNativeTouchMaxNormalizedContactAxis, (float)normalized);
}

static CGFloat SLPointDistance(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y);
}

@interface SLNativeTouchRecord : NSObject
@property (nonatomic) uint32_t pointerId;
@property (nonatomic) NSTimeInterval downTimestamp;
@property (nonatomic) CGPoint downViewPoint;
@property (nonatomic) CGPoint anchorViewPoint;
@property (nonatomic) CGPoint lockedVideoPoint;
@property (nonatomic) BOOL didExitDeadzone;
@property (nonatomic) BOOL hadMultiTouch;
@end

@implementation SLNativeTouchRecord
@end

@implementation SLNativeTouchStateMachine {
    SLNativeTouchEventBlock _eventSender;
    NSMapTable<id, SLNativeTouchRecord *> *_records;
    NSMutableIndexSet *_usedPointerIds;
    uint32_t _nextPointerId;

    BOOL _hasLastTap;
    NSTimeInterval _lastTapTimestamp;
    CGPoint _lastTapViewPoint;
    CGPoint _lastTapVideoPoint;
    CGSize _lastTapVideoSize;
}

- (instancetype)initWithEventSender:(SLNativeTouchEventBlock)eventSender {
    self = [super init];
    if (self) {
        _eventSender = [eventSender copy];
        _records = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory
                                             valueOptions:NSPointerFunctionsStrongMemory
                                                 capacity:10];
        _usedPointerIds = [[NSMutableIndexSet alloc] init];
    }
    return self;
}

- (NSUInteger)activeTouchCount {
    return _records.count;
}

- (uint32_t)allocatePointerId {
    uint32_t candidate = _nextPointerId;
    while ([_usedPointerIds containsIndex:candidate]) {
        candidate = (candidate + 1U) & kSLNativeTouchPointerIdMask;
    }
    _nextPointerId = (candidate + 1U) & kSLNativeTouchPointerIdMask;
    [_usedPointerIds addIndex:candidate];
    return candidate;
}

- (void)clearLastTap {
    _hasLastTap = NO;
}

- (void)markAllActiveTouchesMultiTouch {
    NSEnumerator *enumerator = [_records objectEnumerator];
    SLNativeTouchRecord *record;
    while ((record = [enumerator nextObject]) != nil) {
        record.hadMultiTouch = YES;
    }
}

- (void)emitEvent:(uint8_t)eventType
        pointerId:(uint32_t)pointerId
       videoPoint:(CGPoint)videoPoint
        videoSize:(CGSize)videoSize
         pressure:(float)pressure
      majorRadius:(CGFloat)majorRadius {
    if (_eventSender == nil) {
        return;
    }
    if (videoSize.width <= 0.0 || videoSize.height <= 0.0) {
        if (eventType == LI_TOUCH_EVENT_CANCEL || eventType == LI_TOUCH_EVENT_UP) {
            _eventSender(LI_TOUCH_EVENT_CANCEL, pointerId, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, LI_ROT_UNKNOWN);
        }
        return;
    }
    float x = SLClampUnitFloat((float)(videoPoint.x / videoSize.width));
    float y = SLClampUnitFloat((float)(videoPoint.y / videoSize.height));
    float clampedPressure = SLClampUnitFloat(pressure);
    float contactArea = SLNativeTouchContactArea(majorRadius, videoSize);
    _eventSender(eventType, pointerId, x, y, clampedPressure, contactArea, contactArea, LI_ROT_UNKNOWN);
}

- (uint32_t)beginTouchKey:(id)key
                viewPoint:(CGPoint)viewPoint
               videoPoint:(CGPoint)videoPoint
                videoSize:(CGSize)videoSize
                timestamp:(NSTimeInterval)timestamp
                 pressure:(float)pressure
              majorRadius:(CGFloat)majorRadius
          batchTouchCount:(NSUInteger)batchTouchCount {
    SLNativeTouchRecord *record = [_records objectForKey:key];
    BOOL isNew = (record == nil);
    BOOL isMultiTouch = (_records.count > (isNew ? 0U : 1U)) || (batchTouchCount > 1U);

    if (isNew) {
        record = [[SLNativeTouchRecord alloc] init];
        record.pointerId = [self allocatePointerId];
        record.downTimestamp = timestamp;
        record.downViewPoint = viewPoint;
        record.anchorViewPoint = viewPoint;
        record.lockedVideoPoint = videoPoint;
        record.hadMultiTouch = isMultiTouch;

        if (isMultiTouch) {
            [self markAllActiveTouchesMultiTouch];
            [self clearLastTap];
        } else if (_hasLastTap &&
                   CGSizeEqualToSize(_lastTapVideoSize, videoSize) &&
                   timestamp >= _lastTapTimestamp &&
                   (timestamp - _lastTapTimestamp) <= kSLNativeTouchDoubleTapWindowSec &&
                   SLPointDistance(viewPoint, _lastTapViewPoint) <= kSLNativeTouchDoubleTapDistancePt) {
            record.anchorViewPoint = _lastTapViewPoint;
            record.lockedVideoPoint = _lastTapVideoPoint;
            [self clearLastTap];
        } else {
            [self clearLastTap];
        }

        [_records setObject:record forKey:key];
    }

    [self emitEvent:LI_TOUCH_EVENT_DOWN
          pointerId:record.pointerId
         videoPoint:record.lockedVideoPoint
          videoSize:videoSize
           pressure:pressure
        majorRadius:majorRadius];
    return record.pointerId;
}

- (void)moveTouchKey:(id)key
           viewPoint:(CGPoint)viewPoint
          videoPoint:(CGPoint)videoPoint
           videoSize:(CGSize)videoSize
            pressure:(float)pressure
         majorRadius:(CGFloat)majorRadius {
    SLNativeTouchRecord *record = [_records objectForKey:key];
    if (record == nil) {
        return;
    }

    if (_records.count > 1U) {
        record.hadMultiTouch = YES;
        [self clearLastTap];
    }

    if (!record.hadMultiTouch && !record.didExitDeadzone) {
        if (SLPointDistance(viewPoint, record.downViewPoint) < kSLNativeTouchMoveDeadzonePt) {
            return;
        }
        record.didExitDeadzone = YES;
        [self clearLastTap];
    }

    [self emitEvent:LI_TOUCH_EVENT_MOVE
          pointerId:record.pointerId
         videoPoint:videoPoint
          videoSize:videoSize
           pressure:pressure
        majorRadius:majorRadius];
}

- (void)endTouchKey:(id)key
         videoPoint:(CGPoint)videoPoint
          videoSize:(CGSize)videoSize
          timestamp:(NSTimeInterval)timestamp
           pressure:(float)pressure
        majorRadius:(CGFloat)majorRadius {
    SLNativeTouchRecord *record = [_records objectForKey:key];
    if (record == nil) {
        return;
    }

    BOOL useLockedPoint = (!record.didExitDeadzone && !record.hadMultiTouch);
    CGPoint emitPoint = useLockedPoint ? record.lockedVideoPoint : videoPoint;
    uint32_t pointerId = record.pointerId;
    NSTimeInterval holdDuration = timestamp - record.downTimestamp;
    BOOL isQuickTap = (holdDuration >= 0.0 && holdDuration <= kSLNativeTouchDoubleTapMaxHoldSec);
    CGPoint anchorViewPoint = record.anchorViewPoint;
    CGPoint lockedVideoPoint = record.lockedVideoPoint;

    [_records removeObjectForKey:key];
    [_usedPointerIds removeIndex:pointerId];

    if (useLockedPoint && isQuickTap && _records.count == 0U) {
        _hasLastTap = YES;
        _lastTapTimestamp = timestamp;
        _lastTapViewPoint = anchorViewPoint;
        _lastTapVideoPoint = lockedVideoPoint;
        _lastTapVideoSize = videoSize;
    } else if (!useLockedPoint || !isQuickTap) {
        [self clearLastTap];
    }

    [self emitEvent:LI_TOUCH_EVENT_UP
          pointerId:pointerId
         videoPoint:emitPoint
          videoSize:videoSize
           pressure:pressure
        majorRadius:majorRadius];
}

- (void)cancelTouchKey:(id)key
            videoPoint:(CGPoint)videoPoint
             videoSize:(CGSize)videoSize {
    SLNativeTouchRecord *record = [_records objectForKey:key];
    if (record == nil) {
        return;
    }

    BOOL useLockedPoint = (!record.didExitDeadzone && !record.hadMultiTouch);
    CGPoint emitPoint = useLockedPoint ? record.lockedVideoPoint : videoPoint;
    uint32_t pointerId = record.pointerId;

    [_records removeObjectForKey:key];
    [_usedPointerIds removeIndex:pointerId];
    [self clearLastTap];

    [self emitEvent:LI_TOUCH_EVENT_CANCEL
          pointerId:pointerId
         videoPoint:emitPoint
          videoSize:videoSize
           pressure:0.0f
        majorRadius:0.0];
}

- (void)cancelAllTouches {
    NSArray<id> *keys = [[_records keyEnumerator] allObjects];
    for (id key in keys) {
        SLNativeTouchRecord *record = [_records objectForKey:key];
        if (record != nil && _eventSender != nil) {
            _eventSender(LI_TOUCH_EVENT_CANCEL, record.pointerId, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, LI_ROT_UNKNOWN);
        }
    }
    [_records removeAllObjects];
    [_usedPointerIds removeAllIndexes];
    [self clearLastTap];
}

- (nullable NSNumber *)pointerIdForKey:(id)key {
    SLNativeTouchRecord *record = [_records objectForKey:key];
    return record != nil ? @(record.pointerId) : nil;
}

- (NSArray<id> *)activeKeys {
    return [[_records keyEnumerator] allObjects];
}

- (BOOL)containsPointerId:(uint32_t)pointerId {
    return [_usedPointerIds containsIndex:pointerId];
}

@end

#ifndef SL_NATIVE_TOUCH_NO_UIKIT
@implementation NativeTouchHandler {
    __weak StreamView *_view;
    NSMapTable<UITouch *, NSNumber *> *_activeTouches;
    NSMutableIndexSet *_usedPointerIds;
    SLNativeTouchStateMachine *_stateMachine;
}

- (id)initWithView:(StreamView *)view {
    self = [super init];
    if (self) {
        _view = view;
        _activeTouches = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory
                                                   valueOptions:NSPointerFunctionsStrongMemory
                                                       capacity:10];
        _usedPointerIds = [[NSMutableIndexSet alloc] init];
        _stateMachine = [[SLNativeTouchStateMachine alloc] initWithEventSender:^(
            uint8_t eventType,
            uint32_t pointerId,
            float x,
            float y,
            float pressure,
            float contactAreaMajor,
            float contactAreaMinor,
            uint16_t rotation
        ) {
            LiSendTouchEvent(eventType, pointerId, x, y, pressure, contactAreaMajor, contactAreaMinor, rotation);
        }];
    }
    return self;
}

- (BOOL)shouldIgnoreTouch:(UITouch *)touch {
#if !TARGET_OS_TV
    if (touch.type == UITouchTypePencil) {
        return YES;
    }
    if (@available(iOS 13.4, *)) {
        if (touch.type == UITouchTypeIndirectPointer) {
            return YES;
        }
    }
#endif
    return NO;
}

- (float)pressureForTouch:(UITouch *)touch {
    if (touch.maximumPossibleForce <= 0.0 || !isfinite(touch.maximumPossibleForce) || !isfinite(touch.force)) {
        return 0.0f;
    }
    return SLClampUnitFloat((float)(touch.force / touch.maximumPossibleForce));
}

- (void)cancelTouches {
    [_stateMachine cancelAllTouches];
    [_activeTouches removeAllObjects];
    [_usedPointerIds removeAllIndexes];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    StreamView *view = _view;
    if (view == nil) {
        return;
    }
    CGSize videoSize = [view getVideoAreaSize];
    if (videoSize.width <= 0.0 || videoSize.height <= 0.0) {
        return;
    }

    NSMutableArray<UITouch *> *validTouches = [NSMutableArray arrayWithCapacity:touches.count];
    for (UITouch *touch in touches) {
        if (![self shouldIgnoreTouch:touch]) {
            [validTouches addObject:touch];
        }
    }

    for (UITouch *touch in validTouches) {
        CGPoint viewPoint = [touch locationInView:view];
        CGPoint videoPoint = [view adjustCoordinatesForVideoArea:viewPoint];
        uint32_t pointerId = [_stateMachine beginTouchKey:touch
                                                viewPoint:viewPoint
                                               videoPoint:videoPoint
                                                videoSize:videoSize
                                                timestamp:touch.timestamp
                                                 pressure:[self pressureForTouch:touch]
                                              majorRadius:touch.majorRadius
                                          batchTouchCount:validTouches.count];
        [_activeTouches setObject:@(pointerId) forKey:touch];
        [_usedPointerIds addIndex:pointerId];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    StreamView *view = _view;
    if (view == nil) {
        return;
    }
    CGSize videoSize = [view getVideoAreaSize];
    if (videoSize.width <= 0.0 || videoSize.height <= 0.0) {
        return;
    }

    for (UITouch *touch in touches) {
        if ([self shouldIgnoreTouch:touch]) {
            continue;
        }
        CGPoint viewPoint = [touch locationInView:view];
        CGPoint videoPoint = [view adjustCoordinatesForVideoArea:viewPoint];
        [_stateMachine moveTouchKey:touch
                          viewPoint:viewPoint
                         videoPoint:videoPoint
                          videoSize:videoSize
                           pressure:[self pressureForTouch:touch]
                        majorRadius:touch.majorRadius];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    StreamView *view = _view;
    CGSize videoSize = view != nil ? [view getVideoAreaSize] : CGSizeZero;

    for (UITouch *touch in touches) {
        if ([self shouldIgnoreTouch:touch]) {
            continue;
        }
        NSNumber *pointerIdNumber = [_activeTouches objectForKey:touch];
        if (pointerIdNumber == nil) {
            continue;
        }
        CGPoint videoPoint = view != nil ? [view adjustCoordinatesForVideoArea:[touch locationInView:view]] : CGPointZero;
        [_stateMachine endTouchKey:touch
                        videoPoint:videoPoint
                         videoSize:videoSize
                         timestamp:touch.timestamp
                          pressure:[self pressureForTouch:touch]
                       majorRadius:touch.majorRadius];
        [_activeTouches removeObjectForKey:touch];
        [_usedPointerIds removeIndex:pointerIdNumber.unsignedIntValue];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    StreamView *view = _view;
    CGSize videoSize = view != nil ? [view getVideoAreaSize] : CGSizeZero;

    for (UITouch *touch in touches) {
        if ([self shouldIgnoreTouch:touch]) {
            continue;
        }
        NSNumber *pointerIdNumber = [_activeTouches objectForKey:touch];
        if (pointerIdNumber == nil) {
            continue;
        }
        CGPoint videoPoint = view != nil ? [view adjustCoordinatesForVideoArea:[touch locationInView:view]] : CGPointZero;
        [_stateMachine cancelTouchKey:touch videoPoint:videoPoint videoSize:videoSize];
        [_activeTouches removeObjectForKey:touch];
        [_usedPointerIds removeIndex:pointerIdNumber.unsignedIntValue];
    }
}

@end
#endif
