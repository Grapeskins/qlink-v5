#import <UIKit/UIKit.h>
#import <unistd.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>

// Loaded into the simulator's Debug app to exercise production dual-bitrate,
// route detection, live bitrate hot-switch commit triggers, timeouts, and error UI.

@protocol DualCheckDataManager <NSObject>
- (id)getSettings;
- (void)saveVideoWidth:(NSNumber *)width height:(NSNumber *)height framerate:(NSNumber *)framerate bitrate:(NSNumber *)bitrate;
- (void)saveRemoteBitrate:(NSInteger)remoteBitrate;
- (void)saveVideoBitrate:(NSInteger)bitrate forRemoteRoute:(BOOL)isRemote;
@end

@protocol DualCheckTempSettings <NSObject>
+ (NSInteger)clampedBitrate:(NSInteger)bitrate;
+ (NSInteger)defaultRemoteBitrateForLANBitrate:(NSInteger)lanBitrate;
+ (BOOL)hasExplicitRemoteBitrateInUserDefaults:(NSUserDefaults *)defaults;
+ (NSInteger)resolvedRemoteBitrateFromUserDefaults:(NSUserDefaults *)defaults lanBitrate:(NSInteger)lanBitrate;
@end

@protocol DualCheckTailscaleManager <NSObject>
+ (id)sharedManager;
- (id)initWithUserDefaults:(NSUserDefaults *)userDefaults enableSystemObservers:(BOOL)enableSystemObservers;
- (void)publishState:(id)newState;
- (void)setActiveTargetUuid:(NSString *)uuid;
- (void)bindHostUUID:(NSString *)uuid toTailscaleIP:(NSString *)ip peerID:(NSString *)peerID hostname:(NSString *)hostname basePort:(NSInteger)basePort;
- (BOOL)isLoopbackTargetForUUID:(NSString *)uuid;
- (BOOL)isProxiedLoopbackAddress:(NSString *)addressPortString;
- (BOOL)isRemoteRouteForAddress:(NSString *)addressPortString hostUUID:(NSString *)hostUUID vpnActive:(BOOL)vpnActive;
- (BOOL)isRemoteRouteForAddress:(NSString *)addressPortString hostUUID:(NSString *)hostUUID vpnActive:(BOOL)vpnActive onLinkLAN:(BOOL)onLinkLAN;
- (void)setHostRoute:(NSInteger)route relay:(NSString *)relay forUUID:(NSString *)uuid;
- (void)clearHostRouteForUUID:(NSString *)uuid;
@end

@protocol DualCheckHostBinding <NSObject>
- (id)initWithProviderId:(NSString *)providerId
                   peerIP:(NSString *)peerIP
                   peerID:(NSString *)peerID
                 hostname:(NSString *)hostname
                 basePort:(NSInteger)basePort;
@end

@protocol DualCheckNetworkRouter <NSObject>
+ (id)sharedRouter;
- (void)registerProvider:(id)provider;
- (void)setHostRoute:(NSInteger)route
          providerId:(NSString *)providerId
               relay:(NSString *)relay
             forUUID:(NSString *)uuid;
- (NSInteger)hostRouteForUUID:(NSString *)uuid;
- (NSString *)hostProviderIdForUUID:(NSString *)uuid;
- (NSString *)hostRelayForUUID:(NSString *)uuid;
- (void)clearHostRouteForUUID:(NSString *)uuid;
- (void)clearHostRouteForUUID:(NSString *)uuid providerId:(NSString *)providerId;
- (void)bindHostUUID:(NSString *)uuid binding:(id)binding;
- (void)removeBindingForHostUUID:(NSString *)uuid providerId:(NSString *)providerId;
- (NSString *)connectionModeForHostUUID:(NSString *)uuid targetIP:(NSString *)targetIP;
- (BOOL)isRemoteRouteForAddress:(NSString *)addressPortString
                       hostUUID:(NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive
                      onLinkLAN:(BOOL)onLinkLAN;
@end

@protocol DualCheckRelayUpgradeController <NSObject>
- (id)initWithSavedTargetBitrateKbps:(NSInteger)savedTargetBitrateKbps
                            schedule:(void (^)(NSTimeInterval delay, void (^operation)(void)))schedule
                      restoreHandler:(void (^)(NSInteger targetBitrateKbps))restoreHandler;
- (void)handleConnectionMode:(NSString *)connectionMode;
- (void)markManualVideoReady;
- (void)markRestoreSucceeded;
@property (nonatomic, readonly) BOOL pendingDirectDebounce;
@property (nonatomic, readonly) BOOL restoreInFlight;
@property (nonatomic, readonly) BOOL relayBitrateCapped;
@end

@interface DualCheckForwardingProvider : NSObject
@property (nonatomic, strong) id forwarder;
@end

@implementation DualCheckForwardingProvider
- (NSString *)providerId { return @"tailscale"; }
- (NSString *)displayName { return @"Tailscale"; }
- (NSInteger)authType { return 1; }
- (BOOL)supportsRelay { return YES; }
- (BOOL)supportsPeerDiscovery { return YES; }
- (NSInteger)mtuPacketCap { return 1024; }
- (NSInteger)relayPreferenceRank { return 100; }
- (BOOL)isAvailable { return YES; }
- (BOOL)enabled { return YES; }
- (NSInteger)phase {
    return [self.forwarder respondsToSelector:@selector(phase)] ? [self.forwarder phase] : 4;
}
- (NSString *)selfIP { return @""; }
- (NSArray *)peers { return @[]; }
- (void)startIfEnabled {}
- (void)setEnabled:(BOOL)enabled completion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)recoverIfNeededWithCompletion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)refreshPeersWithCompletion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)warmupPeers:(NSArray<NSString *> *)ips {
    if ([self.forwarder respondsToSelector:@selector(warmupPeers:)]) {
        [self.forwarder warmupPeers:ips];
    }
}
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs {
    if ([self.forwarder respondsToSelector:@selector(waitForDirect:timeoutMs:)]) {
        return [self.forwarder waitForDirect:targetIP timeoutMs:timeoutMs];
    }
    return @"direct";
}
- (NSString *)connectionModeForTargetIP:(NSString *)targetIP {
    if ([self.forwarder respondsToSelector:@selector(connectionModeForTargetIP:)]) {
        return [self.forwarder connectionModeForTargetIP:targetIP];
    }
    return @"idle";
}
- (BOOL)isOverlayAddress:(NSString *)addressPortString {
    if ([self.forwarder respondsToSelector:@selector(isOverlayAddress:)]) {
        return [self.forwarder isOverlayAddress:addressPortString];
    }
    return NO;
}
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError **)error {
    return NO;
}
- (void)selectTargetIP:(NSString *)targetIP basePort:(NSInteger)basePort completion:(void (^)(NSString *, NSError *))completion {
    if (completion) completion(@"127.0.0.1", nil);
}
- (void)clearTarget {}
- (BOOL)isProxiedLoopbackAddress:(NSString *)addressPortString {
    if ([self.forwarder respondsToSelector:@selector(isProxiedLoopbackAddress:)]) {
        return [self.forwarder isProxiedLoopbackAddress:addressPortString];
    }
    return NO;
}
@end

@interface DualCheckSyntheticProvider : NSObject
@property (nonatomic, copy) NSString *providerIdentifier;
@property (nonatomic, copy) NSString *overlayPrefix;
@end

@implementation DualCheckSyntheticProvider
- (instancetype)init {
    if ((self = [super init])) {
        _providerIdentifier = @"easytier";
        _overlayPrefix = @"10.126.";
    }
    return self;
}
- (NSString *)providerId { return self.providerIdentifier; }
- (NSString *)displayName { return self.providerIdentifier; }
- (NSInteger)authType { return 1; }
- (BOOL)supportsRelay { return YES; }
- (BOOL)supportsPeerDiscovery { return YES; }
- (NSInteger)mtuPacketCap { return 1024; }
- (NSInteger)relayPreferenceRank { return 10; }
- (BOOL)isAvailable { return YES; }
- (BOOL)enabled { return YES; }
- (NSInteger)phase { return 4; }
- (NSString *)selfIP { return @"10.126.0.1"; }
- (NSArray *)peers { return @[]; }
- (void)startIfEnabled {}
- (void)setEnabled:(BOOL)enabled completion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)recoverIfNeededWithCompletion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)refreshPeersWithCompletion:(void (^)(NSError *))completion { if (completion) completion(nil); }
- (void)warmupPeers:(NSArray<NSString *> *)ips {}
- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs { return @"direct"; }
- (NSString *)connectionModeForTargetIP:(NSString *)targetIP { return @"relay"; }
- (BOOL)isOverlayAddress:(NSString *)addressPortString {
    return self.overlayPrefix.length > 0 && [addressPortString hasPrefix:self.overlayPrefix];
}
- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError **)error {
    return NO;
}
- (void)selectTargetIP:(NSString *)targetIP basePort:(NSInteger)basePort completion:(void (^)(NSString *, NSError *))completion {
    if (completion) completion(@"127.0.0.1", nil);
}
- (void)clearTarget {}
- (BOOL)isProxiedLoopbackAddress:(NSString *)addressPortString { return NO; }
@end

@protocol DualCheckTailscaleState <NSObject>
+ (id)stoppedState;
+ (id)stateFromJSONString:(NSString *)jsonString;
@end

@protocol DualCheckTailscaleProviderClass <NSObject>
+ (id)sharedProvider;
@end

@protocol DualCheckMainFrame <NSObject>
- (void)prepareToStreamApp:(id)app;
@end

@protocol DualCheckHttpManager <NSObject>
@property (nonatomic) BOOL remoteRoute;
- (id)initWithAddress:(NSString *)address httpsPort:(unsigned short)port serverCert:(NSData *)cert;
- (NSURLRequest *)newStreamModesRequest;
- (NSURLRequest *)newManualVideoRequestForSession:(NSString *)sessionIdentifier settings:(id)settings;
@end

@protocol DualCheckManualVideoSettings <NSObject>
- (id)initWithWidth:(NSInteger)width height:(NSInteger)height frameRate:(NSInteger)frameRate bitrate:(NSInteger)bitrate;
@property (nonatomic, readonly) NSInteger bitrate;
@end

@protocol DualCheckBitrateBudget <NSObject>
- (id)initWithBudget:(NSInteger)budget encoderBitrate:(NSInteger)encoderBitrate audioChannels:(NSInteger)audioChannels;
- (NSInteger)encoderBitrateForBudget:(NSInteger)budget;
@end

@protocol DualCheckSettingsVC <NSObject>
@property (strong, nonatomic) UILabel *bitrateLabel;
@property (strong, nonatomic) UISlider *bitrateSlider;
@property (strong, nonatomic) UISegmentedControl *framerateSelector;
@property (nonatomic) BOOL streaming;
@property (nonatomic) BOOL remoteRoute;
@property (nonatomic, copy) void (^videoSettingsChanged)(id settings, NSUInteger fields);
- (void)saveSettings;
- (void)updateManualVideoSettings:(id)settings
                        available:(BOOL)available
                         updating:(BOOL)updating
                          message:(NSString *)message
                          isError:(BOOL)isError
           confirmedBitrateBudget:(NSInteger)confirmedBitrateBudget;
@end

@protocol DualCheckSidebar <NSObject>
@property (nonatomic, readonly) id<DualCheckSettingsVC> settings;
@property (nonatomic) BOOL remoteRoute;
- (id)initWithParent:(UIViewController *)parent overlayParent:(UIViewController *)overlayParent;
- (void)showForHost:(id)host frame:(CGRect)frame streaming:(BOOL)streaming;
- (void)closeImmediately;
@end

@protocol DualCheckUtils <NSObject>
+ (BOOL)isActiveNetworkVPN;
+ (BOOL)isTailscaleCGNATAddress:(NSString *)addressPort;
+ (BOOL)isLinkLocalIPv4Address:(NSString *)addressPort;
+ (BOOL)isAddressOnLocalEnInterface:(NSString *)addressPort;
@end

@protocol DualCheckTemporaryHost <NSObject>
- (void)propagateChangesToParent:(id)parentHost;
@end

@interface DualCheckFakeParentHost : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *externalAddress;
@property (nonatomic, copy) NSString *localAddress;
@property (nonatomic, copy) NSString *ipv6Address;
@property (nonatomic, copy) NSString *mac;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *uuid;
@property (nonatomic) int serverCodecModeSupport;
@property (nonatomic, strong) NSData *serverCert;
@property (nonatomic, strong) NSNumber *pairState;
@end

@implementation DualCheckFakeParentHost
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        @throw [NSException exceptionWithName:@"DualBitrateCheckFailed" reason:message userInfo:nil];
    }
}

static void OnMain(void (^action)(void)) {
    __block NSException *failure;
    dispatch_sync(dispatch_get_main_queue(), ^{
        @try {
            action();
        } @catch (NSException *exception) {
            failure = exception;
        }
    });
    if (failure) @throw failure;
}

static void CheckPersistence(id<DualCheckDataManager> dataMan) {
    Class tempSettingsCls = NSClassFromString(@"TemporarySettings");
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *key = @"SideLantern.RemoteBitrateKbps";

    // Default helper edge cases
    Require([tempSettingsCls defaultRemoteBitrateForLANBitrate:0] == 15000, @"Unset LAN should default Remote to 15000 kbps");
    Require([tempSettingsCls defaultRemoteBitrateForLANBitrate:80000] == 15000, @"High LAN should cap default Remote to 15000 kbps");
    Require([tempSettingsCls defaultRemoteBitrateForLANBitrate:8000] == 8000, @"Low LAN should default Remote to MIN(lan, 15000)");
    Require([tempSettingsCls clampedBitrate:100] == 500, @"Bitrate below min did not clamp to 500");
    Require([tempSettingsCls clampedBitrate:300000] == 150000, @"Bitrate above max did not clamp to 150000");

    // Unset Remote defaults via DataManager
    [defaults removeObjectForKey:key];
    Require(![tempSettingsCls hasExplicitRemoteBitrateInUserDefaults:defaults], @"Unset remote key should report no explicit remote bitrate");
    [dataMan saveVideoWidth:nil height:nil framerate:nil bitrate:@80000];
    id settings = [dataMan getSettings];
    Require([[settings valueForKey:@"bitrate"] integerValue] == 80000, @"LAN bitrate was not persisted to CoreData");
    Require([[settings valueForKey:@"remoteBitrate"] integerValue] == 15000, @"Unset Remote bitrate did not default to 15000 kbps");

    [defaults removeObjectForKey:key];
    [dataMan saveVideoWidth:nil height:nil framerate:nil bitrate:@8000];
    settings = [dataMan getSettings];
    Require([[settings valueForKey:@"remoteBitrate"] integerValue] == 8000, @"Unset Remote bitrate did not default to MIN(lan, 15000)");

    // Clamping & independent route persistence
    [dataMan saveRemoteBitrate:100];
    Require([tempSettingsCls hasExplicitRemoteBitrateInUserDefaults:defaults], @"Saved remote bitrate should report explicit remote bitrate");
    Require([[[dataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 500, @"saveRemoteBitrate did not clamp low value");
    [dataMan saveRemoteBitrate:999999];
    Require([[[dataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 150000, @"saveRemoteBitrate did not clamp high value");

    [dataMan saveVideoBitrate:80000 forRemoteRoute:NO];
    [dataMan saveVideoBitrate:12000 forRemoteRoute:YES];
    settings = [dataMan getSettings];
    Require([[settings valueForKey:@"bitrate"] integerValue] == 80000, @"Remote save modified LAN bitrate");
    Require([[settings valueForKey:@"remoteBitrate"] integerValue] == 12000, @"Remote save did not persist Remote bitrate");

    [dataMan saveVideoBitrate:20000 forRemoteRoute:YES];
    settings = [dataMan getSettings];
    Require([[settings valueForKey:@"bitrate"] integerValue] == 80000, @"Second Remote save clobbered LAN bitrate");
    Require([[settings valueForKey:@"remoteBitrate"] integerValue] == 20000, @"Second Remote save did not update Remote bitrate");

    [dataMan saveVideoBitrate:50000 forRemoteRoute:NO];
    settings = [dataMan getSettings];
    Require([[settings valueForKey:@"bitrate"] integerValue] == 50000, @"LAN save did not update LAN bitrate");
    Require([[settings valueForKey:@"remoteBitrate"] integerValue] == 20000, @"LAN save clobbered Remote bitrate");

    puts("DualBitrateRuntimeCheck: TemporarySettings & DataManager persistence passed");
}

static void CheckRouteSelectionAndTimeouts(id<DualCheckDataManager> dataMan) {
    Class utilsCls = NSClassFromString(@"Utils");
    Class tsMgrCls = NSClassFromString(@"TailscaleManager");
    Class tsStateCls = NSClassFromString(@"TailscaleState");
    BOOL hostVpnActive = [utilsCls isActiveNetworkVPN];

    Require([utilsCls isTailscaleCGNATAddress:@"100.64.1.9:47989"], @"CGNAT address with port not detected");
    Require([utilsCls isTailscaleCGNATAddress:@"100.127.255.254"], @"Upper CGNAT boundary not detected");
    Require(![utilsCls isTailscaleCGNATAddress:@"192.168.1.50:47989"], @"LAN address falsely classified as CGNAT");
    Require(![utilsCls isTailscaleCGNATAddress:@"100.63.255.255"], @"Below CGNAT range falsely classified as CGNAT");
    Require(![utilsCls isTailscaleCGNATAddress:@"100.128.0.1"], @"Above CGNAT range falsely classified as CGNAT");

    Require([utilsCls isLinkLocalIPv4Address:@"169.254.0.1:47989"], @"Link-local IPv4 with port not detected");
    Require([utilsCls isLinkLocalIPv4Address:@"169.254.254.254"], @"Upper link-local boundary not detected");
    Require(![utilsCls isLinkLocalIPv4Address:@"192.168.1.50:47989"], @"Private LAN address falsely classified as link-local");

    // Verify getifaddrs() on-link en* helper never treats CGNAT, link-local, loopback, Tailscale IPv6, or WAN as on-link
    Require(![utilsCls isAddressOnLocalEnInterface:@"100.64.1.9:47989"], @"CGNAT must never be on-link LAN");
    Require(![utilsCls isAddressOnLocalEnInterface:@"169.254.10.20:47989"], @"Link-local 169.254.0.0/16 must never be on-link LAN");
    Require(![utilsCls isAddressOnLocalEnInterface:@"127.0.0.1:47989"], @"Loopback must never be on-link LAN");
    Require(![utilsCls isAddressOnLocalEnInterface:@"[fd7a:115c:a1e0::1]:47989"], @"Tailscale IPv6 ULA must never be on-link LAN");
    Require(![utilsCls isAddressOnLocalEnInterface:@"203.0.113.55:47989"], @"TEST-NET-3 WAN must not be on-link LAN");
    struct ifaddrs *ifList = NULL;
    if (getifaddrs(&ifList) == 0 && ifList != NULL) {
        for (struct ifaddrs *ifa = ifList; ifa != NULL; ifa = ifa->ifa_next) {
            if (ifa->ifa_name && ifa->ifa_addr && ifa->ifa_netmask &&
                (ifa->ifa_flags & IFF_UP) && !(ifa->ifa_flags & IFF_LOOPBACK) &&
                strncmp(ifa->ifa_name, "en", 2) == 0 && ifa->ifa_addr->sa_family == AF_INET) {
                uint32_t ip = ntohl(((struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr);
                if (ip != 0 && (ip & 0xFFFF0000) != 0xA9FE0000 && (ip & 0xFFC00000) != 0x64400000) {
                    char buf[INET_ADDRSTRLEN] = {0};
                    inet_ntop(AF_INET, &((struct sockaddr_in *)ifa->ifa_addr)->sin_addr, buf, sizeof(buf));
                    NSString *localEnHost = [NSString stringWithFormat:@"%s:47989", buf];
                    Require([utilsCls isAddressOnLocalEnInterface:localEnHost], @"Active en* IPv4 was not detected as on-link LAN");
                    Require([utilsCls isAddressOnLocalEnInterface:@"studio-pc.local:47989"], @"mDNS .local host should be on-link when active en* IPv4 exists");
                    break;
                }
            }
        }
        freeifaddrs(ifList);
    }

    // Deterministic TailscaleManager route matrix (including split-tunnel VPN + on-link LAN vs off-link LAN)
    NSString *suite = [@"SideLantern.DualBitrateCheck." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSUserDefaults *suiteDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    @try {
        id<DualCheckTailscaleManager> mgr = [[tsMgrCls alloc] initWithUserDefaults:suiteDefaults enableSystemObservers:NO];
        Require(![mgr isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u1" vpnActive:NO onLinkLAN:YES], @"On-link LAN without VPN should not be remote");
        Require(![mgr isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u1" vpnActive:YES onLinkLAN:YES], @"Split-tunnel VPN must keep on-link home LAN host as LAN");
        Require(![mgr isRemoteRouteForAddress:@"home-pc.local:47989" hostUUID:@"u1" vpnActive:YES onLinkLAN:YES], @"Split-tunnel VPN must keep on-link .local host as LAN");
        Require([mgr isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u1" vpnActive:YES onLinkLAN:NO], @"Off-link private IP over active VPN (e.g. 5G subnet router) must stay remote");
        Require([mgr isRemoteRouteForAddress:@"100.64.1.9:47989" hostUUID:@"u1" vpnActive:NO onLinkLAN:NO], @"Tailscale CGNAT should be remote");
        Require([mgr isRemoteRouteForAddress:@"100.64.1.9:47989" hostUUID:@"u1" vpnActive:YES onLinkLAN:YES], @"Tailscale CGNAT must always be remote");
        Require(![mgr isRemoteRouteForAddress:@"127.0.0.1" hostUUID:@"u1" vpnActive:NO onLinkLAN:NO], @"Stopped loopback should not be remote");

        id runningState = [tsStateCls stateFromJSONString:@"{\"phase\":\"running\",\"ip\":\"100.64.1.2\",\"targetIp\":\"100.64.1.9\",\"connectionMode\":\"relay\",\"relay\":\"hkg\",\"peers\":[]}"];
        [mgr publishState:runningState];
        [mgr setActiveTargetUuid:@"u1"];
        Require([mgr isLoopbackTargetForUUID:@"u1"], @"Active Tailscale host should be loopback target");
        Require([mgr isProxiedLoopbackAddress:@"127.0.0.1"], @"127.0.0.1 should be proxied loopback");
        Require([mgr isRemoteRouteForAddress:@"127.0.0.1" hostUUID:@"u1" vpnActive:NO onLinkLAN:NO], @"Loopback proxy should be remote");
        Require(![mgr isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u1" vpnActive:NO onLinkLAN:YES], @"LAN recovery with stale activeTargetUuid must stay LAN");
        Require(![mgr isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u1" vpnActive:YES onLinkLAN:YES], @"LAN recovery with split-tunnel VPN must stay LAN");

        // TailscaleManager normalized route sync into SLNetworkRouter
        id<DualCheckNetworkRouter> router = [(id<DualCheckNetworkRouter>)NSClassFromString(@"SLNetworkRouter") sharedRouter];
        [mgr setHostRoute:3 relay:@"hkg" forUUID:@"u-sync"];
        Require([router hostRouteForUUID:@"u-sync"] == 3, @"Tailscale relay route did not sync into SLNetworkRouter");
        Require([[router hostProviderIdForUUID:@"u-sync"] isEqualToString:@"tailscale"],
                @"Tailscale providerId did not sync into SLNetworkRouter");
        Require([[router hostRelayForUUID:@"u-sync"] isEqualToString:@"hkg"],
                @"Tailscale relay label did not sync into SLNetworkRouter");
        [mgr clearHostRouteForUUID:@"u-sync"];
        Require([router hostRouteForUUID:@"u-sync"] == 0,
                @"Clearing Tailscale route did not clear SLNetworkRouter route");
        Require([router hostProviderIdForUUID:@"u-sync"] == nil,
                @"Clearing Tailscale route did not clear SLNetworkRouter providerId");

        // Stale LAN route must not override 5G+VPN off-link private IP or CGNAT
        [mgr setHostRoute:1 relay:nil forUUID:@"u-stale-lan"];
        Require([router isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u-stale-lan" vpnActive:YES onLinkLAN:NO],
                @"5G+VPN off-link private IP must override stale LAN route");
        Require([router isRemoteRouteForAddress:@"100.64.1.9:47989" hostUUID:@"u-stale-lan" vpnActive:NO onLinkLAN:NO],
                @"CGNAT address must override stale LAN route");
        Require(![router isRemoteRouteForAddress:@"192.168.1.50:47989" hostUUID:@"u-stale-lan" vpnActive:YES onLinkLAN:YES],
                @"Split-tunnel on-link LAN must stay LAN");
        [mgr clearHostRouteForUUID:@"u-stale-lan"];

        // TemporaryHost.propagateChangesToParent: protects persisted localAddress from 169.254.x.x
        // and protects paired pairState from unauthenticated (serverCert == nil) probes.
        DualCheckFakeParentHost *parentHost = [[DualCheckFakeParentHost alloc] init];
        parentHost.uuid = @"u-protect";
        parentHost.name = @"Studio";
        parentHost.localAddress = @"192.168.1.50:47989";
        parentHost.serverCert = [@"pinned-cert" dataUsingEncoding:NSUTF8StringEncoding];
        parentHost.pairState = @(2); // PairStatePaired

        id<DualCheckTemporaryHost> unauthProbe = [NSClassFromString(@"TemporaryHost") new];
        [(id)unauthProbe setValue:@"u-protect" forKey:@"uuid"];
        [(id)unauthProbe setValue:@"Studio" forKey:@"name"];
        [(id)unauthProbe setValue:@"169.254.22.10:47989" forKey:@"localAddress"];
        [(id)unauthProbe setValue:nil forKey:@"serverCert"];
        [(id)unauthProbe setValue:@(1) forKey:@"pairState"]; // PairStateUnpaired
        [unauthProbe propagateChangesToParent:parentHost];

        Require([parentHost.localAddress isEqualToString:@"192.168.1.50:47989"],
                @"Link-local 169.254.x.x must not overwrite persisted localAddress");
        Require([parentHost.pairState intValue] == 2,
                @"Unauthenticated probe (serverCert == nil) must not overwrite paired pairState");
    } @finally {
        [suiteDefaults removePersistentDomainForName:suite];
    }

    // Ensure the shared router has a ready Tailscale provider that reflects real manager phase.
    Class tsProviderCls = NSClassFromString(@"SLTailscaleProvider");
    id realProvider = (tsProviderCls != Nil)
        ? [(id<DualCheckTailscaleProviderClass>)tsProviderCls sharedProvider]
        : nil;
    DualCheckForwardingProvider *readyProvider = [[DualCheckForwardingProvider alloc] init];
    readyProvider.forwarder = realProvider;
    id<DualCheckNetworkRouter> sharedRouter =
        [(id<DualCheckNetworkRouter>)NSClassFromString(@"SLNetworkRouter") sharedRouter];
    [sharedRouter registerProvider:readyProvider];
    DualCheckSyntheticProvider *easyTierProvider = [[DualCheckSyntheticProvider alloc] init];
    easyTierProvider.providerIdentifier = @"easytier";
    easyTierProvider.overlayPrefix = @"10.126.";
    [sharedRouter registerProvider:easyTierProvider];

    // End-to-end MainFrameViewController.prepareToStreamApp:
    [dataMan saveVideoBitrate:80000 forRemoteRoute:NO];
    [dataMan saveVideoBitrate:12000 forRemoteRoute:YES];

    id<DualCheckMainFrame> main = (id)[(UICollectionViewController *)[NSClassFromString(@"MainFrameViewController") alloc] initWithCollectionViewLayout:[UICollectionViewFlowLayout new]];
    id host = [NSClassFromString(@"TemporaryHost") new];
    [host setValue:@"route-check-uuid" forKey:@"uuid"];
    [host setValue:@"Route Check PC" forKey:@"name"];
    [host setValue:@47984 forKey:@"httpsPort"];
    id app = [NSClassFromString(@"TemporaryApp") new];
    [app setValue:@"Desktop" forKey:@"name"];
    [app setValue:@"1" forKey:@"id"];
    [app setValue:host forKey:@"host"];

    // 1) LAN host
    [host setValue:@"192.168.1.50:47989" forKey:@"activeAddress"];
    [main prepareToStreamApp:app];
    id cfg = [(id)main valueForKey:@"streamConfig"];
    if (!hostVpnActive) {
        Require(![[cfg valueForKey:@"remoteRoute"] boolValue], @"LAN host should set remoteRoute=NO");
        Require([[cfg valueForKey:@"bitRate"] intValue] == 80000, @"LAN host should pick LAN bitrate");
    }

    // 2) Tailscale CGNAT host
    [host setValue:@"100.64.1.9:47989" forKey:@"activeAddress"];
    [main prepareToStreamApp:app];
    cfg = [(id)main valueForKey:@"streamConfig"];
    Require([[cfg valueForKey:@"remoteRoute"] boolValue], @"Tailscale CGNAT host should set remoteRoute=YES");
    Require([[cfg valueForKey:@"bitRate"] intValue] == 12000, @"Tailscale CGNAT host should pick Remote bitrate");
    Require([[cfg valueForKey:@"sideLanternMode"] isEqualToString:@"primary"], @"Normal desktop stream must use primary mode for manual video");

    // 2b) Non-Tailscale (EasyTier-style 10.126.x overlay) binding/route selects remote bitrate
    id<DualCheckNetworkRouter> router = [(id<DualCheckNetworkRouter>)NSClassFromString(@"SLNetworkRouter") sharedRouter];
    id etBinding = [(id<DualCheckHostBinding>)[NSClassFromString(@"SLMeshHostBinding") alloc]
        initWithProviderId:@"easytier"
                   peerIP:@"10.126.126.42"
                   peerID:@"et-42"
                 hostname:@"Route Check PC"
                 basePort:47989];
    [router bindHostUUID:@"route-check-uuid" binding:etBinding];
    [router setHostRoute:3 providerId:@"easytier" relay:@"pub" forUUID:@"route-check-uuid"];
    [host setValue:@"10.126.126.42:47989" forKey:@"activeAddress"];
    [main prepareToStreamApp:app];
    cfg = [(id)main valueForKey:@"streamConfig"];
    Require([[cfg valueForKey:@"remoteRoute"] boolValue], @"EasyTier 10.126.x overlay host should set remoteRoute=YES");
    Require([[cfg valueForKey:@"bitRate"] intValue] == 12000, @"EasyTier overlay host should pick Remote bitrate");
    Require([[cfg valueForKey:@"remoteTargetIP"] isEqualToString:@"10.126.126.42"],
            @"EasyTier overlay host should resolve stream target IP from router binding");
    [router clearHostRouteForUUID:@"route-check-uuid"];
    [router removeBindingForHostUUID:@"route-check-uuid" providerId:@"easytier"];

    // 3) Embedded Tailscale loopback proxy host
    id<DualCheckTailscaleManager> sharedTs = [tsMgrCls sharedManager];
    id savedState = [(id)sharedTs valueForKey:@"state"];
    NSString *savedTargetUuid = [(id)sharedTs valueForKey:@"activeTargetUuid"];
    @try {
        id runningState = [tsStateCls stateFromJSONString:@"{\"phase\":\"running\",\"ip\":\"100.64.1.2\",\"targetIp\":\"100.64.1.9\",\"connectionMode\":\"relay\",\"relay\":\"hkg\",\"peers\":[]}"];
        [sharedTs publishState:runningState];
        [sharedTs setActiveTargetUuid:@"route-check-uuid"];
        [host setValue:@"127.0.0.1" forKey:@"activeAddress"];
        [main prepareToStreamApp:app];
        cfg = [(id)main valueForKey:@"streamConfig"];
        Require([[cfg valueForKey:@"remoteRoute"] boolValue], @"Loopback proxy host should set remoteRoute=YES");
        Require([[cfg valueForKey:@"bitRate"] intValue] == 12000, @"Loopback proxy host should pick Remote bitrate");
    } @finally {
        [sharedTs setActiveTargetUuid:savedTargetUuid];
        [sharedTs publishState:savedState ?: [tsStateCls stoppedState]];
    }

    // HttpManager timeouts for manual-video and stream-modes
    NSData *dummyCert = [@"dummy-cert" dataUsingEncoding:NSUTF8StringEncoding];
    id mvSettings = [(id<DualCheckManualVideoSettings>)[NSClassFromString(@"ManualVideoSettings") alloc] initWithWidth:1920 height:1080 frameRate:60 bitrate:10000];

    id<DualCheckHttpManager> lanHttp = [(id<DualCheckHttpManager>)[NSClassFromString(@"HttpManager") alloc] initWithAddress:@"192.168.1.50:47989" httpsPort:47984 serverCert:dummyCert];
    if (!hostVpnActive) {
        NSURLRequest *lanMv = [lanHttp newManualVideoRequestForSession:@"42" settings:mvSettings];
        NSURLRequest *lanModes = [lanHttp newStreamModesRequest];
        Require(lanMv != nil && lanMv.timeoutInterval == 10, @"LAN manual-video request should keep 10s timeout");
        Require(lanModes != nil && lanModes.timeoutInterval == 5, @"LAN stream-modes request should keep 5s timeout");
    }

    id<DualCheckHttpManager> cgnatHttp = [(id<DualCheckHttpManager>)[NSClassFromString(@"HttpManager") alloc] initWithAddress:@"100.64.1.9:47989" httpsPort:47984 serverCert:dummyCert];
    NSURLRequest *cgnatMv = [cgnatHttp newManualVideoRequestForSession:@"42" settings:mvSettings];
    NSURLRequest *cgnatModes = [cgnatHttp newStreamModesRequest];
    Require(cgnatMv != nil && cgnatMv.timeoutInterval == 30, @"CGNAT manual-video request should use 30s remote timeout");
    Require(cgnatModes != nil && cgnatModes.timeoutInterval == 25, @"CGNAT stream-modes request should use 25s remote timeout");

    id<DualCheckHttpManager> loopbackRemoteHttp = [(id<DualCheckHttpManager>)[NSClassFromString(@"HttpManager") alloc] initWithAddress:@"127.0.0.1:47989" httpsPort:47984 serverCert:dummyCert];
    loopbackRemoteHttp.remoteRoute = YES;
    NSURLRequest *loopbackMv = [loopbackRemoteHttp newManualVideoRequestForSession:@"42" settings:mvSettings];
    NSURLRequest *loopbackModes = [loopbackRemoteHttp newStreamModesRequest];
    Require(loopbackMv != nil && loopbackMv.timeoutInterval == 30, @"Loopback remote manual-video request should use 30s timeout");
    Require(loopbackModes != nil && loopbackModes.timeoutInterval == 25, @"Loopback remote stream-modes request should use 25s timeout");

    puts("DualBitrateRuntimeCheck: Route detection, prepareToStreamApp, and HttpManager timeouts passed");
}

static void CheckRouteLessUpgradeAndCrossProviderClear(void) {
    Class tsMgrCls = NSClassFromString(@"TailscaleManager");
    Class tsStateCls = NSClassFromString(@"TailscaleState");
    Class ctrlCls = NSClassFromString(@"TailscaleRelayUpgradeController");
    id<DualCheckTailscaleManager> sharedTs = [tsMgrCls sharedManager];
    id<DualCheckNetworkRouter> router =
        [(id<DualCheckNetworkRouter>)NSClassFromString(@"SLNetworkRouter") sharedRouter];
    id savedState = [(id)sharedTs valueForKey:@"state"];
    NSString *savedTargetUuid = [(id)sharedTs valueForKey:@"activeTargetUuid"];
    @try {
        // Route NONE + persisted binding: TailscaleManager publishState relay -> direct
        // must notify the router and drive the generic upgrade controller into auto-restore.
        [router clearHostRouteForUUID:@"route-less-uuid"];
        [sharedTs bindHostUUID:@"route-less-uuid"
                  toTailscaleIP:@"100.64.1.9"
                        peerID:@"peer-rl"
                      hostname:@"Route Less"
                      basePort:47989];
        id relayState = [tsStateCls stateFromJSONString:
            @"{\"phase\":\"running\",\"ip\":\"100.64.1.2\",\"targetIp\":\"100.64.1.9\",\"connectionMode\":\"relay\",\"relay\":\"hkg\",\"peers\":[{\"id\":\"peer-rl\",\"hostname\":\"Route Less\",\"ip\":\"100.64.1.9\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"relay\",\"relay\":\"hkg\"}]}"];
        [sharedTs publishState:relayState];

        NSMutableArray<void (^)(void)> *scheduledBlocks = [NSMutableArray array];
        NSMutableArray<NSNumber *> *restoredBitrates = [NSMutableArray array];
        id<DualCheckRelayUpgradeController> ctrl = [(id<DualCheckRelayUpgradeController>)[ctrlCls alloc]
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
        id token = [NSNotificationCenter.defaultCenter
            addObserverForName:@"SideLanternNetworkRouterDidUpdateStateNotification"
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        NSString *mode = [router connectionModeForHostUUID:@"route-less-uuid"
                                                                  targetIP:@"100.64.1.9"];
                        [ctrl handleConnectionMode:mode];
                    }];
        @try {
            id directState = [tsStateCls stateFromJSONString:
                @"{\"phase\":\"running\",\"ip\":\"100.64.1.2\",\"targetIp\":\"100.64.1.9\",\"connectionMode\":\"direct\",\"relay\":\"\",\"peers\":[{\"id\":\"peer-rl\",\"hostname\":\"Route Less\",\"ip\":\"100.64.1.9\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"direct\",\"relay\":\"\"}]}"];
            [sharedTs publishState:directState];
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
            while (!ctrl.pendingDirectDebounce && deadline.timeIntervalSinceNow > 0) {
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                      beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            }
            Require([router hostRouteForUUID:@"route-less-uuid"] == 0,
                    @"Route-less host should still have no host route entry");
            Require(ctrl.pendingDirectDebounce,
                    @"Tailscale publishState relay->direct must notify router even without a host route");
            Require(scheduledBlocks.count == 1, @"Upgrade debounce should be scheduled exactly once");
            scheduledBlocks.firstObject();
            Require(restoredBitrates.count == 1 && restoredBitrates.firstObject.integerValue == 18000,
                    @"Route-less provider upgrade should restore saved remote bitrate");
            [ctrl markRestoreSucceeded];
        } @finally {
            [NSNotificationCenter.defaultCenter removeObserver:token];
        }

        // TailscaleManager clear must not wipe another provider's route for the same host.
        id etBinding = [(id<DualCheckHostBinding>)[NSClassFromString(@"SLMeshHostBinding") alloc]
            initWithProviderId:@"easytier"
                       peerIP:@"10.126.126.99"
                       peerID:@"et-cross"
                     hostname:@"Cross Host"
                     basePort:47989];
        [router bindHostUUID:@"cross-runtime-uuid" binding:etBinding];
        [router setHostRoute:3 providerId:@"easytier" relay:@"pub" forUUID:@"cross-runtime-uuid"];
        [sharedTs clearHostRouteForUUID:@"cross-runtime-uuid"];
        Require([router hostRouteForUUID:@"cross-runtime-uuid"] == 3,
                @"Tailscale clearHostRoute wiped another provider's route");
        Require([[router hostProviderIdForUUID:@"cross-runtime-uuid"] isEqualToString:@"easytier"],
                @"Tailscale clearHostRoute changed another provider's route owner");
        [router clearHostRouteForUUID:@"cross-runtime-uuid" providerId:@"easytier"];
        [router removeBindingForHostUUID:@"cross-runtime-uuid" providerId:@"easytier"];
    } @finally {
        [sharedTs setActiveTargetUuid:savedTargetUuid];
        [sharedTs publishState:savedState ?: [tsStateCls stoppedState]];
        [router clearHostRouteForUUID:@"route-less-uuid" providerId:@"tailscale"];
        [router removeBindingForHostUUID:@"route-less-uuid" providerId:@"tailscale"];
    }
    puts("DualBitrateRuntimeCheck: Route-less provider upgrade notification and cross-provider clear protection passed");
}

static void CheckBitrateBudgetInApp(void) {
    Class budgetCls = NSClassFromString(@"ManualVideoBitrateBudget");
    id<DualCheckBitrateBudget> limited = [[budgetCls alloc] initWithBudget:80000 encoderBitrate:50000 audioChannels:2];
    Require([limited encoderBitrateForBudget:80000] == 50000, @"Capped startup budget did not preserve initial encoder bitrate");
    Require([limited encoderBitrateForBudget:40000] == 25000, @"Capped startup budget double-subtracted overhead");
    Require([limited encoderBitrateForBudget:1000] == 625, @"Capped startup low budget dropped below proportional value");
    Require([limited encoderBitrateForBudget:500] == 500, @"Minimum valid budget did not clamp to 500 kbps");
    Require([limited encoderBitrateForBudget:499] == 0, @"Sub-minimum budget should return 0");
    puts("DualBitrateRuntimeCheck: ManualVideoBitrateBudget runtime check passed");
}

static void CheckSettingsUI(id<DualCheckDataManager> dataMan) {
    NSString *storyboardName = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
    UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:nil];

    [dataMan saveVideoBitrate:60000 forRemoteRoute:NO];
    [dataMan saveVideoBitrate:12000 forRemoteRoute:YES];

    // 1) Pre-stream SettingsViewController: dual sliders, res/fps only changes LAN
    UIViewController<DualCheckSettingsVC> *preStream = (id)[storyboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
    preStream.streaming = NO;
    [preStream loadViewIfNeeded];

    UISlider *remoteSlider = [preStream valueForKey:@"_remoteBitrateSlider"];
    UILabel *remoteLabel = [preStream valueForKey:@"_remoteBitrateLabel"];
    Require(remoteSlider != nil && remoteSlider.superview != nil, @"Pre-stream settings missing Remote bitrate slider");
    Require(remoteLabel != nil && remoteLabel.superview != nil, @"Pre-stream settings missing Remote bitrate label");
    Require([preStream.bitrateLabel.text containsString:@"60.0"], @"Pre-stream LAN label did not show 60.0 Mbps");
    Require([remoteLabel.text containsString:@"12.0"], @"Pre-stream Remote label did not show 12.0 Mbps");
    Require([preStream.bitrateSlider.accessibilityLabel containsString:@"60.0"], @"Pre-stream LAN slider missing accessibilityLabel");
    Require([remoteSlider.accessibilityLabel containsString:@"12.0"], @"Pre-stream Remote slider missing accessibilityLabel");
    Require(![preStream.bitrateLabel.text isEqualToString:remoteLabel.text], @"LAN and Remote labels should be distinct");

    // Changing framerate pre-stream must NOT overwrite Remote bitrate
    preStream.framerateSelector.selectedSegmentIndex = preStream.framerateSelector.numberOfSegments - 1;
    [preStream.framerateSelector sendActionsForControlEvents:UIControlEventValueChanged];
    Require([[preStream valueForKey:@"_remoteBitrate"] integerValue] == 12000, @"Framerate change overwrote Remote bitrate");

    // Adjust Remote slider to 18000 (index 15 in bitrateTable) and finish with TouchUpOutside
    remoteSlider.value = 15;
    [remoteSlider sendActionsForControlEvents:UIControlEventTouchUpOutside];
    Require([[[dataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 18000, @"Remote slider TouchUpOutside did not persist Remote bitrate");

    // TouchCancel on pre-stream Remote slider must revert without persisting cancelled value
    remoteSlider.value = 7; // 5000 kbps
    [remoteSlider sendActionsForControlEvents:UIControlEventTouchCancel];
    Require([[preStream valueForKey:@"_remoteBitrate"] integerValue] == 18000, @"TouchCancel on pre-stream Remote slider did not revert value");
    Require([[[dataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 18000, @"TouchCancel on pre-stream Remote slider persisted cancelled value");

    // Save known LAN + Remote values for in-stream tests
    [dataMan saveVideoBitrate:60000 forRemoteRoute:NO];
    [dataMan saveVideoBitrate:18000 forRemoteRoute:YES];

    // 2) In-stream Remote SettingsViewController
    UIViewController<DualCheckSettingsVC> *inStreamRemote = (id)[storyboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
    inStreamRemote.streaming = YES;
    inStreamRemote.remoteRoute = YES;
    [inStreamRemote loadViewIfNeeded];

    Require([inStreamRemote valueForKey:@"_remoteBitrateSlider"] == nil, @"In-stream settings should only show one active bitrate slider");
    Require([inStreamRemote.bitrateLabel.text containsString:@"18.0"], @"In-stream Remote slider did not initialize to Remote bitrate 18.0");
    Require([inStreamRemote.bitrateSlider.accessibilityLabel containsString:@"18.0"], @"In-stream Remote slider missing accessibilityLabel");
    Require([inStreamRemote.bitrateLabel.text isEqualToString:remoteLabel.text] ||
            [inStreamRemote.bitrateLabel.text containsString:@"Tailscale"], @"In-stream Remote label should indicate Remote (Tailscale)");

    id activeMV = [(id<DualCheckManualVideoSettings>)[NSClassFromString(@"ManualVideoSettings") alloc] initWithWidth:1920 height:1080 frameRate:60 bitrate:13388];
    [inStreamRemote updateManualVideoSettings:activeMV available:YES updating:NO message:nil isError:NO confirmedBitrateBudget:18000];

    __block NSUInteger commitCount = 0;
    __block NSInteger lastRequestedBitrate = 0;
    __block NSUInteger lastFields = 0;
    inStreamRemote.videoSettingsChanged = ^(id<DualCheckManualVideoSettings> settings, NSUInteger fields) {
        commitCount++;
        lastRequestedBitrate = settings.bitrate;
        lastFields = fields;
    };

    // TouchUpOutside must commit live bitrate change
    inStreamRemote.bitrateSlider.value = 12; // 10000 kbps
    [inStreamRemote.bitrateSlider sendActionsForControlEvents:UIControlEventTouchUpOutside];
    Require(commitCount == 1 && lastRequestedBitrate == 10000 && (lastFields & (1 << 2)) != 0,
            @"TouchUpOutside on in-stream bitrate slider did not fire videoSettingsChanged");

    // TouchCancel must NOT commit a half-dragged/cancelled value; it must revert to confirmed 18000
    inStreamRemote.bitrateSlider.value = 10; // 8000 kbps
    [inStreamRemote.bitrateSlider sendActionsForControlEvents:UIControlEventTouchCancel];
    Require(commitCount == 1, @"TouchCancel on in-stream bitrate slider must not fire videoSettingsChanged");
    Require([inStreamRemote.bitrateLabel.text containsString:@"18.0"], @"TouchCancel on in-stream bitrate slider did not revert to confirmed bitrate");
    Require(![[inStreamRemote valueForKey:@"_activeBitrateDirty"] boolValue], @"TouchCancel did not clear _activeBitrateDirty");

    // Rejected live update: must show red error notice, snap slider back to confirmed 18000, and leave LAN untouched
    [inStreamRemote updateManualVideoSettings:activeMV
                                    available:YES
                                     updating:NO
                                      message:@"Host limit exceeded"
                                      isError:YES
                       confirmedBitrateBudget:18000];
    UILabel *notice = [inStreamRemote valueForKey:@"_manualVideoNotice"];
    Require(notice != nil && !notice.hidden, @"Error notice was hidden on live bitrate failure");
    Require([notice.text isEqualToString:@"Host limit exceeded"], @"Error notice text mismatch");
    Require([notice.textColor isEqual:UIColor.systemRedColor], @"Error notice should use systemRedColor");
    Require([inStreamRemote.bitrateLabel.text containsString:@"18.0"], @"Slider did not revert to confirmed bitrate after rejection");
    id<DualCheckDataManager> afterRejectDataMan = [NSClassFromString(@"DataManager") new];
    Require([[[afterRejectDataMan getSettings] valueForKey:@"bitrate"] integerValue] == 60000, @"Remote stream touched LAN bitrate");
    Require([[[afterRejectDataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 18000, @"Rejected live bitrate overwrote saved Remote bitrate");

    // 3) In-stream LAN SettingsViewController (direct persistence when no videoSettingsChanged handler)
    UIViewController<DualCheckSettingsVC> *inStreamLAN = (id)[storyboard instantiateViewControllerWithIdentifier:@"settingsFrame"];
    inStreamLAN.streaming = YES;
    inStreamLAN.remoteRoute = NO;
    [inStreamLAN loadViewIfNeeded];
    Require([inStreamLAN.bitrateLabel.text containsString:@"60.0"], @"In-stream LAN slider did not initialize to LAN bitrate 60.0");
    inStreamLAN.bitrateSlider.value = 18; // 40000 kbps
    [inStreamLAN.bitrateSlider sendActionsForControlEvents:UIControlEventTouchUpInside];
    id<DualCheckDataManager> freshDataMan = [NSClassFromString(@"DataManager") new];
    Require([[[freshDataMan getSettings] valueForKey:@"bitrate"] integerValue] == 40000, @"In-stream LAN commit did not save LAN bitrate");
    Require([[[freshDataMan getSettings] valueForKey:@"remoteBitrate"] integerValue] == 18000, @"In-stream LAN commit clobbered Remote bitrate");

    // 4) SettingsSidebar -> StreamSettingsContainerViewController -> SettingsViewController remoteRoute forwarding
    UIWindow *window = ((UIWindowScene *)UIApplication.sharedApplication.connectedScenes.anyObject).windows.firstObject;
    UIViewController *root = window.rootViewController;
    id<DualCheckSidebar> sidebar = [(id<DualCheckSidebar>)[NSClassFromString(@"SettingsSidebar") alloc] initWithParent:root overlayParent:root];
    sidebar.remoteRoute = YES;
    id host = [NSClassFromString(@"TemporaryHost") new];
    [host setValue:@"sidebar-check" forKey:@"uuid"];
    [sidebar showForHost:host frame:CGRectMake(0, 0, 360, 600) streaming:YES];
    Require(sidebar.settings != nil && sidebar.settings.remoteRoute == YES, @"SettingsSidebar did not forward remoteRoute to SettingsViewController");
    Require([sidebar.settings.bitrateLabel.text containsString:@"18.0"], @"Sidebar SettingsViewController did not display Remote bitrate");
    [sidebar closeImmediately];

    puts("DualBitrateRuntimeCheck: SettingsViewController dual sliders, live commit triggers, error revert, and sidebar forwarding passed");
}

static void RunChecks(void) {
    __block id<DualCheckDataManager> dataMan;
    __block NSNumber *origLanBitrate;
    __block id origRemoteBitrate;
    NSString *remoteKey = @"SideLantern.RemoteBitrateKbps";

    OnMain(^{
        dataMan = [NSClassFromString(@"DataManager") new];
        origLanBitrate = [[dataMan getSettings] valueForKey:@"bitrate"];
        origRemoteBitrate = [NSUserDefaults.standardUserDefaults objectForKey:remoteKey];
    });

    @try {
        OnMain(^{
            CheckPersistence(dataMan);
            CheckRouteSelectionAndTimeouts(dataMan);
            CheckRouteLessUpgradeAndCrossProviderClear();
            CheckBitrateBudgetInApp();
            CheckSettingsUI(dataMan);
        });
        puts("All DualBitrateRuntimeCheck assertions passed");
    } @finally {
        OnMain(^{
            if (origLanBitrate != nil) {
                [dataMan saveVideoWidth:nil height:nil framerate:nil bitrate:origLanBitrate];
            }
            if (origRemoteBitrate != nil) {
                [NSUserDefaults.standardUserDefaults setObject:origRemoteBitrate forKey:remoteKey];
            } else {
                [NSUserDefaults.standardUserDefaults removeObjectForKey:remoteKey];
            }
        });
    }
}

__attribute__((constructor)) static void StartDualBitrateRuntimeCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            RunChecks();
            fflush(stdout);
            _exit(0);
        } @catch (NSException *exception) {
            fprintf(stderr, "DualBitrateRuntimeCheck failed: %s\n", exception.description.UTF8String);
            fflush(stderr);
            _exit(1);
        }
    });
}
