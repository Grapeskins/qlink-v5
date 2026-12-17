#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"
#import "SLNetworkRouter.h"
#import "TailscaleState.h"

@interface FakeMeshProvider : NSObject <SLMeshProvider>
@property (nonatomic, copy) NSString *providerId;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic) SLMeshAuthType authType;
@property (nonatomic) BOOL supportsRelay;
@property (nonatomic) BOOL supportsPeerDiscovery;
@property (nonatomic) NSInteger mtuPacketCap;
@property (nonatomic) NSInteger relayPreferenceRank;
@property (nonatomic) BOOL isAvailable;
@property (nonatomic) BOOL enabled;
@property (nonatomic) SLMeshPhase phase;
@property (nonatomic, copy) NSString *selfIP;
@property (nonatomic, copy) NSArray<SLMeshPeer *> *peers;
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic) BOOL deferSelectCompletion;
@property (nonatomic, copy, nullable) void (^pendingSelectCompletion)(NSString * _Nullable, NSError * _Nullable);
@property (nonatomic) BOOL deferClearCompletion;
@property (nonatomic, copy, nullable) dispatch_block_t pendingClearCompletion;
@property (nonatomic, copy) NSString *connectionMode;
@property (nonatomic) BOOL overlayAddress;
@property (nonatomic, copy) NSString *waitForDirectMode;
@property (nonatomic) BOOL proxiedLoopbackAddress;
@property (nonatomic) NSInteger waitForDirectCallCount;
@end

@implementation FakeMeshProvider
- (instancetype)initWithId:(NSString *)pid rank:(NSInteger)rank events:(NSMutableArray<NSString *> *)events {
    if ((self = [super init])) {
        _providerId = [pid copy];
        _displayName = [pid copy];
        _authType = SLMeshAuthTypeOAuth;
        _supportsRelay = YES;
        _supportsPeerDiscovery = YES;
        _mtuPacketCap = SLMeshDefaultMtuPacketCap;
        _relayPreferenceRank = rank;
        _isAvailable = YES;
        _enabled = YES;
        _phase = SLMeshPhaseRunning;
        _selfIP = @"100.64.0.1";
        _peers = @[];
        _events = events;
        _connectionMode = @"direct";
        _overlayAddress = NO;
        _waitForDirectMode = @"direct";
        _proxiedLoopbackAddress = NO;
        _waitForDirectCallCount = 0;
    }
    return self;
}
- (void)startIfEnabled {}
- (void)setEnabled:(BOOL)enabled completion:(void (^)(NSError * _Nullable))completion { if (completion) completion(nil); }
- (void)recoverIfNeededWithCompletion:(void (^)(NSError * _Nullable))completion { if (completion) completion(nil); }
- (void)refreshPeersWithCompletion:(void (^)(NSError * _Nullable))completion { if (completion) completion(nil); }
- (void)warmupPeers:(NSArray<NSString *> *)ips {}
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs {
    _waitForDirectCallCount++;
    return _waitForDirectMode ?: @"direct";
}
- (NSString *)connectionModeForTargetIP:(NSString *)targetIP { return _connectionMode; }
- (BOOL)isOverlayAddress:(NSString *)addressPortString { return _overlayAddress; }
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable __autoreleasing *)error { return YES; }
- (void)selectTargetIP:(NSString *)targetIP basePort:(NSInteger)basePort completion:(void (^)(NSString * _Nullable, NSError * _Nullable))completion {
    [_events addObject:[NSString stringWithFormat:@"%@:select:%@:%ld", _providerId, targetIP, (long)basePort]];
    if (_deferSelectCompletion) {
        _pendingSelectCompletion = [completion copy];
        return;
    }
    if (completion) completion(@"127.0.0.1", nil);
}
- (void)clearTarget {
    [_events addObject:[NSString stringWithFormat:@"%@:clear", _providerId]];
}
- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion {
    [_events addObject:[NSString stringWithFormat:@"%@:clear", _providerId]];
    if (_deferClearCompletion) {
        _pendingClearCompletion = [completion copy];
        return;
    }
    if (completion) {
        completion();
    }
}
- (BOOL)isProxiedLoopbackAddress:(NSString *)addressPortString { return _proxiedLoopbackAddress; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // 1. Route arbitration priority: LAN > Mesh Direct > Mesh Relay > WAN > Offline
        SLMeshRouteCandidate *tsRelay = [[SLMeshRouteCandidate alloc] initWithProviderId:@"tailscale"
                                                                                    peer:nil
                                                                                  online:YES
                                                                          connectionMode:@"relay"
                                                                                   relay:@"hkg"
                                                                                   rttMs:80
                                                                     relayPreferenceRank:100];
        SLMeshRouteCandidate *etDirect = [[SLMeshRouteCandidate alloc] initWithProviderId:@"easytier"
                                                                                     peer:nil
                                                                                   online:YES
                                                                           connectionMode:@"direct"
                                                                                    relay:nil
                                                                                    rttMs:22
                                                                      relayPreferenceRank:10];
        SLMeshRouteCandidate *tsDirectSlow = [[SLMeshRouteCandidate alloc] initWithProviderId:@"tailscale"
                                                                                         peer:nil
                                                                                       online:YES
                                                                               connectionMode:@"direct"
                                                                                        relay:nil
                                                                                        rttMs:45
                                                                          relayPreferenceRank:100];
        SLMeshRouteCandidate *etRelay = [[SLMeshRouteCandidate alloc] initWithProviderId:@"easytier"
                                                                                    peer:nil
                                                                                  online:YES
                                                                          connectionMode:@"relay"
                                                                                   relay:@"pub"
                                                                                   rttMs:120
                                                                     relayPreferenceRank:10];

        SLMeshRouteDecision *lanDecision = [SLNetworkRouter arbitrateRouteWithLANReachable:YES
                                                                                candidates:@[etDirect]
                                                                              wanReachable:YES
                                                                            lastProviderId:nil];
        assert(lanDecision.route == SLHostRouteLAN);

        SLMeshRouteDecision *directBeatsRelay = [SLNetworkRouter arbitrateRouteWithLANReachable:NO
                                                                                     candidates:@[tsRelay, etDirect]
                                                                                   wanReachable:YES
                                                                                 lastProviderId:@"tailscale"];
        assert(directBeatsRelay.route == SLHostRouteMeshDirect);
        assert([directBeatsRelay.providerId isEqualToString:@"easytier"]);

        SLMeshRouteDecision *rttTieBreak = [SLNetworkRouter arbitrateRouteWithLANReachable:NO
                                                                                candidates:@[tsDirectSlow, etDirect]
                                                                              wanReachable:NO
                                                                            lastProviderId:@"tailscale"];
        assert(rttTieBreak.route == SLHostRouteMeshDirect);
        assert([rttTieBreak.providerId isEqualToString:@"easytier"]);

        SLMeshRouteDecision *relayRankTieBreak = [SLNetworkRouter arbitrateRouteWithLANReachable:NO
                                                                                      candidates:@[etRelay, tsRelay]
                                                                                    wanReachable:NO
                                                                                  lastProviderId:nil];
        assert(relayRankTieBreak.route == SLHostRouteMeshRelay);
        assert([relayRankTieBreak.providerId isEqualToString:@"tailscale"]);
        assert([relayRankTieBreak.relay isEqualToString:@"hkg"]);

        SLMeshRouteDecision *wanDecision = [SLNetworkRouter arbitrateRouteWithLANReachable:NO
                                                                                candidates:@[]
                                                                              wanReachable:YES
                                                                            lastProviderId:nil];
        assert(wanDecision.route == SLHostRouteWAN);

        SLMeshRouteDecision *offlineDecision = [SLNetworkRouter arbitrateRouteWithLANReachable:NO
                                                                                    candidates:@[]
                                                                                  wanReachable:NO
                                                                                lastProviderId:nil];
        assert(offlineDecision.route == SLHostRouteNone);

        // 2. Legacy V1 Tailscale bindings migrate cleanly into V2 provider-keyed store without data loss
        NSString *suite = [NSString stringWithFormat:@"sl.netrouter.test.%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        [defaults setObject:@{
            @"HOST-UUID-1": @{
                @"ip": @"100.64.0.10",
                @"peerId": @"node-1",
                @"hostname": @"Studio-sl-server",
                @"basePort": @(48989),
            }
        } forKey:SLLegacyTailscaleHostBindingsDefaultsKey];

        SLNetworkRouter *router = [[SLNetworkRouter alloc] initWithUserDefaults:defaults];
        SLMeshHostBinding *migrated = [router bindingForHostUUID:@"HOST-UUID-1" providerId:@"tailscale"];
        assert(migrated != nil);
        assert([migrated.peerIP isEqualToString:@"100.64.0.10"]);
        assert([migrated.peerID isEqualToString:@"node-1"]);
        assert(migrated.basePort == 48989);

        // Add second provider binding for the same host UUID and verify reload preserves both
        SLMeshHostBinding *etBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"easytier"
                                                                              peerIP:@"10.126.126.1"
                                                                              peerID:@"et-1"
                                                                            hostname:@"Studio"
                                                                            basePort:47989];
        [router bindHostUUID:@"HOST-UUID-1" binding:etBinding];

        SLNetworkRouter *reloaded = [[SLNetworkRouter alloc] initWithUserDefaults:defaults];
        assert([reloaded allBindingsForHostUUID:@"HOST-UUID-1"].count == 2);
        assert([[reloaded bindingForHostUUID:@"HOST-UUID-1" providerId:@"tailscale"].peerIP isEqualToString:@"100.64.0.10"]);
        assert([[reloaded bindingForHostUUID:@"HOST-UUID-1" providerId:@"easytier"].peerIP isEqualToString:@"10.126.126.1"]);

        // 3. Single loopback slot switching clears previous provider before binding next provider
        NSMutableArray<NSString *> *events = [NSMutableArray array];
        FakeMeshProvider *p1 = [[FakeMeshProvider alloc] initWithId:@"tailscale" rank:100 events:events];
        FakeMeshProvider *p2 = [[FakeMeshProvider alloc] initWithId:@"easytier" rank:10 events:events];
        [router registerProvider:p1];
        [router registerProvider:p2];

        __block NSString *loop1 = nil;
        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"tailscale" targetIP:@"100.64.0.10" basePort:48989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil);
            loop1 = addr;
        }];
        assert([loop1 isEqualToString:@"127.0.0.1"]);
        assert([router.activeProviderId isEqualToString:@"tailscale"]);
        [events removeAllObjects];

        __block NSString *loop2 = nil;
        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"easytier" targetIP:@"10.126.126.1" basePort:47989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil);
            loop2 = addr;
        }];
        assert([loop2 isEqualToString:@"127.0.0.1"]);
        assert([router.activeProviderId isEqualToString:@"easytier"]);
        assert(events.count == 2);
        assert([events[0] isEqualToString:@"tailscale:clear"]);
        assert([events[1] isEqualToString:@"easytier:select:10.126.126.1:47989"]);

        // 3b. Regression (real-device iPan EADDRINUSE 47998/udp): even when _activeProviderId is nil,
        // selecting easytier MUST clear another provider holding loopback (tailscale) before binding 127.0.0.1.
        [router clearActiveTarget];
        [events removeAllObjects];
        p1.proxiedLoopbackAddress = YES;
        __block NSString *loop2b = nil;
        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"easytier" targetIP:@"10.126.126.1" basePort:47989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil);
            loop2b = addr;
        }];
        assert([loop2b isEqualToString:@"127.0.0.1"]);
        assert(events.count == 2);
        assert([events[0] isEqualToString:@"tailscale:clear"]);
        assert([events[1] isEqualToString:@"easytier:select:10.126.126.1:47989"]);
        p1.proxiedLoopbackAddress = NO;

        // 4. Regression (P1): nil/empty providerId resolves to first registered provider and clears previous provider
        [events removeAllObjects];
        [router clearActiveTarget];
        [events removeAllObjects];

        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:nil targetIP:@"100.64.0.10" basePort:47989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil && [addr isEqualToString:@"127.0.0.1"]);
        }];
        assert([router.activeProviderId isEqualToString:@"tailscale"]);

        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"easytier" targetIP:@"10.126.126.1" basePort:47989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil && [addr isEqualToString:@"127.0.0.1"]);
        }];
        assert([router.activeProviderId isEqualToString:@"easytier"]);

        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"" targetIP:@"100.64.0.11" basePort:47989 completion:^(NSString *addr, NSError *err) {
            assert(err == nil && [addr isEqualToString:@"127.0.0.1"]);
        }];
        assert([router.activeProviderId isEqualToString:@"tailscale"]);
        assert(events.count == 5);
        assert([events[0] isEqualToString:@"tailscale:select:100.64.0.10:47989"]);
        assert([events[1] isEqualToString:@"tailscale:clear"]);
        assert([events[2] isEqualToString:@"easytier:select:10.126.126.1:47989"]);
        assert([events[3] isEqualToString:@"easytier:clear"]);
        assert([events[4] isEqualToString:@"tailscale:select:100.64.0.11:47989"]);

        // 5. Regression (P1): stale async completion must not clobber newer active target or clearActiveTarget
        [router clearActiveTarget];
        [events removeAllObjects];
        p1.deferSelectCompletion = YES;
        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"tailscale" targetIP:@"100.64.0.10" basePort:47989 completion:nil];
        assert(p1.pendingSelectCompletion != nil);

        // Newer selection supersedes p1 while p1 is still in flight
        [router selectTargetForHostUUID:@"HOST-UUID-2" providerId:@"easytier" targetIP:@"10.126.126.1" basePort:47989 completion:nil];
        assert([router.activeProviderId isEqualToString:@"easytier"]);
        assert([router.activeTargetUUID isEqualToString:@"HOST-UUID-2"]);

        // Now p1's stale completion arrives: must not clobber easytier and must clear p1
        void (^staleCompletion)(NSString *, NSError *) = p1.pendingSelectCompletion;
        p1.pendingSelectCompletion = nil;
        staleCompletion(@"127.0.0.1", nil);
        assert([router.activeProviderId isEqualToString:@"easytier"]);
        assert([router.activeTargetUUID isEqualToString:@"HOST-UUID-2"]);
        assert([events.lastObject isEqualToString:@"tailscale:clear"]);

        // Stale completion arriving after clearActiveTarget must leave activeProviderId nil
        [router clearActiveTarget];
        [events removeAllObjects];
        [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"tailscale" targetIP:@"100.64.0.10" basePort:47989 completion:nil];
        [router clearActiveTarget];
        void (^staleAfterClear)(NSString *, NSError *) = p1.pendingSelectCompletion;
        p1.pendingSelectCompletion = nil;
        staleAfterClear(@"127.0.0.1", nil);
        assert(router.activeProviderId == nil);
        assert([events.lastObject isEqualToString:@"tailscale:clear"]);
        p1.deferSelectCompletion = NO;

        // 6. Normalized Tailscale route mapping + generic router route sync/notification
        assert(SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteNone) == SLHostRouteNone);
        assert(SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteLAN) == SLHostRouteLAN);
        assert(SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteTailscaleDirect) == SLHostRouteMeshDirect);
        assert(SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteTailscaleRelay) == SLHostRouteMeshRelay);
        assert(SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteWAN) == SLHostRouteWAN);

        __block BOOL routeNotified = NO;
        id routeToken = [NSNotificationCenter.defaultCenter addObserverForName:SLNetworkRouterDidUpdateStateNotification
                                                                        object:router
                                                                         queue:nil
                                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            routeNotified = YES;
        }];
        [router setHostRoute:SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteTailscaleRelay)
                  providerId:@"tailscale"
                       relay:@"hkg"
                     forUUID:@"HOST-UUID-TS"];
        assert([router hostRouteForUUID:@"HOST-UUID-TS"] == SLHostRouteMeshRelay);
        assert([[router hostProviderIdForUUID:@"HOST-UUID-TS"] isEqualToString:@"tailscale"]);
        assert([[router hostRelayForUUID:@"HOST-UUID-TS"] isEqualToString:@"hkg"]);
        NSDate *notifyDeadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
        while (!routeNotified && notifyDeadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(routeNotified);
        routeNotified = NO;
        [router setHostRoute:SLHostRouteFromTailscaleHostRoute(TailscaleHostRouteTailscaleDirect)
                  providerId:@"tailscale"
                       relay:nil
                     forUUID:@"HOST-UUID-TS"];
        assert([router hostRouteForUUID:@"HOST-UUID-TS"] == SLHostRouteMeshDirect);
        assert([router hostRelayForUUID:@"HOST-UUID-TS"] == nil);
        notifyDeadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
        while (!routeNotified && notifyDeadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(routeNotified);
        [NSNotificationCenter.defaultCenter removeObserver:routeToken];

        // 7. Non-Tailscale provider (EasyTier-style 10.126.x overlay IP) route classification
        SLMeshHostBinding *etRouteBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"easytier"
                                                                                   peerIP:@"10.126.126.42"
                                                                                   peerID:@"et-42"
                                                                                 hostname:@"Studio"
                                                                                 basePort:47989];
        [router bindHostUUID:@"HOST-UUID-ET" binding:etRouteBinding];
        p2.overlayAddress = YES;
        p2.connectionMode = @"relay";
        p2.waitForDirectMode = @"direct";
        [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"pub" forUUID:@"HOST-UUID-ET"];
        assert([router isOverlayRouteForUUID:@"HOST-UUID-ET"]);
        assert([router isRemoteRouteForAddress:@"10.126.126.42:47989"
                                      hostUUID:@"HOST-UUID-ET"
                                     vpnActive:NO
                                     onLinkLAN:YES]);
        assert([router isRemoteRouteForAddress:@"10.126.126.42:47989"
                                      hostUUID:@"HOST-UUID-ET"
                                     vpnActive:NO
                                     onLinkLAN:NO]);
        assert([router isOverlayAddress:@"10.126.126.42" forHostUUID:@"HOST-UUID-ET"]);
        assert([[router connectionModeForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"] isEqualToString:@"relay"]);
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET"
                                        targetIP:@"10.126.126.42"
                                       timeoutMs:99999] isEqualToString:@"direct"]);
        assert([[router targetIPForStreamAddress:@"10.126.126.42:47989"
                                         hostUUID:@"HOST-UUID-ET"] isEqualToString:@"10.126.126.42"]);
        p2.connectionMode = @"direct";
        assert([[router connectionModeForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"] isEqualToString:@"direct"]);

        // Binding-only overlay state (route not yet synced) must also classify as remote.
        [router clearHostRouteForUUID:@"HOST-UUID-ET"];
        assert(![router isOverlayRouteForUUID:@"HOST-UUID-ET"]);
        assert([router isRemoteRouteForAddress:@"10.126.126.42:47989"
                                      hostUUID:@"HOST-UUID-ET"
                                     vpnActive:NO
                                     onLinkLAN:YES]);
        assert([[router targetIPForStreamAddress:@"127.0.0.1"
                                         hostUUID:@"HOST-UUID-ET"] isEqualToString:@"10.126.126.42"]);
        [router clearActiveTarget];
        [router noteActiveTargetForHostUUID:@"HOST-UUID-ET" providerId:@"easytier" targetIP:@"10.126.126.42"];
        assert([[router targetIPForStreamAddress:@"127.0.0.1:47989"
                                         hostUUID:@"HOST-UUID-ET"] isEqualToString:@"10.126.126.42"]);
        assert([router isRemoteRouteForAddress:@"127.0.0.1"
                                      hostUUID:@"HOST-UUID-ET"
                                     vpnActive:NO
                                     onLinkLAN:NO]);
        [router clearActiveTargetForProviderId:@"easytier"];

        // LAN route always wins over stale overlay binding/provider state.
        [router setHostRoute:SLHostRouteLAN providerId:@"tailscale" relay:nil forUUID:@"HOST-UUID-ET"];
        assert(![router isRemoteRouteForAddress:@"192.168.1.50:47989"
                                       hostUUID:@"HOST-UUID-ET"
                                      vpnActive:YES
                                      onLinkLAN:YES]);
        assert(![router isOverlayRouteForUUID:@"HOST-UUID-ET"]);

        // 8. Provider-agnostic relay bitrate plan (6 Mbps cap) driven by normalized mode
        SLRelayBitratePlan cappedPlan = SLResolveRelayBitratePlan(18000, @"relay");
        assert(cappedPlan.relayBitrateCapped);
        assert(cappedPlan.effectiveBitrateKbps == 6000);
        assert(cappedPlan.savedTargetRemoteBitrateKbps == 18000);
        SLRelayBitratePlan directPlan = SLResolveRelayBitratePlan(18000, @"direct");
        assert(!directPlan.relayBitrateCapped);
        assert(directPlan.effectiveBitrateKbps == 18000);
        SLRelayBitratePlan nilPlan = SLResolveRelayBitratePlan(18000, nil);
        assert(!nilPlan.relayBitrateCapped);
        assert(nilPlan.effectiveBitrateKbps == 18000);
        TailscaleRelayBitratePlan legacyPlan = TailscaleResolveRelayBitratePlan(15000, @"relay");
        assert(legacyPlan.relayBitrateCapped && legacyPlan.effectiveBitrateKbps == 6000);

        // 9. Relay upgrade controller driven by generic provider/router mode updates + manual override
        {
            NSMutableArray<void (^)(void)> *scheduledBlocks = [NSMutableArray array];
            NSMutableArray<NSNumber *> *scheduledDelays = [NSMutableArray array];
            NSMutableArray<NSNumber *> *restoredBitrates = [NSMutableArray array];
            TailscaleRelayUpgradeController *ctrl = [[TailscaleRelayUpgradeController alloc]
                initWithSavedTargetBitrateKbps:18000
                                      schedule:^(NSTimeInterval delay, void (^operation)(void)) {
                                          [scheduledDelays addObject:@(delay)];
                                          [scheduledBlocks addObject:[operation copy]];
                                      }
                                restoreHandler:^(NSInteger targetBitrateKbps) {
                                    [restoredBitrates addObject:@(targetBitrateKbps)];
                                }];
            [ctrl markManualVideoReady];
            [ctrl handleConnectionMode:@"relay"];
            assert(scheduledBlocks.count == 0);
            p2.connectionMode = @"direct";
            [router setHostRoute:SLHostRouteMeshDirect providerId:@"easytier" relay:nil forUUID:@"HOST-UUID-ET"];
            NSString *mode = [router connectionModeForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"];
            [ctrl handleConnectionMode:mode];
            assert(ctrl.pendingDirectDebounce);
            assert(scheduledBlocks.count == 1);
            assert(scheduledDelays.firstObject.doubleValue == 1.0);
            scheduledBlocks.firstObject();
            assert(ctrl.restoreInFlight);
            assert(restoredBitrates.count == 1 && restoredBitrates.firstObject.integerValue == 18000);
            [ctrl markRestoreSucceeded];
            assert(!ctrl.relayBitrateCapped);
        }
        {
            NSMutableArray<void (^)(void)> *scheduledBlocks = [NSMutableArray array];
            NSMutableArray<NSNumber *> *restoredBitrates = [NSMutableArray array];
            TailscaleRelayUpgradeController *ctrl = [[TailscaleRelayUpgradeController alloc]
                initWithSavedTargetBitrateKbps:20000
                                      schedule:^(NSTimeInterval delay, void (^operation)(void)) {
                                          (void)delay;
                                          [scheduledBlocks addObject:[operation copy]];
                                      }
                                restoreHandler:^(NSInteger targetBitrateKbps) {
                                    [restoredBitrates addObject:@(targetBitrateKbps)];
                                }];
            [ctrl markManualVideoReady];
            [ctrl handleConnectionMode:@"direct"];
            assert(ctrl.pendingDirectDebounce && scheduledBlocks.count == 1);
            [ctrl markUserManuallyAdjustedBitrate];
            assert(ctrl.userManuallyAdjustedBitrate);
            assert(!ctrl.pendingDirectDebounce);
            scheduledBlocks.firstObject();
            assert(restoredBitrates.count == 0);
            [ctrl handleConnectionMode:@"relay"];
            [ctrl handleConnectionMode:@"direct"];
            assert(scheduledBlocks.count == 1);
            assert(restoredBitrates.count == 0);
        }

        // 10. Nil/empty addresses are not remote unless VPN/loopback-target metadata applies
        [router clearHostRouteForUUID:@"EMPTY-UUID"];
        [router clearActiveTarget];
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRunning;
        assert(![router isRemoteRouteForAddress:nil hostUUID:@"EMPTY-UUID" vpnActive:NO onLinkLAN:NO]);
        assert(![router isRemoteRouteForAddress:@"" hostUUID:@"EMPTY-UUID" vpnActive:NO onLinkLAN:NO]);
        assert([router isRemoteRouteForAddress:@"" hostUUID:@"EMPTY-UUID" vpnActive:YES onLinkLAN:NO]);
        [router noteActiveTargetForHostUUID:@"EMPTY-UUID" providerId:@"easytier" targetIP:@"10.126.126.42"];
        assert([router isRemoteRouteForAddress:nil hostUUID:@"EMPTY-UUID" vpnActive:NO onLinkLAN:NO]);
        assert([router isRemoteRouteForAddress:@"" hostUUID:@"EMPTY-UUID" vpnActive:NO onLinkLAN:NO]);
        [router clearActiveTargetForProviderId:@"easytier"];

        // 11. Loopback metadata is gated on provider enabled + RUNNING (not recovering/disabled)
        [router clearHostRouteForUUID:@"PHASE-UUID"];
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRunning;
        p2.proxiedLoopbackAddress = NO;
        p2.overlayAddress = NO;
        [router noteActiveTargetForHostUUID:@"PHASE-UUID" providerId:@"easytier" targetIP:@"10.126.126.42"];
        assert([router isActiveLoopbackAddress:@"127.0.0.1"]);
        assert([router isLoopbackTargetForUUID:@"PHASE-UUID"]);
        assert([[router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"PHASE-UUID"] isEqualToString:@"10.126.126.42"]);
        // Active loopback metadata wins over a stale LAN route, while a real LAN address stays LAN.
        [router setHostRoute:SLHostRouteLAN providerId:@"tailscale" relay:nil forUUID:@"PHASE-UUID"];
        assert([router isRemoteRouteForAddress:@"127.0.0.1" hostUUID:@"PHASE-UUID" vpnActive:NO onLinkLAN:NO]);
        assert(![router isRemoteRouteForAddress:@"192.168.1.50" hostUUID:@"PHASE-UUID" vpnActive:NO onLinkLAN:YES]);
        [router clearHostRouteForUUID:@"PHASE-UUID"];
        p2.phase = SLMeshPhaseRecovering;
        assert(![router isActiveLoopbackAddress:@"127.0.0.1"]);
        assert(![router isLoopbackTargetForUUID:@"PHASE-UUID"]);
        assert(![router isRemoteRouteForAddress:@"127.0.0.1" hostUUID:@"PHASE-UUID" vpnActive:NO onLinkLAN:NO]);
        assert([router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"PHASE-UUID"] == nil);
        p2.phase = SLMeshPhaseRunning;
        p2.enabled = NO;
        assert(![router isActiveLoopbackAddress:@"127.0.0.1"]);
        assert(![router isLoopbackTargetForUUID:@"PHASE-UUID"]);
        assert([router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"PHASE-UUID"] == nil);
        p2.enabled = YES;
        assert([router isActiveLoopbackAddress:@"127.0.0.1"]);
        // Proxied loopback provider hook is also gated on readiness.
        p2.proxiedLoopbackAddress = YES;
        p2.phase = SLMeshPhaseRecovering;
        assert(![router isAnyProviderProxyingLoopbackAddress:@"127.0.0.1"]);
        p2.phase = SLMeshPhaseRunning;
        assert([router isAnyProviderProxyingLoopbackAddress:@"127.0.0.1"]);
        p2.proxiedLoopbackAddress = NO;
        [router clearActiveTargetForProviderId:@"easytier"];

        // 12. waitForDirect / overlay readiness gated on provider enabled + RUNNING
        [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"pub" forUUID:@"HOST-UUID-ET"];
        p2.connectionMode = @"relay";
        p2.waitForDirectMode = @"direct";
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRunning;
        assert([router isOverlayTargetReadyForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"]);
        p2.enabled = NO;
        assert(![router isOverlayTargetReadyForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"]);
        assert(![router isOverlayAddress:@"10.126.126.42" forHostUUID:@"HOST-UUID-ET"]);
        assert([router targetIPForStreamAddress:@"10.126.126.42" hostUUID:@"HOST-UUID-ET"] == nil);
        p2.waitForDirectCallCount = 0;
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42" timeoutMs:1500]
                isEqualToString:@"relay"]);
        assert(p2.waitForDirectCallCount == 0);
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRecovering;
        assert(![router isOverlayTargetReadyForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"]);
        assert(![router isOverlayAddress:@"10.126.126.42" forHostUUID:@"HOST-UUID-ET"]);
        assert([router targetIPForStreamAddress:@"10.126.126.42" hostUUID:@"HOST-UUID-ET"] == nil);
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42" timeoutMs:1500]
                isEqualToString:@"relay"]);
        assert(p2.waitForDirectCallCount == 0);
        p2.phase = SLMeshPhaseRunning;
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42" timeoutMs:1500]
                isEqualToString:@"direct"]);
        assert(p2.waitForDirectCallCount == 1);
        // LAN/WAN routes never enter pre-launch wait or relay cap even with a ready overlay binding.
        p2.connectionMode = @"relay";
        [router setHostRoute:SLHostRouteLAN providerId:@"easytier" relay:nil forUUID:@"HOST-UUID-ET"];
        p2.waitForDirectCallCount = 0;
        assert(![router isOverlayTargetReadyForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"]);
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42" timeoutMs:1500]
                isEqualToString:@"idle"]);
        assert(p2.waitForDirectCallCount == 0);
        [router setHostRoute:SLHostRouteWAN providerId:@"easytier" relay:nil forUUID:@"HOST-UUID-ET"];
        assert(![router isOverlayTargetReadyForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42"]);
        assert([[router waitForDirectForHostUUID:@"HOST-UUID-ET" targetIP:@"10.126.126.42" timeoutMs:1500]
                isEqualToString:@"idle"]);
        assert(p2.waitForDirectCallCount == 0);
        [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"pub" forUUID:@"HOST-UUID-ET"];

        // Unregistered provider bindings are not treated as ready/overlay for target or
        // loopback resolution (stricter registered-ready gating).
        SLMeshHostBinding *unregisteredBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"unknownmesh"
                                                                                       peerIP:@"10.99.0.1"
                                                                                       peerID:@"unreg"
                                                                                     hostname:@"Unknown Mesh"
                                                                                     basePort:47989];
        [router bindHostUUID:@"UNREG-UUID" binding:unregisteredBinding];
        assert(![router isOverlayAddress:@"10.99.0.1" forHostUUID:@"UNREG-UUID"]);
        assert(![router isOverlayAddress:@"10.99.0.1" forHostUUID:nil]);
        assert([router targetIPForStreamAddress:@"10.99.0.1" hostUUID:@"UNREG-UUID"] == nil);
        assert([router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"UNREG-UUID"] == nil);
        [router removeBindingForHostUUID:@"UNREG-UUID" providerId:@"unknownmesh"];

        // Multi-provider loopback target resolution skips recovering bindings and returns
        // the first ready provider binding.
        SLMeshHostBinding *tailscaleLoopBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"tailscale"
                                                                                         peerIP:@"100.64.1.9"
                                                                                         peerID:@"ts-multi"
                                                                                       hostname:@"Multi"
                                                                                       basePort:47989];
        SLMeshHostBinding *easyTierLoopBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"easytier"
                                                                                        peerIP:@"10.126.126.77"
                                                                                        peerID:@"et-multi"
                                                                                      hostname:@"Multi"
                                                                                      basePort:47989];
        [router bindHostUUID:@"MULTI-UUID" binding:tailscaleLoopBinding];
        [router bindHostUUID:@"MULTI-UUID" binding:easyTierLoopBinding];
        [router clearHostRouteForUUID:@"MULTI-UUID"];
        [router clearActiveTarget];
        p1.enabled = YES;
        p1.phase = SLMeshPhaseRecovering;
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRunning;
        assert([[router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"MULTI-UUID"]
                isEqualToString:@"10.126.126.77"]);
        p1.phase = SLMeshPhaseRunning;
        assert([[router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"MULTI-UUID"]
                isEqualToString:@"100.64.1.9"]);
        p2.enabled = NO;
        assert([[router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"MULTI-UUID"]
                isEqualToString:@"100.64.1.9"]);
        p1.enabled = NO;
        assert([router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"MULTI-UUID"] == nil);
        p1.enabled = YES;
        p1.phase = SLMeshPhaseRunning;
        p2.enabled = YES;
        p2.phase = SLMeshPhaseRunning;
        [router removeBindingsForHostUUID:@"MULTI-UUID"];

        // 13. Provider-scoped clear preserves another provider's route
        [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"pub" forUUID:@"CROSS-UUID"];
        assert(![router setHostRoute:SLHostRouteMeshDirect
                          providerId:@"tailscale"
                               relay:nil
                             forUUID:@"CROSS-UUID"
                preservingProviderId:@"tailscale"]);
        assert([router hostRouteForUUID:@"CROSS-UUID"] == SLHostRouteMeshRelay);
        assert([[router hostProviderIdForUUID:@"CROSS-UUID"] isEqualToString:@"easytier"]);
        assert([router setHostRoute:SLHostRouteMeshDirect
                         providerId:@"easytier"
                              relay:nil
                            forUUID:@"CROSS-UUID"
               preservingProviderId:@"easytier"]);
        assert([router hostRouteForUUID:@"CROSS-UUID"] == SLHostRouteMeshDirect);
        [router clearHostRouteForUUID:@"CROSS-UUID" providerId:@"tailscale"];
        assert([router hostRouteForUUID:@"CROSS-UUID"] == SLHostRouteMeshDirect);
        assert([[router hostProviderIdForUUID:@"CROSS-UUID"] isEqualToString:@"easytier"]);
        [router clearHostRouteForUUID:@"CROSS-UUID" providerId:@"easytier"];
        assert([router hostRouteForUUID:@"CROSS-UUID"] == SLHostRouteNone);

        // 14. Overlay binding scan is scoped to requested hostUUID (global only when nil/empty)
        p2.overlayAddress = NO;
        SLMeshHostBinding *scopeBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"easytier"
                                                                                 peerIP:@"10.10.0.5"
                                                                                 peerID:@"scope-a"
                                                                               hostname:@"Scope A"
                                                                               basePort:47989];
        [router bindHostUUID:@"SCOPE-A" binding:scopeBinding];
        [router clearHostRouteForUUID:@"SCOPE-B"];
        assert([router isOverlayAddress:@"10.10.0.5" forHostUUID:@"SCOPE-A"]);
        assert(![router isOverlayAddress:@"10.10.0.5" forHostUUID:@"SCOPE-B"]);
        assert([router isOverlayAddress:@"10.10.0.5" forHostUUID:nil]);
        assert(![router isRemoteRouteForAddress:@"10.10.0.5"
                                       hostUUID:@"SCOPE-B"
                                      vpnActive:NO
                                      onLinkLAN:YES]);
        // LAN/WAN routes always classify as non-overlay, even with ready bindings/provider hooks.
        [router setHostRoute:SLHostRouteLAN providerId:@"tailscale" relay:nil forUUID:@"SCOPE-A"];
        assert(![router isOverlayAddress:@"10.10.0.5" forHostUUID:@"SCOPE-A"]);
        [router setHostRoute:SLHostRouteWAN providerId:@"tailscale" relay:nil forUUID:@"SCOPE-A"];
        assert(![router isOverlayAddress:@"10.10.0.5" forHostUUID:@"SCOPE-A"]);
        [router clearHostRouteForUUID:@"SCOPE-A"];
        assert([router isOverlayAddress:@"10.10.0.5" forHostUUID:@"SCOPE-A"]);
        p2.overlayAddress = YES;

        // 15. Route-less provider state update drives router notification into auto-restore
        {
            [router clearHostRouteForUUID:@"HOST-UUID-ET"];
            p2.connectionMode = @"relay";
            NSMutableArray<void (^)(void)> *scheduledBlocks = [NSMutableArray array];
            NSMutableArray<NSNumber *> *restoredBitrates = [NSMutableArray array];
            TailscaleRelayUpgradeController *ctrl = [[TailscaleRelayUpgradeController alloc]
                initWithSavedTargetBitrateKbps:18000
                                      schedule:^(NSTimeInterval delay, void (^operation)(void)) {
                                          (void)delay;
                                          [scheduledBlocks addObject:[operation copy]];
                                      }
                                restoreHandler:^(NSInteger targetBitrateKbps) {
                                    [restoredBitrates addObject:@(targetBitrateKbps)];
                                }];
            [ctrl markManualVideoReady];
            [ctrl handleConnectionMode:@"relay"];
            id token = [NSNotificationCenter.defaultCenter addObserverForName:SLNetworkRouterDidUpdateStateNotification
                                                                       object:router
                                                                        queue:nil
                                                                   usingBlock:^(NSNotification *note) {
                (void)note;
                NSString *mode = [router connectionModeForHostUUID:@"HOST-UUID-ET"
                                                           targetIP:@"10.126.126.42"];
                [ctrl handleConnectionMode:mode];
            }];
            p2.connectionMode = @"direct";
            [router notifyProviderStateChangedForProviderId:@"easytier"];
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
            while (!ctrl.pendingDirectDebounce && deadline.timeIntervalSinceNow > 0) {
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                      beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            }
            assert([router hostRouteForUUID:@"HOST-UUID-ET"] == SLHostRouteNone);
            assert(ctrl.pendingDirectDebounce);
            assert(scheduledBlocks.count == 1);
            scheduledBlocks.firstObject();
            assert(restoredBitrates.count == 1 && restoredBitrates.firstObject.integerValue == 18000);
            [NSNotificationCenter.defaultCenter removeObserver:token];
            [ctrl markRestoreSucceeded];
        }

        // 16. Concurrent provider-scoped iOS route set/clear preserves ownership invariants
        {
            dispatch_apply(2, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t idx) {
                for (int i = 0; i < 500; i++) {
                    if (idx == 0) {
                        (void)[router setHostRoute:SLHostRouteMeshDirect
                                        providerId:@"tailscale"
                                             relay:nil
                                           forUUID:@"RACE-IOS"
                              preservingProviderId:@"tailscale"];
                    } else {
                        (void)[router setHostRoute:SLHostRouteMeshRelay
                                        providerId:@"easytier"
                                             relay:@"pub"
                                           forUUID:@"RACE-IOS"
                              preservingProviderId:@"easytier"];
                    }
                }
            });
            SLHostRoute raceRoute = [router hostRouteForUUID:@"RACE-IOS"];
            NSString *raceOwner = [router hostProviderIdForUUID:@"RACE-IOS"];
            assert(([raceOwner isEqualToString:@"tailscale"] && raceRoute == SLHostRouteMeshDirect) ||
                   ([raceOwner isEqualToString:@"easytier"] && raceRoute == SLHostRouteMeshRelay));

            [router clearHostRouteForUUID:@"RACE-IOS"];
            dispatch_apply(2, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t idx) {
                for (int i = 0; i < 500; i++) {
                    if (idx == 0) {
                        (void)[router setHostRoute:SLHostRouteMeshRelay
                                        providerId:@"easytier"
                                             relay:@"pub"
                                           forUUID:@"RACE-CLEAR-IOS"
                              preservingProviderId:@"easytier"];
                    } else {
                        [router clearHostRouteForUUID:@"RACE-CLEAR-IOS" providerId:@"tailscale"];
                    }
                }
            });
            assert([router hostRouteForUUID:@"RACE-CLEAR-IOS"] == SLHostRouteMeshRelay);
            assert([[router hostProviderIdForUUID:@"RACE-CLEAR-IOS"] isEqualToString:@"easytier"]);
            [router clearHostRouteForUUID:@"RACE-CLEAR-IOS"];
        }

        // 17. Link-local 169.254.0.0/16 exclusion & SLNetworkRouter remote-route precedence over stale LAN
        {
            assert(!SLIsPrivateLANAddressString(@"169.254.0.1"));
            assert(!SLIsPrivateLANAddressString(@"169.254.254.254:47989"));
            assert(!TailscaleIsPrivateLANAddress(@"169.254.12.34:47989"));
            assert(SLIsPrivateLANAddressString(@"192.168.1.50:47989"));
            assert(SLIsPrivateLANAddressString(@"10.0.0.1"));
            assert(SLIsPrivateLANAddressString(@"172.16.0.1"));

            [router setHostRoute:SLHostRouteLAN providerId:nil relay:nil forUUID:@"STALE-LAN-UUID"];
            // Stale LAN route must NEVER override 5G+VPN off-link private IP, CGNAT, or Tailscale ULA
            assert([router isRemoteRouteForAddress:@"192.168.1.50:47989"
                                          hostUUID:@"STALE-LAN-UUID"
                                         vpnActive:YES
                                         onLinkLAN:NO]);
            assert([router isRemoteRouteForAddress:@"100.64.1.9:47989"
                                          hostUUID:@"STALE-LAN-UUID"
                                         vpnActive:NO
                                         onLinkLAN:NO]);
            assert([router isRemoteRouteForAddress:@"[fd7a:115c:a1e0::1]:47989"
                                          hostUUID:@"STALE-LAN-UUID"
                                         vpnActive:NO
                                         onLinkLAN:NO]);
            // Split-tunnel VPN on home Wi-Fi (onLinkLAN == YES) with real LAN route stays LAN
            assert(![router isRemoteRouteForAddress:@"192.168.1.50:47989"
                                           hostUUID:@"STALE-LAN-UUID"
                                          vpnActive:YES
                                          onLinkLAN:YES]);
            [router clearHostRouteForUUID:@"STALE-LAN-UUID"];

            // Unclassified 169.254.x.x is not private LAN, so off-link treats it as remote
            assert([router isRemoteRouteForAddress:@"169.254.10.20:47989"
                                          hostUUID:@"LINKLOCAL-UUID"
                                         vpnActive:NO
                                         onLinkLAN:NO]);
        }

        // 18. Regression (Finding 8): case-insensitive UUID canonicalization across bindings, routes, and loopback matching
        {
            SLMeshHostBinding *caseBinding = [[SLMeshHostBinding alloc] initWithProviderId:@"easytier"
                                                                                    peerIP:@"10.126.126.88"
                                                                                    peerID:@"et-case"
                                                                                  hostname:@"CaseHost"
                                                                                  basePort:47989];
            [router bindHostUUID:@"a1b2c3d4-e5f6-7890-abcd-ef1234567890" binding:caseBinding];
            assert([[router bindingForHostUUID:@"A1B2C3D4-E5F6-7890-ABCD-EF1234567890" providerId:@"easytier"].peerIP isEqualToString:@"10.126.126.88"]);
            assert([[router bindingForHostUUID:@"  a1B2c3D4-e5F6-7890-aBcD-ef1234567890  " providerId:@"easytier"].peerIP isEqualToString:@"10.126.126.88"]);

            // Route set under uppercase CoreData UUID can be queried and upgraded under lowercase EasyTier uniqueId
            [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"node-a" forUUID:@"A1B2C3D4-E5F6-7890-ABCD-EF1234567890"];
            assert([router hostRouteForUUID:@"a1b2c3d4-e5f6-7890-abcd-ef1234567890"] == SLHostRouteMeshRelay);
            assert([[router hostProviderIdForUUID:@"a1b2c3d4-e5f6-7890-abcd-ef1234567890"] isEqualToString:@"easytier"]);
            assert([router setHostRoute:SLHostRouteMeshDirect
                             providerId:@"easytier"
                                  relay:nil
                                forUUID:@"a1b2c3d4-e5f6-7890-abcd-ef1234567890"
                   preservingProviderId:@"easytier"]);
            assert([router hostRouteForUUID:@"A1B2C3D4-E5F6-7890-ABCD-EF1234567890"] == SLHostRouteMeshDirect);

            // Active target UUID canonicalization for loopback matching
            p2.enabled = YES;
            p2.phase = SLMeshPhaseRunning;
            [router clearActiveTarget];
            [router noteActiveTargetForHostUUID:@"a1b2c3d4-e5f6-7890-abcd-ef1234567890" providerId:@"easytier" targetIP:@"10.126.126.88"];
            assert([router isLoopbackTargetForUUID:@"A1B2C3D4-E5F6-7890-ABCD-EF1234567890"]);
            assert([[router targetIPForStreamAddress:@"127.0.0.1" hostUUID:@"A1B2C3D4-E5F6-7890-ABCD-EF1234567890"] isEqualToString:@"10.126.126.88"]);
            [router clearActiveTargetForProviderId:@"easytier"];

            // Migrating persisted lowercase V2 keys on init
            NSString *migSuite = [NSString stringWithFormat:@"sl.netrouter.case.%@", NSUUID.UUID.UUIDString];
            NSUserDefaults *migDefaults = [[NSUserDefaults alloc] initWithSuiteName:migSuite];
            [migDefaults setObject:@{
                @"deadbeef-0000-1111-2222-333344445555": @{
                    @"easytier": @{
                        @"ip": @"10.126.126.9",
                        @"peerId": @"et-9",
                        @"hostname": @"LowerHost",
                        @"basePort": @(47989),
                    }
                }
            } forKey:SLNetworkHostBindingsV2DefaultsKey];
            SLNetworkRouter *migRouter = [[SLNetworkRouter alloc] initWithUserDefaults:migDefaults];
            assert([[migRouter bindingForHostUUID:@"DEADBEEF-0000-1111-2222-333344445555" providerId:@"easytier"].peerIP isEqualToString:@"10.126.126.9"]);
            NSDictionary *persisted = [migDefaults dictionaryForKey:SLNetworkHostBindingsV2DefaultsKey];
            assert(persisted[@"DEADBEEF-0000-1111-2222-333344445555"] != nil);
            assert(persisted[@"deadbeef-0000-1111-2222-333344445555"] == nil);
            [migDefaults removePersistentDomainForName:migSuite];
        }

        // 19. Regression (Finding 7): clearHostRoutesForProviderId: clears only target provider routes
        {
            [router setHostRoute:SLHostRouteMeshDirect providerId:@"easytier" relay:nil forUUID:@"CLEAR-ET-1"];
            [router setHostRoute:SLHostRouteMeshRelay providerId:@"easytier" relay:@"node-1" forUUID:@"CLEAR-ET-2"];
            [router setHostRoute:SLHostRouteMeshRelay providerId:@"tailscale" relay:@"hkg" forUUID:@"KEEP-TS-1"];
            __block BOOL clearNotified = NO;
            id clearToken = [NSNotificationCenter.defaultCenter addObserverForName:SLNetworkRouterDidUpdateStateNotification
                                                                            object:router
                                                                             queue:nil
                                                                        usingBlock:^(NSNotification *note) {
                (void)note;
                clearNotified = YES;
            }];
            [router clearHostRoutesForProviderId:@"easytier"];
            assert([router hostRouteForUUID:@"CLEAR-ET-1"] == SLHostRouteNone);
            assert([router hostProviderIdForUUID:@"CLEAR-ET-1"] == nil);
            assert([router hostRouteForUUID:@"CLEAR-ET-2"] == SLHostRouteNone);
            assert([router hostRelayForUUID:@"CLEAR-ET-2"] == nil);
            assert([router hostRouteForUUID:@"KEEP-TS-1"] == SLHostRouteMeshRelay);
            assert([[router hostProviderIdForUUID:@"KEEP-TS-1"] isEqualToString:@"tailscale"]);
            assert([[router hostRelayForUUID:@"KEEP-TS-1"] isEqualToString:@"hkg"]);
            NSDate *clearDeadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
            while (!clearNotified && clearDeadline.timeIntervalSinceNow > 0) {
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            }
            assert(clearNotified);
            [NSNotificationCenter.defaultCenter removeObserver:clearToken];
            [router clearHostRouteForUUID:@"KEEP-TS-1"];
        }

        // 20. Regression (Finding 4): SLNetworkRouter chains prevProvider.clearTargetWithCompletion: BEFORE nextProvider.selectTargetIP:
        {
            [router clearActiveTarget];
            [events removeAllObjects];
            p1.deferSelectCompletion = NO;
            p1.deferClearCompletion = NO;
            p2.deferSelectCompletion = NO;
            p2.deferClearCompletion = NO;

            [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"tailscale" targetIP:@"100.64.0.10" basePort:48989 completion:^(NSString *addr, NSError *err) {
                assert(err == nil && [addr isEqualToString:@"127.0.0.1"]);
            }];
            assert([router.activeProviderId isEqualToString:@"tailscale"]);
            [events removeAllObjects];

            // Defer tailscale clearTargetWithCompletion: to simulate async socket teardown on provider serial queue
            p1.deferClearCompletion = YES;
            __block BOOL etSelectFinished = NO;
            __block NSString *etLoopback = nil;
            [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"easytier" targetIP:@"10.126.126.1" basePort:47989 completion:^(NSString *addr, NSError *err) {
                assert(err == nil);
                etLoopback = addr;
                etSelectFinished = YES;
            }];

            // EasyTier MUST NOT bind loopback while Tailscale teardown is still in flight
            assert(p1.pendingClearCompletion != nil);
            assert(events.count == 1 && [events[0] isEqualToString:@"tailscale:clear"]);
            assert(!etSelectFinished);

            // Real providers (TailscaleManager / SLEasyTierManager) call clearActiveTargetForProviderId:
            // during teardown and idle publishState:; neither may bump _targetGeneration and abort the switch!
            [router clearActiveTargetForProviderId:@"tailscale"];
            [router clearActiveTargetForProviderId:@"easytier"];

            // Once Tailscale finishes closing all 6 loopback sockets, EasyTier binds cleanly
            dispatch_block_t finishClear = p1.pendingClearCompletion;
            p1.pendingClearCompletion = nil;
            finishClear();
            assert(etSelectFinished && [etLoopback isEqualToString:@"127.0.0.1"]);
            assert([router.activeProviderId isEqualToString:@"easytier"]);
            assert(events.count == 2);
            assert([events[0] isEqualToString:@"tailscale:clear"]);
            assert([events[1] isEqualToString:@"easytier:select:10.126.126.1:47989"]);

            // Superseding a selection while prevProvider is still clearing must abort the superseded selection
            p2.deferClearCompletion = YES;
            [events removeAllObjects];
            __block NSError *supersededErr = nil;
            [router selectTargetForHostUUID:@"HOST-UUID-1" providerId:@"tailscale" targetIP:@"100.64.0.10" basePort:48989 completion:^(NSString *addr, NSError *err) {
                assert(addr == nil);
                supersededErr = err;
            }];
            assert(p2.pendingClearCompletion != nil);
            dispatch_block_t staleClearDone = p2.pendingClearCompletion;
            p2.pendingClearCompletion = nil;
            p2.deferClearCompletion = NO;
            // Clear active target supersedes the pending selection
            [router clearActiveTarget];
            staleClearDone();
            assert(supersededErr != nil && supersededErr.code == 499);
            assert(events.count == 1 && [events[0] isEqualToString:@"easytier:clear"]);
            p1.deferClearCompletion = NO;
        }

        [defaults removePersistentDomainForName:suite];
        NSLog(@"NetworkRouterCheck passed!");
    }
    return 0;
}
