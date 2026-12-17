#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"
#import "SLEasyTierManager.h"

NS_ASSUME_NONNULL_BEGIN

@interface SLEasyTierProvider : NSObject <SLMeshProvider>

@property (nonatomic, strong, readonly) SLEasyTierManager *manager;

+ (instancetype)sharedProvider;
- (instancetype)initWithEasyTierManager:(SLEasyTierManager *)manager NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

+ (SLMeshPeer *)meshPeerFromEasyTierPeer:(SLEasyTierPeer *)peer;
+ (SLMeshPhase)meshPhaseFromEasyTierState:(SLEasyTierState *)state;

@end

NS_ASSUME_NONNULL_END
