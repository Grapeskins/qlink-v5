#import <Foundation/Foundation.h>
#import "SLStreamBackgroundStateMachine.h"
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

    // Grace timer expires at 20s -> BackgroundStopping
    now += 20.0;
    SLStreamBackgroundTransition *timeout = [sm onGraceTimeout];
    assert(timeout.didTransition);
    assert(timeout.state == SLStreamBackgroundStateBackgroundStopping);
    assert((timeout.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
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

    // iOS triggers expirationHandler early at 7s
    now += 7.0;
    SLStreamBackgroundTransition *expired = [sm onBackgroundTaskExpired];
    assert(expired.didTransition);
    assert(expired.state == SLStreamBackgroundStateBackgroundStopping);
    assert((expired.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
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

    // Host drops connection during grace -> suppress error, tear down cleanly
    SLStreamBackgroundTransition *term = [sm onConnectionTerminated];
    assert(term.didTransition);
    assert(term.errorSuppressed);
    assert(term.state == SLStreamBackgroundStateBackgroundStopping);
    assert((term.actions & SLStreamBackgroundActionCancelGraceTimer) != 0);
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
        if (argc > 1) {
            NSString *iosRoot = [NSString stringWithUTF8String:argv[1]];
            CheckLocalizationKeys(iosRoot);
        }
        printf("Background resume state machine, overlay grace, and localization checks passed.\n");
    }
    return 0;
}
