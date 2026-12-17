#import <UIKit/UIKit.h>
#import "TailscaleState.h"
#import "SLEasyTierState.h"

NS_ASSUME_NONNULL_BEGIN

@interface TailscaleViewController : UITableViewController

@property (nonatomic, copy, nullable) void (^onSelectPeer)(TailscalePeer *peer, NSString *loopbackAddress);
@property (nonatomic, copy, nullable) void (^onSelectEasyTierPeer)(SLEasyTierPeer *peer, NSString *loopbackAddress);

@end

NS_ASSUME_NONNULL_END
