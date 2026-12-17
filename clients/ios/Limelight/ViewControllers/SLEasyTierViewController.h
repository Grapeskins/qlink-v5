#import <UIKit/UIKit.h>
#import "SLEasyTierState.h"

NS_ASSUME_NONNULL_BEGIN

@interface SLEasyTierViewController : UITableViewController

@property (nonatomic, copy, nullable) void (^onSelectPeer)(SLEasyTierPeer *peer, NSString *loopbackAddress);

@end

NS_ASSUME_NONNULL_END
