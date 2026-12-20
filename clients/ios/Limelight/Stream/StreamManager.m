//
//  StreamManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamManager.h"
#import "StreamModesResponse.h"
#import "CryptoManager.h"
#import "HttpManager.h"
#import "Utils.h"

#import "StreamView.h"
#import "ServerInfoResponse.h"
#import "HttpResponse.h"
#import "HttpRequest.h"
#import "IdManager.h"
#if !TARGET_OS_TV
#import "SLNetworkRouter.h"
#endif

#include <math.h>
#include <stdatomic.h>
#include <Limelight.h>

@implementation StreamManager {
    StreamConfiguration* _config;

    UIView* _renderView;
    id<ConnectionCallbacks> _callbacks;
    VideoDecoderRenderer* _renderer;
    Connection* _connection;
    HttpManager* _activeHttpManager;
    BOOL _mainRunning;
    NSMutableArray<dispatch_block_t>* _pendingStopCompletions;
    BOOL _mediaPausedForBackground;
    _Atomic BOOL _stopped;
}

- (void)notifyLaunchFailed:(NSString *)message {
    if (self.cancelled || atomic_load(&_stopped)) {
        return;
    }
    [_callbacks launchFailed:message];
}

- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callbacks {
    self = [super init];
    _config = [config copy];
    _renderView = view;
    _callbacks = callbacks;
    _pendingStopCompletions = [NSMutableArray array];
    atomic_init(&_stopped, NO);
    _config.riKey = [Utils randomBytes:16];
    _config.riKeyId = arc4random();
    return self;
}

- (StreamConfiguration*)copyConfigSnapshot {
    @synchronized(self) {
        return [_config copy];
    }
}

- (void)main {
    @synchronized(self) {
        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }
        _mainRunning = YES;
    }

    @try {
        [CryptoManager generateKeyPairUsingSSL];
        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }

#if !TARGET_OS_TV
        SLNetworkRouter *networkRouter = SLNetworkRouter.sharedRouter;
        NSString *remoteTargetIP = _config.remoteTargetIP;
        NSString *streamHostUUID = _config.settingsHost.uuid;
        if (remoteTargetIP.length == 0) {
            remoteTargetIP = [networkRouter targetIPForStreamAddress:_config.host hostUUID:streamHostUUID];
            @synchronized(self) {
                _config.remoteTargetIP = remoteTargetIP;
            }
        }
        if (_config.remoteRoute && remoteTargetIP.length > 0 &&
            [networkRouter isOverlayTargetReadyForHostUUID:streamHostUUID targetIP:remoteTargetIP] &&
            ![[networkRouter connectionModeForHostUUID:streamHostUUID targetIP:remoteTargetIP] isEqualToString:@"direct"]) {
            [networkRouter warmupPeers:@[remoteTargetIP] forHostUUID:streamHostUUID];
        }
#endif

        HttpManager* hMan = [[HttpManager alloc] initWithAddress:_config.host httpsPort:_config.httpsPort
                                                         serverCert:_config.serverCert];
        hMan.remoteRoute = _config.remoteRoute;
        @synchronized(self) {
            if (self.cancelled || atomic_load(&_stopped)) {
                return;
            }
            _activeHttpManager = hMan;
        }

        ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[hMan newServerInfoRequest:false]
                                           fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }
        NSString* pairStatus = [serverInfoResp getStringTag:@"PairStatus"];
        NSString* appversion = [serverInfoResp getStringTag:@"appversion"];
        NSString* gfeVersion = [serverInfoResp getStringTag:@"GfeVersion"];
        NSString* serverState = [serverInfoResp getStringTag:@"state"];
        if (![serverInfoResp isStatusOk]) {
            [self notifyLaunchFailed:serverInfoResp.statusMessage];
            return;
        }
        else if (pairStatus == NULL || appversion == NULL || serverState == NULL) {
            [self notifyLaunchFailed:@"Failed to connect to PC"];
            return;
        }

        if (![pairStatus isEqualToString:@"1"]) {
            // Not paired
            [self notifyLaunchFailed:@"Device not paired to PC"];
            return;
        }

        // Only perform this check on GFE (as indicated by MJOLNIR in state value)
        if ((_config.width > 4096 || _config.height > 4096) && [serverState containsString:@"MJOLNIR"]) {
            // Pascal added support for 8K HEVC encoding support. Maxwell 2 could encode HEVC but only up to 4K.
            // We can't directly identify Pascal, but we can look for HEVC Main10 which was added in the same generation.
            NSString* codecSupport = [serverInfoResp getStringTag:@"ServerCodecModeSupport"];
            if (codecSupport == nil || !([codecSupport intValue] & 0x200)) {
                [self notifyLaunchFailed:@"Your host PC's GPU doesn't support streaming video resolutions over 4K."];
                return;
            }
        }

        // Populate the config's version fields from serverinfo
        @synchronized(self) {
            _config.appVersion = appversion;
            _config.gfeVersion = gfeVersion;
        }

        if (_config.sideLanternMode != nil) {
            StreamModesResponse *modes = [[StreamModesResponse alloc] init];
            [hMan executeRequestSynchronously:[HttpRequest requestForResponse:modes withUrlRequest:[hMan newStreamModesRequest]]];
            if (self.cancelled || atomic_load(&_stopped)) {
                return;
            }
            if (!modes.supportsDisplayModes) {
                if (modes.isLegacyHost && [_config.sideLanternMode isEqualToString:@"primary"]) {
                    // Preserve normal GameStream on hosts without explicit display selection.
                    @synchronized(self) {
                        _config.sideLanternMode = nil;
                    }
                }
                else {
                    [self notifyLaunchFailed:NSLocalizedStringFromTable(modes.isLegacyHost ? @"target.legacy" : @"target.error.discovery", @"StreamTarget", nil)];
                    return;
                }
            }
            else if (![modes isModeAvailable:_config.sideLanternMode]) {
                [self notifyLaunchFailed:StreamModeFailureMessage([modes reasonForMode:_config.sideLanternMode])];
                return;
            }
            @synchronized(self) {
                _config.manualVideoEnabled = _config.sideLanternMode != nil && modes.supportsManualVideo;
            }
        }

        // resumeApp and launchApp handle calling launchFailed
        NSString* sessionUrl;
        if ([serverState hasSuffix:@"_SERVER_BUSY"]) {
            // App already running, resume it
            if (![self resumeApp:hMan receiveSessionUrl:&sessionUrl]) {
                return;
            }
        } else {
            // Start app
            if (![self launchApp:hMan receiveSessionUrl:&sessionUrl]) {
                return;
            }
        }
        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }

        // Populate RTSP session URL from launch/resume response
        @synchronized(self) {
            _config.rtspSessionUrl = sessionUrl;
        }

#if !TARGET_OS_TV
        if (!self.cancelled && !atomic_load(&_stopped) && _config.remoteRoute && remoteTargetIP.length > 0 &&
            [networkRouter isOverlayTargetReadyForHostUUID:streamHostUUID targetIP:remoteTargetIP]) {
            NSString *currentMode = [networkRouter connectionModeForHostUUID:streamHostUUID targetIP:remoteTargetIP];
            if (![currentMode isEqualToString:@"direct"]) {
                currentMode = [networkRouter waitForDirectForHostUUID:streamHostUUID
                                                             targetIP:remoteTargetIP
                                                            timeoutMs:SLPreLaunchDirectWaitTimeoutMs];
            }
            if (self.cancelled || atomic_load(&_stopped)) {
                return;
            }
            SLRelayBitratePlan plan = SLResolveRelayBitratePlan(_config.bitRate, currentMode);
            if (plan.relayBitrateCapped) {
                int originalBitrate = (int)plan.savedTargetRemoteBitrateKbps;
                int cappedBitrate = (int)plan.effectiveBitrateKbps;
                @synchronized(self) {
                    _config.relayBitrateCapped = YES;
                    _config.savedTargetRemoteBitrateKbps = originalBitrate;
                    _config.bitRate = cappedBitrate;
                }
                Log(LOG_I, @"Overlay peer %@ still on relay after pre-launch wait; capping session bitrate %d -> %d kbps",
                    remoteTargetIP, originalBitrate, cappedBitrate);
                __weak id<ConnectionCallbacks> weakCallbacks = _callbacks;
                if ([weakCallbacks respondsToSelector:@selector(relayBitrateCappedFromBitrate:toBitrate:)]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        id<ConnectionCallbacks> strongCallbacks = weakCallbacks;
                        if (self.cancelled || atomic_load(&self->_stopped) || strongCallbacks == nil) {
                            return;
                        }
                        [strongCallbacks relayBitrateCappedFromBitrate:originalBitrate toBitrate:cappedBitrate];
                    });
                }
            }
        }
#endif

        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }

        StreamConfiguration *launchConfig = [self copyConfigSnapshot];
        // Initializing the renderer must be done on the main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.cancelled || atomic_load(&self->_stopped)) {
                return;
            }
            VideoDecoderRenderer* renderer = [[VideoDecoderRenderer alloc] initWithView:self->_renderView callbacks:self->_callbacks streamAspectRatio:(float)launchConfig.width / (float)launchConfig.height useFramePacing:launchConfig.useFramePacing];
            Connection* connection = [[Connection alloc] initWithConfig:launchConfig renderer:renderer connectionCallbacks:self->_callbacks];
            BOOL pausedForBackground = NO;
            @synchronized(self) {
                if (self.cancelled || atomic_load(&self->_stopped)) {
                    [renderer stop];
                    return;
                }
                self->_renderer = renderer;
                self->_connection = connection;
                pausedForBackground = self->_mediaPausedForBackground;
            }
            if (pausedForBackground) {
                [renderer pauseForBackground];
                [connection pauseAudioForBackground];
            }
            NSOperationQueue* opQueue = [[NSOperationQueue alloc] init];
            [opQueue addOperation:connection];
        });
    } @finally {
        NSArray<dispatch_block_t> *pendingCompletions = nil;
        Connection *connection = nil;
        @synchronized(self) {
            _activeHttpManager = nil;
            _mainRunning = NO;
            connection = _connection;
            if (connection == nil && _pendingStopCompletions.count > 0) {
                pendingCompletions = [_pendingStopCompletions copy];
                [_pendingStopCompletions removeAllObjects];
            }
        }
        if (pendingCompletions.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                for (dispatch_block_t block in pendingCompletions) {
                    block();
                }
            });
        } else if (connection != nil && atomic_load(&_stopped)) {
            NSArray<dispatch_block_t> *more = nil;
            @synchronized(self) {
                if (_pendingStopCompletions.count > 0) {
                    more = [_pendingStopCompletions copy];
                    [_pendingStopCompletions removeAllObjects];
                }
            }
            if (more.count > 0) {
                [connection terminateWithCompletion:^{
                    for (dispatch_block_t block in more) {
                        block();
                    }
                }];
            }
        }
    }
}

- (void) stopStream
{
    [self stopStreamWithCompletion:nil];
}

- (void) stopStreamWithCompletion:(dispatch_block_t)completion
{
    Connection *connection = nil;
    HttpManager *httpManager = nil;
    BOOL shouldCompleteImmediately = NO;
    @synchronized(self) {
        atomic_store(&_stopped, YES);
        connection = _connection;
        httpManager = _activeHttpManager;
        if (connection == nil) {
            if (_mainRunning) {
                if (completion != nil) {
                    [_pendingStopCompletions addObject:[completion copy]];
                }
            } else {
                shouldCompleteImmediately = YES;
            }
        }
    }
    [self cancel];
    [httpManager cancelActiveRequests];
    if (connection != nil) {
        [connection terminateWithCompletion:completion];
    } else if (shouldCompleteImmediately && completion != nil) {
        dispatch_async(dispatch_get_main_queue(), completion);
    }
}

- (void) pauseMediaForBackground
{
    VideoDecoderRenderer *renderer = nil;
    Connection *connection = nil;
    @synchronized(self) {
        _mediaPausedForBackground = YES;
        renderer = _renderer;
        connection = _connection;
    }
    [renderer pauseForBackground];
    [connection pauseAudioForBackground];
}

- (void) resumeMediaFromBackground
{
    VideoDecoderRenderer *renderer = nil;
    Connection *connection = nil;
    @synchronized(self) {
        _mediaPausedForBackground = NO;
        renderer = _renderer;
        connection = _connection;
    }
    [renderer resumeFromBackground];
    [connection resumeAudioFromBackground];
}

- (void)updateVideoWidth:(int)width height:(int)height {
    if (width <= 0 || height <= 0) {
        return;
    }
    @synchronized(self) {
        _config.width = width;
        _config.height = height;
    }
}

- (void)updateVideoFrameRate:(int)frameRate bitrate:(int)bitrate {
    Connection *connection = nil;
    @synchronized(self) {
        _config.frameRate = frameRate;
        _config.bitRate = bitrate;
        connection = _connection;
    }
    [connection updateVideoFrameRate:frameRate];
}

- (BOOL) launchApp:(HttpManager*)hMan receiveSessionUrl:(NSString**)sessionUrl {
    HttpResponse* launchResp = [[HttpResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:launchResp withUrlRequest:[hMan newLaunchOrResumeRequest:@"launch" config:_config]]];
    if (self.cancelled || atomic_load(&_stopped)) {
        return FALSE;
    }
    NSString *gameSession = [launchResp getStringTag:@"gamesession"];
    if (![launchResp isStatusOk]) {
        NSString *reason = [launchResp getStringTag:@"sidelantern_reason"];
        [self notifyLaunchFailed:reason.length > 0 ? StreamModeFailureMessage(reason) : launchResp.statusMessage];
        Log(LOG_E, @"Failed Launch Response: %@", launchResp.statusMessage);
        return FALSE;
    } else if (gameSession == NULL || [gameSession isEqualToString:@"0"]) {
        [self notifyLaunchFailed:@"Failed to launch app"];
        Log(LOG_E, @"Failed to parse game session");
        return FALSE;
    }

    *sessionUrl = [launchResp getStringTag:@"sessionUrl0"];
    return TRUE;
}

- (BOOL) resumeApp:(HttpManager*)hMan receiveSessionUrl:(NSString**)sessionUrl {
    HttpResponse* resumeResp = [[HttpResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:resumeResp withUrlRequest:[hMan newLaunchOrResumeRequest:@"resume" config:_config]]];
    if (self.cancelled || atomic_load(&_stopped)) {
        return FALSE;
    }
    NSString* resume = [resumeResp getStringTag:@"resume"];
    if (![resumeResp isStatusOk]) {
        NSString *reason = [resumeResp getStringTag:@"sidelantern_reason"];
        if (reason.length == 0 && (resumeResp.statusCode == 503 || resumeResp.statusCode == 400)) {
            Log(LOG_I, @"Resume returned status %ld (%@); falling back to /launch",
                (long)resumeResp.statusCode, resumeResp.statusMessage);
            return [self launchApp:hMan receiveSessionUrl:sessionUrl];
        }
        [self notifyLaunchFailed:reason.length > 0 ? StreamModeFailureMessage(reason) : resumeResp.statusMessage];
        Log(LOG_E, @"Failed Resume Response: %@", resumeResp.statusMessage);
        return FALSE;
    } else if (resume == NULL || [resume isEqualToString:@"0"]) {
        [self notifyLaunchFailed:@"Failed to resume app"];
        Log(LOG_E, @"Failed to parse resume response");
        return FALSE;
    }

    *sessionUrl = [resumeResp getStringTag:@"sessionUrl0"];
    return TRUE;
}

+ (NSString*) formatStatsOverlayTextWithStats:(const video_stats_t*)stats
                                        width:(int)width
                                       height:(int)height
                                    codecName:(NSString*)codecName
                                       hasRtt:(BOOL)hasRtt
                                        rttMs:(uint32_t)rttMs
                                   varianceMs:(uint32_t)varianceMs {
    if (stats == NULL) {
        return nil;
    }

    NSString* latencyString;
    if (hasRtt) {
        latencyString = [NSString stringWithFormat:@"%u ms (variance: %u ms)", rttMs, varianceMs];
    }
    else {
        latencyString = @"N/A";
    }

    NSString* hostProcessingString;
    if (stats->framesWithHostProcessingLatency != 0) {
        hostProcessingString = [NSString stringWithFormat:@"\nHost processing latency min/max/avg: %.1f/%.1f/%.1f ms",
                                stats->minHostProcessingLatency / 10.f,
                                stats->maxHostProcessingLatency / 10.f,
                                (float)stats->totalHostProcessingLatency / stats->framesWithHostProcessingLatency / 10.f];
    }
    else {
        hostProcessingString = @"";
    }

    double interval = stats->endTime - stats->startTime;
    BOOL validInterval = interval > 0.0 && isfinite(interval);
    double fps = validInterval ? ((double)stats->totalFrames / interval) : 0.0;
    double droppedRate = validInterval ? ((double)stats->networkDroppedFrames / interval) : 0.0;
    double bitrateMbps = [Connection bitrateMbpsForVideoStats:stats];

    return [NSString stringWithFormat:@"Video stream: %dx%d %.2f FPS (Codec: %@)\nBitrate: %.1f Mbps\nFrames dropped by your network connection: %.2f%%\nAverage network latency: %@%@",
            width,
            height,
            fps,
            codecName ?: @"UNKNOWN",
            bitrateMbps,
            droppedRate,
            latencyString,
            hostProcessingString];
}

- (NSString*) getStatsOverlayText {
    video_stats_t stats;
    Connection *connection = nil;
    int width = 0;
    int height = 0;
    @synchronized(self) {
        connection = _connection;
        width = _config.width;
        height = _config.height;
    }

    if (!connection) {
        return nil;
    }

    if (![connection getVideoStats:&stats]) {
        return nil;
    }

    uint32_t rtt = 0, variance = 0;
    BOOL hasRtt = LiGetEstimatedRttInfo(&rtt, &variance);
    return [StreamManager formatStatsOverlayTextWithStats:&stats
                                                    width:width
                                                   height:height
                                                codecName:[connection getActiveCodecName]
                                                   hasRtt:hasRtt
                                                    rttMs:rtt
                                               varianceMs:variance];
}

@end
