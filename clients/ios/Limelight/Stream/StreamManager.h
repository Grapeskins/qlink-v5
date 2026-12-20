//
//  StreamManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"
#import "Connection.h"

@interface StreamManager : NSOperation

- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callback;

- (void) stopStream;
- (void) stopStreamWithCompletion:(dispatch_block_t)completion;
- (void) pauseMediaForBackground;
- (void) resumeMediaFromBackground;
- (StreamConfiguration*) copyConfigSnapshot;

- (NSString*) getStatsOverlayText;
+ (NSString*) formatStatsOverlayTextWithStats:(const video_stats_t*)stats
                                        width:(int)width
                                       height:(int)height
                                    codecName:(NSString*)codecName
                                       hasRtt:(BOOL)hasRtt
                                        rttMs:(uint32_t)rttMs
                                   varianceMs:(uint32_t)varianceMs;
- (void)updateVideoWidth:(int)width height:(int)height;
- (void)updateVideoFrameRate:(int)frameRate bitrate:(int)bitrate;

@end
