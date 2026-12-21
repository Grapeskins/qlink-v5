//
//  Connection.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#import "StreamConfiguration.h"

#define CONN_TEST_SERVER "ios.conntest.moonlight-stream.org"

typedef struct {
    CFTimeInterval startTime;
    CFTimeInterval endTime;
    int totalFrames;
    int receivedFrames;
    int networkDroppedFrames;
    int totalHostProcessingLatency;
    int framesWithHostProcessingLatency;
    int maxHostProcessingLatency;
    int minHostProcessingLatency;
    uint64_t receivedBytes;
} video_stats_t;

@interface Connection : NSOperation <NSStreamDelegate>

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks;
-(void) terminate;
-(void) terminateWithCompletion:(dispatch_block_t)completion;
-(void) pauseAudioForBackground;
-(void) resumeAudioFromBackground;
#if !TARGET_OS_TV
+(void) prepareAudioForSessionChange;
+(void) resumeAudioAfterSessionChange;
+(void) ensureAudioPlaybackResumedAfterSessionChange;
#endif
-(void) main;
-(BOOL) getVideoStats:(video_stats_t*)stats;
-(NSString*) getActiveCodecName;
- (void)updateVideoFrameRate:(int)frameRate;

+ (void)resetVideoStats;
+ (void)recordVideoDecodeUnitWithFrameNumber:(int)frameNumber
                                  fullLength:(int)fullLength
                       hostProcessingLatency:(uint16_t)hostProcessingLatency
                                      atTime:(CFTimeInterval)timestamp;
+ (BOOL)getVideoStats:(video_stats_t*)stats atTime:(CFTimeInterval)timestamp;
+ (double)bitrateMbpsForVideoStats:(const video_stats_t*)stats;

@end
