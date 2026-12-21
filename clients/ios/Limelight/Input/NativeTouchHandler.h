//
//  NativeTouchHandler.h
//  Moonlight
//
//  Copyright © 2026 Moonlight Game Streaming Project. All rights reserved.
//

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#ifndef SL_NATIVE_TOUCH_NO_UIKIT
#import "StreamView.h"
#endif

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const CGFloat kSLNativeTouchMoveDeadzonePt;
FOUNDATION_EXPORT const NSTimeInterval kSLNativeTouchDoubleTapMaxHoldSec;
FOUNDATION_EXPORT const NSTimeInterval kSLNativeTouchDoubleTapWindowSec;
FOUNDATION_EXPORT const CGFloat kSLNativeTouchDoubleTapDistancePt;
FOUNDATION_EXPORT const float kSLNativeTouchMaxNormalizedContactAxis;

typedef void (^SLNativeTouchEventBlock)(
    uint8_t eventType,
    uint32_t pointerId,
    float x,
    float y,
    float pressure,
    float contactAreaMajor,
    float contactAreaMinor,
    uint16_t rotation
);

/**
 * Computes a capped, aspect-consistent normalized contact axis matching
 * Sunshine's LI_ROT_UNKNOWN (45-degree RMS) scaling formula.
 */
FOUNDATION_EXPORT float SLNativeTouchContactArea(CGFloat majorRadius, CGSize videoSize);

/**
 * Pure contact state machine used by NativeTouchHandler (and standalone tests).
 * Handles monotonic pointer IDs, single-finger micro-move deadzone, short-window
 * double-tap coordinate snapping, multi-touch bypass, and accurate UP coordinates.
 */
@interface SLNativeTouchStateMachine : NSObject

@property (nonatomic, readonly) NSUInteger activeTouchCount;

- (instancetype)initWithEventSender:(SLNativeTouchEventBlock)eventSender;

- (uint32_t)beginTouchKey:(id)key
                viewPoint:(CGPoint)viewPoint
               videoPoint:(CGPoint)videoPoint
                videoSize:(CGSize)videoSize
                timestamp:(NSTimeInterval)timestamp
                 pressure:(float)pressure
              majorRadius:(CGFloat)majorRadius
           batchTouchCount:(NSUInteger)batchTouchCount;

- (void)moveTouchKey:(id)key
           viewPoint:(CGPoint)viewPoint
          videoPoint:(CGPoint)videoPoint
           videoSize:(CGSize)videoSize
            pressure:(float)pressure
         majorRadius:(CGFloat)majorRadius;

- (void)endTouchKey:(id)key
         videoPoint:(CGPoint)videoPoint
          videoSize:(CGSize)videoSize
          timestamp:(NSTimeInterval)timestamp
           pressure:(float)pressure
        majorRadius:(CGFloat)majorRadius;

- (void)cancelTouchKey:(id)key
            videoPoint:(CGPoint)videoPoint
             videoSize:(CGSize)videoSize;

- (void)cancelAllTouches;

- (nullable NSNumber *)pointerIdForKey:(id)key;
- (NSArray<id> *)activeKeys;
- (BOOL)containsPointerId:(uint32_t)pointerId;

@end

#ifndef SL_NATIVE_TOUCH_NO_UIKIT
@interface NativeTouchHandler : UIResponder

- (id)initWithView:(StreamView *)view;
- (void)cancelTouches;

@end
#endif

NS_ASSUME_NONNULL_END
