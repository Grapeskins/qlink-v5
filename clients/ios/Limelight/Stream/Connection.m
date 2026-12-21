//
//  Connection.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/19/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "Connection.h"
#import "Utils.h"
#if !TARGET_OS_TV
#import "SLMicForwarder.h"
#import "SLNetworkRouter.h"
#endif

#import <VideoToolbox/VideoToolbox.h>
#import <os/lock.h>

#define SDL_MAIN_HANDLED
#import <SDL.h>

#include <math.h>
#include <stdatomic.h>
#include "Limelight.h"
#include "opus_multistream.h"

@implementation Connection {
    SERVER_INFORMATION _serverInfo;
    STREAM_CONFIGURATION _streamConfig;
    CONNECTION_LISTENER_CALLBACKS _clCallbacks;
    DECODER_RENDERER_CALLBACKS _drCallbacks;
    AUDIO_RENDERER_CALLBACKS _arCallbacks;
    char _hostString[256];
    char _appVersionString[32];
    char _gfeVersionString[32];
    char _rtspSessionUrl[128];
    VideoDecoderRenderer *_renderer;
    id<ConnectionCallbacks> _instanceCallbacks;
    BOOL _didStartConnection;
    BOOL _audioPausedForBackground;
    NSInteger _terminateState; // 0 = active, 1 = stopping, 2 = stopped
    NSMutableArray<dispatch_block_t> *_terminateCompletions;
}

static NSLock* SLConnectionInitLock(void)
{
    static NSLock* sharedInitLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInitLock = [[NSLock alloc] init];
    });
    return sharedInitLock;
}

static OpusMSDecoder* opusDecoder;
static id<ConnectionCallbacks> _callbacks;
static BOOL hasVideoStatsSession;
static BOOL hasLastVideoStats;
static int lastFrameNumber;
static int activeVideoFormat;
static video_stats_t currentVideoStats;
static video_stats_t lastVideoStats;
static os_unfair_lock videoStatsLock = OS_UNFAIR_LOCK_INIT;

static SDL_AudioDeviceID audioDevice;
static OPUS_MULTISTREAM_CONFIGURATION audioConfig;
static BOOL hasAudioConfig = NO;
static BOOL audioSubsystemInitialized = NO;
static void* audioBuffer;
static int audioFrameSize;
static const int kMaxPendingAudioDurationMs = 80;
static _Atomic BOOL audioBackgroundPaused = NO;
static _Atomic BOOL audioSessionTransitioning = NO;

static NSLock* SLAudioLifecycleLock(void)
{
    static NSLock* sharedAudioLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedAudioLock = [[NSLock alloc] init];
    });
    return sharedAudioLock;
}

static void SLRestorePlaybackAudioSession(NSString *context)
{
    NSError *categoryError = nil;
    if (![[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                                 mode:AVAudioSessionModeDefault
                                              options:AVAudioSessionCategoryOptionMixWithOthers
                                                error:&categoryError]) {
        Log(LOG_W, @"Failed to restore AVAudioSession Playback/Default (%@): %@", context, categoryError);
    }
    NSError *activeError = nil;
    if (![[AVAudioSession sharedInstance] setActive:YES error:&activeError]) {
        Log(LOG_W, @"Failed to activate AVAudioSession (%@): %@", context, activeError);
    }
}

static SDL_AudioDeviceID SLOpenAudioDeviceLocked(void)
{
    if (!audioSubsystemInitialized || !hasAudioConfig) {
        return 0;
    }
#if !TARGET_OS_TV
    SDL_SetHint(SDL_HINT_AUDIO_CATEGORY, [SLMicForwarder isAudioCaptureActive] ? "playandrecord" : "playback");
#endif
    SDL_AudioSpec want, have;
    SDL_zero(want);
    want.freq = audioConfig.sampleRate;
    want.format = AUDIO_S16;
    want.channels = audioConfig.channelCount;
    want.samples = audioConfig.samplesPerFrame;
    audioDevice = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
    return audioDevice;
}

static VideoDecoderRenderer* renderer;

static void ResetVideoStatsLocked(void)
{
    hasVideoStatsSession = NO;
    hasLastVideoStats = NO;
    lastFrameNumber = 0;
    memset(&currentVideoStats, 0, sizeof(currentVideoStats));
    memset(&lastVideoStats, 0, sizeof(lastVideoStats));
}

static void RollVideoStatsWindowLocked(CFTimeInterval now)
{
    currentVideoStats.endTime = now;
    lastVideoStats = currentVideoStats;
    hasLastVideoStats = YES;
    memset(&currentVideoStats, 0, sizeof(currentVideoStats));
    currentVideoStats.startTime = now;
}

static void RecordVideoDecodeUnitStats(int frameNumber,
                                       int fullLength,
                                       uint16_t frameHostProcessingLatency,
                                       CFTimeInterval now)
{
    if (!isfinite(now)) {
        return;
    }

    os_unfair_lock_lock(&videoStatsLock);
    if (!hasVideoStatsSession) {
        hasVideoStatsSession = YES;
        currentVideoStats.startTime = now;
        lastFrameNumber = frameNumber;
    }
    else {
        // Flip stats roughly every second
        if (now - currentVideoStats.startTime >= 1.0) {
            RollVideoStatsWindowLocked(now);
        }

        // Any frame number greater than lastFrameNumber + 1 represents a dropped frame
        int droppedFrames = frameNumber - (lastFrameNumber + 1);
        if (droppedFrames > 0) {
            currentVideoStats.networkDroppedFrames += droppedFrames;
            currentVideoStats.totalFrames += droppedFrames;
        }
        lastFrameNumber = frameNumber;
    }

    if (frameHostProcessingLatency != 0) {
        if (currentVideoStats.minHostProcessingLatency == 0 ||
            frameHostProcessingLatency < currentVideoStats.minHostProcessingLatency) {
            currentVideoStats.minHostProcessingLatency = frameHostProcessingLatency;
        }

        if (frameHostProcessingLatency > currentVideoStats.maxHostProcessingLatency) {
            currentVideoStats.maxHostProcessingLatency = frameHostProcessingLatency;
        }

        currentVideoStats.framesWithHostProcessingLatency++;
        currentVideoStats.totalHostProcessingLatency += frameHostProcessingLatency;
    }

    currentVideoStats.receivedFrames++;
    currentVideoStats.totalFrames++;
    if (fullLength > 0) {
        currentVideoStats.receivedBytes += (uint64_t)fullLength;
    }
    os_unfair_lock_unlock(&videoStatsLock);
}

static BOOL SnapshotVideoStats(video_stats_t* stats, CFTimeInterval now)
{
    if (stats == NULL) {
        return NO;
    }

    os_unfair_lock_lock(&videoStatsLock);
    // Advance stale/idle windows when no decode units have arrived for >= 1 second
    if (hasVideoStatsSession && isfinite(now) && (now - currentVideoStats.startTime >= 1.0)) {
        RollVideoStatsWindowLocked(now);
    }

    if (hasLastVideoStats) {
        memcpy(stats, &lastVideoStats, sizeof(*stats));
        os_unfair_lock_unlock(&videoStatsLock);
        return YES;
    }

    // No stats yet
    os_unfair_lock_unlock(&videoStatsLock);
    return NO;
}

int DrDecoderSetup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags)
{
    [renderer setupWithVideoFormat:videoFormat width:width height:height frameRate:redrawRate];
    os_unfair_lock_lock(&videoStatsLock);
    activeVideoFormat = videoFormat;
    ResetVideoStatsLocked();
    os_unfair_lock_unlock(&videoStatsLock);
    return 0;
}

void DrStart(void)
{
    [renderer start];
}

void DrStop(void)
{
    [renderer stop];
}

void DrCleanup(void)
{
    os_unfair_lock_lock(&videoStatsLock);
    activeVideoFormat = 0;
    ResetVideoStatsLocked();
    os_unfair_lock_unlock(&videoStatsLock);
}

+ (void)resetVideoStats
{
    os_unfair_lock_lock(&videoStatsLock);
    ResetVideoStatsLocked();
    os_unfair_lock_unlock(&videoStatsLock);
}

+ (void)recordVideoDecodeUnitWithFrameNumber:(int)frameNumber
                                  fullLength:(int)fullLength
                       hostProcessingLatency:(uint16_t)hostProcessingLatency
                                      atTime:(CFTimeInterval)timestamp
{
    RecordVideoDecodeUnitStats(frameNumber, fullLength, hostProcessingLatency, timestamp);
}

+ (BOOL)getVideoStats:(video_stats_t*)stats atTime:(CFTimeInterval)timestamp
{
    return SnapshotVideoStats(stats, timestamp);
}

+ (double)bitrateMbpsForVideoStats:(const video_stats_t*)stats
{
    if (stats == NULL) {
        return 0.0;
    }

    double elapsedSec = stats->endTime - stats->startTime;
    if (elapsedSec <= 0.0 || !isfinite(elapsedSec) || stats->receivedBytes == 0) {
        return 0.0;
    }

    return ((double)stats->receivedBytes * 8.0) / (elapsedSec * 1000000.0);
}

-(BOOL) getVideoStats:(video_stats_t*)stats
{
    // We return lastVideoStats because it is a complete 1 second window
    return SnapshotVideoStats(stats, CACurrentMediaTime());
}

-(NSString*) getActiveCodecName
{
    os_unfair_lock_lock(&videoStatsLock);
    int videoFormat = activeVideoFormat;
    os_unfair_lock_unlock(&videoStatsLock);

    switch (videoFormat)
    {
        case VIDEO_FORMAT_H264:
            return @"H.264";
        case VIDEO_FORMAT_H264_HIGH8_444:
            return @"H.264 (4:4:4)";
        case VIDEO_FORMAT_H265:
            return @"HEVC";
        case VIDEO_FORMAT_H265_REXT8_444:
            return @"HEVC (4:4:4)";
        case VIDEO_FORMAT_H265_MAIN10:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR";
            }
            else {
                return @"HEVC Main 10 SDR";
            }
        case VIDEO_FORMAT_H265_REXT10_444:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"HEVC Main 10 HDR (4:4:4)";
            }
            else {
                return @"HEVC Main 10 SDR (4:4:4)";
            }
        case VIDEO_FORMAT_AV1_MAIN8:
            return @"AV1";
        case VIDEO_FORMAT_AV1_HIGH8_444:
            return @"AV1 (4:4:4)";
        case VIDEO_FORMAT_AV1_MAIN10:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR";
            }
            else {
                return @"AV1 10-bit SDR";
            }
        case VIDEO_FORMAT_AV1_HIGH10_444:
            if (LiGetCurrentHostDisplayHdrMode()) {
                return @"AV1 10-bit HDR (4:4:4)";
            }
            else {
                return @"AV1 10-bit SDR (4:4:4)";
            }
        default:
            return @"UNKNOWN";
    }
}

- (void)updateVideoFrameRate:(int)frameRate { [_renderer updateFrameRate:frameRate]; }

int DrSubmitDecodeUnit(PDECODE_UNIT decodeUnit)
{
    int offset = 0;
    int ret;
    unsigned char* data = (unsigned char*) malloc(decodeUnit->fullLength);
    if (data == NULL) {
        // A frame was lost due to OOM condition
        return DR_NEED_IDR;
    }
    
    RecordVideoDecodeUnitStats(decodeUnit->frameNumber,
                               decodeUnit->fullLength,
                               decodeUnit->frameHostProcessingLatency,
                               CACurrentMediaTime());

    PLENTRY entry = decodeUnit->bufferList;
    while (entry != NULL) {
        // Submit parameter set NALUs directly since no copy is required by the decoder
        if (entry->bufferType != BUFFER_TYPE_PICDATA) {
            ret = [renderer submitDecodeBuffer:(unsigned char*)entry->data
                                        length:entry->length
                                    bufferType:entry->bufferType
                                     decodeUnit:decodeUnit];
            if (ret != DR_OK) {
                free(data);
                return ret;
            }
        }
        else {
            memcpy(&data[offset], entry->data, entry->length);
            offset += entry->length;
        }

        entry = entry->next;
    }

    // This function will take our picture data buffer
    return [renderer submitDecodeBuffer:data
                                 length:offset
                             bufferType:BUFFER_TYPE_PICDATA
                             decodeUnit:decodeUnit];
}

int ArInit(int audioConfiguration, POPUS_MULTISTREAM_CONFIGURATION opusConfig, void* context, int flags)
{
    int err;
    NSLock *lock = SLAudioLifecycleLock();

    [lock lock];
    if (SDL_InitSubSystem(SDL_INIT_AUDIO) < 0) {
        Log(LOG_E, @"Failed to initialize audio subsystem: %s\n", SDL_GetError());
        [lock unlock];
        return -1;
    }
    audioSubsystemInitialized = YES;
    audioConfig = *opusConfig;
    hasAudioConfig = YES;
    audioFrameSize = opusConfig->samplesPerFrame * sizeof(short) * opusConfig->channelCount;

    SDL_AudioDeviceID openedDevice = SLOpenAudioDeviceLocked();
    if (openedDevice == 0) {
        Log(LOG_E, @"Failed to open audio device: %s\n", SDL_GetError());
        [lock unlock];
        ArCleanup();
        return -1;
    }

    audioBuffer = SDL_malloc(audioFrameSize);
    if (audioBuffer == NULL) {
        Log(LOG_E, @"Failed to allocate audio frame buffer");
        [lock unlock];
        ArCleanup();
        return -1;
    }

    opusDecoder = opus_multistream_decoder_create(opusConfig->sampleRate,
                                                  opusConfig->channelCount,
                                                  opusConfig->streams,
                                                  opusConfig->coupledStreams,
                                                  opusConfig->mapping,
                                                  &err);
    if (opusDecoder == NULL) {
        Log(LOG_E, @"Failed to create Opus decoder");
        [lock unlock];
        ArCleanup();
        return -1;
    }
    [lock unlock];

    // Disable lowering volume of other audio streams (SDL sets AVAudioSessionCategoryOptionDuckOthers by default)
#if !TARGET_OS_TV
    if ([SLMicForwarder isAudioCaptureActive]) {
        [SLMicForwarder reapplyActiveAudioSessionCategoryIfNeeded];
    } else {
        SLRestorePlaybackAudioSession(@"ArInit");
    }
#else
    SLRestorePlaybackAudioSession(@"ArInit");
#endif

    // Start playback unless already paused for background grace
    [lock lock];
    if (audioDevice != 0) {
        SDL_PauseAudioDevice(audioDevice, (atomic_load(&audioBackgroundPaused) || atomic_load(&audioSessionTransitioning)) ? 1 : 0);
    }
    [lock unlock];

    return 0;
}

void ArCleanup(void)
{
    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    atomic_store(&audioSessionTransitioning, NO);
    hasAudioConfig = NO;
    if (opusDecoder != NULL) {
        opus_multistream_decoder_destroy(opusDecoder);
        opusDecoder = NULL;
    }

    if (audioDevice != 0) {
        SDL_CloseAudioDevice(audioDevice);
        audioDevice = 0;
    }

    if (audioBuffer != NULL) {
        SDL_free(audioBuffer);
        audioBuffer = NULL;
    }

    if (audioSubsystemInitialized) {
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        audioSubsystemInitialized = NO;
    }
    [lock unlock];
}

void ArDecodeAndPlaySample(char* sampleData, int sampleLength)
{
    int decodeLen;

    if (atomic_load(&audioBackgroundPaused) || atomic_load(&audioSessionTransitioning)) {
        return;
    }

    // Don't queue if there's already more than 80 ms of audio data waiting
    // in Moonlight's audio queue.
    if (LiGetPendingAudioDuration() > kMaxPendingAudioDurationMs) {
        return;
    }

    decodeLen = opus_multistream_decode(opusDecoder, (unsigned char *)sampleData, sampleLength,
                                        (short*)audioBuffer, audioConfig.samplesPerFrame, 0);
    if (decodeLen > 0) {
        if (atomic_load(&audioBackgroundPaused) || atomic_load(&audioSessionTransitioning)) {
            return;
        }
        NSLock *lock = SLAudioLifecycleLock();
        // Provide backpressure on the queue to ensure too many frames don't build up
        // in SDL's audio queue.
        while (!atomic_load(&audioBackgroundPaused) && !atomic_load(&audioSessionTransitioning) && audioFrameSize > 0) {
            [lock lock];
            SDL_AudioDeviceID queuedDevice = audioDevice;
            Uint32 queuedBytes = (queuedDevice != 0) ? SDL_GetQueuedAudioSize(queuedDevice) : 0;
            [lock unlock];
            if (queuedDevice == 0 || queuedBytes / (Uint32)audioFrameSize <= 10) {
                break;
            }
            SDL_Delay(1);
        }

        if (atomic_load(&audioBackgroundPaused) || atomic_load(&audioSessionTransitioning)) {
            return;
        }

        [lock lock];
        if (audioDevice != 0 && !atomic_load(&audioBackgroundPaused) && !atomic_load(&audioSessionTransitioning)) {
            if (SDL_QueueAudio(audioDevice,
                               audioBuffer,
                               sizeof(short) * decodeLen * audioConfig.channelCount) < 0) {
                Log(LOG_E, @"Failed to queue audio sample: %s\n", SDL_GetError());
            }
        }
        [lock unlock];
    }
}

void ClStageStarting(int stage)
{
    [_callbacks stageStarting:LiGetStageName(stage)];
}

void ClStageComplete(int stage)
{
    [_callbacks stageComplete:LiGetStageName(stage)];
}

void ClStageFailed(int stage, int errorCode)
{
    [_callbacks stageFailed:LiGetStageName(stage) withError:errorCode portTestFlags:LiGetPortFlagsFromStage(stage)];
}

void ClConnectionStarted(void)
{
    [_callbacks connectionStarted];
}

void ClConnectionTerminated(int errorCode)
{
    [_callbacks connectionTerminated: errorCode];
}

void ClLogMessage(const char* format, ...)
{
    va_list va;
    va_start(va, format);
    vfprintf(stderr, format, va);
    va_end(va);
}

void ClRumble(unsigned short controllerNumber, unsigned short lowFreqMotor, unsigned short highFreqMotor)
{
    [_callbacks rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

void ClConnectionStatusUpdate(int status)
{
    [_callbacks connectionStatusUpdate:status];
}

void ClSetHdrMode(bool enabled)
{
    [renderer setHdrMode:enabled];
    [_callbacks setHdrMode:enabled];
}

void ClRumbleTriggers(uint16_t controllerNumber, uint16_t leftTriggerMotor, uint16_t rightTriggerMotor)
{
    [_callbacks rumbleTriggers:controllerNumber leftTrigger:leftTriggerMotor rightTrigger:rightTriggerMotor];
}

void ClSetMotionEventState(uint16_t controllerNumber, uint8_t motionType, uint16_t reportRateHz)
{
    [_callbacks setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

void ClSetControllerLED(uint16_t controllerNumber, uint8_t r, uint8_t g, uint8_t b)
{
    [_callbacks setControllerLed:controllerNumber r:r g:g b:b];
}

-(void) pauseAudioForBackground
{
    BOOL isActive = NO;
    @synchronized(self) {
        _audioPausedForBackground = YES;
        isActive = (_terminateState == 0 && _didStartConnection);
    }
    if (!isActive) {
        return;
    }
    atomic_store(&audioBackgroundPaused, YES);
    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    if (audioDevice != 0) {
        SDL_PauseAudioDevice(audioDevice, 1);
        SDL_ClearQueuedAudio(audioDevice);
    }
    [lock unlock];
}

-(void) resumeAudioFromBackground
{
    BOOL isActive = NO;
    @synchronized(self) {
        _audioPausedForBackground = NO;
        isActive = (_terminateState == 0 && _didStartConnection);
    }
    if (!isActive) {
        return;
    }

    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    if (audioSubsystemInitialized && hasAudioConfig) {
        if (audioDevice == 0 && !atomic_load(&audioSessionTransitioning)) {
            SLOpenAudioDeviceLocked();
        }
        if (audioDevice != 0 && !atomic_load(&audioSessionTransitioning)) {
            SDL_ClearQueuedAudio(audioDevice);
            SDL_PauseAudioDevice(audioDevice, 0);
        }
    }
    atomic_store(&audioBackgroundPaused, NO);
    [lock unlock];

#if !TARGET_OS_TV
    if ([SLMicForwarder isAudioCaptureActive]) {
        [SLMicForwarder reapplyActiveAudioSessionCategoryIfNeeded];
    } else {
        SLRestorePlaybackAudioSession(@"resumeAudioFromBackground");
    }
#else
    SLRestorePlaybackAudioSession(@"resumeAudioFromBackground");
#endif
}

#if !TARGET_OS_TV
+(void) prepareAudioForSessionChange
{
    atomic_store(&audioSessionTransitioning, YES);
    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    if (audioDevice != 0) {
        SDL_CloseAudioDevice(audioDevice);
        audioDevice = 0;
    }
    [lock unlock];
}

+(void) resumeAudioAfterSessionChange
{
    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    BOOL reopened = NO;
    if (audioSubsystemInitialized && hasAudioConfig && !atomic_load(&audioBackgroundPaused)) {
        if (audioDevice == 0) {
            reopened = (SLOpenAudioDeviceLocked() != 0);
        }
        if (audioDevice != 0) {
            SDL_ClearQueuedAudio(audioDevice);
            SDL_PauseAudioDevice(audioDevice, 0);
        }
    }
    atomic_store(&audioSessionTransitioning, NO);
    [lock unlock];
    if (reopened) {
        if ([SLMicForwarder isAudioCaptureActive]) {
            [SLMicForwarder reapplyActiveAudioSessionCategoryIfNeeded];
        } else {
            SLRestorePlaybackAudioSession(@"resumeAudioAfterSessionChange");
        }
    }
}

+(void) ensureAudioPlaybackResumedAfterSessionChange
{
    if (atomic_load(&audioBackgroundPaused) || atomic_load(&audioSessionTransitioning)) {
        return;
    }
    NSLock *lock = SLAudioLifecycleLock();
    [lock lock];
    BOOL reopened = NO;
    if (!atomic_load(&audioBackgroundPaused) &&
        !atomic_load(&audioSessionTransitioning) &&
        audioSubsystemInitialized &&
        hasAudioConfig) {
        if (audioDevice != 0) {
            SDL_CloseAudioDevice(audioDevice);
            audioDevice = 0;
        }
        reopened = (SLOpenAudioDeviceLocked() != 0);
        if (audioDevice != 0) {
            SDL_ClearQueuedAudio(audioDevice);
            SDL_PauseAudioDevice(audioDevice, 0);
        }
    }
    [lock unlock];
    if (reopened) {
        if ([SLMicForwarder isAudioCaptureActive]) {
            [SLMicForwarder reapplyActiveAudioSessionCategoryIfNeeded];
        } else {
            SLRestorePlaybackAudioSession(@"ensureAudioPlaybackResumedAfterSessionChange");
        }
    }
}
#endif

-(void) terminate
{
    [self terminateWithCompletion:nil];
}

-(void) terminateWithCompletion:(dispatch_block_t)completion
{
    BOOL shouldStartStop = NO;
    BOOL alreadyStopped = NO;
    BOOL didStart = NO;

    @synchronized(self) {
        if (_terminateState == 2) {
            alreadyStopped = YES;
        } else {
            if (completion != nil) {
                if (_terminateCompletions == nil) {
                    _terminateCompletions = [NSMutableArray array];
                }
                [_terminateCompletions addObject:[completion copy]];
            }
            if (_terminateState == 0) {
                _terminateState = 1;
                shouldStartStop = YES;
                didStart = _didStartConnection;
            }
        }
    }

    if (alreadyStopped) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }

    if (!shouldStartStop) {
        return;
    }

    [self cancel];

    if (didStart) {
        atomic_store(&audioBackgroundPaused, YES);

        // Interrupt any action blocking LiStartConnection(). This is
        // thread-safe and done outside initLock on purpose, since we
        // won't be able to acquire it if LiStartConnection is in
        // progress.
        LiInterruptConnection();
    }

    // We dispatch this async to get out because this can be invoked
    // on a thread inside common and we don't want to deadlock. It also avoids
    // blocking on the caller's thread waiting to acquire initLock.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSLock *initLock = SLConnectionInitLock();
        [initLock lock];
        BOOL shouldStopCommon = NO;
        @synchronized(self) {
            shouldStopCommon = self->_didStartConnection;
        }
        if (shouldStopCommon) {
            LiStopConnection();
        }
        [self->_renderer stop];
        if (renderer == self->_renderer) {
            renderer = nil;
        }
        if (_callbacks == self->_instanceCallbacks) {
            _callbacks = nil;
        }
        [initLock unlock];

        NSArray<dispatch_block_t> *completions = nil;
        @synchronized(self) {
            self->_terminateState = 2;
            completions = [self->_terminateCompletions copy];
            [self->_terminateCompletions removeAllObjects];
        }
        if (completions.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                for (dispatch_block_t block in completions) {
                    block();
                }
            });
        }
    });
}

-(id) initWithConfig:(StreamConfiguration*)config renderer:(VideoDecoderRenderer*)myRenderer connectionCallbacks:(id<ConnectionCallbacks>)callbacks
{
    self = [super init];

    _terminateState = 0;
    _didStartConnection = NO;
    _audioPausedForBackground = NO;
    _renderer = myRenderer;
    _instanceCallbacks = callbacks;

    // Ensure the shared initialization lock exists before main/terminate run.
    (void)SLConnectionInitLock();

    NSString *rawAddress = [Utils addressPortStringToAddress:config.host];
    strncpy(_hostString,
            [rawAddress cStringUsingEncoding:NSUTF8StringEncoding],
            sizeof(_hostString) - 1);
    strncpy(_appVersionString,
            [config.appVersion cStringUsingEncoding:NSUTF8StringEncoding],
            sizeof(_appVersionString) - 1);
    if (config.gfeVersion != nil) {
        strncpy(_gfeVersionString,
                [config.gfeVersion cStringUsingEncoding:NSUTF8StringEncoding],
                sizeof(_gfeVersionString) - 1);
    }
    if (config.rtspSessionUrl != nil) {
        strncpy(_rtspSessionUrl,
                [config.rtspSessionUrl cStringUsingEncoding:NSUTF8StringEncoding],
                sizeof(_rtspSessionUrl) - 1);
    }

    LiInitializeServerInformation(&_serverInfo);
    _serverInfo.address = _hostString;
    _serverInfo.serverInfoAppVersion = _appVersionString;
    if (config.gfeVersion != nil) {
        _serverInfo.serverInfoGfeVersion = _gfeVersionString;
    }
    if (config.rtspSessionUrl != nil) {
        _serverInfo.rtspSessionUrl = _rtspSessionUrl;
    }
    _serverInfo.serverCodecModeSupport = config.serverCodecModeSupport;

    LiInitializeStreamConfiguration(&_streamConfig);
    _streamConfig.width = config.width;
    _streamConfig.height = config.height;
    _streamConfig.fps = config.frameRate;
    _streamConfig.bitrate = config.bitRate;
    _streamConfig.supportedVideoFormats = config.supportedVideoFormats;
    _streamConfig.audioConfiguration = config.audioConfiguration;
    
    // Since we require iOS 12 or above, we're guaranteed to be running
    // on a 64-bit device with ARMv8 crypto instructions, so we don't
    // need to check for that here.
    _streamConfig.encryptionFlags = ENCFLG_ALL;
    
    BOOL isProviderLoopbackProxy = NO;
#if !TARGET_OS_TV
    isProviderLoopbackProxy = [SLNetworkRouter.sharedRouter isAnyProviderProxyingLoopbackAddress:config.host] ||
                              [SLNetworkRouter.sharedRouter isActiveLoopbackAddress:config.host];
#endif
    BOOL isVpnRemote = [Utils isActiveNetworkVPN] && ![Utils isAddressOnLocalEnInterface:config.host];
    if (config.remoteRoute || isVpnRemote || isProviderLoopbackProxy) {
        // Force remote streaming mode and 1024B packet size when over a VPN or overlay proxy (1280B MTU)
        _streamConfig.streamingRemotely = STREAM_CFG_REMOTE;
        _streamConfig.packetSize = 1024;
    }
    else {
        // Detect remote streaming automatically based on the IP address of the target
        _streamConfig.streamingRemotely = STREAM_CFG_AUTO;
        _streamConfig.packetSize = 1392;
    }

    memcpy(_streamConfig.remoteInputAesKey, [config.riKey bytes], [config.riKey length]);
    memset(_streamConfig.remoteInputAesIv, 0, 16);
    int riKeyId = htonl(config.riKeyId);
    memcpy(_streamConfig.remoteInputAesIv, &riKeyId, sizeof(riKeyId));

    LiInitializeVideoCallbacks(&_drCallbacks);
    _drCallbacks.setup = DrDecoderSetup;
    _drCallbacks.start = DrStart;
    _drCallbacks.stop = DrStop;
    _drCallbacks.cleanup = DrCleanup;
    _drCallbacks.capabilities = CAPABILITY_PULL_RENDERER |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
                                CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1;

    LiInitializeAudioCallbacks(&_arCallbacks);
    _arCallbacks.init = ArInit;
    _arCallbacks.cleanup = ArCleanup;
    _arCallbacks.decodeAndPlaySample = ArDecodeAndPlaySample;
    _arCallbacks.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

    LiInitializeConnectionCallbacks(&_clCallbacks);
    _clCallbacks.stageStarting = ClStageStarting;
    _clCallbacks.stageComplete = ClStageComplete;
    _clCallbacks.stageFailed = ClStageFailed;
    _clCallbacks.connectionStarted = ClConnectionStarted;
    _clCallbacks.connectionTerminated = ClConnectionTerminated;
    _clCallbacks.logMessage = ClLogMessage;
    _clCallbacks.rumble = ClRumble;
    _clCallbacks.connectionStatusUpdate = ClConnectionStatusUpdate;
    _clCallbacks.setHdrMode = ClSetHdrMode;
    _clCallbacks.rumbleTriggers = ClRumbleTriggers;
    _clCallbacks.setMotionEventState = ClSetMotionEventState;
    _clCallbacks.setControllerLED = ClSetControllerLED;

    return self;
}

-(void) main
{
    NSLock *initLock = SLConnectionInitLock();
    [initLock lock];
    BOOL shouldAbort = NO;
    @synchronized(self) {
        shouldAbort = (_terminateState != 0 || self.isCancelled);
        if (!shouldAbort) {
            _didStartConnection = YES;
            atomic_store(&audioBackgroundPaused, _audioPausedForBackground);
        }
    }
    if (shouldAbort) {
        [initLock unlock];
        return;
    }
    renderer = _renderer;
    _callbacks = _instanceCallbacks;
    LiStartConnection(&_serverInfo,
                      &_streamConfig,
                      &_clCallbacks,
                      &_drCallbacks,
                      &_arCallbacks,
                      NULL, 0,
                      NULL, 0);
    [initLock unlock];
}

@end
