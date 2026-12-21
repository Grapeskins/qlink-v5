#import "HttpResponse.h"
#import "StreamTargetPreferences.h"

NSString *StreamModeIdentifierForTarget(StreamTarget target);
NSString *StreamModeFailureMessage(NSString *reason);

@interface StreamModesResponse : HttpResponse <NSXMLParserDelegate>

@property (nonatomic, readonly) BOOL supportsDisplayModes;
@property (nonatomic, readonly) BOOL supportsManualVideo;
@property (nonatomic, readonly) BOOL supportsClipboard;
@property (nonatomic, readonly) BOOL clipboardEnabled;
@property (nonatomic, readonly) BOOL supportsMicForwarding;
@property (nonatomic, readonly) NSInteger micVersion;
@property (nonatomic, readonly) BOOL micEnabled;
@property (nonatomic, readonly) BOOL micDriverReady;
@property (nonatomic, readonly) BOOL micAutoTrigger;
@property (nonatomic, readonly) BOOL isLegacyHost;

- (BOOL)isModeAvailable:(NSString *)mode;
- (NSString *)reasonForMode:(NSString *)mode;
- (BOOL)isModeVirtual:(NSString *)mode;
- (NSInteger)widthForMode:(NSString *)mode;
- (NSInteger)heightForMode:(NSString *)mode;

@end
