#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const SLEasyTierErrorDomain;
FOUNDATION_EXPORT NSString *const SLEasyTierInviteTokenPrefix;
FOUNDATION_EXPORT NSString *const SLEasyTierDefaultCIDR;
FOUNDATION_EXPORT NSInteger const SLEasyTierDefaultBasePort;

typedef NS_ENUM(NSInteger, SLEasyTierPhase) {
    SLEasyTierPhaseStopped = 0,
    SLEasyTierPhaseStarting,
    SLEasyTierPhaseReconnecting,
    SLEasyTierPhaseRunning,
    SLEasyTierPhaseError,
};

@interface SLEasyTierInvitePayload : NSObject

@property (nonatomic, copy, readonly) NSString *networkName;
@property (nonatomic, copy, readonly) NSString *networkSecret;
@property (nonatomic, copy, readonly) NSArray<NSString *> *peers;

- (instancetype)initWithNetworkName:(NSString *)networkName
                      networkSecret:(NSString *)networkSecret
                              peers:(NSArray<NSString *> *)peers NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

@interface SLEasyTierPeer : NSObject

@property (nonatomic, copy, readonly) NSString *peerID;
@property (nonatomic, copy, readonly) NSString *hostname;
@property (nonatomic, copy, readonly) NSString *ip;
@property (nonatomic, copy, readonly) NSString *os;
@property (nonatomic, readonly) BOOL online;
@property (nonatomic, readonly) BOOL isSideLantern;
@property (nonatomic, readonly) NSInteger basePort;
@property (nonatomic, readonly) BOOL hasDiscoveredBasePort;
@property (nonatomic, copy, readonly) NSString *uniqueId;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly) NSString *directIpFamily;
@property (nonatomic, copy, readonly) NSString *relay;
@property (nonatomic, readonly) NSInteger rttMs;

- (instancetype)initWithPeerID:(NSString *)peerID
                      hostname:(NSString *)hostname
                            ip:(NSString *)ip
                            os:(NSString *)os
                        online:(BOOL)online
                 isSideLantern:(BOOL)isSideLantern
                      basePort:(NSInteger)basePort
         hasDiscoveredBasePort:(BOOL)hasDiscoveredBasePort
                      uniqueId:(nullable NSString *)uniqueId
                connectionMode:(nullable NSString *)connectionMode
                directIpFamily:(nullable NSString *)directIpFamily
                         relay:(nullable NSString *)relay
                         rttMs:(NSInteger)rttMs NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (NSInteger)resolvedBasePortWithFallback:(NSInteger)fallbackPort;
- (NSString *)displayName;

@end

@interface SLEasyTierState : NSObject

@property (nonatomic, readonly) SLEasyTierPhase phase;
@property (nonatomic, copy, readonly) NSString *phaseString;
@property (nonatomic, readonly) BOOL signalingConnected;
@property (nonatomic, copy, readonly) NSString *ip;
@property (nonatomic, copy, readonly) NSString *cidr;
@property (nonatomic, copy, readonly) NSString *hostname;
@property (nonatomic, copy, readonly) NSString *connectionMode;
@property (nonatomic, copy, readonly) NSString *directIpFamily;
@property (nonatomic, copy, readonly) NSString *relay;
@property (nonatomic, copy, readonly) NSString *targetIP;
@property (nonatomic, readonly) NSInteger targetBasePort;
@property (nonatomic, copy, readonly, nullable) NSString *error;
@property (nonatomic, copy, readonly) NSArray<SLEasyTierPeer *> *peers;

/// Strict real signaling gate: YES only when phase == Running AND signalingConnected == YES AND ip is non-empty.
@property (nonatomic, readonly) BOOL isConnected;

- (instancetype)initWithPhase:(SLEasyTierPhase)phase
                  phaseString:(NSString *)phaseString
           signalingConnected:(BOOL)signalingConnected
                           ip:(NSString *)ip
                         cidr:(NSString *)cidr
                     hostname:(NSString *)hostname
               connectionMode:(NSString *)connectionMode
               directIpFamily:(NSString *)directIpFamily
                        relay:(NSString *)relay
                     targetIP:(NSString *)targetIP
               targetBasePort:(NSInteger)targetBasePort
                        error:(nullable NSString *)error
                        peers:(NSArray<SLEasyTierPeer *> *)peers NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

+ (instancetype)stoppedState;
+ (instancetype)errorStateWithMessage:(NSString *)message;
+ (instancetype)stateFromJSONString:(nullable NSString *)jsonString;
- (instancetype)stateWithPhase:(SLEasyTierPhase)phase
                   phaseString:(NSString *)phaseString
                         error:(nullable NSString *)error;

@end

NSString *SLEasyTierFormatHostname(NSString * _Nullable deviceName);
NSString * _Nullable SLEasyTierValidatePeerURL(NSString * _Nullable rawURL,
                                               NSError * _Nullable * _Nullable error);
NSArray<NSString *> * _Nullable SLEasyTierNormalizeCustomPeers(NSArray<NSString *> * _Nullable rawPeers,
                                                               NSError * _Nullable * _Nullable error);
NSArray<NSString *> * _Nullable SLEasyTierParsePeersText(NSString * _Nullable text,
                                                         NSError * _Nullable * _Nullable error);
NSString * _Nullable SLEasyTierEncodeInviteToken(SLEasyTierInvitePayload *payload,
                                                 NSError * _Nullable * _Nullable error);
SLEasyTierInvitePayload * _Nullable SLEasyTierDecodeInviteToken(NSString * _Nullable rawToken,
                                                                NSError * _Nullable * _Nullable error);
BOOL SLEasyTierAddressMatchesCIDR(NSString * _Nullable addressPortString,
                                  NSString * _Nullable cidrString);

NS_ASSUME_NONNULL_END
