#import "TailscaleState.h"
#include <arpa/inet.h>

NSTimeInterval const TailscaleDirectGraceDuration = 2.0;
NSTimeInterval const TailscaleDirectUpgradeDebounceDuration = 1.0;
NSInteger const TailscaleRelaySafeBitrateKbps = 6000;
NSInteger const TailscalePreLaunchDirectWaitTimeoutMs = 1500;

static NSString *TailscaleStringField(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

static BOOL TailscaleBoolField(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value boolValue] : NO;
}

static NSInteger TailscaleIntField(NSDictionary *dict, NSString *key, NSInteger fallback) {
    id value = dict[key];
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value integerValue] : fallback;
}

static TailscalePhase TailscalePhaseFromString(NSString *phase) {
    if ([phase isEqualToString:@"starting"]) return TailscalePhaseStarting;
    if ([phase isEqualToString:@"needs_login"]) return TailscalePhaseNeedsLogin;
    if ([phase isEqualToString:@"needs_machine_auth"]) return TailscalePhaseNeedsMachineAuth;
    if ([phase isEqualToString:@"running"]) return TailscalePhaseRunning;
    if ([phase isEqualToString:@"recovering"]) return TailscalePhaseRecovering;
    if ([phase isEqualToString:@"error"]) return TailscalePhaseError;
    return TailscalePhaseStopped;
}

BOOL TailscaleIsValidAuthURLString(NSString * _Nullable urlString) {
    return TailscaleValidatedAuthURL(urlString) != nil;
}

NSURL * _Nullable TailscaleValidatedAuthURL(NSString * _Nullable urlString) {
    if (urlString.length == 0) {
        return nil;
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
    if (components == nil) {
        return nil;
    }
    if (![[components.scheme lowercaseString] isEqualToString:@"https"]) {
        return nil;
    }
    NSString *host = [components.host lowercaseString];
    if (host.length == 0) {
        return nil;
    }
    if ([host isEqualToString:@"tailscale.com"] || [host hasSuffix:@".tailscale.com"]) {
        return components.URL;
    }
    return nil;
}

NSString *TailscaleStripPortFromAddress(NSString * _Nullable addressPortString) {
    if (addressPortString.length == 0) {
        return @"";
    }
    NSString *trimmed = [addressPortString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasPrefix:@"["]) {
        NSRange close = [trimmed rangeOfString:@"]"];
        if (close.location != NSNotFound) {
            return [trimmed substringWithRange:NSMakeRange(1, close.location - 1)];
        }
        return trimmed;
    }
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@":"];
    if (parts.count == 2) {
        return parts.firstObject;
    }
    return trimmed;
}

BOOL TailscaleIsLoopbackAddress(NSString * _Nullable addressPortString) {
    NSString *host = TailscaleStripPortFromAddress(addressPortString);
    if (host.length == 0) {
        return NO;
    }
    if ([host isEqualToString:@"::1"] || [host.lowercaseString isEqualToString:@"localhost"]) {
        return YES;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, host.UTF8String, &addr) == 1) {
        uint32_t ip = ntohl(addr.s_addr);
        return (ip & 0xFF000000) == 0x7F000000;
    }
    return NO;
}

BOOL TailscaleIsCGNATAddress(NSString * _Nullable addressPortString) {
    NSString *host = TailscaleStripPortFromAddress(addressPortString);
    if (host.length == 0) {
        return NO;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, host.UTF8String, &addr) != 1) {
        return NO;
    }
    uint32_t ip = ntohl(addr.s_addr);
    // 100.64.0.0/10 (RFC 6598 / Tailscale CGNAT)
    return (ip & 0xFFC00000) == 0x64400000;
}

BOOL TailscaleIsPrivateLANAddress(NSString * _Nullable addressPortString) {
    NSString *host = TailscaleStripPortFromAddress(addressPortString);
    if (host.length == 0 || TailscaleIsLoopbackAddress(host) || TailscaleIsCGNATAddress(host)) {
        return NO;
    }
    if ([host.lowercaseString hasSuffix:@".local"]) {
        return YES;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, host.UTF8String, &addr) == 1) {
        uint32_t ip = ntohl(addr.s_addr);
        if ((ip & 0xFF000000) == 0x0A000000) return YES; // 10.0.0.0/8
        if ((ip & 0xFFF00000) == 0xAC100000) return YES; // 172.16.0.0/12
        if ((ip & 0xFFFF0000) == 0xC0A80000) return YES; // 192.168.0.0/16
        if ((ip & 0xFFFF0000) == 0xA9FE0000) return YES; // 169.254.0.0/16
    }
    return NO;
}

NSString *TailscaleFormatHostname(NSString * _Nullable deviceName) {
    static NSString *const kSuffix = @"-sl-ios";
    static const NSUInteger kMaxTotalLength = 63;
    const NSUInteger maxPrefixLength = kMaxTotalLength - kSuffix.length;

    NSString *raw = [deviceName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([raw.lowercaseString hasSuffix:@".local"]) {
        raw = [raw substringToIndex:raw.length - 6];
    }

    NSMutableString *clean = [NSMutableString string];
    BOOL lastWasHyphen = NO;
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if (c >= 'A' && c <= 'Z') {
            c = (unichar)(c - 'A' + 'a');
        }
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [clean appendFormat:@"%c", (char)c];
            lastWasHyphen = NO;
        } else if (clean.length > 0 && !lastWasHyphen) {
            [clean appendString:@"-"];
            lastWasHyphen = YES;
        }
    }

    NSCharacterSet *hyphens = [NSCharacterSet characterSetWithCharactersInString:@"-"];
    NSString *prefix = [clean stringByTrimmingCharactersInSet:hyphens];
    if (prefix.length > maxPrefixLength) {
        prefix = [[prefix substringToIndex:maxPrefixLength] stringByTrimmingCharactersInSet:hyphens];
    }
    if (prefix.length == 0) {
        prefix = @"sidelantern";
    }
    return [prefix stringByAppendingString:kSuffix];
}

TailscaleStatusBadgeKind TailscaleResolveStatusBadgeKind(BOOL isOnline,
                                                         BOOL isOffline,
                                                         TailscaleHostRoute route,
                                                         BOOL inDirectGraceWindow,
                                                         BOOL detailed,
                                                         BOOL tailscaleReconnecting) {
    if (isOnline) {
        switch (route) {
            case TailscaleHostRouteLAN:
                return TailscaleStatusBadgeOnlineLAN;
            case TailscaleHostRouteTailscaleDirect:
                return TailscaleStatusBadgeOnlineDirect;
            case TailscaleHostRouteTailscaleRelay:
                if (inDirectGraceWindow) {
                    return TailscaleStatusBadgeOptimizingDirect;
                }
                return detailed ? TailscaleStatusBadgeOnlineRelayDetailed : TailscaleStatusBadgeOnlineRelayLimited;
            case TailscaleHostRouteWAN:
                return TailscaleStatusBadgeOnlineWAN;
            case TailscaleHostRouteNone:
                return TailscaleStatusBadgeOnline;
        }
    }
    if (isOffline) {
        return TailscaleStatusBadgeOffline;
    }
    if (tailscaleReconnecting) {
        return TailscaleStatusBadgeReconnecting;
    }
    return TailscaleStatusBadgeConnecting;
}

TailscaleRelayBitratePlan TailscaleResolveRelayBitratePlan(NSInteger userRemoteBitrateKbps,
                                                           NSString * _Nullable connectionMode) {
    return SLResolveRelayBitratePlan(userRemoteBitrateKbps, connectionMode);
}

SLHostRoute SLHostRouteFromTailscaleHostRoute(TailscaleHostRoute route) {
    switch (route) {
        case TailscaleHostRouteNone:
            return SLHostRouteNone;
        case TailscaleHostRouteLAN:
            return SLHostRouteLAN;
        case TailscaleHostRouteTailscaleDirect:
            return SLHostRouteMeshDirect;
        case TailscaleHostRouteTailscaleRelay:
            return SLHostRouteMeshRelay;
        case TailscaleHostRouteWAN:
            return SLHostRouteWAN;
    }
    return SLHostRouteNone;
}

@implementation TailscaleRelayUpgradeController {
    TailscaleRelayUpgradeSchedule _schedule;
    TailscaleRelayUpgradeRestoreHandler _restoreHandler;
    NSUInteger _debounceGeneration;
    BOOL _manualVideoReady;
    BOOL _directConfirmed;
    BOOL _lastKnownDirect;
}

- (instancetype)initWithSavedTargetBitrateKbps:(NSInteger)savedTargetBitrateKbps
                                      schedule:(nullable TailscaleRelayUpgradeSchedule)schedule
                                restoreHandler:(TailscaleRelayUpgradeRestoreHandler)restoreHandler {
    if ((self = [super init])) {
        _savedTargetRemoteBitrateKbps = savedTargetBitrateKbps;
        _relayBitrateCapped = (savedTargetBitrateKbps > TailscaleRelaySafeBitrateKbps);
        _debounceInterval = TailscaleDirectUpgradeDebounceDuration;
        _restoreHandler = [restoreHandler copy];
        if (schedule != nil) {
            _schedule = [schedule copy];
        } else {
            _schedule = ^(NSTimeInterval delay, void (^operation)(void)) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                               dispatch_get_main_queue(),
                               operation);
            };
        }
    }
    return self;
}

- (void)handleConnectionMode:(nullable NSString *)connectionMode {
    if (_invalidated || !_relayBitrateCapped || _userManuallyAdjustedBitrate || _restoreInFlight || _restoreAttempted) {
        return;
    }
    BOOL isDirect = [connectionMode isEqualToString:@"direct"];
    _lastKnownDirect = isDirect;
    if (isDirect) {
        if (_pendingDirectDebounce || _directConfirmed) {
            return;
        }
        _pendingDirectDebounce = YES;
        NSUInteger generation = ++_debounceGeneration;
        NSTimeInterval delay = _debounceInterval > 0 ? _debounceInterval : TailscaleDirectUpgradeDebounceDuration;
        __weak typeof(self) weakSelf = self;
        _schedule(delay, ^{
            TailscaleRelayUpgradeController *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf->_invalidated || generation != strongSelf->_debounceGeneration) {
                return;
            }
            strongSelf->_pendingDirectDebounce = NO;
            if (!strongSelf->_relayBitrateCapped ||
                strongSelf->_userManuallyAdjustedBitrate ||
                strongSelf->_restoreInFlight ||
                strongSelf->_restoreAttempted ||
                !strongSelf->_lastKnownDirect) {
                return;
            }
            strongSelf->_directConfirmed = YES;
            [strongSelf attemptRestoreIfReady];
        });
    } else {
        _debounceGeneration++;
        _pendingDirectDebounce = NO;
        _directConfirmed = NO;
    }
}

- (void)markManualVideoReady {
    if (_invalidated || _manualVideoReady) {
        return;
    }
    _manualVideoReady = YES;
    [self attemptRestoreIfReady];
}

- (void)attemptRestoreIfReady {
    if (_invalidated ||
        !_relayBitrateCapped ||
        _userManuallyAdjustedBitrate ||
        _restoreInFlight ||
        _restoreAttempted ||
        !_directConfirmed ||
        !_manualVideoReady ||
        !_lastKnownDirect ||
        _restoreHandler == nil) {
        return;
    }
    _restoreAttempted = YES;
    _restoreInFlight = YES;
    TailscaleRelayUpgradeRestoreHandler handler = _restoreHandler;
    NSInteger target = _savedTargetRemoteBitrateKbps;
    handler(target);
}

- (void)markUserManuallyAdjustedBitrate {
    _userManuallyAdjustedBitrate = YES;
    _debounceGeneration++;
    _pendingDirectDebounce = NO;
    _directConfirmed = NO;
    _restoreInFlight = NO;
}

- (void)markRestoreSucceeded {
    _restoreAttempted = YES;
    _restoreInFlight = NO;
    _relayBitrateCapped = NO;
    _pendingDirectDebounce = NO;
    _directConfirmed = NO;
    _debounceGeneration++;
}

- (void)markRestoreFailed {
    _restoreAttempted = YES;
    _restoreInFlight = NO;
    _pendingDirectDebounce = NO;
    _directConfirmed = NO;
    _debounceGeneration++;
}

- (void)invalidate {
    _invalidated = YES;
    _debounceGeneration++;
    _pendingDirectDebounce = NO;
    _directConfirmed = NO;
    _restoreInFlight = NO;
    _restoreHandler = nil;
}

@end

@implementation TailscalePeer

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay {
    return [self initWithPeerID:peerID
                       hostname:hostname
                        dnsName:dnsName
                             ip:ip
                             os:os
                         online:online
                  isSideLantern:isSideLantern
                 connectionMode:connectionMode
                          relay:relay
                       basePort:47989
          hasDiscoveredBasePort:NO];
}

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay
                      basePort:(NSInteger)basePort {
    BOOL validPort = (basePort >= 1029 && basePort <= 65514);
    return [self initWithPeerID:peerID
                       hostname:hostname
                        dnsName:dnsName
                             ip:ip
                             os:os
                         online:online
                  isSideLantern:isSideLantern
                 connectionMode:connectionMode
                          relay:relay
                       basePort:validPort ? basePort : 47989
          hasDiscoveredBasePort:validPort];
}

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                       dnsName:(NSString *)dnsName
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                connectionMode:(NSString *)connectionMode
                         relay:(NSString *)relay
                      basePort:(NSInteger)basePort
         hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort {
    if ((self = [super init])) {
        _peerID = [peerID copy];
        _hostname = [hostname copy];
        _dnsName = [dnsName copy];
        _ip = [ip copy];
        _os = [os copy];
        _online = online;
        _isSideLantern = isSideLantern;
        BOOL validPort = (basePort >= 1029 && basePort <= 65514);
        _basePort = validPort ? basePort : 47989;
        _hasDiscoveredBasePort = hasDiscoveredBasePort && validPort;
        _connectionMode = connectionMode.length > 0 ? [connectionMode copy] : @"idle";
        _relay = [relay copy] ?: @"";
    }
    return self;
}

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort {
    if (_hasDiscoveredBasePort) {
        return _basePort;
    }
    return (fallbackPort >= 1029 && fallbackPort <= 65514) ? fallbackPort : 47989;
}

- (NSString *)displayName {
    if (_hostname.length > 0) {
        return _hostname;
    }
    if (_dnsName.length > 0) {
        return [_dnsName stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]];
    }
    return _ip;
}

@end

@implementation TailscaleState

- (instancetype)initWithPhase:(TailscalePhase)phase
                  phaseString:(NSString *)phaseString
                           ip:(NSString *)ip
                      dnsName:(NSString *)dnsName
                     hostname:(NSString *)hostname
                      authUrl:(nullable NSString *)authUrl
                     targetIp:(NSString *)targetIp
               targetBasePort:(NSInteger)targetBasePort
               connectionMode:(NSString *)connectionMode
                        relay:(NSString *)relay
                 errorMessage:(nullable NSString *)errorMessage
                        peers:(NSArray<TailscalePeer *> *)peers {
    if ((self = [super init])) {
        _phase = phase;
        _phaseString = [phaseString copy];
        _ip = [ip copy];
        _dnsName = [dnsName copy];
        _hostname = [hostname copy];
        _authUrl = [authUrl copy];
        _targetIp = [targetIp copy];
        _targetBasePort = targetBasePort;
        _connectionMode = [connectionMode copy] ?: @"";
        _relay = [relay copy] ?: @"";
        _errorMessage = [errorMessage copy];
        _peers = [peers copy];
    }
    return self;
}

+ (instancetype)stoppedState {
    return [[self alloc] initWithPhase:TailscalePhaseStopped
                           phaseString:@"stopped"
                                    ip:@""
                               dnsName:@""
                              hostname:@""
                               authUrl:nil
                              targetIp:@""
                        targetBasePort:47989
                        connectionMode:@""
                                 relay:@""
                          errorMessage:nil
                                 peers:@[]];
}

+ (instancetype)stateFromJSONString:(nullable NSString *)jsonString {
    if (jsonString.length == 0) {
        return [self stoppedState];
    }
    NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length == 0) {
        return [self stoppedState];
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        return [self stoppedState];
    }
    NSDictionary *dict = (NSDictionary *)parsed;
    NSString *phaseStr = TailscaleStringField(dict, @"phase");
    if (phaseStr.length == 0) {
        phaseStr = @"stopped";
    }
    TailscalePhase phase = TailscalePhaseFromString(phaseStr);
    NSString *ip = TailscaleStringField(dict, @"ip");
    NSString *dnsName = TailscaleStringField(dict, @"dnsName");
    NSString *hostname = TailscaleStringField(dict, @"hostname");
    NSString *rawAuthUrl = TailscaleStringField(dict, @"authUrl");
    NSString *validatedAuthUrl = TailscaleValidatedAuthURL(rawAuthUrl).absoluteString;
    NSString *targetIp = TailscaleStringField(dict, @"targetIp");
    NSInteger targetBasePort = TailscaleIntField(dict, @"targetBasePort", 47989);
    if (targetBasePort <= 0) {
        targetBasePort = 47989;
    }
    NSString *stateConnectionMode = TailscaleStringField(dict, @"connectionMode");
    NSString *stateRelay = TailscaleStringField(dict, @"relay");
    NSString *rawError = TailscaleStringField(dict, @"error");
    NSString *errorMessage = rawError.length > 0 ? rawError : nil;

    NSMutableArray<TailscalePeer *> *peers = [NSMutableArray array];
    id rawPeers = dict[@"peers"];
    if ([rawPeers isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)rawPeers) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *peerDict = (NSDictionary *)item;
            NSString *peerIP = TailscaleStringField(peerDict, @"ip");
            NSString *peerHost = TailscaleStringField(peerDict, @"hostname");
            if (peerIP.length == 0 && peerHost.length == 0) continue;
            BOOL isSideLantern = TailscaleBoolField(peerDict, @"isSideLantern");
            if (!isSideLantern && [peerHost.lowercaseString hasSuffix:@"-sl-server"]) {
                isSideLantern = YES;
            }
            NSString *peerConnectionMode = TailscaleStringField(peerDict, @"connectionMode");
            if (peerConnectionMode.length == 0) {
                peerConnectionMode = @"idle";
            }
            NSString *peerRelay = TailscaleStringField(peerDict, @"relay");
            id rawBasePort = peerDict[@"basePort"];
            NSInteger peerBasePort = 47989;
            BOOL hasDiscoveredBasePort = NO;
            if ([rawBasePort isKindOfClass:NSNumber.class]) {
                NSInteger candidatePort = [(NSNumber *)rawBasePort integerValue];
                if (candidatePort >= 1029 && candidatePort <= 65514) {
                    peerBasePort = candidatePort;
                    hasDiscoveredBasePort = YES;
                }
            }
            TailscalePeer *peer = [[TailscalePeer alloc] initWithPeerID:TailscaleStringField(peerDict, @"id")
                                                               hostname:peerHost
                                                                dnsName:TailscaleStringField(peerDict, @"dnsName")
                                                                     ip:peerIP
                                                                     os:TailscaleStringField(peerDict, @"os")
                                                                 online:TailscaleBoolField(peerDict, @"online")
                                                          isSideLantern:isSideLantern
                                                         connectionMode:peerConnectionMode
                                                                  relay:peerRelay
                                                               basePort:peerBasePort
                                                  hasDiscoveredBasePort:hasDiscoveredBasePort];
            [peers addObject:peer];
        }
    }

    [peers sortUsingComparator:^NSComparisonResult(TailscalePeer *a, TailscalePeer *b) {
        if (a.isSideLantern != b.isSideLantern) {
            return a.isSideLantern ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.online != b.online) {
            return a.online ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
    }];

    return [[self alloc] initWithPhase:phase
                           phaseString:phaseStr
                                    ip:ip
                               dnsName:dnsName
                              hostname:hostname
                               authUrl:validatedAuthUrl
                              targetIp:targetIp
                        targetBasePort:targetBasePort
                        connectionMode:stateConnectionMode
                                 relay:stateRelay
                          errorMessage:errorMessage
                                 peers:peers];
}

- (instancetype)stateWithPhase:(TailscalePhase)phase phaseString:(NSString *)phaseString {
    return [[TailscaleState alloc] initWithPhase:phase
                                     phaseString:phaseString
                                              ip:self.ip
                                         dnsName:self.dnsName
                                        hostname:self.hostname
                                         authUrl:self.authUrl
                                        targetIp:self.targetIp
                                  targetBasePort:self.targetBasePort
                                  connectionMode:self.connectionMode
                                           relay:self.relay
                                    errorMessage:self.errorMessage
                                           peers:self.peers];
}

@end
