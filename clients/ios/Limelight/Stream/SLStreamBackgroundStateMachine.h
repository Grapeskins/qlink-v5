//
//  SLStreamBackgroundStateMachine.h
//  Moonlight
//
//  Pure serialized two-tier background continuity & auto-resume state machine.
//

#import <Foundation/Foundation.h>
#import "ConnectionCallbacks.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const NSTimeInterval SLStreamBackgroundGraceTimeoutSeconds;
FOUNDATION_EXPORT const NSTimeInterval SLStreamAutoResumeTTLSeconds;

typedef NS_ENUM(NSInteger, SLStreamBackgroundState) {
    SLStreamBackgroundStateConnecting = 0,
    SLStreamBackgroundStateActive = 1,
    SLStreamBackgroundStateBackgroundGrace = 2,
    SLStreamBackgroundStateBackgroundStopping = 3,
    SLStreamBackgroundStateBackgroundSuspended = 4,
    SLStreamBackgroundStateResuming = 5,
    SLStreamBackgroundStateErrorOverlay = 6,
    SLStreamBackgroundStateExiting = 7,
};

typedef NS_OPTIONS(NSUInteger, SLStreamBackgroundAction) {
    SLStreamBackgroundActionNone = 0,
    SLStreamBackgroundActionPauseMedia = 1 << 0,
    SLStreamBackgroundActionResumeMedia = 1 << 1,
    SLStreamBackgroundActionStartGraceTimer = 1 << 2,
    SLStreamBackgroundActionCancelGraceTimer = 1 << 3,
    SLStreamBackgroundActionBeginTeardown = 1 << 4,
    SLStreamBackgroundActionReleaseOverlayGrace = 1 << 5,
    SLStreamBackgroundActionStartResume = 1 << 6,
    SLStreamBackgroundActionShowResumeOverlay = 1 << 7,
    SLStreamBackgroundActionHideResumeOverlay = 1 << 8,
    SLStreamBackgroundActionShowErrorOverlay = 1 << 9,
    SLStreamBackgroundActionExitStream = 1 << 10,
};

typedef NSTimeInterval (^SLStreamBackgroundClockBlock)(void);

/**
 * @brief Immutable result of a state-machine event.
 */
@interface SLStreamBackgroundTransition : NSObject

@property (nonatomic, readonly) SLStreamBackgroundState previousState;
@property (nonatomic, readonly) SLStreamBackgroundState state;
@property (nonatomic, readonly) SLStreamBackgroundAction actions;
@property (nonatomic, readonly) BOOL errorSuppressed;
@property (nonatomic, readonly) BOOL didTransition;

- (instancetype)initWithPreviousState:(SLStreamBackgroundState)previousState
                                state:(SLStreamBackgroundState)state
                              actions:(SLStreamBackgroundAction)actions
                      errorSuppressed:(BOOL)errorSuppressed
                        didTransition:(BOOL)didTransition NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief Serialized two-tier background grace and auto-resume state machine for iOS streaming.
 *
 * Enforces strict single-instance serialization around moonlight-common-c's global C state:
 * never permits a new connection to start while BackgroundStopping is still tearing down.
 */
@interface SLStreamBackgroundStateMachine : NSObject

@property (nonatomic, readonly) SLStreamBackgroundState state;
@property (nonatomic, readonly) NSTimeInterval graceTimeoutSeconds;
@property (nonatomic, readonly) NSTimeInterval autoResumeTTLSeconds;
@property (nonatomic, readonly) BOOL pendingForegroundResume;
@property (nonatomic, readonly) BOOL hasSuspendedTimestamp;
@property (nonatomic, readonly) NSTimeInterval suspendedAt;
@property (nonatomic, readonly) BOOL shouldSuppressDisconnectError;

- (instancetype)init;
- (instancetype)initWithGraceTimeout:(NSTimeInterval)graceTimeout
                       autoResumeTTL:(NSTimeInterval)autoResumeTTL
                               clock:(nullable SLStreamBackgroundClockBlock)clock NS_DESIGNATED_INITIALIZER;

- (SLStreamBackgroundTransition *)onConnected;
- (SLStreamBackgroundTransition *)onDidEnterBackground;
- (SLStreamBackgroundTransition *)onDidEnterForeground;
- (SLStreamBackgroundTransition *)onGraceTimeout;
- (SLStreamBackgroundTransition *)onBackgroundTaskExpired;
- (SLStreamBackgroundTransition *)onStopComplete;
- (SLStreamBackgroundTransition *)onConnectionTerminated;
- (SLStreamBackgroundTransition *)onResumeFailed;
- (SLStreamBackgroundTransition *)onRetryRequested;
- (SLStreamBackgroundTransition *)onUserExit;

@end

/**
 * @brief Generation-tagged receiver for ConnectionCallbacks routed through SLStreamAttemptCallbackProxy.
 */
@protocol SLStreamAttemptCallbackReceiver <NSObject>

- (BOOL)isStreamAttemptGenerationCurrent:(NSUInteger)generation;
- (void)connectionStartedForGeneration:(NSUInteger)generation;
- (void)connectionTerminated:(int)errorCode forGeneration:(NSUInteger)generation;
- (void)stageStarting:(const char *)stageName forGeneration:(NSUInteger)generation;
- (void)stageComplete:(const char *)stageName forGeneration:(NSUInteger)generation;
- (void)stageFailed:(const char *)stageName
          withError:(int)errorCode
      portTestFlags:(int)portTestFlags
      forGeneration:(NSUInteger)generation;
- (void)launchFailed:(NSString *)message forGeneration:(NSUInteger)generation;
- (void)rumble:(unsigned short)controllerNumber
  lowFreqMotor:(unsigned short)lowFreqMotor
 highFreqMotor:(unsigned short)highFreqMotor
 forGeneration:(NSUInteger)generation;
- (void)connectionStatusUpdate:(int)status forGeneration:(NSUInteger)generation;
- (void)setHdrMode:(bool)enabled forGeneration:(NSUInteger)generation;
- (void)rumbleTriggers:(uint16_t)controllerNumber
           leftTrigger:(uint16_t)leftTrigger
          rightTrigger:(uint16_t)rightTrigger
         forGeneration:(NSUInteger)generation;
- (void)setMotionEventState:(uint16_t)controllerNumber
                 motionType:(uint8_t)motionType
               reportRateHz:(uint16_t)reportRateHz
              forGeneration:(NSUInteger)generation;
- (void)setControllerLed:(uint16_t)controllerNumber
                       r:(uint8_t)r
                       g:(uint8_t)g
                       b:(uint8_t)b
           forGeneration:(NSUInteger)generation;
- (void)videoContentShownForGeneration:(NSUInteger)generation;

@optional
- (void)videoSizeChangedWithWidth:(int)width height:(int)height forGeneration:(NSUInteger)generation;
- (void)relayBitrateCappedFromBitrate:(int)originalBitrateKbps
                            toBitrate:(int)cappedBitrateKbps
                        forGeneration:(NSUInteger)generation;

@end

/**
 * @brief Lightweight per-attempt ConnectionCallbacks proxy that fences stale callbacks by generation.
 */
@interface SLStreamAttemptCallbackProxy : NSObject <ConnectionCallbacks>

@property (nonatomic, readonly) NSUInteger attemptGeneration;

- (instancetype)initWithReceiver:(id<SLStreamAttemptCallbackReceiver>)receiver
               attemptGeneration:(NSUInteger)attemptGeneration NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
