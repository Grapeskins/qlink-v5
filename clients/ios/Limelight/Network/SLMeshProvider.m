#import "SLMeshProvider.h"

NSInteger const SLMeshDefaultBasePort = 47989;
NSInteger const SLMeshDefaultMtuPacketCap = 1024;

static BOOL SLMeshIsValidBasePort(NSInteger port) {
    return port >= 1029 && port <= 65514;
}

@implementation SLMeshPeer

- (instancetype)initWithProviderId:(NSString *)providerId
                            peerID:(NSString *)peerID
                          hostname:(NSString *)hostname
                           dnsName:(NSString *)dnsName
                                ip:(NSString *)ip
                                os:(NSString *)os
                            online:(BOOL)online
                     isSideLantern:(BOOL)isSideLantern
                          basePort:(NSInteger)basePort
             hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                    connectionMode:(NSString *)connectionMode
                             relay:(NSString *)relay
                             rttMs:(NSInteger)rttMs {
    if ((self = [super init])) {
        _providerId = [providerId copy] ?: @"";
        _peerID = [peerID copy] ?: @"";
        _hostname = [hostname copy] ?: @"";
        _dnsName = [dnsName copy] ?: @"";
        _ip = [ip copy] ?: @"";
        _os = [os copy] ?: @"";
        _online = online;
        _isSideLantern = isSideLantern;
        _hasDiscoveredBasePort = hasDiscoveredBasePort && SLMeshIsValidBasePort(basePort);
        _basePort = SLMeshIsValidBasePort(basePort) ? basePort : SLMeshDefaultBasePort;
        _connectionMode = [connectionMode copy] ?: @"";
        _relay = [relay copy] ?: @"";
        _rttMs = rttMs;
    }
    return self;
}

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort {
    if (_hasDiscoveredBasePort) {
        return _basePort;
    }
    if (SLMeshIsValidBasePort(fallbackPort)) {
        return fallbackPort;
    }
    return SLMeshDefaultBasePort;
}

@end

@implementation SLMeshHostBinding

- (instancetype)initWithProviderId:(NSString *)providerId
                            peerIP:(NSString *)peerIP
                            peerID:(nullable NSString *)peerID
                          hostname:(nullable NSString *)hostname
                          basePort:(NSInteger)basePort {
    if ((self = [super init])) {
        _providerId = [providerId copy] ?: @"";
        _peerIP = [peerIP copy] ?: @"";
        _peerID = [peerID copy] ?: @"";
        _hostname = [hostname copy] ?: @"";
        _basePort = SLMeshIsValidBasePort(basePort) ? basePort : SLMeshDefaultBasePort;
    }
    return self;
}

- (NSDictionary<NSString *, id> *)toDictionary {
    return @{
        @"providerId": _providerId,
        @"ip": _peerIP,
        @"peerId": _peerID,
        @"hostname": _hostname,
        @"basePort": @(_basePort),
    };
}

+ (nullable instancetype)fromDictionary:(NSDictionary<NSString *, id> *)dict providerId:(NSString *)providerId {
    if (![dict isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    id rawIp = dict[@"ip"];
    if (![rawIp isKindOfClass:NSString.class] || [(NSString *)rawIp length] == 0) {
        return nil;
    }
    id rawPeerId = dict[@"peerId"];
    id rawHostname = dict[@"hostname"];
    id rawPort = dict[@"basePort"];
    NSInteger port = [rawPort isKindOfClass:NSNumber.class] ? [(NSNumber *)rawPort integerValue] : SLMeshDefaultBasePort;
    return [[SLMeshHostBinding alloc] initWithProviderId:providerId
                                                  peerIP:(NSString *)rawIp
                                                  peerID:[rawPeerId isKindOfClass:NSString.class] ? (NSString *)rawPeerId : @""
                                                hostname:[rawHostname isKindOfClass:NSString.class] ? (NSString *)rawHostname : @""
                                                basePort:port];
}

@end

@implementation SLMeshRouteCandidate

- (instancetype)initWithProviderId:(NSString *)providerId
                              peer:(nullable SLMeshPeer *)peer
                            online:(BOOL)online
                    connectionMode:(nullable NSString *)connectionMode
                             relay:(nullable NSString *)relay
                             rttMs:(NSInteger)rttMs
               relayPreferenceRank:(NSInteger)relayPreferenceRank {
    if ((self = [super init])) {
        _providerId = [providerId copy] ?: @"";
        _peer = peer;
        _online = online;
        _connectionMode = [[connectionMode lowercaseString] copy] ?: @"";
        _relay = [relay copy] ?: @"";
        _rttMs = rttMs;
        _relayPreferenceRank = relayPreferenceRank;
    }
    return self;
}

@end

@implementation SLMeshRouteDecision

- (instancetype)initWithRoute:(SLHostRoute)route
                   providerId:(nullable NSString *)providerId
               connectionMode:(nullable NSString *)connectionMode
                        relay:(nullable NSString *)relay
                         peer:(nullable SLMeshPeer *)peer {
    if ((self = [super init])) {
        _route = route;
        _providerId = providerId.length > 0 ? [providerId copy] : nil;
        _connectionMode = [connectionMode copy] ?: @"";
        _relay = relay.length > 0 ? [relay copy] : nil;
        _peer = peer;
    }
    return self;
}

@end
