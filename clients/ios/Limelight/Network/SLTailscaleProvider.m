#import "SLTailscaleProvider.h"

NSString *const SLTailscaleProviderId = @"tailscale";

@implementation SLTailscaleProvider

+ (instancetype)sharedProvider {
    static SLTailscaleProvider *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SLTailscaleProvider alloc] initWithTailscaleManager:TailscaleManager.sharedManager];
    });
    return instance;
}

- (instancetype)initWithTailscaleManager:(TailscaleManager *)manager {
    if ((self = [super init])) {
        _manager = manager ?: TailscaleManager.sharedManager;
    }
    return self;
}

+ (SLMeshPeer *)meshPeerFromTailscalePeer:(TailscalePeer *)peer {
    return [[SLMeshPeer alloc] initWithProviderId:SLTailscaleProviderId
                                           peerID:peer.peerID
                                         hostname:peer.hostname
                                          dnsName:peer.dnsName
                                               ip:peer.ip
                                               os:peer.os
                                           online:peer.online
                                    isSideLantern:peer.isSideLantern
                                         basePort:peer.basePort
                            hasDiscoveredBasePort:peer.hasDiscoveredBasePort
                                   connectionMode:peer.connectionMode
                                            relay:peer.relay
                                            rttMs:0
                                         uniqueId:peer.uniqueId];
}

+ (SLMeshPhase)meshPhaseFromTailscalePhase:(TailscalePhase)phase {
    switch (phase) {
        case TailscalePhaseStopped:
            return SLMeshPhaseStopped;
        case TailscalePhaseStarting:
            return SLMeshPhaseStarting;
        case TailscalePhaseRecovering:
            return SLMeshPhaseRecovering;
        case TailscalePhaseNeedsLogin:
        case TailscalePhaseNeedsMachineAuth:
            return SLMeshPhaseNeedsAuth;
        case TailscalePhaseRunning:
            return SLMeshPhaseRunning;
        case TailscalePhaseError:
            return SLMeshPhaseError;
    }
}

#pragma mark - SLMeshProvider

- (NSString *)providerId {
    return SLTailscaleProviderId;
}

- (NSString *)displayName {
    return @"Tailscale";
}

- (SLMeshAuthType)authType {
    return SLMeshAuthTypeOAuth;
}

- (BOOL)supportsRelay {
    return YES;
}

- (BOOL)supportsPeerDiscovery {
    return YES;
}

- (NSInteger)mtuPacketCap {
    return SLMeshDefaultMtuPacketCap;
}

- (NSInteger)relayPreferenceRank {
    return 100;
}

- (BOOL)isAvailable {
    return _manager.isAvailable;
}

- (BOOL)enabled {
    return _manager.enabled;
}

- (SLMeshPhase)phase {
    return [SLTailscaleProvider meshPhaseFromTailscalePhase:_manager.state.phase];
}

- (NSString *)selfIP {
    return _manager.state.ip ?: @"";
}

- (NSArray<SLMeshPeer *> *)peers {
    NSArray<TailscalePeer *> *tsPeers = _manager.state.peers;
    NSMutableArray<SLMeshPeer *> *result = [NSMutableArray arrayWithCapacity:tsPeers.count];
    for (TailscalePeer *peer in tsPeers) {
        [result addObject:[SLTailscaleProvider meshPeerFromTailscalePeer:peer]];
    }
    return [result copy];
}

- (void)startIfEnabled {
    [_manager startIfEnabled];
}

- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion {
    [_manager setEnabled:enabled completion:completion];
}

- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    [_manager recoverIfNeededWithCompletion:completion];
}

- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    [_manager refreshPeersWithCompletion:completion];
}

- (void)warmupPeers:(NSArray<NSString *> *)ips {
    [_manager warmupPeers:ips];
}

- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs {
    return [_manager waitForDirect:targetIP timeoutMs:timeoutMs];
}

- (NSString *)connectionModeForTargetIP:(nullable NSString *)targetIP {
    return [_manager connectionModeForIP:targetIP] ?: @"idle";
}

- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString {
    if (addressPortString.length == 0) {
        return NO;
    }
    return SLIsCGNATAddressString(addressPortString) || SLIsTailscaleULAAddressString(addressPortString);
}

- (BOOL)probeHostIP:(NSString *)targetIP basePort:(NSInteger)basePort timeoutMs:(NSInteger)timeoutMs error:(NSError * _Nullable * _Nullable)error {
    return [_manager probeHostIP:targetIP basePort:basePort timeoutMs:timeoutMs error:error];
}

- (void)selectTargetIP:(NSString *)targetIP
              basePort:(NSInteger)basePort
            completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    TailscalePeer *syntheticPeer = [[TailscalePeer alloc] initWithPeerID:@""
                                                                hostname:targetIP
                                                                 dnsName:@""
                                                                      ip:targetIP
                                                                      os:@""
                                                                  online:YES
                                                           isSideLantern:YES
                                                          connectionMode:@""
                                                                   relay:@""
                                                                basePort:basePort
                                                   hasDiscoveredBasePort:YES];
    [_manager selectPeer:syntheticPeer completion:completion];
}

- (void)clearTarget {
    [_manager clearTarget];
}

- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion {
    [_manager clearTargetWithCompletion:completion];
}

- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString {
    return [_manager isProxiedLoopbackAddress:addressPortString];
}

- (BOOL)mayHoldLoopbackPorts {
    return _manager.activeTargetIP.length > 0 ||
           _manager.state.targetIp.length > 0 ||
           _manager.isRecovering;
}

@end
