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
    _config = config;
    _renderView = view;
    _callbacks = callbacks;
    atomic_init(&_stopped, NO);
    _config.riKey = [Utils randomBytes:16];
    _config.riKeyId = arc4random();
    return self;
}

- (void)main {
    [CryptoManager generateKeyPairUsingSSL];

#if !TARGET_OS_TV
    SLNetworkRouter *networkRouter = SLNetworkRouter.sharedRouter;
    NSString *remoteTargetIP = _config.remoteTargetIP;
    NSString *streamHostUUID = _config.settingsHost.uuid;
    if (remoteTargetIP.length == 0) {
        remoteTargetIP = [networkRouter targetIPForStreamAddress:_config.host hostUUID:streamHostUUID];
        _config.remoteTargetIP = remoteTargetIP;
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
    _config.appVersion = appversion;
    _config.gfeVersion = gfeVersion;

    if (_config.sideLanternMode != nil) {
        StreamModesResponse *modes = [[StreamModesResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:modes withUrlRequest:[hMan newStreamModesRequest]]];
        if (self.cancelled || atomic_load(&_stopped)) {
            return;
        }
        if (!modes.supportsDisplayModes) {
            if (modes.isLegacyHost && [_config.sideLanternMode isEqualToString:@"primary"]) {
                // Preserve normal GameStream on hosts without explicit display selection.
                _config.sideLanternMode = nil;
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
        _config.manualVideoEnabled = _config.sideLanternMode != nil && modes.supportsManualVideo;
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
    _config.rtspSessionUrl = sessionUrl;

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
            _config.relayBitrateCapped = YES;
            _config.savedTargetRemoteBitrateKbps = originalBitrate;
            _config.bitRate = cappedBitrate;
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

    // Initializing the renderer must be done on the main thread
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.cancelled || atomic_load(&self->_stopped)) {
            return;
        }
        VideoDecoderRenderer* renderer = [[VideoDecoderRenderer alloc] initWithView:self->_renderView callbacks:self->_callbacks streamAspectRatio:(float)self->_config.width / (float)self->_config.height useFramePacing:self->_config.useFramePacing];
        Connection* connection = [[Connection alloc] initWithConfig:self->_config renderer:renderer connectionCallbacks:self->_callbacks];
        BOOL pausedForBackground = NO;
        @synchronized(self) {
            if (self.cancelled || atomic_load(&self->_stopped)) {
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
}

- (void) stopStream
{
    [self stopStreamWithCompletion:nil];
}

- (void) stopStreamWithCompletion:(dispatch_block_t)completion
{
    Connection *connection = nil;
    @synchronized(self) {
        atomic_store(&_stopped, YES);
        connection = _connection;
    }
    [self cancel];
    if (connection != nil) {
        [connection terminateWithCompletion:completion];
    } else if (completion != nil) {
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

- (void)updateVideoFrameRate:(int)frameRate bitrate:(int)bitrate {
    _config.frameRate = frameRate;
    _config.bitRate = bitrate;
    [_connection updateVideoFrameRate:frameRate];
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

    if (!_connection) {
        return nil;
    }

    if (![_connection getVideoStats:&stats]) {
        return nil;
    }

    uint32_t rtt = 0, variance = 0;
    BOOL hasRtt = LiGetEstimatedRttInfo(&rtt, &variance);
    return [StreamManager formatStatsOverlayTextWithStats:&stats
                                                    width:_config.width
                                                   height:_config.height
                                                codecName:[_connection getActiveCodecName]
                                                   hasRtt:hasRtt
                                                    rttMs:rtt
                                               varianceMs:variance];
}

@end
