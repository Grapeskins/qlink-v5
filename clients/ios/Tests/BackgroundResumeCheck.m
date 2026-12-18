#import <Foundation/Foundation.h>
#import "SLStreamBackgroundStateMachine.h"
#import "StreamConfiguration.h"
#import "SLEasyTierManager.h"
#import "TailscaleManager.h"
#import "SLNetworkRouter.h"
#import "TemporaryHost.h"
#import "Utils.h"
#include <assert.h>

// Minimal runtime stubs for compiling real TailscaleManager & SLEasyTierManager on macOS.
void Log(LogLevel level, NSString *fmt, ...) { (void)level; (void)fmt; }
void LogTag(LogLevel level, NSString *tag, NSString *fmt, ...) { (void)level; (void)tag; (void)fmt; }

@interface TailscaleManager (BackgroundResumeTestHooks)
- (void)handleDidEnterBackground;
- (void)handleWillEnterForeground;
- (void)handleDidBecomeActive;
@end

@interface SLEasyTierManager (BackgroundResumeTestHooks)
- (void)handleDidEnterBackground;
- (void)handleWillEnterForeground;
- (void)handleDidBecomeActive;
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation TemporaryHost
- (id)init {
    if ((self = [super init])) {
        self.appList = [NSSet set];
        self.currentGame = @"0";
        self.state = StateUnknown;
    }
    return self;
}
@end

@implementation Utils
+ (NSString *)addressPortStringToAddress:(NSString *)addressPortString {
    return SLStripPortFromAddress(addressPortString);
}
+ (NSString *)addressAndPortToAddressPortString:(NSString *)address port:(unsigned short)port {
    return [NSString stringWithFormat:@"%@:%u", address ?: @"", port];
}
+ (BOOL)isActiveNetworkVPN { return NO; }
+ (BOOL)isAddressOnLocalEnInterface:(NSString *)address { (void)address; return NO; }
@end
#pragma clang diagnostic pop

@interface SLFakeEasyTierSecretStore : NSObject <SLEasyTierSecretStore>
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *storage;
@end

@implementation SLFakeEasyTierSecretStore
- (instancetype)init {
    if ((self = [super init])) {
        _storage = [NSMutableDictionary dictionary];
    }
    return self;
}
- (nullable NSString *)loadSecretForAccount:(NSString *)account status:(OSStatus * _Nullable)statusOut {
    NSString *val = _storage[account];
    if (statusOut) *statusOut = val != nil ? errSecSuccess : errSecItemNotFound;
    return val;
}
- (BOOL)saveSecret:(NSString *)secret forAccount:(NSString *)account {
    _storage[account] = [secret copy];
    return YES;
}
- (void)deleteSecretForAccount:(NSString *)account {
    [_storage removeObjectForKey:account];
}
@end

static SLStreamBackgroundStateMachine *MakeMachine(NSTimeInterval *clockRef) {
    return [[SLStreamBackgroundStateMachine alloc] initWithGraceTimeout:SLStreamBackgroundGraceTimeoutSeconds
                                                          autoResumeTTL:SLStreamAutoResumeTTLSeconds
                                                                  clock:^NSTimeInterval {
        return *clockRef;
    }];
}

static void CheckConstantsAndInitialState(void) {
    assert(SLStreamBackgroundGraceTimeoutSeconds == 20.0);
    assert(SLStreamAutoResumeTTLSeconds == 300.0);

    NSTimeInterval now = 100.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    assert(sm.state == SLStreamBackgroundStateConnecting);
    assert(sm.graceTimeoutSeconds == 20.0);
    assert(sm.autoResumeTTLSeconds == 300.0);
    assert(!sm.pendingForegroundResume);
    assert(!sm.shouldSuppressDisconnectError);

    SLStreamBackgroundTransition *t = [sm onConnected];
    assert(t.didTransition);
    assert(t.previousState == SLStreamBackgroundStateConnecting);
    assert(t.state == SLStreamBackgroundStateActive);
    assert(t.actions == SLStreamBackgroundActionNone);
    assert(!sm.shouldSuppressDisconnectError);
}

static void CheckTier1GraceInstantReturn(void) {
    NSTimeInterval now = 1000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];

    // Enter background while active -> Tier 1 Grace
    SLStreamBackgroundTransition *bg = [sm onDidEnterBackground];
    assert(bg.didTransition);
    assert(bg.state == SLStreamBackgroundStateBackgroundGrace);
    assert((bg.actions & SLStreamBackgroundActionPauseMedia) != 0);
    assert((bg.actions & SLStreamBackgroundActionStartGraceTimer) != 0);
    assert((bg.actions & SLStreamBackgroundActionBeginTeardown) == 0);
    assert((bg.actions & SLStreamBackgroundActionExitStream) == 0);
    assert(sm.shouldSuppressDisconnectError);

    // Return within 12 seconds -> instant Active return (zero reload)
    now += 12.0;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.didTransition);
    assert(fg.state == SLStreamBackgroundStateActive);
    assert((fg.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
    assert((fg.actions & SLStreamBackgroundActionResumeMedia) != 0);
    assert((fg.actions & SLStreamBackgroundActionStartResume) == 0);
    assert(!sm.shouldSuppressDisconnectError);

    // Duplicate DidBecomeActive after WillEnterForeground is an idempotent no-op
    SLStreamBackgroundTransition *fgDup = [sm onDidEnterForeground];
    assert(!fgDup.didTransition);
    assert(fgDup.state == SLStreamBackgroundStateActive);
    assert(fgDup.actions == SLStreamBackgroundActionNone);

    // Stale grace timeout after already returning to Active is a no-op
    SLStreamBackgroundTransition *staleTimeout = [sm onGraceTimeout];
    assert(!staleTimeout.didTransition);
    assert(staleTimeout.state == SLStreamBackgroundStateActive);
    assert(staleTimeout.actions == SLStreamBackgroundActionNone);
}

static void CheckTier2GraceTimeoutAndAutoResumeWithinTTL(void) {
    NSTimeInterval now = 2000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];
    [sm onDidEnterBackground];
    assert(sm.state == SLStreamBackgroundStateBackgroundGrace);

    // Grace timer expires at 20s -> BackgroundStopping (releases overlay grace immediately)
    now += 20.0;
    SLStreamBackgroundTransition *timeout = [sm onGraceTimeout];
    assert(timeout.didTransition);
    assert(timeout.state == SLStreamBackgroundStateBackgroundStopping);
    assert((timeout.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
    assert((timeout.actions & SLStreamBackgroundActionReleaseOverlayGrace) != 0);
    assert((timeout.actions & SLStreamBackgroundActionBeginTeardown) != 0);
    assert(sm.shouldSuppressDisconnectError);

    // Stop finishes while still in background -> BackgroundSuspended
    now += 0.5;
    SLStreamBackgroundTransition *stopped = [sm onStopComplete];
    assert(stopped.didTransition);
    assert(stopped.state == SLStreamBackgroundStateBackgroundSuspended);
    assert((stopped.actions & SLStreamBackgroundActionReleaseOverlayGrace) != 0);
    assert(sm.hasSuspendedTimestamp);
    assert(sm.shouldSuppressDisconnectError);

    // Foreground returns at exact 300.0s boundary -> Resuming
    now = sm.suspendedAt + 300.0;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.didTransition);
    assert(fg.state == SLStreamBackgroundStateResuming);
    assert((fg.actions & SLStreamBackgroundActionShowResumeOverlay) != 0);
    assert((fg.actions & SLStreamBackgroundActionStartResume) != 0);
    assert(!sm.shouldSuppressDisconnectError);

    // Fresh StreamManager connects -> Active & hides resume overlay
    SLStreamBackgroundTransition *reconnected = [sm onConnected];
    assert(reconnected.didTransition);
    assert(reconnected.state == SLStreamBackgroundStateActive);
    assert((reconnected.actions & SLStreamBackgroundActionHideResumeOverlay) != 0);
}

static void CheckEarlyIOSExpirationAndTTLExpiry(void) {
    NSTimeInterval now = 3000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];
    [sm onDidEnterBackground];

    // iOS triggers expirationHandler early at 7s -> must release overlay grace BEFORE OS freezes process
    now += 7.0;
    SLStreamBackgroundTransition *expired = [sm onBackgroundTaskExpired];
    assert(expired.didTransition);
    assert(expired.state == SLStreamBackgroundStateBackgroundStopping);
    assert((expired.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
    assert((expired.actions & SLStreamBackgroundActionReleaseOverlayGrace) != 0);
    assert((expired.actions & SLStreamBackgroundActionBeginTeardown) != 0);

    SLStreamBackgroundTransition *stopped = [sm onStopComplete];
    assert(stopped.state == SLStreamBackgroundStateBackgroundSuspended);

    // Foreground returns after > 300s (5 min TTL expired) -> Exiting quietly
    now = sm.suspendedAt + 300.1;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.didTransition);
    assert(fg.state == SLStreamBackgroundStateExiting);
    assert((fg.actions & SLStreamBackgroundActionExitStream) != 0);
    assert((fg.actions & SLStreamBackgroundActionStartResume) == 0);
}

static void CheckForegroundReturnDuringBackgroundStoppingIsSerialized(void) {
    // Hard Invariant #1: NEVER start a new connection while BackgroundStopping is in progress.
    NSTimeInterval now = 4000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];
    [sm onDidEnterBackground];
    now += 20.0;
    [sm onGraceTimeout];
    assert(sm.state == SLStreamBackgroundStateBackgroundStopping);

    // User returns to foreground BEFORE LiStopConnection completes!
    now += 0.2;
    SLStreamBackgroundTransition *fgDuringStop = [sm onDidEnterForeground];
    assert(!fgDuringStop.didTransition);
    assert(fgDuringStop.state == SLStreamBackgroundStateBackgroundStopping);
    assert(sm.pendingForegroundResume);
    assert((fgDuringStop.actions & SLStreamBackgroundActionStartResume) == 0);
    assert((fgDuringStop.actions & SLStreamBackgroundActionShowResumeOverlay) != 0);

    // Only when onStopComplete arrives does Resuming start
    now += 0.3;
    SLStreamBackgroundTransition *stopDone = [sm onStopComplete];
    assert(stopDone.didTransition);
    assert(stopDone.state == SLStreamBackgroundStateResuming);
    assert(!sm.pendingForegroundResume);
    assert((stopDone.actions & SLStreamBackgroundActionStartResume) != 0);

    // Now test foreground return -> background AGAIN before onStopComplete
    [sm onConnected];
    [sm onDidEnterBackground];
    now += 20.0;
    [sm onGraceTimeout];
    [sm onDidEnterForeground];
    assert(sm.pendingForegroundResume);
    SLStreamBackgroundTransition *bgAgain = [sm onDidEnterBackground];
    assert(bgAgain.state == SLStreamBackgroundStateBackgroundStopping);
    assert(!sm.pendingForegroundResume);
    SLStreamBackgroundTransition *stopDoneBg = [sm onStopComplete];
    assert(stopDoneBg.state == SLStreamBackgroundStateBackgroundSuspended);
    assert((stopDoneBg.actions & SLStreamBackgroundActionStartResume) == 0);

    // Now test foreground return during BackgroundStopping when TTL already exceeded (>300s)
    SLStreamBackgroundStateMachine *smLate = MakeMachine(&now);
    [smLate onConnected];
    [smLate onDidEnterBackground];
    now += 20.0;
    [smLate onGraceTimeout];
    now += 350.0; // frozen > 5 min
    SLStreamBackgroundTransition *lateFg = [smLate onDidEnterForeground];
    assert(lateFg.state == SLStreamBackgroundStateBackgroundStopping);
    assert(smLate.pendingForegroundResume);
    SLStreamBackgroundTransition *lateStop = [smLate onStopComplete];
    assert(lateStop.state == SLStreamBackgroundStateExiting);
    assert((lateStop.actions & SLStreamBackgroundActionExitStream) != 0);
    assert((lateStop.actions & SLStreamBackgroundActionStartResume) == 0);
}

static void CheckBackgroundDisconnectSuppressesErrorPopups(void) {
    // Hard Invariant #2: Disconnect in BackgroundGrace / BackgroundStopping / BackgroundSuspended
    // suppresses error popups and allows smooth auto-resume on return.
    NSTimeInterval now = 5000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];
    [sm onDidEnterBackground];
    assert(sm.state == SLStreamBackgroundStateBackgroundGrace);

    // Host drops connection during grace -> suppress error, release overlay grace, tear down cleanly
    SLStreamBackgroundTransition *term = [sm onConnectionTerminated];
    assert(term.didTransition);
    assert(term.errorSuppressed);
    assert(term.state == SLStreamBackgroundStateBackgroundStopping);
    assert((term.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
    assert((term.actions & SLStreamBackgroundActionReleaseOverlayGrace) != 0);
    assert((term.actions & SLStreamBackgroundActionBeginTeardown) != 0);

    // Additional termination / failure callbacks while stopping or suspended remain suppressed
    SLStreamBackgroundTransition *termStopping = [sm onConnectionTerminated];
    assert(termStopping.errorSuppressed);
    assert(termStopping.state == SLStreamBackgroundStateBackgroundStopping);

    [sm onStopComplete];
    assert(sm.state == SLStreamBackgroundStateBackgroundSuspended);

    SLStreamBackgroundTransition *termSuspended = [sm onConnectionTerminated];
    assert(termSuspended.errorSuppressed);
    assert(termSuspended.state == SLStreamBackgroundStateBackgroundSuspended);

    SLStreamBackgroundTransition *failSuspended = [sm onResumeFailed];
    assert(failSuspended.errorSuppressed);
    assert(failSuspended.state == SLStreamBackgroundStateBackgroundSuspended);

    // Returning within 5 min smoothly auto-resumes!
    now += 45.0;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.state == SLStreamBackgroundStateResuming);
    assert((fg.actions & SLStreamBackgroundActionStartResume) != 0);

    // Contrast: disconnect in foreground Active does NOT suppress error
    [sm onConnected];
    SLStreamBackgroundTransition *activeTerm = [sm onConnectionTerminated];
    assert(!activeTerm.errorSuppressed);
    assert(activeTerm.state == SLStreamBackgroundStateActive);
}

static void CheckConnectingAndResumingEdgeCasesAndErrorOverlay(void) {
    NSTimeInterval now = 6000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);

    // Background before initial connection finishes -> BackgroundStopping -> BackgroundSuspended
    SLStreamBackgroundTransition *bgConn = [sm onDidEnterBackground];
    assert(bgConn.didTransition);
    assert(bgConn.state == SLStreamBackgroundStateBackgroundStopping);
    assert((bgConn.actions & SLStreamBackgroundActionBeginTeardown) != 0);

    SLStreamBackgroundTransition *stopConn = [sm onStopComplete];
    assert(stopConn.state == SLStreamBackgroundStateBackgroundSuspended);

    // Return within TTL -> Resuming
    now += 15.0;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.state == SLStreamBackgroundStateResuming);

    // Background again while Resuming -> BackgroundStopping
    SLStreamBackgroundTransition *bgResuming = [sm onDidEnterBackground];
    assert(bgResuming.state == SLStreamBackgroundStateBackgroundStopping);
    assert((bgResuming.actions & SLStreamBackgroundActionBeginTeardown) != 0);
    [sm onStopComplete];
    assert(sm.state == SLStreamBackgroundStateBackgroundSuspended);

    // Return -> Resuming -> Reconnect error -> ErrorOverlay -> Retry -> Connected
    now += 10.0;
    [sm onDidEnterForeground];
    assert(sm.state == SLStreamBackgroundStateResuming);

    SLStreamBackgroundTransition *err = [sm onResumeFailed];
    assert(err.didTransition);
    assert(!err.errorSuppressed);
    assert(err.state == SLStreamBackgroundStateErrorOverlay);
    assert((err.actions & SLStreamBackgroundActionShowErrorOverlay) != 0);

    // Background from ErrorOverlay -> BackgroundSuspended (no teardown needed)
    now += 5.0;
    SLStreamBackgroundTransition *bgErr = [sm onDidEnterBackground];
    assert(bgErr.state == SLStreamBackgroundStateBackgroundSuspended);
    assert((bgErr.actions & SLStreamBackgroundActionBeginTeardown) == 0);

    // Return -> Resuming -> ConnectionTerminated -> ErrorOverlay -> Retry -> Active
    now += 5.0;
    [sm onDidEnterForeground];
    SLStreamBackgroundTransition *resTerm = [sm onConnectionTerminated];
    assert(resTerm.state == SLStreamBackgroundStateErrorOverlay);
    assert((resTerm.actions & SLStreamBackgroundActionShowErrorOverlay) != 0);

    SLStreamBackgroundTransition *retry = [sm onRetryRequested];
    assert(retry.didTransition);
    assert(retry.state == SLStreamBackgroundStateResuming);
    assert((retry.actions & SLStreamBackgroundActionStartResume) != 0);

    SLStreamBackgroundTransition *ok = [sm onConnected];
    assert(ok.state == SLStreamBackgroundStateActive);
    assert((ok.actions & SLStreamBackgroundActionHideResumeOverlay) != 0);
}

static void CheckExplicitUserExitFromAllStates(void) {
    NSArray<NSNumber *> *targetStates = @[
        @(SLStreamBackgroundStateConnecting),
        @(SLStreamBackgroundStateActive),
        @(SLStreamBackgroundStateBackgroundGrace),
        @(SLStreamBackgroundStateBackgroundStopping),
        @(SLStreamBackgroundStateBackgroundSuspended),
        @(SLStreamBackgroundStateResuming),
        @(SLStreamBackgroundStateErrorOverlay),
    ];

    for (NSNumber *stateNum in targetStates) {
        NSTimeInterval now = 7000.0;
        SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
        SLStreamBackgroundState target = (SLStreamBackgroundState)stateNum.integerValue;
        switch (target) {
            case SLStreamBackgroundStateConnecting:
                break;
            case SLStreamBackgroundStateActive:
                [sm onConnected];
                break;
            case SLStreamBackgroundStateBackgroundGrace:
                [sm onConnected];
                [sm onDidEnterBackground];
                break;
            case SLStreamBackgroundStateBackgroundStopping:
                [sm onConnected];
                [sm onDidEnterBackground];
                [sm onGraceTimeout];
                break;
            case SLStreamBackgroundStateBackgroundSuspended:
                [sm onConnected];
                [sm onDidEnterBackground];
                [sm onGraceTimeout];
                [sm onStopComplete];
                break;
            case SLStreamBackgroundStateResuming:
                [sm onConnected];
                [sm onDidEnterBackground];
                [sm onGraceTimeout];
                [sm onStopComplete];
                [sm onDidEnterForeground];
                break;
            case SLStreamBackgroundStateErrorOverlay:
                [sm onConnected];
                [sm onDidEnterBackground];
                [sm onGraceTimeout];
                [sm onStopComplete];
                [sm onDidEnterForeground];
                [sm onResumeFailed];
                break;
            case SLStreamBackgroundStateExiting:
                break;
        }
        assert(sm.state == target);

        SLStreamBackgroundTransition *exitT = [sm onUserExit];
        assert(exitT.didTransition);
        assert(exitT.state == SLStreamBackgroundStateExiting);
        assert((exitT.actions & SLStreamBackgroundActionExitStream) != 0);
        assert(exitT.errorSuppressed);
        if (target == SLStreamBackgroundStateBackgroundGrace) {
            assert((exitT.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
        }

        // Subsequent events after Exiting are no-ops
        assert(![sm onUserExit].didTransition);
        assert(![sm onDidEnterForeground].didTransition);
        assert(![sm onStopComplete].didTransition);
        assert([sm onConnectionTerminated].errorSuppressed);
        assert(sm.state == SLStreamBackgroundStateExiting);
    }
}

static void CheckOverlayGraceDeferral(void) {
    NSString *suiteName = [NSString stringWithFormat:@"com.sidelantern.test.bgresume.%@", NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
    [defaults setBool:YES forKey:@"SideLanternTailscaleEnabled"];
    [defaults setBool:YES forKey:@"SideLanternEasyTierEnabled"];
    [defaults setObject:@[@"tcp://127.0.0.1:11010"] forKey:@"SideLanternEasyTierCustomPeers"];

    // 1. TailscaleManager grace deferral
    TailscaleManager *ts = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
    assert(ts.enabled);
    assert(!ts.needsRecovery);
    assert(!ts.isStreamBackgroundGraceActive);

    // Without grace: entering background marks needsRecovery immediately
    [ts handleDidEnterBackground];
    assert(ts.needsRecovery);

    // Fresh instance with grace armed BEFORE DidEnterBackground (observer-order proof!)
    TailscaleManager *tsGrace = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
    [tsGrace beginStreamBackgroundGrace];
    assert(tsGrace.isStreamBackgroundGraceActive);
    [tsGrace handleDidEnterBackground];
    assert(!tsGrace.needsRecovery);

    // Tier 1 return before expiry: foreground clears deferred flag, needsRecovery stays NO
    [tsGrace handleWillEnterForeground];
    assert(!tsGrace.needsRecovery);
    [tsGrace endStreamBackgroundGraceWithStillInBackground:NO];
    assert(!tsGrace.isStreamBackgroundGraceActive);
    assert(!tsGrace.needsRecovery);

    // Tier 2 expiry while still in background: endStreamBackgroundGraceWithStillInBackground:YES sets needsRecovery
    [tsGrace beginStreamBackgroundGrace];
    [tsGrace handleDidEnterBackground];
    assert(!tsGrace.needsRecovery);
    [tsGrace endStreamBackgroundGraceWithStillInBackground:YES];
    assert(!tsGrace.isStreamBackgroundGraceActive);
    assert(tsGrace.needsRecovery);

    // 2. SLEasyTierManager grace deferral
    SLNetworkRouter *router = [[SLNetworkRouter alloc] initWithUserDefaults:defaults];
    SLFakeEasyTierSecretStore *secretStore = [[SLFakeEasyTierSecretStore alloc] init];
    SLEasyTierManager *et = [[SLEasyTierManager alloc] initWithUserDefaults:defaults
                                                                secretStore:secretStore
                                                                     router:router
                                                      enableSystemObservers:NO];
    assert(et.enabled);
    assert(!et.needsRecovery);
    assert(!et.isStreamBackgroundGraceActive);

    // Without grace: entering background marks needsRecovery immediately
    [et handleDidEnterBackground];
    assert(et.needsRecovery);

    // With grace armed BEFORE DidEnterBackground: deferred!
    SLEasyTierManager *etGrace = [[SLEasyTierManager alloc] initWithUserDefaults:defaults
                                                                     secretStore:secretStore
                                                                          router:router
                                                           enableSystemObservers:NO];
    [etGrace beginStreamBackgroundGrace];
    assert(etGrace.isStreamBackgroundGraceActive);
    [etGrace handleDidEnterBackground];
    assert(!etGrace.needsRecovery);

    // Tier 1 foreground return skips recovery
    [etGrace handleWillEnterForeground];
    assert(!etGrace.needsRecovery);
    [etGrace endStreamBackgroundGraceWithStillInBackground:NO];
    assert(!etGrace.isStreamBackgroundGraceActive);
    assert(!etGrace.needsRecovery);

    // Tier 2 grace expiry while still in background marks needsRecovery
    [etGrace beginStreamBackgroundGrace];
    [etGrace handleDidEnterBackground];
    assert(!etGrace.needsRecovery);
    [etGrace endStreamBackgroundGraceWithStillInBackground:YES];
    assert(!etGrace.isStreamBackgroundGraceActive);
    assert(etGrace.needsRecovery);

    [defaults removePersistentDomainForName:suiteName];
}

// Regression test for P1-1: Early expirationHandler -> OS freeze before onStopComplete
// must release overlay grace immediately so TailscaleManager and SLEasyTierManager mark needsRecovery = YES.
static void CheckEarlyExpirationOverlayFreezeRecovery(void) {
    NSString *suiteName = [NSString stringWithFormat:@"com.sidelantern.test.bgresume.freeze.%@", NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
    [defaults setBool:YES forKey:@"SideLanternTailscaleEnabled"];
    [defaults setBool:YES forKey:@"SideLanternEasyTierEnabled"];
    [defaults setObject:@[@"tcp://127.0.0.1:11010"] forKey:@"SideLanternEasyTierCustomPeers"];

    NSTimeInterval now = 8000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];

    TailscaleManager *ts = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
    SLNetworkRouter *router = [[SLNetworkRouter alloc] initWithUserDefaults:defaults];
    SLFakeEasyTierSecretStore *secretStore = [[SLFakeEasyTierSecretStore alloc] init];
    SLEasyTierManager *et = [[SLEasyTierManager alloc] initWithUserDefaults:defaults
                                                                secretStore:secretStore
                                                                     router:router
                                                      enableSystemObservers:NO];

    // Arm grace on Active and enter background
    [ts beginStreamBackgroundGrace];
    [et beginStreamBackgroundGrace];
    [ts handleDidEnterBackground];
    [et handleDidEnterBackground];
    [sm onDidEnterBackground];
    assert(sm.state == SLStreamBackgroundStateBackgroundGrace);
    assert(!ts.needsRecovery);
    assert(!et.needsRecovery);

    // iOS fires expirationHandler early at 7s -> BackgroundStopping emits ReleaseOverlayGrace immediately
    now += 7.0;
    SLStreamBackgroundTransition *expired = [sm onBackgroundTaskExpired];
    assert(expired.state == SLStreamBackgroundStateBackgroundStopping);
    assert((expired.actions & SLStreamBackgroundActionReleaseOverlayGrace) != 0);

    // StreamFrameViewController applies ReleaseOverlayGrace with stillInBackground = YES (state == BackgroundStopping)
    BOOL stillInBackground = (expired.state == SLStreamBackgroundStateBackgroundStopping) ||
                             (expired.state == SLStreamBackgroundStateBackgroundSuspended);
    assert(stillInBackground);
    [ts endStreamBackgroundGraceWithStillInBackground:stillInBackground];
    [et endStreamBackgroundGraceWithStillInBackground:stillInBackground];
    assert(ts.needsRecovery);
    assert(et.needsRecovery);

    // OS freezes process for 4 minutes BEFORE onStopComplete runs; user returns to foreground.
    // Even if WillEnterForeground clears _deferredBackgroundSuspend, _needsRecovery was ALREADY latched YES!
    now += 240.0;
    SLStreamBackgroundTransition *fg = [sm onDidEnterForeground];
    assert(fg.state == SLStreamBackgroundStateBackgroundStopping);
    assert(sm.pendingForegroundResume);
    assert(ts.needsRecovery);
    assert(et.needsRecovery);

    // Teardown completes -> Resuming starts with needsRecovery still YES so overlay recovers before serverinfo!
    SLStreamBackgroundTransition *stopDone = [sm onStopComplete];
    assert(stopDone.state == SLStreamBackgroundStateResuming);
    assert((stopDone.actions & SLStreamBackgroundActionStartResume) != 0);
    assert(ts.needsRecovery);
    assert(et.needsRecovery);

    [defaults removePersistentDomainForName:suiteName];
}

// Regression test for P1-4: onConnected returns didTransition == NO in BackgroundGrace / ErrorOverlay /
// BackgroundStopping / BackgroundSuspended / Exiting / Active, and emits HideResumeOverlay on Resuming -> Active.
static void CheckOnConnectedTransitionGuards(void) {
    NSTimeInterval now = 9000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);

    // Connecting -> Active
    SLStreamBackgroundTransition *t1 = [sm onConnected];
    assert(t1.didTransition);
    assert(t1.state == SLStreamBackgroundStateActive);
    assert(t1.actions == SLStreamBackgroundActionNone);

    // Duplicate onConnected in Active is a no-op
    SLStreamBackgroundTransition *dupActive = [sm onConnected];
    assert(!dupActive.didTransition);
    assert(dupActive.actions == SLStreamBackgroundActionNone);

    // onConnected in BackgroundGrace must NOT transition or start helpers
    [sm onDidEnterBackground];
    assert(sm.state == SLStreamBackgroundStateBackgroundGrace);
    SLStreamBackgroundTransition *inGrace = [sm onConnected];
    assert(!inGrace.didTransition);
    assert(inGrace.state == SLStreamBackgroundStateBackgroundGrace);
    assert(inGrace.actions == SLStreamBackgroundActionNone);

    // onConnected in BackgroundStopping must NOT transition
    now += 20.0;
    [sm onGraceTimeout];
    assert(sm.state == SLStreamBackgroundStateBackgroundStopping);
    SLStreamBackgroundTransition *inStopping = [sm onConnected];
    assert(!inStopping.didTransition);
    assert(inStopping.state == SLStreamBackgroundStateBackgroundStopping);

    // onConnected in BackgroundSuspended must NOT transition
    [sm onStopComplete];
    assert(sm.state == SLStreamBackgroundStateBackgroundSuspended);
    SLStreamBackgroundTransition *inSuspended = [sm onConnected];
    assert(!inSuspended.didTransition);
    assert(inSuspended.state == SLStreamBackgroundStateBackgroundSuspended);

    // Foreground -> Resuming -> onResumeFailed -> ErrorOverlay
    now += 10.0;
    [sm onDidEnterForeground];
    assert(sm.state == SLStreamBackgroundStateResuming);
    [sm onResumeFailed];
    assert(sm.state == SLStreamBackgroundStateErrorOverlay);

    // onConnected in ErrorOverlay must NOT transition
    SLStreamBackgroundTransition *inError = [sm onConnected];
    assert(!inError.didTransition);
    assert(inError.state == SLStreamBackgroundStateErrorOverlay);
    assert(inError.actions == SLStreamBackgroundActionNone);

    // Retry -> Resuming -> onConnected -> Active with HideResumeOverlay!
    [sm onRetryRequested];
    assert(sm.state == SLStreamBackgroundStateResuming);
    SLStreamBackgroundTransition *resumed = [sm onConnected];
    assert(resumed.didTransition);
    assert(resumed.state == SLStreamBackgroundStateActive);
    assert((resumed.actions & SLStreamBackgroundActionHideResumeOverlay) != 0);

    // onConnected in Exiting must NOT transition
    [sm onUserExit];
    assert(sm.state == SLStreamBackgroundStateExiting);
    SLStreamBackgroundTransition *inExiting = [sm onConnected];
    assert(!inExiting.didTransition);
    assert(inExiting.state == SLStreamBackgroundStateExiting);
}

// Regression test for P1-5: Secondary connectionTerminated / stageFailed / launchFailed in ErrorOverlay
// must be suppressed so they never pop a fatal UIAlertController over the Retry/Exit overlay.
static void CheckErrorOverlaySuppressesSecondaryCallbacks(void) {
    NSTimeInterval now = 10000.0;
    SLStreamBackgroundStateMachine *sm = MakeMachine(&now);
    [sm onConnected];
    [sm onDidEnterBackground];
    now += 20.0;
    [sm onGraceTimeout];
    [sm onStopComplete];
    now += 15.0;
    [sm onDidEnterForeground];
    assert(sm.state == SLStreamBackgroundStateResuming);

    // Primary resume failure enters ErrorOverlay (error NOT suppressed; shows ErrorOverlay)
    SLStreamBackgroundTransition *primary = [sm onResumeFailed];
    assert(primary.didTransition);
    assert(!primary.errorSuppressed);
    assert(primary.state == SLStreamBackgroundStateErrorOverlay);
    assert((primary.actions & SLStreamBackgroundActionShowErrorOverlay) != 0);
    assert(sm.shouldSuppressDisconnectError);

    // Secondary connectionTerminated in ErrorOverlay MUST be suppressed (no fatal alert!)
    SLStreamBackgroundTransition *secTerm = [sm onConnectionTerminated];
    assert(!secTerm.didTransition);
    assert(secTerm.errorSuppressed);
    assert(secTerm.state == SLStreamBackgroundStateErrorOverlay);
    assert(secTerm.actions == SLStreamBackgroundActionNone);

    // Secondary onResumeFailed (stageFailed / launchFailed) in ErrorOverlay MUST be suppressed
    SLStreamBackgroundTransition *secFail = [sm onResumeFailed];
    assert(!secFail.didTransition);
    assert(secFail.errorSuppressed);
    assert(secFail.state == SLStreamBackgroundStateErrorOverlay);
    assert(secFail.actions == SLStreamBackgroundActionNone);

    // Retry still recovers cleanly out of ErrorOverlay
    SLStreamBackgroundTransition *retry = [sm onRetryRequested];
    assert(retry.didTransition);
    assert(retry.state == SLStreamBackgroundStateResuming);
    assert(!sm.shouldSuppressDisconnectError);
}

// Regression test for P0-2: SLStreamAttemptCallbackProxy fences stale callbacks by attempt generation.
@interface SLFakeAttemptCallbackReceiver : NSObject <SLStreamAttemptCallbackReceiver>
@property (nonatomic) NSUInteger currentGeneration;
@property (nonatomic) NSInteger callbackCount;
@property (nonatomic) NSUInteger lastGeneration;
@property (nonatomic, copy) NSString *lastCallbackName;
@end

@implementation SLFakeAttemptCallbackReceiver
- (BOOL)isStreamAttemptGenerationCurrent:(NSUInteger)generation {
    return self.currentGeneration == generation;
}
- (void)record:(NSString *)name generation:(NSUInteger)generation {
    self.callbackCount++;
    self.lastGeneration = generation;
    self.lastCallbackName = name;
}
- (void)connectionStartedForGeneration:(NSUInteger)generation { [self record:@"connectionStarted" generation:generation]; }
- (void)connectionTerminated:(int)errorCode forGeneration:(NSUInteger)generation { (void)errorCode; [self record:@"connectionTerminated" generation:generation]; }
- (void)stageStarting:(const char *)stageName forGeneration:(NSUInteger)generation { (void)stageName; [self record:@"stageStarting" generation:generation]; }
- (void)stageComplete:(const char *)stageName forGeneration:(NSUInteger)generation { (void)stageName; [self record:@"stageComplete" generation:generation]; }
- (void)stageFailed:(const char *)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags forGeneration:(NSUInteger)generation {
    (void)stageName; (void)errorCode; (void)portTestFlags;
    [self record:@"stageFailed" generation:generation];
}
- (void)launchFailed:(NSString *)message forGeneration:(NSUInteger)generation { (void)message; [self record:@"launchFailed" generation:generation]; }
- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor forGeneration:(NSUInteger)generation {
    (void)controllerNumber; (void)lowFreqMotor; (void)highFreqMotor;
    [self record:@"rumble" generation:generation];
}
- (void)connectionStatusUpdate:(int)status forGeneration:(NSUInteger)generation { (void)status; [self record:@"connectionStatusUpdate" generation:generation]; }
- (void)setHdrMode:(bool)enabled forGeneration:(NSUInteger)generation { (void)enabled; [self record:@"setHdrMode" generation:generation]; }
- (void)rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger forGeneration:(NSUInteger)generation {
    (void)controllerNumber; (void)leftTrigger; (void)rightTrigger;
    [self record:@"rumbleTriggers" generation:generation];
}
- (void)setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz forGeneration:(NSUInteger)generation {
    (void)controllerNumber; (void)motionType; (void)reportRateHz;
    [self record:@"setMotionEventState" generation:generation];
}
- (void)setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b forGeneration:(NSUInteger)generation {
    (void)controllerNumber; (void)r; (void)g; (void)b;
    [self record:@"setControllerLed" generation:generation];
}
- (void)videoContentShownForGeneration:(NSUInteger)generation { [self record:@"videoContentShown" generation:generation]; }
- (void)videoSizeChangedWithWidth:(int)width height:(int)height forGeneration:(NSUInteger)generation {
    (void)width; (void)height;
    [self record:@"videoSizeChanged" generation:generation];
}
- (void)relayBitrateCappedFromBitrate:(int)originalBitrateKbps toBitrate:(int)cappedBitrateKbps forGeneration:(NSUInteger)generation {
    (void)originalBitrateKbps; (void)cappedBitrateKbps;
    [self record:@"relayBitrateCapped" generation:generation];
}
@end

static void CheckStreamAttemptCallbackProxyGenerationFencing(void) {
    SLFakeAttemptCallbackReceiver *receiver = [[SLFakeAttemptCallbackReceiver alloc] init];
    receiver.currentGeneration = 1;

    SLStreamAttemptCallbackProxy *proxyGen1 = [[SLStreamAttemptCallbackProxy alloc] initWithReceiver:receiver attemptGeneration:1];
    SLStreamAttemptCallbackProxy *proxyGen2 = [[SLStreamAttemptCallbackProxy alloc] initWithReceiver:receiver attemptGeneration:2];
    assert(proxyGen1.attemptGeneration == 1);
    assert(proxyGen2.attemptGeneration == 2);

    // Gen 1 active: gen 1 delivers, gen 2 dropped
    [proxyGen1 connectionStarted];
    assert(receiver.callbackCount == 1);
    assert(receiver.lastGeneration == 1);
    assert([receiver.lastCallbackName isEqualToString:@"connectionStarted"]);

    [proxyGen2 connectionStarted];
    assert(receiver.callbackCount == 1);

    // Advance to gen 2 (simulating teardown + Tier 2 auto-resume)
    receiver.currentGeneration = 2;

    // EVERY callback from stale gen 1 must be fenced out
    [proxyGen1 connectionStarted];
    [proxyGen1 connectionTerminated:-1];
    [proxyGen1 stageStarting:"RTSP handshake"];
    [proxyGen1 stageComplete:"RTSP handshake"];
    [proxyGen1 stageFailed:"RTSP handshake" withError:-1 portTestFlags:0];
    [proxyGen1 launchFailed:@"stale error"];
    [proxyGen1 rumble:0 lowFreqMotor:1 highFreqMotor:1];
    [proxyGen1 connectionStatusUpdate:1];
    [proxyGen1 setHdrMode:true];
    [proxyGen1 rumbleTriggers:0 leftTrigger:1 rightTrigger:1];
    [proxyGen1 setMotionEventState:0 motionType:1 reportRateHz:100];
    [proxyGen1 setControllerLed:0 r:1 g:2 b:3];
    [proxyGen1 videoContentShown];
    [proxyGen1 videoSizeChangedWithWidth:1920 height:1080];
    [proxyGen1 relayBitrateCappedFromBitrate:20000 toBitrate:8000];
    assert(receiver.callbackCount == 1);

    // Gen 2 callbacks deliver cleanly
    [proxyGen2 connectionStarted];
    assert(receiver.callbackCount == 2);
    assert(receiver.lastGeneration == 2);
    [proxyGen2 videoContentShown];
    assert(receiver.callbackCount == 3);
    assert([receiver.lastCallbackName isEqualToString:@"videoContentShown"]);
    [proxyGen2 relayBitrateCappedFromBitrate:20000 toBitrate:8000];
    assert(receiver.callbackCount == 4);
    assert([receiver.lastCallbackName isEqualToString:@"relayBitrateCapped"]);

    // Weak receiver safety after deallocation
    @autoreleasepool {
        SLFakeAttemptCallbackReceiver *ephemeral = [[SLFakeAttemptCallbackReceiver alloc] init];
        ephemeral.currentGeneration = 5;
        SLStreamAttemptCallbackProxy *weakProxy = [[SLStreamAttemptCallbackProxy alloc] initWithReceiver:ephemeral attemptGeneration:5];
        [weakProxy connectionStarted];
        assert(ephemeral.callbackCount == 1);
        ephemeral = nil;
        [weakProxy connectionTerminated:-1];
    }
}

// Regression test for P0-3: StreamConfiguration NSCopying isolates per-attempt mutations.
static void CheckStreamConfigurationCopyIsolation(void) {
    StreamConfiguration *orig = [[StreamConfiguration alloc] init];
    orig.host = @"100.64.0.10:47989";
    orig.httpsPort = 47984;
    orig.appVersion = @"7.1.431.-1";
    orig.gfeVersion = @"3.23.0.74";
    orig.appID = @"881448767";
    orig.appName = @"Desktop";
    orig.sideLanternMode = @"virtual";
    orig.manualVideoEnabled = YES;
    orig.remoteRoute = YES;
    orig.remoteTargetIP = @"100.64.0.10";
    orig.relayBitrateCapped = NO;
    orig.savedTargetRemoteBitrateKbps = 25000;
    orig.rtspSessionUrl = @"rtsp://100.64.0.10:48010";
    orig.width = 1920;
    orig.height = 1080;
    orig.frameRate = 60;
    orig.bitRate = 25000;
    orig.riKeyId = 42;
    orig.riKey = [NSData dataWithBytes:"0123456789ABCDEF" length:16];
    orig.serverCert = [NSData dataWithBytes:"CERT" length:4];
    orig.useFramePacing = YES;

    StreamConfiguration *copy = [orig copy];
    assert(copy != orig);
    assert([copy.host isEqualToString:orig.host]);
    assert(copy.httpsPort == orig.httpsPort);
    assert([copy.appVersion isEqualToString:orig.appVersion]);
    assert([copy.gfeVersion isEqualToString:orig.gfeVersion]);
    assert([copy.appID isEqualToString:orig.appID]);
    assert([copy.appName isEqualToString:orig.appName]);
    assert([copy.sideLanternMode isEqualToString:orig.sideLanternMode]);
    assert(copy.manualVideoEnabled == orig.manualVideoEnabled);
    assert(copy.remoteRoute == orig.remoteRoute);
    assert([copy.remoteTargetIP isEqualToString:orig.remoteTargetIP]);
    assert(copy.relayBitrateCapped == orig.relayBitrateCapped);
    assert(copy.savedTargetRemoteBitrateKbps == orig.savedTargetRemoteBitrateKbps);
    assert([copy.rtspSessionUrl isEqualToString:orig.rtspSessionUrl]);
    assert(copy.width == orig.width && copy.height == orig.height);
    assert(copy.frameRate == orig.frameRate && copy.bitRate == orig.bitRate);
    assert(copy.riKeyId == orig.riKeyId);
    assert([copy.riKey isEqualToData:orig.riKey]);
    assert([copy.serverCert isEqualToData:orig.serverCert]);
    assert(copy.useFramePacing == orig.useFramePacing);

    // Mutating the copy must never affect the original
    copy.riKeyId = 9999;
    copy.riKey = [NSData dataWithBytes:"FEDCBA9876543210" length:16];
    copy.appVersion = @"9.9.9.-1";
    copy.gfeVersion = nil;
    copy.rtspSessionUrl = @"rtsp://changed";
    copy.sideLanternMode = nil;
    copy.manualVideoEnabled = NO;
    copy.remoteTargetIP = @"100.64.0.99";
    copy.relayBitrateCapped = YES;
    copy.savedTargetRemoteBitrateKbps = 15000;
    copy.bitRate = 8000;

    assert(orig.riKeyId == 42);
    assert([orig.riKey isEqualToData:[NSData dataWithBytes:"0123456789ABCDEF" length:16]]);
    assert([orig.appVersion isEqualToString:@"7.1.431.-1"]);
    assert([orig.gfeVersion isEqualToString:@"3.23.0.74"]);
    assert([orig.rtspSessionUrl isEqualToString:@"rtsp://100.64.0.10:48010"]);
    assert([orig.sideLanternMode isEqualToString:@"virtual"]);
    assert(orig.manualVideoEnabled == YES);
    assert([orig.remoteTargetIP isEqualToString:@"100.64.0.10"]);
    assert(orig.relayBitrateCapped == NO);
    assert(orig.savedTargetRemoteBitrateKbps == 25000);
    assert(orig.bitRate == 25000);
}

// Source-level invariant verification for P0-1, P0-3, P1-2, P1-3, P2-1, P2-2, P2-3 & iOS constraints.
static void CheckSourceLevelSafetyInvariants(NSString *iosRoot) {
    NSError *err = nil;
    NSString *connectionSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Stream/Connection.m"]
                                                        encoding:NSUTF8StringEncoding
                                                           error:&err];
    assert(connectionSrc != nil && err == nil);
    // P0-1: Connection.main fences against _terminateState / isCancelled under initLock before LiStartConnection
    assert([connectionSrc containsString:@"shouldAbort = (_terminateState != 0 || self.isCancelled)"]);
    assert([connectionSrc containsString:@"[self cancel];"]);
    assert([connectionSrc containsString:@"[self->_renderer stop];"]);
    // P1-3: resumeAudioFromBackground reactivates AVAudioSession
    assert([connectionSrc containsString:@"setCategory:AVAudioSessionCategoryPlayback"]);
    assert([connectionSrc containsString:@"setActive:YES error:&activeError"]);

    NSString *rendererSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Stream/VideoDecoderRenderer.m"]
                                                      encoding:NSUTF8StringEncoding
                                                         error:&err];
    assert(rendererSrc != nil && err == nil);
    // P1-2: VideoDecoderRenderer.stop flushes & removes displayLayer and releases formatDesc (+ dealloc)
    assert([rendererSrc containsString:@"[self->displayLayer flushAndRemoveImage];"]);
    assert([rendererSrc containsString:@"[self->displayLayer removeFromSuperlayer];"]);
    assert([rendererSrc containsString:@"- (void)dealloc"]);

    NSString *streamManSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/Stream/StreamManager.m"]
                                                       encoding:NSUTF8StringEncoding
                                                          error:&err];
    assert(streamManSrc != nil && err == nil);
    // P0-3: StreamManager copies config and cancels active HTTP requests on stop
    assert([streamManSrc containsString:@"_config = [config copy];"]);
    assert([streamManSrc containsString:@"[httpManager cancelActiveRequests];"]);
    // P2-1: /resume -> /launch fallback on 503/400
    assert([streamManSrc containsString:@"resumeResp.statusCode == 503 || resumeResp.statusCode == 400"]);

    NSString *streamVcSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/ViewControllers/StreamFrameViewController.m"]
                                                      encoding:NSUTF8StringEncoding
                                                         error:&err];
    assert(streamVcSrc != nil && err == nil);
    // P0-2: generation proxy used
    assert([streamVcSrc containsString:@"SLStreamAttemptCallbackProxy"]);
    // P1-4: onConnected transition checked & applied
    assert([streamVcSrc containsString:@"SLStreamBackgroundTransition *transition = [self->_backgroundStateMachine onConnected];"]);
    // P2-2: expirationHandler uses dispatch_sync when off-main
    assert([streamVcSrc containsString:@"dispatch_sync(dispatch_get_main_queue(), expireBlock);"]);
    assert(![streamVcSrc containsString:@"keyboardLayoutGuide"]);

    NSString *settingsVcSrc = [NSString stringWithContentsOfFile:[iosRoot stringByAppendingPathComponent:@"Limelight/ViewControllers/SettingsViewController.m"]
                                                        encoding:NSUTF8StringEncoding
                                                           error:&err];
    assert(settingsVcSrc != nil && err == nil);
    // P2-3: UIPasteConfiguration accepts NSString types cleanly, zero keyboardLayoutGuide
    assert([settingsVcSrc containsString:@"initWithTypeIdentifiersForAcceptingClass:NSString.class"]);
    assert(![settingsVcSrc containsString:@"keyboardLayoutGuide"]);
}

static void CheckLocalizationKeys(NSString *iosRoot) {
    NSArray<NSString *> *requiredKeys = @[
        @"stream.resume.reconnecting",
        @"stream.resume.failed_title",
        @"stream.resume.failed_detail",
        @"stream.resume.retry",
        @"stream.resume.exit",
    ];
    NSArray<NSString *> *locales = @[@"en.lproj", @"zh-Hans.lproj"];
    for (NSString *locale in locales) {
        NSString *path = [[iosRoot stringByAppendingPathComponent:@"Limelight"]
            stringByAppendingPathComponent:[locale stringByAppendingPathComponent:@"StreamTarget.strings"]];
        NSDictionary<NSString *, NSString *> *strings = [NSDictionary dictionaryWithContentsOfFile:path];
        assert(strings != nil);
        for (NSString *key in requiredKeys) {
            NSString *val = strings[key];
            assert([val isKindOfClass:NSString.class] && val.length > 0);
        }
    }
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        CheckConstantsAndInitialState();
        CheckTier1GraceInstantReturn();
        CheckTier2GraceTimeoutAndAutoResumeWithinTTL();
        CheckEarlyIOSExpirationAndTTLExpiry();
        CheckForegroundReturnDuringBackgroundStoppingIsSerialized();
        CheckBackgroundDisconnectSuppressesErrorPopups();
        CheckConnectingAndResumingEdgeCasesAndErrorOverlay();
        CheckExplicitUserExitFromAllStates();
        CheckOverlayGraceDeferral();
        CheckEarlyExpirationOverlayFreezeRecovery();
        CheckOnConnectedTransitionGuards();
        CheckErrorOverlaySuppressesSecondaryCallbacks();
        CheckStreamAttemptCallbackProxyGenerationFencing();
        CheckStreamConfigurationCopyIsolation();
        if (argc > 1) {
            NSString *iosRoot = [NSString stringWithUTF8String:argv[1]];
            CheckLocalizationKeys(iosRoot);
            CheckSourceLevelSafetyInvariants(iosRoot);
        }
        printf("Background resume state machine, overlay grace, generation fencing, config isolation, and localization checks passed.\n");
    }
    return 0;
}
