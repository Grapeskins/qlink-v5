#import "TailscaleManager.h"
#import "SLNetworkRouter.h"
#import "TemporaryHost.h"
#import "Utils.h"
#if TARGET_OS_IOS || TARGET_OS_TV
#import <UIKit/UIKit.h>
#endif
#if TARGET_OS_IOS
#import <Network/Network.h>
#endif

#if !TARGET_OS_TV && __has_include(<TsnetMobile/TsnetMobile.h>)
#import <TsnetMobile/TsnetMobile.h>
#define SIDELANTERN_HAS_TSNET 1
#else
#define SIDELANTERN_HAS_TSNET 0
#endif

NSNotificationName const TailscaleManagerDidUpdateStateNotification = @"SideLanternTailscaleManagerDidUpdateStateNotification";
NSInteger const TailscaleDefaultBasePort = 47989;
static NSString *const kTailscaleEnabledDefaultsKey = @"SideLanternTailscaleEnabled";
static NSString *const kTailscaleHostBindingsDefaultsKey = @"SideLanternTailscaleHostBindings";
static NSString *const kTailscaleLastTargetUuidDefaultsKey = @"SideLanternTailscaleLastTargetUuid";
static NSString *const kTailscaleLastTargetIPDefaultsKey = @"SideLanternTailscaleLastTargetIP";
static const int64_t kPathMonitorDebounceNsec = 600 * NSEC_PER_MSEC;

static NSString * _Nullable TailscaleStateDirectory(NSError **error) {
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (base == nil) {
        return nil;
    }
    NSURL *dir = [base URLByAppendingPathComponent:@"SideLanternTailscale" isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:error]) {
        return nil;
    }
    [dir setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return dir.path;
}

static NSString *TailscaleNormalizedHostName(NSString * _Nullable name) {
    NSString *trimmed = [[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString] ?: @"";
    if ([trimmed hasSuffix:@"-sl-server"] && trimmed.length > 10) {
        return [trimmed substringToIndex:trimmed.length - 10];
    }
    return trimmed;
}

#if SIDELANTERN_HAS_TSNET
@interface SLTsnetTsnetmobileClient (SideLanternRecovery)
- (BOOL)resume:(NSError * _Nullable * _Nullable)error;
- (BOOL)probeHost:(NSString * _Nullable)targetIP basePort:(long)basePort timeoutMs:(long)timeoutMs error:(NSError * _Nullable * _Nullable)error;
- (void)warmupPeers:(NSString * _Nullable)ipsCSV;
- (NSString * _Nonnull)waitForDirect:(NSString * _Nullable)targetIP timeoutMs:(long)timeoutMs;
@end

@interface TailscaleManager () <SLTsnetTsnetmobileEventListener>
@end
#endif

@implementation TailscaleManager {
    dispatch_queue_t _queue;
    NSUserDefaults *_defaults;
    TailscaleState *_state;
    NSString *_activeTargetIP;
    NSString *_activeTargetName;
    NSString *_activeTargetUuid;
    NSString *_lastActiveTargetUuid;
    NSString *_lastActiveTargetIP;
    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *_hostBindings;
    NSMutableDictionary<NSString *, NSNumber *> *_hostRoutes;
    NSMutableDictionary<NSString *, NSString *> *_hostRelays;
    NSMutableArray<void (^)(NSError * _Nullable)> *_recoveryCompletions;
    NSDate *_backgroundedAt;
    NSDate *_directGraceUntil;
    dispatch_block_t _graceExpiryBlock;
    NSUInteger _graceGeneration;
    uint64_t _targetGeneration;
    BOOL _targetCleared;
    NSDate *_lastFallbackWarmupAt;
    BOOL _enabled;
    BOOL _isRecovering;
    BOOL _needsRecovery;
    BOOL _inBackground;
    NSUInteger _streamBackgroundGraceCount;
    BOOL _deferredBackgroundSuspend;
#if TARGET_OS_IOS
    nw_path_monitor_t _pathMonitor;
    dispatch_queue_t _pathMonitorQueue;
    NSString *_lastPathSignature;
    dispatch_block_t _pendingPathRecoveryBlock;
#endif
#if SIDELANTERN_HAS_TSNET
    SLTsnetTsnetmobileClient *_client;
#endif
}

+ (instancetype)sharedManager {
    static TailscaleManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TailscaleManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    return [self initWithUserDefaults:NSUserDefaults.standardUserDefaults enableSystemObservers:YES];
}

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults enableSystemObservers:(BOOL)enableSystemObservers {
    if ((self = [super init])) {
        _defaults = userDefaults ?: NSUserDefaults.standardUserDefaults;
        _queue = dispatch_queue_create("SideLantern.TailscaleManager", DISPATCH_QUEUE_SERIAL);
        _state = [TailscaleState stoppedState];
        _enabled = [_defaults boolForKey:kTailscaleEnabledDefaultsKey];
        _hostRoutes = [NSMutableDictionary dictionary];
        _hostRelays = [NSMutableDictionary dictionary];
        _recoveryCompletions = [NSMutableArray array];
        _hostBindings = [NSMutableDictionary dictionary];

        id savedBindings = [_defaults dictionaryForKey:kTailscaleHostBindingsDefaultsKey];
        if ([savedBindings isKindOfClass:NSDictionary.class]) {
            [(NSDictionary *)savedBindings enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                if ([key isKindOfClass:NSString.class] && [obj isKindOfClass:NSDictionary.class]) {
                    self->_hostBindings[(NSString *)key] = [(NSDictionary *)obj copy];
                }
            }];
        }
        NSString *savedUuid = [_defaults stringForKey:kTailscaleLastTargetUuidDefaultsKey];
        NSString *savedIP = [_defaults stringForKey:kTailscaleLastTargetIPDefaultsKey];
        _lastActiveTargetUuid = savedUuid.length > 0 ? [savedUuid copy] : nil;
        _lastActiveTargetIP = savedIP.length > 0 ? [savedIP copy] : nil;

        if (enableSystemObservers) {
#if TARGET_OS_IOS || TARGET_OS_TV
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleDidEnterBackground)
                                                       name:UIApplicationDidEnterBackgroundNotification
                                                     object:nil];
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleWillEnterForeground)
                                                       name:UIApplicationWillEnterForegroundNotification
                                                     object:nil];
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleDidBecomeActive)
                                                       name:UIApplicationDidBecomeActiveNotification
                                                     object:nil];
#endif
#if TARGET_OS_IOS
            [self startPathMonitor];
#endif
        }
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_graceExpiryBlock != nil) {
        dispatch_block_cancel(_graceExpiryBlock);
        _graceExpiryBlock = nil;
    }
#if TARGET_OS_IOS
    if (_pendingPathRecoveryBlock != nil) {
        dispatch_block_cancel(_pendingPathRecoveryBlock);
        _pendingPathRecoveryBlock = nil;
    }
    if (_pathMonitor != nil) {
        nw_path_monitor_cancel(_pathMonitor);
        _pathMonitor = nil;
    }
#endif
}

#if TARGET_OS_IOS
- (void)startPathMonitor {
    _pathMonitorQueue = dispatch_queue_create("SideLantern.TailscalePathMonitor", DISPATCH_QUEUE_SERIAL);
    _pathMonitor = nw_path_monitor_create();
    __weak typeof(self) weakSelf = self;
    nw_path_monitor_set_update_handler(_pathMonitor, ^(nw_path_t path) {
        TailscaleManager *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        nw_path_status_t status = nw_path_get_status(path);
        BOOL wifi = nw_path_uses_interface_type(path, nw_interface_type_wifi);
        BOOL cellular = nw_path_uses_interface_type(path, nw_interface_type_cellular);
        BOOL wired = nw_path_uses_interface_type(path, nw_interface_type_wired);
        NSString *signature = [NSString stringWithFormat:@"%d-%d-%d-%d", (int)status, wifi, cellular, wired];

        BOOL shouldTrigger = NO;
        @synchronized(strongSelf) {
            if (strongSelf->_lastPathSignature == nil) {
                strongSelf->_lastPathSignature = signature;
                return;
            }
            if ([strongSelf->_lastPathSignature isEqualToString:signature]) {
                return;
            }
            strongSelf->_lastPathSignature = signature;
            shouldTrigger = (status == nw_path_status_satisfied && !strongSelf->_inBackground && strongSelf->_enabled);
        }
        if (shouldTrigger) {
            [strongSelf scheduleDebouncedNetworkRecovery];
        }
    });
    nw_path_monitor_set_queue(_pathMonitor, _pathMonitorQueue);
    nw_path_monitor_start(_pathMonitor);
}

- (void)scheduleDebouncedNetworkRecovery {
    @synchronized(self) {
        if (_pendingPathRecoveryBlock != nil) {
            dispatch_block_cancel(_pendingPathRecoveryBlock);
            _pendingPathRecoveryBlock = nil;
        }
        __weak typeof(self) weakSelf = self;
        dispatch_block_t block = dispatch_block_create(0, ^{
            TailscaleManager *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            BOOL shouldRecover = NO;
            @synchronized(strongSelf) {
                strongSelf->_pendingPathRecoveryBlock = nil;
                if (!strongSelf->_inBackground && strongSelf->_enabled) {
                    strongSelf->_needsRecovery = YES;
                    shouldRecover = YES;
                }
            }
            if (shouldRecover) {
                [strongSelf recoverIfNeededWithCompletion:nil];
            }
        });
        _pendingPathRecoveryBlock = block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kPathMonitorDebounceNsec), _pathMonitorQueue, block);
    }
}
#endif

- (BOOL)isAvailable {
#if SIDELANTERN_HAS_TSNET
    return YES;
#else
    return NO;
#endif
}

- (TailscaleState *)state {
    @synchronized(self) {
        return _state;
    }
}

- (BOOL)enabled {
    @synchronized(self) {
        return _enabled;
    }
}

- (BOOL)isRecovering {
    @synchronized(self) {
        return _isRecovering;
    }
}

- (BOOL)needsRecovery {
    @synchronized(self) {
        return _needsRecovery;
    }
}

- (void)markNeedsRecovery {
    @synchronized(self) {
        if (_enabled) {
            _needsRecovery = YES;
        }
    }
}

- (NSString *)activeTargetIP {
    @synchronized(self) {
        return _activeTargetIP;
    }
}

- (NSString *)activeTargetName {
    @synchronized(self) {
        return _activeTargetName;
    }
}

- (NSString *)activeTargetUuid {
    @synchronized(self) {
        return _activeTargetUuid;
    }
}

- (NSString *)lastActiveTargetUuid {
    @synchronized(self) {
        return _lastActiveTargetUuid;
    }
}

- (NSString *)lastActiveTargetIP {
    @synchronized(self) {
        return _lastActiveTargetIP;
    }
}

- (nullable NSDate *)directGraceUntil {
    @synchronized(self) {
        return _directGraceUntil;
    }
}

- (BOOL)isInDirectGraceWindow {
    return [self isInDirectGraceWindowAtDate:[NSDate date]];
}

- (BOOL)isInDirectGraceWindowAtDate:(NSDate *)date {
    if (date == nil) {
        return NO;
    }
    @synchronized(self) {
        return _directGraceUntil != nil && [date compare:_directGraceUntil] == NSOrderedAscending;
    }
}

- (void)clearDirectGraceWindowLocked {
    _directGraceUntil = nil;
    _graceGeneration++;
    if (_graceExpiryBlock != nil) {
        dispatch_block_cancel(_graceExpiryBlock);
        _graceExpiryBlock = nil;
    }
}

- (void)beginDirectGraceWindow {
    [self beginDirectGraceWindowWithDuration:TailscaleDirectGraceDuration];
}

- (void)beginDirectGraceWindowWithDuration:(NSTimeInterval)duration {
    if (duration <= 0) {
        @synchronized(self) {
            [self clearDirectGraceWindowLocked];
        }
        return;
    }
    NSDate *target = [NSDate dateWithTimeIntervalSinceNow:duration];
    dispatch_block_t block = nil;
    NSTimeInterval scheduleDelay = duration + 0.05;
    @synchronized(self) {
        if (_directGraceUntil == nil || [target compare:_directGraceUntil] == NSOrderedDescending) {
            _directGraceUntil = target;
        }
        scheduleDelay = MAX(0.05, [_directGraceUntil timeIntervalSinceNow] + 0.05);
        if (_graceExpiryBlock != nil) {
            dispatch_block_cancel(_graceExpiryBlock);
            _graceExpiryBlock = nil;
        }
        NSUInteger generation = ++_graceGeneration;
        __weak typeof(self) weakSelf = self;
        block = dispatch_block_create(0, ^{
            TailscaleManager *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            BOOL shouldNotify = NO;
            @synchronized(strongSelf) {
                if (strongSelf->_graceGeneration == generation) {
                    strongSelf->_graceExpiryBlock = nil;
                    shouldNotify = YES;
                }
            }
            if (shouldNotify) {
                [NSNotificationCenter.defaultCenter postNotificationName:TailscaleManagerDidUpdateStateNotification object:strongSelf];
            }
        });
        _graceExpiryBlock = block;
    }
    if (block != nil) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(scheduleDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(),
                       block);
    }
}

- (NSArray<NSString *> *)allKnownBoundTailscaleIPsLocked {
    NSMutableOrderedSet<NSString *> *ips = [NSMutableOrderedSet orderedSet];
    [_hostBindings enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSDictionary<NSString *, id> *entry, BOOL *stop) {
        id rawIP = entry[@"ip"];
        if ([rawIP isKindOfClass:NSString.class]) {
            NSString *trimmed = [(NSString *)rawIP stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length > 0) {
                [ips addObject:trimmed];
            }
        }
    }];
    if (_activeTargetIP.length > 0) {
        [ips addObject:_activeTargetIP];
    }
    if (_lastActiveTargetIP.length > 0) {
        [ips addObject:_lastActiveTargetIP];
    }
    return ips.array;
}

- (NSArray<NSString *> *)allKnownBoundTailscaleIPs {
    @synchronized(self) {
        return [self allKnownBoundTailscaleIPsLocked];
    }
}

- (NSArray<NSString *> *)tailscaleIPsForHosts:(nullable NSArray<TemporaryHost *> *)hosts {
    if (hosts == nil) {
        return [self allKnownBoundTailscaleIPs];
    }
    NSMutableOrderedSet<NSString *> *ips = [NSMutableOrderedSet orderedSet];
    for (TemporaryHost *host in hosts) {
        if (host == nil) continue;
        NSString *persisted = [self persistedTailscaleIPForHostUUID:host.uuid];
        if (persisted.length > 0) {
            [ips addObject:persisted];
        }
        NSString *stripped = TailscaleStripPortFromAddress(host.address);
        if (TailscaleIsCGNATAddress(stripped)) {
            [ips addObject:stripped];
        }
        TailscalePeer *peer = [self matchingOnlinePeerForHost:host];
        if (peer.ip.length > 0) {
            [ips addObject:peer.ip];
        }
    }
    return ips.array;
}

- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP
                                   inState:(TailscaleState *)state
                                  relayOut:(NSString * _Nullable * _Nullable)relayOut {
    NSString *trimmed = [targetIP stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || state == nil) {
        if (relayOut != NULL) *relayOut = nil;
        return nil;
    }
    NSString *mode = nil;
    NSString *relay = nil;
    for (TailscalePeer *peer in state.peers) {
        if ([peer.ip isEqualToString:trimmed]) {
            mode = peer.connectionMode;
            relay = peer.relay;
            break;
        }
    }
    if ([trimmed isEqualToString:state.targetIp] &&
        state.connectionMode.length > 0 &&
        ![state.connectionMode isEqualToString:@"idle"]) {
        mode = state.connectionMode;
        if (state.relay.length > 0) {
            relay = state.relay;
        }
    }
    if (relayOut != NULL) {
        *relayOut = relay.length > 0 ? relay : nil;
    }
    return mode.length > 0 ? mode : @"idle";
}

- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP {
    TailscaleState *snapshot = self.state;
    return [self connectionModeForIP:targetIP inState:snapshot relayOut:nil];
}

// Legacy Phase 1.5 compatibility helper (checks only); production launch uses
// SLNetworkRouter targetIPForStreamAddress:hostUUID:.
- (nullable NSString *)tailscaleTargetIPForStreamAddress:(nullable NSString *)address host:(nullable TemporaryHost *)host {
    if (!self.enabled || self.state.phase != TailscalePhaseRunning) {
        return nil;
    }
    if ([self isProxiedLoopbackAddress:address] ||
        (TailscaleIsLoopbackAddress(address) && [self isProxyingHostUUID:host.uuid])) {
        NSString *activeIP = self.activeTargetIP;
        if (activeIP.length > 0) {
            return activeIP;
        }
        NSString *persisted = [self persistedTailscaleIPForHostUUID:host.uuid];
        if (persisted.length > 0) {
            return persisted;
        }
        TailscalePeer *matched = [self matchingOnlinePeerForHost:host];
        return matched.ip.length > 0 ? matched.ip : nil;
    }
    if (TailscaleIsCGNATAddress(address)) {
        NSString *stripped = TailscaleStripPortFromAddress(address);
        TailscaleState *snapshot = self.state;
        for (TailscalePeer *peer in snapshot.peers) {
            if ([peer.ip isEqualToString:stripped]) {
                return stripped;
            }
        }
        if ([snapshot.targetIp isEqualToString:stripped]) {
            return stripped;
        }
    }
    return nil;
}

- (void)setActiveTargetUuid:(nullable NSString *)uuid {
    NSString *syncedTargetIP = nil;
    NSString *syncedUUID = nil;
    BOOL isRunning = NO;
    @synchronized(self) {
        _activeTargetUuid = uuid.length > 0 ? [uuid copy] : nil;
        if (_activeTargetUuid.length > 0) {
            _lastActiveTargetUuid = [_activeTargetUuid copy];
            [_defaults setObject:_lastActiveTargetUuid forKey:kTailscaleLastTargetUuidDefaultsKey];
        }
        syncedTargetIP = [_activeTargetIP copy];
        syncedUUID = [_activeTargetUuid copy];
        isRunning = _state.phase == TailscalePhaseRunning;
    }
    if (syncedTargetIP.length > 0 && isRunning) {
        [[SLNetworkRouter sharedRouter] noteActiveTargetForHostUUID:syncedUUID
                                                         providerId:@"tailscale"
                                                            targetIP:syncedTargetIP];
    } else {
        [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
    }
}

- (BOOL)isProxyingHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return NO;
    }
    @synchronized(self) {
        return _activeTargetIP.length > 0 &&
               _state.phase == TailscalePhaseRunning &&
               !_isRecovering &&
               !_needsRecovery &&
               _activeTargetUuid.length > 0 &&
               [_activeTargetUuid isEqualToString:uuid];
    }
}

- (BOOL)isLoopbackTargetForUUID:(nullable NSString *)uuid {
    return [self isProxyingHostUUID:uuid];
}

- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString {
    if (!TailscaleIsLoopbackAddress(addressPortString)) {
        return NO;
    }
    @synchronized(self) {
        return _activeTargetIP.length > 0 &&
               _state.phase == TailscalePhaseRunning &&
               !_isRecovering;
    }
}

// Legacy Phase 1.5 compatibility helper (checks only); production classification uses
// SLNetworkRouter isRemoteRouteForAddress:hostUUID:vpnActive:onLinkLAN:.
- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive {
    BOOL onLinkLAN = [Utils isAddressOnLocalEnInterface:addressPortString];
    return [self isRemoteRouteForAddress:addressPortString
                                hostUUID:hostUUID
                               vpnActive:vpnActive
                               onLinkLAN:onLinkLAN];
}

- (BOOL)isRemoteRouteForAddress:(nullable NSString *)addressPortString
                       hostUUID:(nullable NSString *)hostUUID
                      vpnActive:(BOOL)vpnActive
                      onLinkLAN:(BOOL)onLinkLAN {
    if (TailscaleIsCGNATAddress(addressPortString)) {
        return YES;
    }
    if ([self isProxiedLoopbackAddress:addressPortString]) {
        return YES;
    }
    if (TailscaleIsLoopbackAddress(addressPortString) && [self isLoopbackTargetForUUID:hostUUID]) {
        return YES;
    }
    if (addressPortString.length == 0 && [self isLoopbackTargetForUUID:hostUUID]) {
        return YES;
    }
    if (vpnActive && !onLinkLAN) {
        return YES;
    }
    if (!onLinkLAN && !TailscaleIsPrivateLANAddress(addressPortString) && !TailscaleIsLoopbackAddress(addressPortString)) {
        TailscaleHostRoute route = [self hostRouteForUUID:hostUUID];
        if (route == TailscaleHostRouteTailscaleDirect || route == TailscaleHostRouteTailscaleRelay) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - Host Bindings & Route Tracking

- (void)bindHostUUID:(NSString *)uuid toPeer:(TailscalePeer *)peer {
    if (uuid.length == 0 || peer == nil || peer.ip.length == 0) {
        return;
    }
    NSDictionary<NSString *, id> *existing = [self persistedBindingForHostUUID:uuid];
    id existingPortVal = existing[@"basePort"];
    NSInteger existingPort = [existingPortVal isKindOfClass:NSNumber.class] ? [(NSNumber *)existingPortVal integerValue] : 0;
    NSInteger resolvedPort = [peer resolvedBasePortWithFallback:existingPort];
    [self bindHostUUID:uuid
         toTailscaleIP:peer.ip
                peerID:peer.peerID
              hostname:peer.hostname
              basePort:resolvedPort];
}

- (void)bindHostUUID:(NSString *)uuid
       toTailscaleIP:(NSString *)ip
              peerID:(nullable NSString *)peerID
            hostname:(nullable NSString *)hostname
            basePort:(NSInteger)basePort {
    if (uuid.length == 0 || ip.length == 0) {
        return;
    }
    NSInteger resolvedPort = basePort > 0 ? basePort : TailscaleDefaultBasePort;
    NSDictionary<NSString *, id> *entry = @{
        @"ip": [ip copy],
        @"peerId": peerID.length > 0 ? [peerID copy] : @"",
        @"hostname": hostname.length > 0 ? [hostname copy] : @"",
        @"basePort": @(resolvedPort),
    };
    @synchronized(self) {
        _hostBindings[uuid] = entry;
        [_defaults setObject:[_hostBindings copy] forKey:kTailscaleHostBindingsDefaultsKey];
    }
    SLMeshHostBinding *v2Binding = [[SLMeshHostBinding alloc] initWithProviderId:@"tailscale"
                                                                          peerIP:ip
                                                                          peerID:peerID
                                                                        hostname:hostname
                                                                        basePort:resolvedPort];
    [[SLNetworkRouter sharedRouter] bindHostUUID:uuid binding:v2Binding];
}

- (nullable NSString *)persistedTailscaleIPForHostUUID:(nullable NSString *)uuid {
    NSDictionary<NSString *, id> *binding = [self persistedBindingForHostUUID:uuid];
    id ip = binding[@"ip"];
    return ([ip isKindOfClass:NSString.class] && [(NSString *)ip length] > 0) ? (NSString *)ip : nil;
}

- (nullable NSDictionary<NSString *, id> *)persistedBindingForHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return nil;
    }
    @synchronized(self) {
        return [_hostBindings[uuid] copy];
    }
}

- (void)removeBindingForHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return;
    }
    @synchronized(self) {
        [_hostBindings removeObjectForKey:uuid];
        [_defaults setObject:[_hostBindings copy] forKey:kTailscaleHostBindingsDefaultsKey];
        [_hostRoutes removeObjectForKey:uuid];
        [_hostRelays removeObjectForKey:uuid];
    }
    [[SLNetworkRouter sharedRouter] removeBindingForHostUUID:uuid providerId:@"tailscale"];
}

- (nullable TailscalePeer *)matchingOnlinePeerForHost:(nullable TemporaryHost *)host {
    if (host == nil) {
        return nil;
    }
    NSArray<TailscalePeer *> *peers = nil;
    NSDictionary<NSString *, id> *binding = nil;
    @synchronized(self) {
        peers = _state.peers;
        if (host.uuid.length > 0) {
            binding = _hostBindings[host.uuid];
        }
    }
    if (peers.count == 0) {
        return nil;
    }

    // 1. Exact persisted UUID binding (IP first, then peerID)
    if (binding != nil) {
        NSString *boundIP = [binding[@"ip"] isKindOfClass:NSString.class] ? binding[@"ip"] : @"";
        NSString *boundPeerID = [binding[@"peerId"] isKindOfClass:NSString.class] ? binding[@"peerId"] : @"";
        if (boundIP.length > 0) {
            for (TailscalePeer *peer in peers) {
                if (peer.online && peer.ip.length > 0 && [peer.ip isEqualToString:boundIP]) {
                    return peer;
                }
            }
        }
        if (boundPeerID.length > 0) {
            for (TailscalePeer *peer in peers) {
                if (peer.online && peer.ip.length > 0 && [peer.peerID isEqualToString:boundPeerID]) {
                    return peer;
                }
            }
        }
    }

    // 2. Host stored address is a Tailscale CGNAT IP matching an online peer
    NSString *hostAddress = TailscaleStripPortFromAddress(host.address);
    if (TailscaleIsCGNATAddress(hostAddress)) {
        for (TailscalePeer *peer in peers) {
            if (peer.online && peer.ip.length > 0 && [peer.ip isEqualToString:hostAddress]) {
                return peer;
            }
        }
    }

    // 3. Hostname match against online peers (exact normalized name first, then SideLantern substring)
    NSString *normalizedHost = TailscaleNormalizedHostName(host.name);
    if (normalizedHost.length > 0) {
        for (TailscalePeer *peer in peers) {
            if (!peer.online || peer.ip.length == 0) continue;
            NSString *normalizedPeer = TailscaleNormalizedHostName(peer.hostname);
            if (normalizedPeer.length > 0 && [normalizedPeer isEqualToString:normalizedHost]) {
                return peer;
            }
        }
        for (TailscalePeer *peer in peers) {
            if (!peer.online || peer.ip.length == 0 || !peer.isSideLantern) continue;
            NSString *peerLower = peer.hostname.lowercaseString ?: @"";
            if ([peerLower containsString:normalizedHost]) {
                return peer;
            }
        }
    }

    return nil;
}

- (BOOL)hasTailscaleAssociationForHost:(nullable TemporaryHost *)host {
    if (host == nil) {
        return NO;
    }
    if ([self persistedTailscaleIPForHostUUID:host.uuid].length > 0) {
        return YES;
    }
    if (TailscaleIsCGNATAddress(host.address) || TailscaleIsLoopbackAddress(host.activeAddress)) {
        return YES;
    }
    TailscaleHostRoute route = [self hostRouteForUUID:host.uuid];
    if (route == TailscaleHostRouteTailscaleDirect || route == TailscaleHostRouteTailscaleRelay) {
        return YES;
    }
    @synchronized(self) {
        if (host.uuid.length > 0 &&
            ([_activeTargetUuid isEqualToString:host.uuid] || [_lastActiveTargetUuid isEqualToString:host.uuid])) {
            return YES;
        }
    }
    return [self matchingOnlinePeerForHost:host] != nil;
}

- (TailscaleHostRoute)hostRouteForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return TailscaleHostRouteNone;
    }
    @synchronized(self) {
        NSNumber *val = _hostRoutes[uuid];
        return val != nil ? (TailscaleHostRoute)val.integerValue : TailscaleHostRouteNone;
    }
}

- (nullable NSString *)hostRelayForUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return nil;
    }
    @synchronized(self) {
        NSString *relay = _hostRelays[uuid];
        return relay.length > 0 ? [relay copy] : nil;
    }
}

- (void)setHostRoute:(TailscaleHostRoute)route relay:(nullable NSString *)relay forUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return;
    }
    BOOL changed = NO;
    @synchronized(self) {
        NSNumber *oldRoute = _hostRoutes[uuid];
        NSString *oldRelay = _hostRelays[uuid] ?: @"";
        NSString *newRelay = relay.length > 0 ? [relay copy] : @"";
        if (oldRoute == nil || oldRoute.integerValue != route || ![oldRelay isEqualToString:newRelay]) {
            changed = YES;
        }
        if (route == TailscaleHostRouteNone) {
            [_hostRoutes removeObjectForKey:uuid];
            [_hostRelays removeObjectForKey:uuid];
        } else {
            _hostRoutes[uuid] = @(route);
            if (newRelay.length > 0) {
                _hostRelays[uuid] = newRelay;
            } else {
                [_hostRelays removeObjectForKey:uuid];
            }
        }
    }
    if (route == TailscaleHostRouteNone) {
        [[SLNetworkRouter sharedRouter] clearHostRouteForUUID:uuid providerId:@"tailscale"];
    } else {
        (void)[[SLNetworkRouter sharedRouter] setHostRoute:SLHostRouteFromTailscaleHostRoute(route)
                                                providerId:@"tailscale"
                                                     relay:relay
                                                   forUUID:uuid
                                      preservingProviderId:@"tailscale"];
    }
    if (changed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:TailscaleManagerDidUpdateStateNotification object:self];
        });
    }
}

- (void)clearHostRouteForUUID:(nullable NSString *)uuid {
    [self setHostRoute:TailscaleHostRouteNone relay:nil forUUID:uuid];
}

- (void)clearAllTailscaleHostRoutesLocked {
    NSMutableArray<NSString *> *toRemove = [NSMutableArray array];
    [_hostRoutes enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSNumber *routeNum, BOOL *stop) {
        TailscaleHostRoute r = (TailscaleHostRoute)routeNum.integerValue;
        if (r == TailscaleHostRouteTailscaleDirect || r == TailscaleHostRouteTailscaleRelay) {
            [toRemove addObject:uuid];
        }
    }];
    for (NSString *uuid in toRemove) {
        [_hostRoutes removeObjectForKey:uuid];
        [_hostRelays removeObjectForKey:uuid];
        [[SLNetworkRouter sharedRouter] clearHostRouteForUUID:uuid providerId:@"tailscale"];
    }
}

- (void)syncTailscaleHostRoutesWithStateLocked:(TailscaleState *)state {
    if (state == nil || state.phase != TailscalePhaseRunning) {
        return;
    }
    NSArray<NSString *> *uuids = [_hostRoutes allKeys];
    for (NSString *uuid in uuids) {
        TailscaleHostRoute currentRoute = (TailscaleHostRoute)_hostRoutes[uuid].integerValue;
        if (currentRoute != TailscaleHostRouteTailscaleDirect &&
            currentRoute != TailscaleHostRouteTailscaleRelay) {
            continue;
        }
        NSString *boundIP = nil;
        NSDictionary<NSString *, id> *binding = _hostBindings[uuid];
        if ([binding[@"ip"] isKindOfClass:NSString.class]) {
            boundIP = binding[@"ip"];
        }
        if (boundIP.length == 0 && _activeTargetUuid.length > 0 && [_activeTargetUuid isEqualToString:uuid]) {
            boundIP = _activeTargetIP.length > 0 ? _activeTargetIP : state.targetIp;
        }
        if (boundIP.length == 0) {
            continue;
        }
        NSString *relay = nil;
        NSString *mode = [self connectionModeForIP:boundIP inState:state relayOut:&relay];
        if ([mode isEqualToString:@"direct"]) {
            _hostRoutes[uuid] = @(TailscaleHostRouteTailscaleDirect);
            [_hostRelays removeObjectForKey:uuid];
        } else if ([mode isEqualToString:@"relay"]) {
            _hostRoutes[uuid] = @(TailscaleHostRouteTailscaleRelay);
            if (relay.length > 0) {
                _hostRelays[uuid] = [relay copy];
            } else {
                [_hostRelays removeObjectForKey:uuid];
            }
        }
        TailscaleHostRoute finalRoute = (TailscaleHostRoute)_hostRoutes[uuid].integerValue;
        NSString *finalRelay = _hostRelays[uuid];
        (void)[[SLNetworkRouter sharedRouter] setHostRoute:SLHostRouteFromTailscaleHostRoute(finalRoute)
                                                providerId:@"tailscale"
                                                     relay:finalRelay
                                                   forUUID:uuid
                                      preservingProviderId:@"tailscale"];
    }
}

- (void)publishState:(TailscaleState *)newState {
    BOOL enteredRunning = NO;
    BOOL recovering = NO;
    NSArray<NSString *> *boundIPsToWarm = nil;
    NSString *routerTargetIP = nil;
    NSString *routerTargetUUID = nil;
    @synchronized(self) {
        recovering = _isRecovering;
        TailscalePhase previousPhase = _state.phase;
        if (_isRecovering && (newState.phase == TailscalePhaseStopped || newState.phase == TailscalePhaseStarting)) {
            // Keep UI showing recovering and preserve target intent during stop->start fallback.
            _state = [newState stateWithPhase:TailscalePhaseRecovering phaseString:@"recovering"];
        } else {
            _state = newState;
        }
        if (newState.targetIp.length > 0) {
            if (!_targetCleared) {
                _activeTargetIP = [newState.targetIp copy];
                _lastActiveTargetIP = [newState.targetIp copy];
                [_defaults setObject:_lastActiveTargetIP forKey:kTailscaleLastTargetIPDefaultsKey];
            }
        } else if (!_isRecovering) {
            _activeTargetIP = nil;
            _activeTargetName = nil;
            _activeTargetUuid = nil;
        }
        if (_state.phase == TailscalePhaseRunning) {
            [self syncTailscaleHostRoutesWithStateLocked:_state];
            if (previousPhase != TailscalePhaseRunning && _enabled) {
                enteredRunning = YES;
                boundIPsToWarm = [self allKnownBoundTailscaleIPsLocked];
            }
        }
        routerTargetIP = _state.phase == TailscalePhaseRunning ? [_activeTargetIP copy] : nil;
        routerTargetUUID = [_activeTargetUuid copy];
    }
    if (routerTargetIP.length > 0) {
        [[SLNetworkRouter sharedRouter] noteActiveTargetForHostUUID:routerTargetUUID
                                                         providerId:@"tailscale"
                                                            targetIP:routerTargetIP];
    } else if (!recovering) {
        [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
    }
    [[SLNetworkRouter sharedRouter] notifyProviderStateChangedForProviderId:@"tailscale"];
    if (enteredRunning) {
        [self beginDirectGraceWindow];
        if (boundIPsToWarm.count > 0) {
            [self warmupPeers:boundIPsToWarm];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:TailscaleManagerDidUpdateStateNotification object:self];
    });
}

#if SIDELANTERN_HAS_TSNET
- (void)onStateChanged:(NSString * _Nullable)stateJSON {
    [self publishState:[TailscaleState stateFromJSONString:stateJSON]];
}

- (SLTsnetTsnetmobileClient * _Nullable)ensureClientLocked:(NSError **)error {
    @synchronized(self) {
        if (_client != nil) {
            return _client;
        }
    }
    NSString *stateDir = TailscaleStateDirectory(error);
    if (stateDir.length == 0) {
        return nil;
    }
    SLTsnetTsnetmobileClient *created = SLTsnetTsnetmobileNewClient(stateDir, TailscaleFormatHostname(UIDevice.currentDevice.name), self, error);
    @synchronized(self) {
        if (_client == nil) {
            _client = created;
        }
        return _client;
    }
}
#endif

- (BOOL)isStreamBackgroundGraceActive {
    @synchronized(self) {
        return _streamBackgroundGraceCount > 0;
    }
}

- (void)beginStreamBackgroundGrace {
    @synchronized(self) {
        _streamBackgroundGraceCount++;
    }
}

- (void)endStreamBackgroundGraceWithStillInBackground:(BOOL)stillInBackground {
    @synchronized(self) {
        if (_streamBackgroundGraceCount > 0) {
            _streamBackgroundGraceCount--;
        }
        if (_streamBackgroundGraceCount == 0) {
            if (stillInBackground && (_deferredBackgroundSuspend || _inBackground) && _enabled) {
                _needsRecovery = YES;
            }
            _deferredBackgroundSuspend = NO;
        }
    }
}

- (void)handleDidEnterBackground {
    @synchronized(self) {
        _inBackground = YES;
        _backgroundedAt = [NSDate date];
        if (_enabled) {
            if (_streamBackgroundGraceCount > 0) {
                _deferredBackgroundSuspend = YES;
            } else {
                _needsRecovery = YES;
            }
        }
#if TARGET_OS_IOS
        if (_pendingPathRecoveryBlock != nil) {
            dispatch_block_cancel(_pendingPathRecoveryBlock);
            _pendingPathRecoveryBlock = nil;
        }
#endif
    }
}

- (void)handleWillEnterForeground {
    BOOL shouldRecover = NO;
    @synchronized(self) {
        _inBackground = NO;
        _deferredBackgroundSuspend = NO;
        shouldRecover = _enabled && _needsRecovery;
    }
    if (!self.enabled) {
        return;
    }
    if (shouldRecover) {
        [self recoverIfNeededWithCompletion:nil];
    } else if (self.state.phase == TailscalePhaseRunning) {
        NSArray<NSString *> *boundIPs = [self allKnownBoundTailscaleIPs];
        if (boundIPs.count > 0) {
            [self warmupPeers:boundIPs];
        } else {
            [self beginDirectGraceWindow];
        }
        [self refreshPeersWithCompletion:nil];
    }
}

- (void)handleDidBecomeActive {
    BOOL shouldRecover = NO;
    @synchronized(self) {
        _inBackground = NO;
        _deferredBackgroundSuspend = NO;
        shouldRecover = _enabled && _needsRecovery;
    }
    if (shouldRecover) {
        [self recoverIfNeededWithCompletion:nil];
    }
}

- (void)startIfEnabled {
    if (!self.enabled || !self.isAvailable) {
        return;
    }
    [self setEnabled:YES completion:nil];
}

- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion {
    @synchronized(self) {
        _enabled = enabled;
        if (!enabled) {
            _needsRecovery = NO;
            _deferredBackgroundSuspend = NO;
            [self clearDirectGraceWindowLocked];
        }
    }
    [_defaults setBool:enabled forKey:kTailscaleEnabledDefaultsKey];

    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_TSNET
        if (enabled) {
            SLTsnetTsnetmobileClient *client = [self ensureClientLocked:&error];
            if (client != nil) {
                [client start:&error];
                [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
            }
        } else {
            if (self->_client != nil) {
                [self->_client setTarget:@"" basePort:(long)TailscaleDefaultBasePort error:nil];
                [self->_client stop:&error];
                [self publishState:[TailscaleState stateFromJSONString:[self->_client getStateJSON]]];
            } else {
                [self publishState:[TailscaleState stoppedState]];
            }
            @synchronized(self) {
                self->_activeTargetIP = nil;
                self->_activeTargetName = nil;
                self->_activeTargetUuid = nil;
                self->_lastActiveTargetIP = nil;
                self->_lastActiveTargetUuid = nil;
                [self->_defaults removeObjectForKey:kTailscaleLastTargetIPDefaultsKey];
                [self->_defaults removeObjectForKey:kTailscaleLastTargetUuidDefaultsKey];
                [self clearAllTailscaleHostRoutesLocked];
                [self clearDirectGraceWindowLocked];
            }
            [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
        }
#else
        error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                    code:501
                                userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
#endif
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        }
    });
}

- (void)loginWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_TSNET
        SLTsnetTsnetmobileClient *client = [self ensureClientLocked:&error];
        if (client != nil) {
            [client login:&error];
            [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
        }
#else
        error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                    code:501
                                userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
#endif
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        }
    });
}

- (void)logoutWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_TSNET
        if (self->_client != nil) {
            [self->_client setTarget:@"" basePort:(long)TailscaleDefaultBasePort error:nil];
            [self->_client logout:&error];
            [self publishState:[TailscaleState stateFromJSONString:[self->_client getStateJSON]]];
        }
        @synchronized(self) {
            self->_activeTargetIP = nil;
            self->_activeTargetName = nil;
            self->_activeTargetUuid = nil;
            self->_lastActiveTargetIP = nil;
            self->_lastActiveTargetUuid = nil;
            self->_needsRecovery = NO;
            [self->_defaults removeObjectForKey:kTailscaleLastTargetIPDefaultsKey];
            [self->_defaults removeObjectForKey:kTailscaleLastTargetUuidDefaultsKey];
            [self clearAllTailscaleHostRoutesLocked];
            [self clearDirectGraceWindowLocked];
        }
        [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
#endif
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        }
    });
}

- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_TSNET
        if (self->_client != nil) {
            [self->_client refreshPeers:&error];
            [self publishState:[TailscaleState stateFromJSONString:[self->_client getStateJSON]]];
        }
#endif
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        }
    });
}

- (void)warmupPeers:(NSArray<NSString *> *)ips {
    if (ips.count == 0 || !self.enabled) {
        return;
    }
    NSMutableOrderedSet<NSString *> *cleaned = [NSMutableOrderedSet orderedSetWithCapacity:ips.count];
    for (id item in ips) {
        if (![item isKindOfClass:NSString.class]) continue;
        NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0 && ![[self connectionModeForIP:trimmed] isEqualToString:@"direct"]) {
            [cleaned addObject:trimmed];
        }
    }
    if (cleaned.count == 0) {
        return;
    }
    [self beginDirectGraceWindow];
    NSString *ipsCSV = [cleaned.array componentsJoinedByString:@","];
    dispatch_async(_queue, ^{
#if SIDELANTERN_HAS_TSNET
        SLTsnetTsnetmobileClient *client = nil;
        BOOL ready = NO;
        @synchronized(self) {
            client = self->_client;
            ready = self->_enabled && self->_state.phase == TailscalePhaseRunning && !self->_isRecovering;
        }
        if (ready && client != nil) {
            if ([client respondsToSelector:@selector(warmupPeers:)]) {
                [client warmupPeers:ipsCSV];
            } else {
                BOOL shouldRefresh = NO;
                @synchronized(self) {
                    if (self->_lastFallbackWarmupAt == nil ||
                        [[NSDate date] timeIntervalSinceDate:self->_lastFallbackWarmupAt] >= 1.5) {
                        self->_lastFallbackWarmupAt = [NSDate date];
                        shouldRefresh = YES;
                    }
                }
                if (shouldRefresh) {
                    [client refreshPeers:nil];
                    [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
                }
            }
        }
#else
        (void)ipsCSV;
#endif
    });
}

- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs {
    NSString *trimmed = [targetIP stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        return @"idle";
    }
    NSInteger clampedTimeout = MAX(0, MIN(3000, timeoutMs));
    NSString *currentMode = [self connectionModeForIP:trimmed] ?: @"idle";
    if ([currentMode isEqualToString:@"direct"]) {
        return @"direct";
    }
    if ([NSThread isMainThread]) {
        Log(LOG_W, @"waitForDirect:timeoutMs: called on main thread for %@; returning cached mode '%@' without blocking", trimmed, currentMode);
        return currentMode;
    }
#if SIDELANTERN_HAS_TSNET
    SLTsnetTsnetmobileClient *client = nil;
    BOOL ready = NO;
    @synchronized(self) {
        client = _client;
        ready = _enabled && !_isRecovering && !_needsRecovery && _state.phase == TailscalePhaseRunning;
    }
    if (ready && client != nil) {
        if ([client respondsToSelector:@selector(waitForDirect:timeoutMs:)]) {
            NSString *result = [client waitForDirect:trimmed timeoutMs:(long)clampedTimeout];
            [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
            if (result.length > 0) {
                return result;
            }
            return [self connectionModeForIP:trimmed] ?: @"idle";
        }
        [client refreshPeers:nil];
        [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
        return [self connectionModeForIP:trimmed] ?: @"idle";
    }
#else
    (void)clampedTimeout;
#endif
    return currentMode;
}

- (void)selectPeer:(TailscalePeer *)peer completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    NSString *peerIP = [peer.ip copy];
    NSString *peerName = [peer.displayName copy];
    NSInteger peerBasePort = (peer.basePort >= 1029 && peer.basePort <= 65514) ? peer.basePort : TailscaleDefaultBasePort;
    uint64_t generation = 0;
    @synchronized(self) {
        generation = ++_targetGeneration;
        _targetCleared = NO;
    }
    dispatch_async(_queue, ^{
        NSError *error = nil;
        NSString *loopback = nil;
#if SIDELANTERN_HAS_TSNET
        SLTsnetTsnetmobileClient *client = [self ensureClientLocked:&error];
        if (client != nil && peerIP.length > 0) {
            BOOL stillCurrent = NO;
            @synchronized(self) {
                stillCurrent = (self->_targetGeneration == generation);
            }
            if (stillCurrent && [client setTarget:peerIP basePort:(long)peerBasePort error:&error]) {
                BOOL committed = NO;
                @synchronized(self) {
                    if (self->_targetGeneration == generation) {
                        if (![self->_activeTargetIP isEqualToString:peerIP]) {
                            self->_activeTargetUuid = nil;
                        }
                        self->_activeTargetIP = peerIP;
                        self->_activeTargetName = peerName;
                        self->_lastActiveTargetIP = peerIP;
                        self->_targetCleared = NO;
                        [self->_defaults setObject:peerIP forKey:kTailscaleLastTargetIPDefaultsKey];
                        committed = YES;
                    }
                }
                if (committed) {
                    loopback = (peerBasePort != TailscaleDefaultBasePort)
                        ? [NSString stringWithFormat:@"127.0.0.1:%ld", (long)peerBasePort]
                        : @"127.0.0.1";
                    [self publishState:[TailscaleState stateFromJSONString:[client getStateJSON]]];
                }
            }
        }
#else
        (void)generation;
        error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                    code:501
                                userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
#endif
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(loopback, error);
        });
    });
}

- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    NSString *savedTargetIP = nil;
    NSString *savedTargetUuid = nil;
    NSInteger savedBasePort = TailscaleDefaultBasePort;
    uint64_t recoveryTargetGeneration = 0;
    TailscaleState *recoveringState = nil;

    @synchronized(self) {
        if (!_enabled) {
            if (completion != nil) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
            }
            return;
        }
        if (!self.isAvailable) {
            if (completion != nil) {
                NSError *unavail = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                                       code:501
                                                   userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
                dispatch_async(dispatch_get_main_queue(), ^{ completion(unavail); });
            }
            return;
        }
        if (_isRecovering) {
            if (completion != nil) {
                [_recoveryCompletions addObject:[completion copy]];
            }
            return;
        }
        if (!_needsRecovery && _state.phase == TailscalePhaseRunning) {
            if (completion != nil) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
            }
            return;
        }
        _isRecovering = YES;
        if (completion != nil) {
            [_recoveryCompletions addObject:[completion copy]];
        }
        savedTargetIP = _activeTargetIP.length > 0 ? [_activeTargetIP copy] : [_lastActiveTargetIP copy];
        savedTargetUuid = _activeTargetUuid.length > 0 ? [_activeTargetUuid copy] : [_lastActiveTargetUuid copy];
        recoveryTargetGeneration = _targetGeneration;
        if (savedTargetUuid.length > 0) {
            NSDictionary<NSString *, id> *binding = _hostBindings[savedTargetUuid];
            id portVal = binding[@"basePort"];
            if ([portVal isKindOfClass:NSNumber.class] && [(NSNumber *)portVal integerValue] > 0) {
                savedBasePort = [(NSNumber *)portVal integerValue];
            }
        }
        recoveringState = [_state stateWithPhase:TailscalePhaseRecovering phaseString:@"recovering"];
    }

    [self publishState:recoveringState];

    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_TSNET
        SLTsnetTsnetmobileClient *client = [self ensureClientLocked:&error];
        if (client != nil) {
            NSString *ownerBeforeResume = [SLNetworkRouter sharedRouter].activeProviderId;
            BOOL otherOwnsLoopbackBeforeResume = (ownerBeforeResume.length > 0 && ![ownerBeforeResume isEqualToString:@"tailscale"]);
            BOOL targetWasCleared = NO;
            @synchronized(self) {
                targetWasCleared = self->_targetCleared || (self->_targetGeneration != recoveryTargetGeneration);
            }
            BOOL skipLoopbackRestore = (otherOwnsLoopbackBeforeResume || targetWasCleared);
            if (skipLoopbackRestore) {
                // Ensure tsnet-mobile does not silently rebind 127.0.0.1 GameStream ports during Resume().
                [client setTarget:@"" basePort:(long)TailscaleDefaultBasePort error:nil];
            }
            TailscaleState *beforeState = [TailscaleState stateFromJSONString:[client getStateJSON]];
            if (beforeState.phase == TailscalePhaseStopped) {
                [client start:&error];
            } else if ([client respondsToSelector:@selector(resume:)]) {
                BOOL ok = [client resume:&error];
                TailscaleState *afterResume = [TailscaleState stateFromJSONString:[client getStateJSON]];
                if (!ok || error != nil ||
                    (afterResume.phase != TailscalePhaseRunning &&
                     afterResume.phase != TailscalePhaseNeedsLogin &&
                     afterResume.phase != TailscalePhaseNeedsMachineAuth)) {
                    error = nil;
                    [client stop:nil];
                    [client start:&error];
                    if (error == nil && !skipLoopbackRestore && savedTargetIP.length > 0) {
                        NSString *activeOwner = [SLNetworkRouter sharedRouter].activeProviderId;
                        BOOL anotherProviderOwnsLoopback = (activeOwner.length > 0 && ![activeOwner isEqualToString:@"tailscale"]);
                        BOOL shouldRestoreTarget = NO;
                        @synchronized(self) {
                            shouldRestoreTarget = (self->_targetGeneration == recoveryTargetGeneration &&
                                                   !self->_targetCleared &&
                                                   !anotherProviderOwnsLoopback);
                        }
                        if (shouldRestoreTarget) {
                            [client setTarget:savedTargetIP basePort:(long)savedBasePort error:&error];
                        }
                    }
                }
            } else {
                // Fallback before TsnetMobile.xcframework exposes resume:
                [client stop:nil];
                [client start:&error];
                if (error == nil && !skipLoopbackRestore && savedTargetIP.length > 0) {
                    NSString *activeOwner = [SLNetworkRouter sharedRouter].activeProviderId;
                    BOOL anotherProviderOwnsLoopback = (activeOwner.length > 0 && ![activeOwner isEqualToString:@"tailscale"]);
                    BOOL shouldRestoreTarget = NO;
                    @synchronized(self) {
                        shouldRestoreTarget = (self->_targetGeneration == recoveryTargetGeneration &&
                                               !self->_targetCleared &&
                                               !anotherProviderOwnsLoopback);
                    }
                    if (shouldRestoreTarget) {
                        [client setTarget:savedTargetIP basePort:(long)savedBasePort error:&error];
                    }
                }
            }

            TailscaleState *freshState = [TailscaleState stateFromJSONString:[client getStateJSON]];
            if (error == nil && freshState.phase == TailscalePhaseStarting) {
                // Start() transitions to Running asynchronously via watchLoop; wait briefly before mounting target.
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4.0];
                while (freshState.phase == TailscalePhaseStarting && deadline.timeIntervalSinceNow > 0) {
                    [NSThread sleepForTimeInterval:0.15];
                    freshState = [TailscaleState stateFromJSONString:[client getStateJSON]];
                }
            }
            if (error == nil && !skipLoopbackRestore && freshState.phase == TailscalePhaseRunning &&
                savedTargetIP.length > 0 && freshState.targetIp.length == 0) {
                NSString *activeOwner = [SLNetworkRouter sharedRouter].activeProviderId;
                BOOL anotherProviderOwnsLoopback = (activeOwner.length > 0 && ![activeOwner isEqualToString:@"tailscale"]);
                BOOL shouldRestoreTarget = NO;
                @synchronized(self) {
                    shouldRestoreTarget = (self->_targetGeneration == recoveryTargetGeneration &&
                                           !self->_targetCleared &&
                                           !anotherProviderOwnsLoopback);
                }
                NSError *targetError = nil;
                if (shouldRestoreTarget && [client setTarget:savedTargetIP basePort:(long)savedBasePort error:&targetError]) {
                    freshState = [TailscaleState stateFromJSONString:[client getStateJSON]];
                } else if (targetError != nil) {
                    error = targetError;
                }
            }

            @synchronized(self) {
                self->_isRecovering = NO;
                if (error == nil && freshState.phase == TailscalePhaseRunning) {
                    self->_needsRecovery = NO;
                    if (freshState.targetIp.length > 0 && savedTargetUuid.length > 0 && self->_activeTargetUuid.length == 0) {
                        self->_activeTargetUuid = [savedTargetUuid copy];
                    }
                } else if (freshState.phase == TailscalePhaseNeedsLogin ||
                           freshState.phase == TailscalePhaseNeedsMachineAuth ||
                           (error == nil && freshState.phase == TailscalePhaseStarting)) {
                    self->_needsRecovery = NO;
                } else {
                    self->_needsRecovery = YES;
                }
            }
            [self publishState:freshState];
        } else {
            @synchronized(self) {
                self->_isRecovering = NO;
                self->_needsRecovery = YES;
            }
        }
#else
        error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                    code:501
                                userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
        @synchronized(self) {
            self->_isRecovering = NO;
        }
#endif
        NSArray<void (^)(NSError * _Nullable)> *callbacks = nil;
        @synchronized(self) {
            callbacks = [self->_recoveryCompletions copy];
            [self->_recoveryCompletions removeAllObjects];
        }
        if (callbacks.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(NSError * _Nullable) in callbacks) {
                    cb(error);
                }
            });
        }
    });
}

- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable * _Nullable)error {
    if (targetIP.length == 0) {
        if (error != nil) {
            *error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                         code:400
                                     userInfo:@{NSLocalizedDescriptionKey: @"Target IP is empty."}];
        }
        return NO;
    }
#if SIDELANTERN_HAS_TSNET
    SLTsnetTsnetmobileClient *client = nil;
    TailscaleState *snapshot = nil;
    BOOL blocked = NO;
    @synchronized(self) {
        client = _client;
        snapshot = _state;
        blocked = !_enabled || _isRecovering || _needsRecovery || _state.phase != TailscalePhaseRunning;
    }
    if (blocked || client == nil) {
        if (error != nil) {
            *error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                         code:503
                                     userInfo:@{NSLocalizedDescriptionKey: @"Tailscale channel is not ready."}];
        }
        return NO;
    }
    long resolvedPort = (long)(basePort > 0 ? basePort : TailscaleDefaultBasePort);
    long resolvedTimeout = (long)(timeoutMs > 0 ? timeoutMs : 2500);
    if ([client respondsToSelector:@selector(probeHost:basePort:timeoutMs:error:)]) {
        return [client probeHost:targetIP basePort:resolvedPort timeoutMs:resolvedTimeout error:error];
    }
    // Fallback before TsnetMobile.xcframework exposes probeHost:basePort:timeoutMs:error:
    for (TailscalePeer *peer in snapshot.peers) {
        if (peer.online && [peer.ip isEqualToString:targetIP]) {
            return YES;
        }
    }
    if (error != nil) {
        *error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                     code:404
                                 userInfo:@{NSLocalizedDescriptionKey: @"Tailscale peer is offline."}];
    }
    return NO;
#else
    if (error != nil) {
        *error = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                     code:501
                                 userInfo:@{NSLocalizedDescriptionKey: @"Embedded Tailscale framework is not bundled in this build."}];
    }
    return NO;
#endif
}

- (void)ensureRouteForHost:(TemporaryHost *)host
                completion:(void (^)(NSString * _Nullable loopbackAddress, TailscalePeer * _Nullable peer, NSError * _Nullable error))completion {
    if (host == nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, nil, [NSError errorWithDomain:@"SideLantern.Tailscale"
                                                     code:400
                                                 userInfo:@{NSLocalizedDescriptionKey: @"Host is nil."}]);
        });
        return;
    }
    if (!self.enabled || !self.isAvailable) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, nil, [NSError errorWithDomain:@"SideLantern.Tailscale"
                                                     code:503
                                                 userInfo:@{NSLocalizedDescriptionKey: @"Tailscale remote access is disabled."}]);
        });
        return;
    }

    __weak typeof(self) weakSelf = self;
    void (^mountPeer)(TailscalePeer * _Nullable) = ^(TailscalePeer * _Nullable resolvedPeer) {
        TailscaleManager *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (resolvedPeer == nil || resolvedPeer.ip.length == 0) {
            NSError *notFound = [NSError errorWithDomain:@"SideLantern.Tailscale"
                                                    code:404
                                                userInfo:@{NSLocalizedDescriptionKey: @"No online Tailscale peer matched this device."}];
            completion(nil, nil, notFound);
            return;
        }
        [strongSelf selectPeer:resolvedPeer completion:^(NSString * _Nullable loopbackAddress, NSError * _Nullable selectError) {
            if (loopbackAddress.length > 0 && selectError == nil) {
                if (host.uuid.length > 0) {
                    [strongSelf bindHostUUID:host.uuid toPeer:resolvedPeer];
                    [strongSelf setActiveTargetUuid:host.uuid];
                    NSString *mode = resolvedPeer.connectionMode;
                    NSString *relay = resolvedPeer.relay;
                    if (mode.length == 0 || [mode isEqualToString:@"idle"]) {
                        mode = strongSelf.state.connectionMode;
                        if (relay.length == 0) {
                            relay = strongSelf.state.relay;
                        }
                    }
                    TailscaleHostRoute route = [mode isEqualToString:@"direct"]
                        ? TailscaleHostRouteTailscaleDirect
                        : TailscaleHostRouteTailscaleRelay;
                    [strongSelf setHostRoute:route relay:relay forUUID:host.uuid];
                }
                completion(loopbackAddress, resolvedPeer, nil);
            } else {
                completion(nil, resolvedPeer, selectError);
            }
        }];
    };

    [self recoverIfNeededWithCompletion:^(NSError * _Nullable recoverError) {
        TailscaleManager *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (strongSelf.state.phase != TailscalePhaseRunning) {
            NSError *err = recoverError ?: [NSError errorWithDomain:@"SideLantern.Tailscale"
                                                               code:503
                                                           userInfo:@{NSLocalizedDescriptionKey: @"Tailscale channel is not running."}];
            completion(nil, nil, err);
            return;
        }
        TailscalePeer *peer = [strongSelf matchingOnlinePeerForHost:host];
        if (peer != nil) {
            mountPeer(peer);
            return;
        }
        [strongSelf refreshPeersWithCompletion:^(NSError * _Nullable refreshError) {
            mountPeer([strongSelf matchingOnlinePeerForHost:host]);
        }];
    }];
}

- (void)clearTarget {
    [self clearTargetWithCompletion:nil];
}

- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion {
    uint64_t generation = 0;
    @synchronized(self) {
        generation = ++_targetGeneration;
        _targetCleared = YES;
        _activeTargetIP = nil;
        _activeTargetName = nil;
        _activeTargetUuid = nil;
        _lastActiveTargetIP = nil;
        _lastActiveTargetUuid = nil;
        [_defaults removeObjectForKey:kTailscaleLastTargetIPDefaultsKey];
        [_defaults removeObjectForKey:kTailscaleLastTargetUuidDefaultsKey];
    }
    [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
    dispatch_async(_queue, ^{
        BOOL stillCurrent = NO;
        @synchronized(self) {
            stillCurrent = (self->_targetGeneration == generation);
        }
        if (stillCurrent) {
#if SIDELANTERN_HAS_TSNET
            TailscaleState *updatedState = nil;
            if (self->_client != nil) {
                [self->_client setTarget:@"" basePort:(long)TailscaleDefaultBasePort error:nil];
                updatedState = [TailscaleState stateFromJSONString:[self->_client getStateJSON]];
            }
#endif
            BOOL shouldClearRouter = NO;
            @synchronized(self) {
                if (self->_targetGeneration == generation) {
                    self->_activeTargetIP = nil;
                    self->_activeTargetName = nil;
                    self->_activeTargetUuid = nil;
                    self->_lastActiveTargetIP = nil;
                    self->_lastActiveTargetUuid = nil;
                    [self->_defaults removeObjectForKey:kTailscaleLastTargetIPDefaultsKey];
                    [self->_defaults removeObjectForKey:kTailscaleLastTargetUuidDefaultsKey];
                    shouldClearRouter = YES;
                }
            }
            if (shouldClearRouter) {
                [[SLNetworkRouter sharedRouter] clearActiveTargetForProviderId:@"tailscale"];
            }
#if SIDELANTERN_HAS_TSNET
            if (updatedState != nil && shouldClearRouter) {
                [self publishState:updatedState];
            }
#endif
        }
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
    });
}

- (BOOL)openAuthURLIfAvailable {
    NSURL *url = TailscaleValidatedAuthURL(self.state.authUrl);
    if (url == nil) {
        return NO;
    }
#if TARGET_OS_IOS || TARGET_OS_TV
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    });
#endif
    return YES;
}

@end
