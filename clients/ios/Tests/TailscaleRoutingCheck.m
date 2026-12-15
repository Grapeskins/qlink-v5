#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "TailscaleState.h"
#import "TailscaleManager.h"
#import "DiscoveryWorker.h"
#import "TemporaryHost.h"
#import "ServerInfoResponse.h"
#import "HttpManager.h"
#import "HttpRequest.h"
#import "DataManager.h"
#import "SLNetworkRouter.h"
#include <assert.h>

// Minimal runtime stubs so we can execute the real TailscaleState, TailscaleManager,
// and DiscoveryWorker classes without CoreData or live network I/O.
void Log(LogLevel level, NSString *fmt, ...) {}
void LogTag(LogLevel level, NSString *tag, NSString *fmt, ...) {}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wprotocol"

@implementation HttpResponse
@synthesize data, statusCode, statusMessage;
- (BOOL)isStatusOk { return NO; }
- (NSString *)getStringTag:(NSString *)tag { return nil; }
@end

@implementation TemporaryHost
- (id)init {
    if ((self = [super init])) {
        self.appList = [NSSet set];
        self.currentGame = @"0";
        self.state = StateUnknown;
    }
    return self;
}
- (id)initFromHost:(Host *)host { return [self init]; }
- (NSComparisonResult)compareName:(TemporaryHost *)other { return [self.name caseInsensitiveCompare:other.name]; }
- (void)propagateChangesToParent:(Host *)host {}
@end

@implementation HttpRequest
+ (HttpRequest *)requestForResponse:(id<Response>)response withUrlRequest:(NSURLRequest *)req { return [[HttpRequest alloc] init]; }
+ (HttpRequest *)requestForResponse:(id<Response>)response withUrlRequest:(NSURLRequest *)req fallbackError:(int)error fallbackRequest:(NSURLRequest *)fallbackReq { return [[HttpRequest alloc] init]; }
@end

@implementation HttpManager
- (id)initWithAddress:(NSString *)address httpsPort:(unsigned short)httpsPort serverCert:(NSData *)serverCert { return [super init]; }
- (NSURLRequest *)newServerInfoRequest:(bool)fastFail { return [NSURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1"]]; }
- (NSURLRequest *)newHttpServerInfoRequest { return [NSURLRequest requestWithURL:[NSURL URLWithString:@"http://127.0.0.1"]]; }
- (void)executeRequestSynchronously:(HttpRequest *)request {}
@end

@implementation DataManager
- (void)updateHost:(TemporaryHost *)host {}
@end

@interface FakeServerInfoResponse : ServerInfoResponse
@property (nonatomic) BOOL ok;
@property (nonatomic, copy) NSString *responseUUID;
@property (nonatomic, copy) NSString *responseLocalAddress;
@property (nonatomic, copy) NSString *responseExternalAddress;
@end

@implementation FakeServerInfoResponse
- (BOOL)isStatusOk { return self.ok; }
- (NSString *)getStringTag:(NSString *)tag {
    if ([tag isEqualToString:TAG_UNIQUE_ID]) return self.responseUUID;
    return nil;
}
- (void)populateHost:(TemporaryHost *)host {
    if (self.responseUUID.length > 0) host.uuid = self.responseUUID;
    if (self.responseLocalAddress.length > 0) host.localAddress = self.responseLocalAddress;
    if (self.responseExternalAddress.length > 0) host.externalAddress = self.responseExternalAddress;
}
@end

@implementation ServerInfoResponse
- (BOOL)isStatusOk { return NO; }
- (void)populateWithData:(NSData *)xml {}
- (void)populateHost:(TemporaryHost *)host {}
@end

#pragma clang diagnostic pop

// Expose private selectors for deterministic unit testing.
@interface TailscaleManager (TestingHooks)
- (void)publishState:(TailscaleState *)newState;
- (void)handleDidEnterBackground;
@end

@interface FakeTailscaleManager : TailscaleManager
@property (nonatomic) BOOL stubEnabled;
@property (nonatomic) BOOL stubIsRecovering;
@property (nonatomic) BOOL stubNeedsRecovery;
@property (nonatomic, copy, nullable) NSString *stubActiveTargetIP;
@property (nonatomic, copy, nullable) NSString *stubActiveTargetUuid;
@property (nonatomic, copy) NSSet<NSString *> *reachableProbeIPs;
@property (nonatomic, strong) NSMutableArray<NSString *> *probedHostIPs;
@property (nonatomic) NSUInteger clearTargetCallCount;
@end

@implementation FakeTailscaleManager
- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults {
    if ((self = [super initWithUserDefaults:userDefaults enableSystemObservers:NO])) {
        _probedHostIPs = [NSMutableArray array];
        _reachableProbeIPs = [NSSet set];
    }
    return self;
}
- (BOOL)enabled { return self.stubEnabled; }
- (BOOL)isRecovering { return self.stubIsRecovering; }
- (BOOL)needsRecovery { return self.stubNeedsRecovery; }
- (NSString *)activeTargetIP { return self.stubActiveTargetIP; }
- (NSString *)activeTargetUuid { return self.stubActiveTargetUuid; }
- (void)clearTarget {
    self.clearTargetCallCount++;
    self.stubActiveTargetIP = nil;
    self.stubActiveTargetUuid = nil;
    [super clearTarget];
}
- (BOOL)isProxyingHostUUID:(NSString *)uuid {
    return uuid.length > 0 &&
           self.stubActiveTargetIP.length > 0 &&
           self.state.phase == TailscalePhaseRunning &&
           !self.stubIsRecovering &&
           !self.stubNeedsRecovery &&
           [self.stubActiveTargetUuid isEqualToString:uuid];
}
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable __autoreleasing *)error {
    [self.probedHostIPs addObject:targetIP ?: @""];
    return [self.reachableProbeIPs containsObject:targetIP];
}
@end

@interface DiscoveryWorker (TestingOverrides)
- (TailscaleManager *)tailscaleManager;
- (BOOL)isActiveNetworkVPN;
- (BOOL)isAddressOnLocalEnInterface:(NSString *)address;
- (ServerInfoResponse *)requestInfoAtAddress:(NSString *)address cert:(NSData *)cert;
- (void)persistHostUpdate;
@end

@interface TestableDiscoveryWorker : DiscoveryWorker
@property (nonatomic, strong) TailscaleManager *injectedTailscaleManager;
@property (nonatomic, copy) NSDictionary<NSString *, FakeServerInfoResponse *> *responsesByAddress;
@property (nonatomic, strong) NSMutableArray<NSString *> *requestedAddresses;
@property (nonatomic) NSUInteger persistCount;
@property (nonatomic) BOOL stubVpnActive;
@property (nonatomic, copy) NSSet<NSString *> *stubOnLinkAddresses;
@end

@implementation TestableDiscoveryWorker
- (instancetype)initWithHost:(TemporaryHost *)host manager:(TailscaleManager *)manager {
    if ((self = [super initWithHost:host uniqueId:@"test-client"])) {
        _injectedTailscaleManager = manager;
        _requestedAddresses = [NSMutableArray array];
        _stubOnLinkAddresses = [NSSet set];
    }
    return self;
}
- (TailscaleManager *)tailscaleManager {
    return self.injectedTailscaleManager;
}
- (BOOL)isActiveNetworkVPN {
    return self.stubVpnActive;
}
- (BOOL)isAddressOnLocalEnInterface:(NSString *)address {
    return [self.stubOnLinkAddresses containsObject:address ?: @""];
}
- (ServerInfoResponse *)requestInfoAtAddress:(NSString *)address cert:(NSData *)cert {
    [self.requestedAddresses addObject:address ?: @""];
    FakeServerInfoResponse *resp = self.responsesByAddress[address];
    if (resp != nil) return resp;
    FakeServerInfoResponse *fail = [[FakeServerInfoResponse alloc] init];
    fail.ok = NO;
    return fail;
}
- (void)persistHostUpdate {
    if (self.skipPersistence) {
        return;
    }
    self.persistCount++;
}
@end

static FakeServerInfoResponse *OKResponse(NSString *uuid) {
    FakeServerInfoResponse *resp = [[FakeServerInfoResponse alloc] init];
    resp.ok = YES;
    resp.responseUUID = uuid;
    return resp;
}

static TailscaleState *RunningStateWithPeers(NSString *targetIp, NSString *connMode, NSString *relay) {
    NSString *json = [NSString stringWithFormat:
        @"{\"phase\":\"running\",\"ip\":\"100.64.1.2\",\"targetIp\":\"%@\",\"connectionMode\":\"%@\",\"relay\":\"%@\","
         "\"peers\":["
         "{\"id\":\"peer-a\",\"hostname\":\"studio-sl-server\",\"ip\":\"100.64.1.9\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"relay\",\"relay\":\"hkg\"},"
         "{\"id\":\"peer-b\",\"hostname\":\"workstation-sl-server\",\"ip\":\"100.64.1.20\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"direct\",\"relay\":\"\"}"
         "]}",
        targetIp ?: @"", connMode ?: @"", relay ?: @""];
    return [TailscaleState stateFromJSONString:json];
}

int main(void) {
    @autoreleasepool {
        NSString *suiteName = [NSString stringWithFormat:@"SideLantern.RoutingCheck.%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];

        // 1. Persisted UUID-to-Tailscale mapping survives re-initialization and matches peer even with LAN IP / different display name.
        {
            TailscaleManager *mgr1 = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
            TailscalePeer *peerA = [[TailscalePeer alloc] initWithPeerID:@"peer-a"
                                                                hostname:@"studio-sl-server"
                                                                 dnsName:@"studio.ts.net."
                                                                      ip:@"100.64.1.9"
                                                                      os:@"macOS"
                                                                  online:YES
                                                           isSideLantern:YES
                                                          connectionMode:@"relay"
                                                                   relay:@"hkg"];
            [mgr1 bindHostUUID:@"uuid-a" toPeer:peerA];
            [mgr1 setActiveTargetUuid:@"uuid-a"];
            assert([[mgr1 persistedTailscaleIPForHostUUID:@"uuid-a"] isEqualToString:@"100.64.1.9"]);
            assert([mgr1.lastActiveTargetUuid isEqualToString:@"uuid-a"]);

            // Re-create manager from same defaults (cold start simulation)
            TailscaleManager *mgr2 = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
            assert([[mgr2 persistedTailscaleIPForHostUUID:@"uuid-a"] isEqualToString:@"100.64.1.9"]);
            assert([mgr2.lastActiveTargetUuid isEqualToString:@"uuid-a"]);
            [mgr2 publishState:RunningStateWithPeers(@"", @"", @"")];

            TemporaryHost *hostA = [[TemporaryHost alloc] init];
            hostA.uuid = @"uuid-a";
            hostA.name = @"Completely Renamed Mac";
            hostA.address = @"192.168.1.50";
            TailscalePeer *matched = [mgr2 matchingOnlinePeerForHost:hostA];
            assert(matched != nil && [matched.ip isEqualToString:@"100.64.1.9"]);

            // Background notification marks needsRecovery while keeping target intent
            [mgr2 setEnabled:YES completion:nil];
            [mgr2 handleDidEnterBackground];
            assert(mgr2.needsRecovery == YES);
            assert([mgr2.lastActiveTargetUuid isEqualToString:@"uuid-a"]);
        }

        // 2. Fake-online removal: active 127.0.0.1 target whose real /serverinfo fails MUST become StateOffline (never fake StateOnline).
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.stubActiveTargetIP = @"100.64.1.9";
            mgr.stubActiveTargetUuid = @"uuid-a";
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"relay", @"hkg")];

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-a";
            host.name = @"Studio";
            host.localAddress = @"192.168.1.50:47989";
            host.activeAddress = @"127.0.0.1";
            host.state = StateOnline;

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{}; // LAN and 127.0.0.1 both fail
            [worker discoverHost];

            assert(host.state == StateOffline);
            assert([mgr hostRouteForUUID:@"uuid-a"] == TailscaleHostRouteNone);
            assert([worker.requestedAddresses containsObject:@"192.168.1.50:47989"]);
            assert([worker.requestedAddresses containsObject:@"127.0.0.1"]);
        }

        // 3. LAN priority over Tailscale: when LAN succeeds, route switches to LAN without probing 127.0.0.1.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.stubActiveTargetIP = @"100.64.1.9";
            mgr.stubActiveTargetUuid = @"uuid-a";
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"direct", @"")];

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-a";
            host.name = @"Studio";
            host.localAddress = @"192.168.1.50:47989";
            host.address = @"100.64.1.9";
            host.activeAddress = @"127.0.0.1";
            host.state = StateUnknown;

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{@"192.168.1.50:47989": OKResponse(@"uuid-a")};
            [worker discoverHost];

            assert(host.state == StateOnline);
            assert([host.activeAddress isEqualToString:@"192.168.1.50:47989"]);
            assert([mgr hostRouteForUUID:@"uuid-a"] == TailscaleHostRouteLAN);
            assert(mgr.clearTargetCallCount == 1);
            assert(mgr.activeTargetIP == nil);
            assert(mgr.activeTargetUuid == nil);
            assert(![worker.requestedAddresses containsObject:@"127.0.0.1"]);
            assert(![worker.requestedAddresses containsObject:@"100.64.1.9"]);
        }

        // 4. Tailscale recovering/needsRecovery -> host stays StateUnknown (Checking) when LAN fails.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.stubNeedsRecovery = YES;
            [mgr publishState:[RunningStateWithPeers(@"100.64.1.9", @"relay", @"hkg") stateWithPhase:TailscalePhaseRecovering phaseString:@"recovering"]];

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-a";
            host.name = @"Studio";
            host.localAddress = @"192.168.1.50:47989";
            host.state = StateOnline;

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{};
            [worker discoverHost];

            assert(host.state == StateUnknown);
            assert(![worker.requestedAddresses containsObject:@"127.0.0.1"]);
        }

        // 5. LAN fails -> Tailscale Running -> active 127.0.0.1 probe succeeds -> preserves LAN/WAN addresses and sets Relay route.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.stubActiveTargetIP = @"100.64.1.9";
            mgr.stubActiveTargetUuid = @"uuid-a";
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"relay", @"hkg")];

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-a";
            host.name = @"Studio";
            host.address = @"192.168.1.50";
            host.localAddress = @"192.168.1.50:47989";
            host.externalAddress = @"203.0.113.10:47989";
            host.activeAddress = @"127.0.0.1";

            FakeServerInfoResponse *ok = OKResponse(@"uuid-a");
            ok.responseLocalAddress = @"10.0.0.99:47989"; // ensure saved localAddress is preserved
            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{@"127.0.0.1": ok};
            [worker discoverHost];

            assert(host.state == StateOnline);
            assert([host.activeAddress isEqualToString:@"127.0.0.1"]);
            assert([host.localAddress isEqualToString:@"192.168.1.50:47989"]);
            assert([host.externalAddress isEqualToString:@"203.0.113.10:47989"]);
            assert([mgr hostRouteForUUID:@"uuid-a"] == TailscaleHostRouteTailscaleRelay);
            assert([[mgr hostRelayForUUID:@"uuid-a"] isEqualToString:@"hkg"]);
        }

        // 6. Non-active Tailscale host uses probeHostIP: without hijacking 127.0.0.1.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.stubActiveTargetIP = @"100.64.1.9"; // Host A owns 127.0.0.1
            mgr.stubActiveTargetUuid = @"uuid-a";
            mgr.reachableProbeIPs = [NSSet setWithObject:@"100.64.1.20"];
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"relay", @"hkg")];
            [mgr bindHostUUID:@"uuid-b" toTailscaleIP:@"100.64.1.20" peerID:@"peer-b" hostname:@"workstation-sl-server" basePort:47989];

            TemporaryHost *hostB = [[TemporaryHost alloc] init];
            hostB.uuid = @"uuid-b";
            hostB.name = @"Workstation";
            hostB.localAddress = @"192.168.1.60:47989";
            hostB.activeAddress = @"127.0.0.1"; // stale loopback from earlier session

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:hostB manager:mgr];
            worker.responsesByAddress = @{};
            [worker discoverHost];

            assert(hostB.state == StateOnline);
            assert(![worker.requestedAddresses containsObject:@"127.0.0.1"]);
            assert([mgr.probedHostIPs containsObject:@"100.64.1.20"]);
            assert([mgr hostRouteForUUID:@"uuid-b"] == TailscaleHostRouteTailscaleDirect);
            assert(!TailscaleIsLoopbackAddress(hostB.activeAddress));
        }

        // 7. LAN + Tailscale unavailable -> WAN fallback sets TailscaleHostRouteWAN.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = NO;

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-wan";
            host.name = @"RemoteBox";
            host.localAddress = @"192.168.1.70:47989";
            host.externalAddress = @"203.0.113.55:47989";

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{@"203.0.113.55:47989": OKResponse(@"uuid-wan")};
            [worker discoverHost];

            assert(host.state == StateOnline);
            assert([host.activeAddress isEqualToString:@"203.0.113.55:47989"]);
            assert([mgr hostRouteForUUID:@"uuid-wan"] == TailscaleHostRouteWAN);
        }

        // 8. Direct grace window tracking, expiry notification, warmupPeers:, waitForDirect:, route sync, and target resolution.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"relay", @"hkg")];
            [mgr bindHostUUID:@"uuid-a" toTailscaleIP:@"100.64.1.9" peerID:@"peer-a" hostname:@"studio-sl-server" basePort:47989];
            [mgr setHostRoute:TailscaleHostRouteTailscaleRelay relay:@"hkg" forUUID:@"uuid-a"];
            [mgr setHostRoute:TailscaleHostRouteLAN relay:nil forUUID:@"uuid-lan"];
            assert([SLNetworkRouter.sharedRouter hostRouteForUUID:@"uuid-a"] == SLHostRouteMeshRelay);
            assert([[SLNetworkRouter.sharedRouter hostProviderIdForUUID:@"uuid-a"] isEqualToString:@"tailscale"]);
            assert([[SLNetworkRouter.sharedRouter hostRelayForUUID:@"uuid-a"] isEqualToString:@"hkg"]);
            assert([SLNetworkRouter.sharedRouter hostRouteForUUID:@"uuid-lan"] == SLHostRouteLAN);

            // Entering Running from Stopped automatically opens the 2.0s direct-optimization grace window
            assert(mgr.directGraceUntil != nil);
            assert([mgr isInDirectGraceWindow]);

            // Reset grace window and verify explicit duration + one-shot expiry notification
            [mgr beginDirectGraceWindowWithDuration:0];
            assert(![mgr isInDirectGraceWindow]);

            __block BOOL graceExpiredNotified = NO;
            id token = [NSNotificationCenter.defaultCenter addObserverForName:TailscaleManagerDidUpdateStateNotification
                                                                       object:mgr
                                                                        queue:nil
                                                                   usingBlock:^(NSNotification *note) {
                (void)note;
                if (![mgr isInDirectGraceWindow]) {
                    graceExpiredNotified = YES;
                }
            }];
            [mgr beginDirectGraceWindowWithDuration:0.12];
            assert(mgr.directGraceUntil != nil);
            assert([mgr isInDirectGraceWindow]);
            assert([mgr isInDirectGraceWindowAtDate:[mgr.directGraceUntil dateByAddingTimeInterval:-0.01]]);
            assert(![mgr isInDirectGraceWindowAtDate:[mgr.directGraceUntil dateByAddingTimeInterval:0.01]]);

            NSDate *spinUntil = [NSDate dateWithTimeIntervalSinceNow:0.5];
            while (!graceExpiredNotified && spinUntil.timeIntervalSinceNow > 0) {
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            [NSNotificationCenter.defaultCenter removeObserver:token];
            assert(![mgr isInDirectGraceWindow]);
            assert(graceExpiredNotified);

            // warmupPeers: for already-direct peers only MUST NOT reopen global 2.0s grace window
            [mgr warmupPeers:@[@"100.64.1.20"]];
            assert(![mgr isInDirectGraceWindow]);

            // warmupPeers: with a non-direct peer reopens 2.0s grace window safely even without live TsnetMobile client
            [mgr warmupPeers:@[@" 100.64.1.9 ", @"", @"100.64.1.9", @"100.64.1.20"]];
            assert([mgr isInDirectGraceWindow]);

            // waitForDirect: returns immediately for already-direct peer, guards main thread without blocking for relay peer
            assert([NSThread isMainThread]);
            assert([[mgr waitForDirect:@"100.64.1.20" timeoutMs:1500] isEqualToString:@"direct"]);
            assert([[mgr waitForDirect:@"100.64.1.9" timeoutMs:1500] isEqualToString:@"relay"]);
            assert([[mgr waitForDirect:@"" timeoutMs:1500] isEqualToString:@"idle"]);

            // publishState: immediately syncs Tailscale relay -> direct route without disturbing LAN routes
            [mgr publishState:RunningStateWithPeers(@"100.64.1.9", @"direct", @"")];
            assert([mgr hostRouteForUUID:@"uuid-a"] == TailscaleHostRouteTailscaleDirect);
            assert([mgr hostRelayForUUID:@"uuid-a"] == nil);
            assert([mgr hostRouteForUUID:@"uuid-lan"] == TailscaleHostRouteLAN);
            assert([SLNetworkRouter.sharedRouter hostRouteForUUID:@"uuid-a"] == SLHostRouteMeshDirect);
            assert([SLNetworkRouter.sharedRouter hostRelayForUUID:@"uuid-a"] == nil);
            assert([SLNetworkRouter.sharedRouter hostRouteForUUID:@"uuid-lan"] == SLHostRouteLAN);

            // tailscaleIPsForHosts: deduplicates persisted, CGNAT, and matched peer IPs
            TemporaryHost *hostA = [[TemporaryHost alloc] init];
            hostA.uuid = @"uuid-a";
            hostA.name = @"Studio";
            hostA.address = @"100.64.1.9:47989";
            TemporaryHost *hostB = [[TemporaryHost alloc] init];
            hostB.uuid = @"uuid-b";
            hostB.name = @"workstation";
            NSArray<NSString *> *ips = [mgr tailscaleIPsForHosts:@[hostA, hostB]];
            assert(ips.count == 2);
            assert([ips containsObject:@"100.64.1.9"]);
            assert([ips containsObject:@"100.64.1.20"]);

            // tailscaleTargetIPForStreamAddress: resolves only Tailscale routes (nil for LAN/WAN)
            mgr.stubActiveTargetIP = @"100.64.1.9";
            mgr.stubActiveTargetUuid = @"uuid-a";
            assert([[mgr tailscaleTargetIPForStreamAddress:@"127.0.0.1:47989" host:hostA] isEqualToString:@"100.64.1.9"]);
            assert([[mgr tailscaleTargetIPForStreamAddress:@"100.64.1.20:47989" host:hostB] isEqualToString:@"100.64.1.20"]);
            assert([mgr tailscaleTargetIPForStreamAddress:@"192.168.1.50:47989" host:hostA] == nil);
            assert([mgr tailscaleTargetIPForStreamAddress:@"203.0.113.10:47989" host:hostA] == nil);

            // Clearing a manager route clears the corresponding router route/provider/relay.
            [mgr clearHostRouteForUUID:@"uuid-a"];
            assert([SLNetworkRouter.sharedRouter hostRouteForUUID:@"uuid-a"] == SLHostRouteNone);
            assert([SLNetworkRouter.sharedRouter hostProviderIdForUUID:@"uuid-a"] == nil);
        }

        // 9. Link-local 169.254.0.0/16 is excluded from LAN probing; 5G+VPN off-link private IP routes via Tailscale/WAN, not LAN; skipPersistence guards CoreData.
        {
            FakeTailscaleManager *mgr = [[FakeTailscaleManager alloc] initWithUserDefaults:defaults];
            mgr.stubEnabled = YES;
            mgr.reachableProbeIPs = [NSSet setWithObject:@"100.64.1.9"];
            [mgr publishState:RunningStateWithPeers(@"", @"", @"")];
            [mgr bindHostUUID:@"uuid-ll" toTailscaleIP:@"100.64.1.9" peerID:@"peer-a" hostname:@"studio-sl-server" basePort:47989];

            TemporaryHost *host = [[TemporaryHost alloc] init];
            host.uuid = @"uuid-ll";
            host.name = @"Studio";
            host.localAddress = @"169.254.22.10:47989";
            host.address = @"169.254.22.10:47989";

            TestableDiscoveryWorker *worker = [[TestableDiscoveryWorker alloc] initWithHost:host manager:mgr];
            worker.responsesByAddress = @{@"169.254.22.10:47989": OKResponse(@"uuid-ll")};
            [worker discoverHost];

            assert(![worker.requestedAddresses containsObject:@"169.254.22.10:47989"]);
            assert(host.state == StateOnline);
            assert([mgr hostRouteForUUID:@"uuid-ll"] == TailscaleHostRouteTailscaleRelay);

            // 5G + VPN with off-link private IP must NOT probe as LAN; routes via Tailscale instead.
            TemporaryHost *vpnHost = [[TemporaryHost alloc] init];
            vpnHost.uuid = @"uuid-ll";
            vpnHost.name = @"Studio";
            vpnHost.localAddress = @"192.168.1.50:47989";

            TestableDiscoveryWorker *vpnWorker = [[TestableDiscoveryWorker alloc] initWithHost:vpnHost manager:mgr];
            vpnWorker.stubVpnActive = YES;
            vpnWorker.stubOnLinkAddresses = [NSSet set]; // off-link
            vpnWorker.responsesByAddress = @{@"192.168.1.50:47989": OKResponse(@"uuid-ll")};
            [vpnWorker discoverHost];

            assert(![vpnWorker.requestedAddresses containsObject:@"192.168.1.50:47989"]);
            assert([mgr hostRouteForUUID:@"uuid-ll"] == TailscaleHostRouteTailscaleRelay);

            // 5G + VPN with Tailscale disabled falls back to WAN (never LAN) for off-link private IP.
            mgr.stubEnabled = NO;
            TestableDiscoveryWorker *vpnWanWorker = [[TestableDiscoveryWorker alloc] initWithHost:vpnHost manager:mgr];
            vpnWanWorker.stubVpnActive = YES;
            vpnWanWorker.stubOnLinkAddresses = [NSSet set];
            vpnWanWorker.responsesByAddress = @{@"192.168.1.50:47989": OKResponse(@"uuid-ll")};
            [vpnWanWorker discoverHost];

            assert(vpnHost.state == StateOnline);
            assert([mgr hostRouteForUUID:@"uuid-ll"] == TailscaleHostRouteWAN);

            // Split-tunnel VPN with on-link private IP keeps LAN route.
            TestableDiscoveryWorker *splitWorker = [[TestableDiscoveryWorker alloc] initWithHost:vpnHost manager:mgr];
            splitWorker.stubVpnActive = YES;
            splitWorker.stubOnLinkAddresses = [NSSet setWithObject:@"192.168.1.50:47989"];
            splitWorker.responsesByAddress = @{@"192.168.1.50:47989": OKResponse(@"uuid-ll")};
            splitWorker.skipPersistence = YES;
            [splitWorker discoverHost];

            assert(vpnHost.state == StateOnline);
            assert([mgr hostRouteForUUID:@"uuid-ll"] == TailscaleHostRouteLAN);
            assert(splitWorker.persistCount == 0);
        }

        // 10. clearTarget prevents stale publishState: from resurrecting activeTargetIP / router target,
        // and publishState: with empty targetIp while Running clears activeTargetIP.
        {
            TailscaleManager *realMgr = [[TailscaleManager alloc] initWithUserDefaults:defaults enableSystemObservers:NO];
            [realMgr publishState:RunningStateWithPeers(@"100.64.1.9", @"direct", @"")];
            [realMgr setActiveTargetUuid:@"uuid-a"];
            assert([realMgr.activeTargetIP isEqualToString:@"100.64.1.9"]);
            assert([SLNetworkRouter.sharedRouter.activeTargetIP isEqualToString:@"100.64.1.9"]);

            // Empty targetIp while Running clears activeTargetIP
            [realMgr publishState:RunningStateWithPeers(@"", @"idle", @"")];
            assert(realMgr.activeTargetIP == nil);
            assert(SLNetworkRouter.sharedRouter.activeTargetIP == nil);

            // Re-establish target, then clearTarget -> stale publishState: with old targetIp must NOT resurrect it
            [realMgr publishState:RunningStateWithPeers(@"100.64.1.9", @"direct", @"")];
            [realMgr setActiveTargetUuid:@"uuid-a"];
            assert([realMgr.activeTargetIP isEqualToString:@"100.64.1.9"]);
            [realMgr clearTarget];
            assert(realMgr.activeTargetIP == nil);
            assert(SLNetworkRouter.sharedRouter.activeTargetIP == nil);
            [realMgr publishState:RunningStateWithPeers(@"100.64.1.9", @"direct", @"")];
            assert(realMgr.activeTargetIP == nil);
            assert(SLNetworkRouter.sharedRouter.activeTargetIP == nil);
        }

        [defaults removePersistentDomainForName:suiteName];
        puts("Tailscale routing and lifecycle checks passed");
    }
    return 0;
}
