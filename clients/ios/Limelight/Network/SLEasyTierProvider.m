#import "SLEasyTierProvider.h"

@implementation SLEasyTierProvider

+ (instancetype)sharedProvider {
    static SLEasyTierProvider *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SLEasyTierProvider alloc] initWithEasyTierManager:SLEasyTierManager.sharedManager];
    });
    return instance;
}

- (instancetype)initWithEasyTierManager:(SLEasyTierManager *)manager {
    if ((self = [super init])) {
        _manager = manager ?: SLEasyTierManager.sharedManager;
    }
    return self;
}

+ (SLMeshPeer *)meshPeerFromEasyTierPeer:(SLEasyTierPeer *)peer {
    return [[SLMeshPeer alloc] initWithProviderId:SLEasyTierProviderId
                                           peerID:peer.peerID
                                         hostname:peer.hostname
                                          dnsName:@""
                                               ip:peer.ip
                                               os:peer.os
                                           online:peer.online
                                    isSideLantern:peer.isSideLantern
                                         basePort:peer.basePort
                            hasDiscoveredBasePort:peer.hasDiscoveredBasePort
                                   connectionMode:peer.connectionMode
                                            relay:peer.relay
                                            rttMs:peer.rttMs
                                         uniqueId:peer.uniqueId];
}

+ (SLMeshPhase)meshPhaseFromEasyTierState:(SLEasyTierState *)state {
    if (state == nil) {
        return SLMeshPhaseStopped;
    }
    switch (state.phase) {
        case SLEasyTierPhaseStopped:
            return SLMeshPhaseStopped;
        case SLEasyTierPhaseStarting:
            return SLMeshPhaseStarting;
        case SLEasyTierPhaseReconnecting:
            return SLMeshPhaseRecovering;
        case SLEasyTierPhaseRunning:
            // Strict signaling gate: never report Running without real signalingConnected + IP.
            return state.isConnected ? SLMeshPhaseRunning : SLMeshPhaseStarting;
        case SLEasyTierPhaseError:
            return SLMeshPhaseError;
    }
}

#pragma mark - SLMeshProvider

- (NSString *)providerId {
    return SLEasyTierProviderId;
}

- (NSString *)displayName {
    return @"EasyTier";
}

- (SLMeshAuthType)authType {
    return SLMeshAuthTypeSharedSecret;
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
    return 50;
}

- (BOOL)isAvailable {
    return _manager.isAvailable;
}

- (BOOL)enabled {
    return _manager.enabled;
}

- (SLMeshPhase)phase {
    return [SLEasyTierProvider meshPhaseFromEasyTierState:_manager.state];
}

- (NSString *)selfIP {
    return _manager.state.ip ?: @"";
}

- (NSArray<SLMeshPeer *> *)peers {
    NSArray<SLEasyTierPeer *> *etPeers = _manager.state.peers;
    NSMutableArray<SLMeshPeer *> *result = [NSMutableArray arrayWithCapacity:etPeers.count];
    for (SLEasyTierPeer *peer in etPeers) {
        [result addObject:[SLEasyTierProvider meshPeerFromEasyTierPeer:peer]];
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
    return [_manager isOverlayAddress:addressPortString];
}

- (BOOL)probeHostIP:(NSString *)targetIP
           basePort:(NSInteger)basePort
          timeoutMs:(NSInteger)timeoutMs
              error:(NSError * _Nullable * _Nullable)error {
    return [_manager probeHostIP:targetIP basePort:basePort timeoutMs:timeoutMs error:error];
}

- (void)selectTargetIP:(NSString *)targetIP
              basePort:(NSInteger)basePort
            completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    [_manager selectTargetIP:targetIP basePort:basePort targetName:targetIP completion:completion];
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
           _manager.state.targetIP.length > 0 ||
           _manager.isRecovering;
}

@end
