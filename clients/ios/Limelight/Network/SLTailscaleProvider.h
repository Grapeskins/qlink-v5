#import <Foundation/Foundation.h>
#import "SLMeshProvider.h"
#import "TailscaleManager.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const SLTailscaleProviderId;

@interface SLTailscaleProvider : NSObject <SLMeshProvider>

@property (nonatomic, strong, readonly) TailscaleManager *manager;

+ (instancetype)sharedProvider;
- (instancetype)initWithTailscaleManager:(TailscaleManager *)manager;

+ (SLMeshPeer *)meshPeerFromTailscalePeer:(TailscalePeer *)peer;
+ (SLMeshPhase)meshPhaseFromTailscalePhase:(TailscalePhase)phase;

@end

NS_ASSUME_NONNULL_END
