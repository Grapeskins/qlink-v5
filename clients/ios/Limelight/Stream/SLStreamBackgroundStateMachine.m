//
//  SLStreamBackgroundStateMachine.m
//  Moonlight
//

#import "SLStreamBackgroundStateMachine.h"

#include <mach/mach_time.h>

const NSTimeInterval SLStreamBackgroundGraceTimeoutSeconds = 20.0;
const NSTimeInterval SLStreamAutoResumeTTLSeconds = 300.0;

static NSTimeInterval SLDefaultMonotonicClockSeconds(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&timebase);
    });
    if (timebase.denom == 0) {
        return [NSDate timeIntervalSinceReferenceDate];
    }
    uint64_t ticks = mach_continuous_time();
    double nanos = (double)ticks * ((double)timebase.numer / (double)timebase.denom);
    return nanos / 1e9;
}

@implementation SLStreamBackgroundTransition

- (instancetype)initWithPreviousState:(SLStreamBackgroundState)previousState
                                state:(SLStreamBackgroundState)state
                              actions:(SLStreamBackgroundAction)actions
                      errorSuppressed:(BOOL)errorSuppressed
                        didTransition:(BOOL)didTransition {
    self = [super init];
    if (self != nil) {
        _previousState = previousState;
        _state = state;
        _actions = actions;
        _errorSuppressed = errorSuppressed;
        _didTransition = didTransition;
    }
    return self;
}

@end

@implementation SLStreamBackgroundStateMachine {
    SLStreamBackgroundState _state;
    NSTimeInterval _graceTimeoutSeconds;
    NSTimeInterval _autoResumeTTLSeconds;
    SLStreamBackgroundClockBlock _clock;
    BOOL _pendingForegroundResume;
    BOOL _hasSuspendedTimestamp;
    NSTimeInterval _suspendedAt;
}

- (instancetype)init {
    return [self initWithGraceTimeout:SLStreamBackgroundGraceTimeoutSeconds
                        autoResumeTTL:SLStreamAutoResumeTTLSeconds
                                clock:nil];
}

- (instancetype)initWithGraceTimeout:(NSTimeInterval)graceTimeout
                       autoResumeTTL:(NSTimeInterval)autoResumeTTL
                               clock:(nullable SLStreamBackgroundClockBlock)clock {
    self = [super init];
    if (self != nil) {
        _state = SLStreamBackgroundStateConnecting;
        _graceTimeoutSeconds = graceTimeout > 0 ? graceTimeout : SLStreamBackgroundGraceTimeoutSeconds;
        _autoResumeTTLSeconds = autoResumeTTL > 0 ? autoResumeTTL : SLStreamAutoResumeTTLSeconds;
        if (clock != nil) {
            _clock = [clock copy];
        } else {
            _clock = ^NSTimeInterval {
                return SLDefaultMonotonicClockSeconds();
            };
        }
        _pendingForegroundResume = NO;
        _hasSuspendedTimestamp = NO;
        _suspendedAt = 0.0;
    }
    return self;
}

- (SLStreamBackgroundState)state {
    @synchronized(self) {
        return _state;
    }
}

- (NSTimeInterval)graceTimeoutSeconds {
    return _graceTimeoutSeconds;
}

- (NSTimeInterval)autoResumeTTLSeconds {
    return _autoResumeTTLSeconds;
}

- (BOOL)pendingForegroundResume {
    @synchronized(self) {
        return _pendingForegroundResume;
    }
}

- (BOOL)hasSuspendedTimestamp {
    @synchronized(self) {
        return _hasSuspendedTimestamp;
    }
}

- (NSTimeInterval)suspendedAt {
    @synchronized(self) {
        return _suspendedAt;
    }
}

- (BOOL)shouldSuppressDisconnectError {
    @synchronized(self) {
        return _state == SLStreamBackgroundStateBackgroundGrace ||
               _state == SLStreamBackgroundStateBackgroundStopping ||
               _state == SLStreamBackgroundStateBackgroundSuspended ||
               _state == SLStreamBackgroundStateExiting;
    }
}

- (NSTimeInterval)nowLocked {
    return _clock();
}

- (BOOL)isWithinAutoResumeTTLLocked:(NSTimeInterval)now {
    if (!_hasSuspendedTimestamp) {
        return YES;
    }
    NSTimeInterval elapsed = now - _suspendedAt;
    if (elapsed < 0.0) {
        return YES;
    }
    return elapsed <= _autoResumeTTLSeconds;
}

- (SLStreamBackgroundTransition *)transitionTo:(SLStreamBackgroundState)nextState
                                       actions:(SLStreamBackgroundAction)actions
                               errorSuppressed:(BOOL)errorSuppressed {
    SLStreamBackgroundState prev = _state;
    _state = nextState;
    return [[SLStreamBackgroundTransition alloc] initWithPreviousState:prev
                                                                 state:nextState
                                                               actions:actions
                                                       errorSuppressed:errorSuppressed
                                                         didTransition:(prev != nextState)];
}

- (SLStreamBackgroundTransition *)noOpWithErrorSuppressed:(BOOL)errorSuppressed {
    return [[SLStreamBackgroundTransition alloc] initWithPreviousState:_state
                                                                 state:_state
                                                               actions:SLStreamBackgroundActionNone
                                                       errorSuppressed:errorSuppressed
                                                         didTransition:NO];
}

- (SLStreamBackgroundTransition *)onConnected {
    @synchronized(self) {
        switch (_state) {
            case SLStreamBackgroundStateConnecting:
                _pendingForegroundResume = NO;
                _hasSuspendedTimestamp = NO;
                _suspendedAt = 0.0;
                return [self transitionTo:SLStreamBackgroundStateActive
                                  actions:SLStreamBackgroundActionNone
                          errorSuppressed:NO];

            case SLStreamBackgroundStateResuming:
                _pendingForegroundResume = NO;
                _hasSuspendedTimestamp = NO;
                _suspendedAt = 0.0;
                return [self transitionTo:SLStreamBackgroundStateActive
                                  actions:SLStreamBackgroundActionHideResumeOverlay
                          errorSuppressed:NO];

            default:
                return [self noOpWithErrorSuppressed:NO];
        }
    }
}

- (SLStreamBackgroundTransition *)onDidEnterBackground {
    @synchronized(self) {
        switch (_state) {
            case SLStreamBackgroundStateActive:
                _pendingForegroundResume = NO;
                return [self transitionTo:SLStreamBackgroundStateBackgroundGrace
                                  actions:(SLStreamBackgroundActionPauseMedia |
                                           SLStreamBackgroundActionStartGraceTimer)
                          errorSuppressed:NO];

            case SLStreamBackgroundStateConnecting:
                _pendingForegroundResume = NO;
                _hasSuspendedTimestamp = YES;
                _suspendedAt = [self nowLocked];
                return [self transitionTo:SLStreamBackgroundStateBackgroundStopping
                                  actions:SLStreamBackgroundActionBeginTeardown
                          errorSuppressed:NO];

            case SLStreamBackgroundStateResuming:
                _pendingForegroundResume = NO;
                _hasSuspendedTimestamp = YES;
                _suspendedAt = [self nowLocked];
                return [self transitionTo:SLStreamBackgroundStateBackgroundStopping
                                  actions:(SLStreamBackgroundActionHideResumeOverlay |
                                           SLStreamBackgroundActionBeginTeardown)
                          errorSuppressed:NO];

            case SLStreamBackgroundStateBackgroundStopping:
                _pendingForegroundResume = NO;
                return [[SLStreamBackgroundTransition alloc] initWithPreviousState:_state
                                                                             state:_state
                                                                           actions:SLStreamBackgroundActionHideResumeOverlay
                                                                   errorSuppressed:NO
                                                                     didTransition:NO];

            case SLStreamBackgroundStateErrorOverlay:
                _pendingForegroundResume = NO;
                _hasSuspendedTimestamp = YES;
                _suspendedAt = [self nowLocked];
                return [self transitionTo:SLStreamBackgroundStateBackgroundSuspended
                                  actions:(SLStreamBackgroundActionHideResumeOverlay |
                                           SLStreamBackgroundActionReleaseOverlayGrace)
                          errorSuppressed:NO];

            case SLStreamBackgroundStateBackgroundGrace:
            case SLStreamBackgroundStateBackgroundSuspended:
            case SLStreamBackgroundStateExiting:
                return [self noOpWithErrorSuppressed:NO];
        }
    }
}

- (SLStreamBackgroundTransition *)onDidEnterForeground {
    @synchronized(self) {
        switch (_state) {
            case SLStreamBackgroundStateBackgroundGrace:
                _pendingForegroundResume = NO;
                return [self transitionTo:SLStreamBackgroundStateActive
                                  actions:(SLStreamBackgroundActionCancelGraceTimer |
                                           SLStreamBackgroundActionResumeMedia)
                          errorSuppressed:NO];

            case SLStreamBackgroundStateBackgroundStopping: {
                _pendingForegroundResume = YES;
                NSTimeInterval now = [self nowLocked];
                SLStreamBackgroundAction actions = [self isWithinAutoResumeTTLLocked:now]
                    ? SLStreamBackgroundActionShowResumeOverlay
                    : SLStreamBackgroundActionNone;
                return [[SLStreamBackgroundTransition alloc] initWithPreviousState:_state
                                                                             state:_state
                                                                           actions:actions
                                                                   errorSuppressed:NO
                                                                     didTransition:NO];
            }

            case SLStreamBackgroundStateBackgroundSuspended: {
                NSTimeInterval now = [self nowLocked];
                if ([self isWithinAutoResumeTTLLocked:now]) {
                    _pendingForegroundResume = NO;
                    _hasSuspendedTimestamp = NO;
                    _suspendedAt = 0.0;
                    return [self transitionTo:SLStreamBackgroundStateResuming
                                      actions:(SLStreamBackgroundActionShowResumeOverlay |
                                               SLStreamBackgroundActionStartResume)
                              errorSuppressed:NO];
                }
                _pendingForegroundResume = NO;
                return [self transitionTo:SLStreamBackgroundStateExiting
                                  actions:(SLStreamBackgroundActionReleaseOverlayGrace |
                                           SLStreamBackgroundActionExitStream)
                          errorSuppressed:NO];
            }

            case SLStreamBackgroundStateConnecting:
            case SLStreamBackgroundStateActive:
            case SLStreamBackgroundStateResuming:
            case SLStreamBackgroundStateErrorOverlay:
            case SLStreamBackgroundStateExiting:
                return [self noOpWithErrorSuppressed:NO];
        }
    }
}

- (SLStreamBackgroundTransition *)enterStoppingFromGraceLockedWithErrorSuppressed:(BOOL)errorSuppressed {
    _pendingForegroundResume = NO;
    _hasSuspendedTimestamp = YES;
    _suspendedAt = [self nowLocked];
    return [self transitionTo:SLStreamBackgroundStateBackgroundStopping
                      actions:(SLStreamBackgroundActionCancelGraceTimer |
                               SLStreamBackgroundActionBeginTeardown)
              errorSuppressed:errorSuppressed];
}

- (SLStreamBackgroundTransition *)onGraceTimeout {
    @synchronized(self) {
        if (_state == SLStreamBackgroundStateBackgroundGrace) {
            return [self enterStoppingFromGraceLockedWithErrorSuppressed:NO];
        }
        return [self noOpWithErrorSuppressed:NO];
    }
}

- (SLStreamBackgroundTransition *)onBackgroundTaskExpired {
    @synchronized(self) {
        if (_state == SLStreamBackgroundStateBackgroundGrace) {
            return [self enterStoppingFromGraceLockedWithErrorSuppressed:NO];
        }
        return [self noOpWithErrorSuppressed:NO];
    }
}

- (SLStreamBackgroundTransition *)onStopComplete {
    @synchronized(self) {
        if (_state != SLStreamBackgroundStateBackgroundStopping) {
            return [self noOpWithErrorSuppressed:NO];
        }
        NSTimeInterval now = [self nowLocked];
        if (_pendingForegroundResume) {
            _pendingForegroundResume = NO;
            if ([self isWithinAutoResumeTTLLocked:now]) {
                _hasSuspendedTimestamp = NO;
                _suspendedAt = 0.0;
                return [self transitionTo:SLStreamBackgroundStateResuming
                                  actions:(SLStreamBackgroundActionShowResumeOverlay |
                                           SLStreamBackgroundActionStartResume)
                          errorSuppressed:NO];
            }
            return [self transitionTo:SLStreamBackgroundStateExiting
                              actions:(SLStreamBackgroundActionHideResumeOverlay |
                                       SLStreamBackgroundActionReleaseOverlayGrace |
                                       SLStreamBackgroundActionExitStream)
                      errorSuppressed:NO];
        }

        if (!_hasSuspendedTimestamp) {
            _hasSuspendedTimestamp = YES;
            _suspendedAt = now;
        }
        return [self transitionTo:SLStreamBackgroundStateBackgroundSuspended
                          actions:SLStreamBackgroundActionReleaseOverlayGrace
                  errorSuppressed:NO];
    }
}

- (SLStreamBackgroundTransition *)onConnectionTerminated {
    @synchronized(self) {
        switch (_state) {
            case SLStreamBackgroundStateBackgroundGrace:
                return [self enterStoppingFromGraceLockedWithErrorSuppressed:YES];

            case SLStreamBackgroundStateBackgroundStopping:
            case SLStreamBackgroundStateBackgroundSuspended:
            case SLStreamBackgroundStateExiting:
                return [self noOpWithErrorSuppressed:YES];

            case SLStreamBackgroundStateResuming:
                _pendingForegroundResume = NO;
                return [self transitionTo:SLStreamBackgroundStateErrorOverlay
                                  actions:SLStreamBackgroundActionShowErrorOverlay
                          errorSuppressed:NO];

            case SLStreamBackgroundStateConnecting:
            case SLStreamBackgroundStateActive:
            case SLStreamBackgroundStateErrorOverlay:
                return [self noOpWithErrorSuppressed:NO];
        }
    }
}

- (SLStreamBackgroundTransition *)onResumeFailed {
    @synchronized(self) {
        switch (_state) {
            case SLStreamBackgroundStateResuming:
                _pendingForegroundResume = NO;
                return [self transitionTo:SLStreamBackgroundStateErrorOverlay
                                  actions:SLStreamBackgroundActionShowErrorOverlay
                          errorSuppressed:NO];

            case SLStreamBackgroundStateBackgroundGrace:
                return [self enterStoppingFromGraceLockedWithErrorSuppressed:YES];

            case SLStreamBackgroundStateBackgroundStopping:
            case SLStreamBackgroundStateBackgroundSuspended:
            case SLStreamBackgroundStateExiting:
                return [self noOpWithErrorSuppressed:YES];

            case SLStreamBackgroundStateConnecting:
            case SLStreamBackgroundStateActive:
            case SLStreamBackgroundStateErrorOverlay:
                return [self noOpWithErrorSuppressed:NO];
        }
    }
}

- (SLStreamBackgroundTransition *)onRetryRequested {
    @synchronized(self) {
        if (_state == SLStreamBackgroundStateErrorOverlay) {
            _pendingForegroundResume = NO;
            _hasSuspendedTimestamp = NO;
            _suspendedAt = 0.0;
            return [self transitionTo:SLStreamBackgroundStateResuming
                              actions:(SLStreamBackgroundActionShowResumeOverlay |
                                       SLStreamBackgroundActionStartResume)
                      errorSuppressed:NO];
        }
        return [self noOpWithErrorSuppressed:NO];
    }
}

- (SLStreamBackgroundTransition *)onUserExit {
    @synchronized(self) {
        if (_state == SLStreamBackgroundStateExiting) {
            return [self noOpWithErrorSuppressed:YES];
        }
        SLStreamBackgroundAction actions = SLStreamBackgroundActionHideResumeOverlay |
                                           SLStreamBackgroundActionReleaseOverlayGrace |
                                           SLStreamBackgroundActionExitStream;
        if (_state == SLStreamBackgroundStateBackgroundGrace) {
            actions |= SLStreamBackgroundActionCancelGraceTimer;
        }
        _pendingForegroundResume = NO;
        _hasSuspendedTimestamp = NO;
        _suspendedAt = 0.0;
        return [self transitionTo:SLStreamBackgroundStateExiting
                          actions:actions
                  errorSuppressed:YES];
    }
}

@end
