//
//  VideoDecoderRenderer.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/18/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#import "SLVideoDecoderHelpers.h"
#import "StreamView.h"

#include <libavcodec/avcodec.h>
#include <libavcodec/cbs.h>
#include <libavcodec/cbs_av1.h>
#include <libavformat/avio.h>
#include <libavutil/mem.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>

// Private libavformat API for writing the AV1 Codec Configuration Box
extern int ff_isom_write_av1c(AVIOContext *pb, const uint8_t *buf, int size,
                              int write_seq_header);

@implementation VideoDecoderRenderer {
    StreamView* _view;
    id<ConnectionCallbacks> _callbacks;
    float _streamAspectRatio;

    AVSampleBufferDisplayLayer* displayLayer;
    int videoFormat;
    _Atomic int frameRate;
    int _videoWidth;
    int _videoHeight;

    NSMutableArray *parameterSetBuffers;
    BOOL _hasParamSetFrameNumber;
    int _paramSetFrameNumber;
    os_unfair_lock _hdrLock;
    BOOL _hdrModeEnabled;
    NSData *masteringDisplayColorVolume;
    NSData *contentLightLevelInfo;
    CMVideoFormatDescriptionRef formatDesc;

    CADisplayLink* _displayLink;
    BOOL framePacing;
    _Atomic BOOL _backgroundPaused;
    _Atomic BOOL _needsIdrAfterResume;
    _Atomic BOOL _stopped;
#if !TARGET_OS_TV
    dispatch_block_t _installedVideoLayoutChanged;
#endif
}

- (void)layoutVideoLayer {
    if (displayLayer == nil) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // Ensure the AVSampleBufferDisplayLayer is sized to preserve the aspect ratio
    // of the video stream. We used to use AVLayerVideoGravityResizeAspect, but that
    // respects the PAR encoded in the SPS which causes our computed video-relative
    // touch location to be wrong in StreamView if the aspect ratio of the host
    // desktop doesn't match the aspect ratio of the stream.
    CGSize videoSize;
    if (_view.bounds.size.width > _view.bounds.size.height * _streamAspectRatio) {
        videoSize = CGSizeMake(_view.bounds.size.height * _streamAspectRatio, _view.bounds.size.height);
    } else {
        videoSize = CGSizeMake(_view.bounds.size.width, _view.bounds.size.width / _streamAspectRatio);
    }
    displayLayer.position = CGPointMake(CGRectGetMidX(_view.bounds), CGRectGetMidY(_view.bounds));
    displayLayer.bounds = CGRectMake(0, 0, videoSize.width, videoSize.height);
    [CATransaction commit];
}

- (void)clearParameterSetBuffers
{
    [parameterSetBuffers removeAllObjects];
    _hasParamSetFrameNumber = NO;
    _paramSetFrameNumber = 0;
}

- (void)reinitializeDisplayLayer
{
    [self reinitializeDisplayLayerKeepingFormatDesc:NO];
}

- (void)reinitializeDisplayLayerKeepingFormatDesc:(BOOL)keepFormatDesc
{
    AVSampleBufferDisplayLayer *oldLayer = displayLayer;
    AVSampleBufferDisplayLayer *newLayer = [[AVSampleBufferDisplayLayer alloc] init];
    newLayer.backgroundColor = [UIColor blackColor].CGColor;
    newLayer.videoGravity = AVLayerVideoGravityResize;

    // Hide the layer until we successfully enqueue an IDR frame. This ensures we
    // can see the loading progress label as the stream is starting.
    newLayer.hidden = YES;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    displayLayer = newLayer;
    [self layoutVideoLayer];

    if (oldLayer != nil) {
        // Replace first, then immediately release queued frames and the old decoder session.
        [_view.layer replaceSublayer:oldLayer with:newLayer];
        [oldLayer flushAndRemoveImage];
    }
    else {
        [_view.layer addSublayer:newLayer];
    }
    [CATransaction commit];

    if (!keepFormatDesc && formatDesc != nil) {
        CFRelease(formatDesc);
        formatDesc = nil;
    }
}

- (id)initWithView:(StreamView*)view callbacks:(id<ConnectionCallbacks>)callbacks streamAspectRatio:(float)aspectRatio useFramePacing:(BOOL)useFramePacing
{
    self = [super init];
    
    _view = view;
#if !TARGET_OS_TV
    __weak typeof(self) weakSelf = self;
    dispatch_block_t layoutBlock = ^{ [weakSelf layoutVideoLayer]; };
    _installedVideoLayoutChanged = layoutBlock;
    _view.videoLayoutChanged = layoutBlock;
#endif
    _callbacks = callbacks;
    _streamAspectRatio = aspectRatio;
    framePacing = useFramePacing;
    _hdrLock = OS_UNFAIR_LOCK_INIT;
    atomic_init(&frameRate, 0);
    atomic_init(&_backgroundPaused, NO);
    atomic_init(&_needsIdrAfterResume, NO);
    atomic_init(&_stopped, NO);

    parameterSetBuffers = [[NSMutableArray alloc] init];

    [self reinitializeDisplayLayer];

    return self;
}

- (BOOL)isBackgroundPaused
{
    return atomic_load(&_backgroundPaused);
}

- (void)pauseForBackground
{
    atomic_store(&_backgroundPaused, YES);
    atomic_store(&_needsIdrAfterResume, YES);
    void (^pauseMain)(void) = ^{
        self->_displayLink.paused = YES;
        [self clearParameterSetBuffers];
    };
    if ([NSThread isMainThread]) {
        pauseMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), pauseMain);
    }
}

- (void)resumeFromBackground
{
    void (^resumeMain)(void) = ^{
        if (atomic_load(&self->_stopped)) {
            return;
        }
        if (self->displayLayer == nil || self->displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            [self reinitializeDisplayLayer];
        } else {
            [self->displayLayer flush];
        }
        [self clearParameterSetBuffers];
        atomic_store(&self->_needsIdrAfterResume, YES);
        atomic_store(&self->_backgroundPaused, NO);
        self->_displayLink.paused = NO;
        LiRequestIdrFrame();
    };
    if ([NSThread isMainThread]) {
        resumeMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), resumeMain);
    }
}

- (void)setupWithVideoFormat:(int)videoFormat width:(int)videoWidth height:(int)videoHeight frameRate:(int)frameRate
{
    self->videoFormat = videoFormat;
    atomic_store(&self->frameRate, frameRate);
    _videoWidth = videoWidth;
    _videoHeight = videoHeight;
}

- (void)updateFrameRate:(int)newFrameRate {
    if (newFrameRate <= 0 || atomic_load(&self->frameRate) == newFrameRate) return;
    atomic_store(&self->frameRate, newFrameRate);
    if ([NSThread isMainThread]) {
        [self updateDisplayFrameRate];
    } else {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf updateDisplayFrameRate];
        });
    }
}

- (void)updateDisplayFrameRate {
    if (_displayLink == nil) return;
    int targetRate = atomic_load(&self->frameRate);
    if (targetRate <= 0) return;
    NSInteger maximum = _view.window.windowScene.screen.maximumFramesPerSecond;
    float displayRate = maximum > 0 ? MIN(targetRate, maximum) : targetRate;
    if (@available(iOS 15.0, tvOS 15.0, *)) {
        // Use an exact rate when it evenly divides the display maximum (30/60/120 on 120Hz ProMotion).
        // For non-divisors such as 90 FPS on 120Hz, allow up to the display maximum so CoreAnimation
        // does not lock down to 60Hz.
        NSInteger roundedRate = (NSInteger)llroundf(displayRate);
        float maxRangeRate = (maximum > roundedRate && roundedRate > 0 && (maximum % roundedRate) != 0)
            ? (float)maximum
            : displayRate;
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(displayRate, maxRangeRate, displayRate);
    }
    else {
        _displayLink.preferredFramesPerSecond = displayRate;
    }
}

- (void)start
{
    if (atomic_load(&_stopped)) {
        return;
    }
    void (^startMain)(void) = ^{
        if (atomic_load(&self->_stopped) || self->_displayLink != nil) {
            return;
        }
        if (@available(iOS 27.0, tvOS 27.0, *)) {
            self->_displayLink = [self->_view.window.windowScene displayLinkWithTarget:self selector:@selector(displayLinkCallback:)];
        }
        if (self->_displayLink == nil) {
            self->_displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkCallback:)];
        }
        [self updateDisplayFrameRate];
        self->_displayLink.paused = atomic_load(&self->_backgroundPaused);
        [self->_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    };
    if ([NSThread isMainThread]) {
        startMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), startMain);
    }
}

// TODO: Refactor this
int DrSubmitDecodeUnit(PDECODE_UNIT decodeUnit);

- (void)displayLinkCallback:(CADisplayLink *)sender
{
    VIDEO_FRAME_HANDLE handle;
    PDECODE_UNIT du;
    
    while (LiPollNextVideoFrame(&handle, &du)) {
        LiCompleteVideoFrame(handle, DrSubmitDecodeUnit(du));
        
        if (framePacing) {
            // Calculate the actual display refresh rate
            double displayRefreshRate = 1 / (_displayLink.targetTimestamp - _displayLink.timestamp);
            
            // Only pace frames if the display refresh rate is >= 90% of our stream frame rate.
            // Battery saver, accessibility settings, or device thermals can cause the actual
            // refresh rate of the display to drop below the physical maximum.
            if (displayRefreshRate >= atomic_load(&frameRate) * 0.9f) {
                // Keep one pending frame to smooth out gaps due to
                // network jitter at the cost of 1 frame of latency
                if (LiGetPendingVideoFrames() == 1) {
                    break;
                }
            }
        }
    }
}

- (void)stop
{
    atomic_store(&_stopped, YES);
    void (^cleanupMain)(void) = ^{
        [self->_displayLink invalidate];
        self->_displayLink = nil;
#if !TARGET_OS_TV
        if (self->_installedVideoLayoutChanged != nil &&
            self->_view.videoLayoutChanged == self->_installedVideoLayoutChanged) {
            self->_view.videoLayoutChanged = nil;
        }
        self->_installedVideoLayoutChanged = nil;
#endif
        if (self->displayLayer != nil) {
            [self->displayLayer flushAndRemoveImage];
            [self->displayLayer removeFromSuperlayer];
            self->displayLayer = nil;
        }
        [self clearParameterSetBuffers];
        if (self->formatDesc != NULL) {
            CFRelease(self->formatDesc);
            self->formatDesc = NULL;
        }
    };
    if ([NSThread isMainThread]) {
        cleanupMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), cleanupMain);
    }
}

- (void)dealloc
{
    if (formatDesc != NULL) {
        CFRelease(formatDesc);
        formatDesc = NULL;
    }
    if (displayLayer != nil) {
        AVSampleBufferDisplayLayer *layerToRemove = displayLayer;
        displayLayer = nil;
        if ([NSThread isMainThread]) {
            [layerToRemove flushAndRemoveImage];
            [layerToRemove removeFromSuperlayer];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [layerToRemove flushAndRemoveImage];
                [layerToRemove removeFromSuperlayer];
            });
        }
    }
}

#define NALU_START_PREFIX_SIZE 3
#define NAL_LENGTH_PREFIX_SIZE 4

- (void)updateAnnexBBufferForRange:(CMBlockBufferRef)frameBuffer dataBlock:(CMBlockBufferRef)dataBuffer offset:(int)offset length:(int)nalLength
{
    OSStatus status;
    size_t oldOffset = CMBlockBufferGetDataLength(frameBuffer);
    
    // Append a 4 byte buffer to the frame block for the length prefix
    status = CMBlockBufferAppendMemoryBlock(frameBuffer, NULL,
                                            NAL_LENGTH_PREFIX_SIZE,
                                            kCFAllocatorDefault, NULL, 0,
                                            NAL_LENGTH_PREFIX_SIZE, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendMemoryBlock failed: %d", (int)status);
        return;
    }
    
    // Write the length prefix to the new buffer
    const int dataLength = nalLength - NALU_START_PREFIX_SIZE;
    const uint8_t lengthBytes[] = {(uint8_t)(dataLength >> 24), (uint8_t)(dataLength >> 16),
        (uint8_t)(dataLength >> 8), (uint8_t)dataLength};
    status = CMBlockBufferReplaceDataBytes(lengthBytes, frameBuffer,
                                           oldOffset, NAL_LENGTH_PREFIX_SIZE);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferReplaceDataBytes failed: %d", (int)status);
        return;
    }
    
    // Attach the data buffer to the frame buffer by reference
    status = CMBlockBufferAppendBufferReference(frameBuffer, dataBuffer, offset + NALU_START_PREFIX_SIZE, dataLength, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
        return;
    }
}

- (NSData*)getAv1CodecConfigurationBox:(NSData*)frameData  {
    AVIOContext* ioctx = NULL;
    int err;
    
    err = avio_open_dyn_buf(&ioctx);
    if (err < 0) {
        Log(LOG_E, @"avio_open_dyn_buf() failed: %d", err);
        return nil;
    }

    // Submit the IDR frame to write the av1C blob
    err = ff_isom_write_av1c(ioctx, (uint8_t*)frameData.bytes, (int)frameData.length, 1);
    if (err < 0) {
        Log(LOG_E, @"ff_isom_write_av1c() failed: %d", err);
        // Fall-through to close and free buffer
    }
    
    // Close the dynbuf and get the underlying buffer back (which we must free)
    uint8_t* av1cBuf = NULL;
    int av1cBufLen = avio_close_dyn_buf(ioctx, &av1cBuf);
    
    Log(LOG_I, @"av1C block is %d bytes", av1cBufLen);
    
    // Only return data if ff_isom_write_av1c() was successful
    NSData* data = nil;
    if (err >= 0 && av1cBufLen > 0) {
        data = [NSData dataWithBytes:av1cBuf length:av1cBufLen];
    }
    else {
        data = nil;
    }
    
    av_free(av1cBuf);
    return data;
}

// Much of this logic comes from Chrome
- (CMVideoFormatDescriptionRef)createAV1FormatDescriptionForIDRFrame:(NSData*)frameData {
    NSMutableDictionary* extensions = [[NSMutableDictionary alloc] init];

    CodedBitstreamContext* cbsCtx = NULL;
    int err = ff_cbs_init(&cbsCtx, AV_CODEC_ID_AV1, NULL);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_init() failed: %d", err);
        return nil;
    }
    
    AVPacket avPacket = {};
    avPacket.data = (uint8_t*)frameData.bytes;
    avPacket.size = (int)frameData.length;
    
    // Read the sequence header OBU
    CodedBitstreamFragment cbsFrag = {};
    err = ff_cbs_read_packet(cbsCtx, &cbsFrag, &avPacket);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_read_packet() failed: %d", err);
        ff_cbs_close(&cbsCtx);
        return nil;
    }
    
#define SET_CFSTR_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (__bridge NSString*)(value)
#define SET_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (value)

    SET_EXTENSION(kCMFormatDescriptionExtension_FormatName, @"av01");
    
    // We use the value for YUV without alpha, same as Chrome
    // https://developer.apple.com/library/archive/qa/qa1183/_index.html
    SET_EXTENSION(kCMFormatDescriptionExtension_Depth, @24);
    
    CodedBitstreamAV1Context* bitstreamCtx = (CodedBitstreamAV1Context*)cbsCtx->priv_data;
    AV1RawSequenceHeader* seqHeader = bitstreamCtx->sequence_header;
    if (seqHeader == NULL) {
        Log(LOG_E, @"AV1 sequence header not found in IDR frame!");
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return nil;
    }
    
    switch (seqHeader->color_config.color_primaries) {
        case 1: // CP_BT_709
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
            break;
            
        case 6: // CP_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_SMPTE_C);
            break;
            
        case 9: // CP_BT_2020
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_2020);
            break;
            
        default:
            Log(LOG_W, @"Unsupported color_primaries value: %d", seqHeader->color_config.color_primaries);
            break;
    }
    
    switch (seqHeader->color_config.transfer_characteristics) {
        case 1: // TC_BT_709
        case 6: // TC_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_709_2);
            break;
            
        case 7: // TC_SMPTE_240
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_240M_1995);
            break;
            
        case 8: // TC_LINEAR
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_Linear);
            break;
            
        case 14: // TC_BT_2020_10_BIT
        case 15: // TC_BT_2020_12_BIT
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2020);
            break;
            
        case 16: // TC_SMPTE_2084
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ);
            break;
            
        case 17: // TC_HLG
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG);
            break;
            
        default:
            Log(LOG_W, @"Unsupported transfer_characteristics value: %d", seqHeader->color_config.transfer_characteristics);
            break;
    }
    
    switch (seqHeader->color_config.matrix_coefficients) {
        case 1: // MC_BT_709
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
            break;
            
        case 6: // MC_BT_601
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4);
            break;
            
        case 7: // MC_SMPTE_240
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995);
            break;
            
        case 9: // MC_BT_2020_NCL
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_2020);
            break;
            
        default:
            Log(LOG_W, @"Unsupported matrix_coefficients value: %d", seqHeader->color_config.matrix_coefficients);
            break;
    }
    
    SET_EXTENSION(kCMFormatDescriptionExtension_FullRangeVideo, @(seqHeader->color_config.color_range == 1));
    
    // Progressive content
    SET_EXTENSION(kCMFormatDescriptionExtension_FieldCount, @(1));
    
    switch (seqHeader->color_config.chroma_sample_position) {
        case 1: // CSP_VERTICAL
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_Left);
            break;
            
        case 2: // CSP_COLOCATED
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_TopLeft);
            break;
            
        default:
            Log(LOG_W, @"Unsupported chroma_sample_position value: %d", seqHeader->color_config.chroma_sample_position);
            break;
    }
    
    os_unfair_lock_lock(&_hdrLock);
    NSData *localCll = contentLightLevelInfo;
    NSData *localMdcv = masteringDisplayColorVolume;
    os_unfair_lock_unlock(&_hdrLock);

    if (localCll) {
        SET_EXTENSION(kCMFormatDescriptionExtension_ContentLightLevelInfo, localCll);
    }
    
    if (localMdcv) {
        SET_EXTENSION(kCMFormatDescriptionExtension_MasteringDisplayColorVolume, localMdcv);
    }
    
    // Referenced the VP9 code in Chrome that performs a similar function
    // https://source.chromium.org/chromium/chromium/src/+/main:media/gpu/mac/vt_config_util.mm;drc=977dc02c431b4979e34c7792bc3d646f649dacb4;l=155
    extensions[(__bridge NSString*)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] =
    @{
        @"av1C" : [self getAv1CodecConfigurationBox:frameData],
    };
    extensions[@"BitsPerComponent"] = @(bitstreamCtx->bit_depth);
    
#undef SET_EXTENSION
#undef SET_CFSTR_EXTENSION
    
    // AV1 doesn't have a special format description function like H.264 and HEVC have, so we just use the generic one
    CMVideoFormatDescriptionRef formatDesc = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCMVideoCodecType_AV1,
                                                     bitstreamCtx->frame_width, bitstreamCtx->frame_height,
                                                     (__bridge CFDictionaryRef)extensions,
                                                     &formatDesc);
    if (status != noErr) {
        Log(LOG_E, @"Failed to create AV1 format description: %d", (int)status);
        formatDesc = NULL;
    }
    
    ff_cbs_fragment_free(&cbsFrag);
    ff_cbs_close(&cbsCtx);
    return formatDesc;
}

// This function must free data for bufferType == BUFFER_TYPE_PICDATA
- (int)submitDecodeBuffer:(unsigned char *)data length:(int)length bufferType:(int)bufferType decodeUnit:(PDECODE_UNIT)du
{
    OSStatus status;

    if (atomic_load(&_stopped) || atomic_load(&_backgroundPaused)) {
        [self clearParameterSetBuffers];
        if (bufferType == BUFFER_TYPE_PICDATA && data != NULL) {
            free(data);
        }
        return DR_OK;
    }

    if (atomic_load(&_needsIdrAfterResume)) {
        if (du->frameType == FRAME_TYPE_IDR) {
            if (bufferType == BUFFER_TYPE_PICDATA) {
                atomic_store(&_needsIdrAfterResume, NO);
            }
        } else {
            [self clearParameterSetBuffers];
            if (bufferType == BUFFER_TYPE_PICDATA && data != NULL) {
                free(data);
            }
            return DR_NEED_IDR;
        }
    }

    // Check for previous decoder errors on non-IDR frames immediately.
    // For IDR picture data, we rebuild formatDesc first so we can immediately
    // feed the new IDR into a freshly replaced display layer without dropping it.
    if (du->frameType != FRAME_TYPE_IDR &&
        (displayLayer == nil || displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed)) {
        Log(LOG_E, @"Display layer rendering failed on frame %d: %@", du->frameNumber, displayLayer.error);
        [self reinitializeDisplayLayerKeepingFormatDesc:NO];
        [self clearParameterSetBuffers];
        if (bufferType == BUFFER_TYPE_PICDATA && data != NULL) {
            free(data);
        }
        return DR_NEED_IDR;
    }

    // Construct a new format description object each time we receive an IDR frame
    if (du->frameType == FRAME_TYPE_IDR) {
        if (bufferType != BUFFER_TYPE_PICDATA) {
            if (bufferType == BUFFER_TYPE_VPS || bufferType == BUFFER_TYPE_SPS || bufferType == BUFFER_TYPE_PPS) {
                if (SLVideoShouldResetParameterSets(_hasParamSetFrameNumber, _paramSetFrameNumber, du->frameNumber)) {
                    Log(LOG_W, @"Clearing stale parameter sets from frame %d before frame %d",
                        _paramSetFrameNumber, du->frameNumber);
                    [self clearParameterSetBuffers];
                }
                int startLen = SLVideoParameterSetStartCodeLength(data, length);
                if (startLen > 0) {
                    _hasParamSetFrameNumber = YES;
                    _paramSetFrameNumber = du->frameNumber;
                    [parameterSetBuffers addObject:[NSData dataWithBytes:&data[startLen] length:length - startLen]];
                } else {
                    Log(LOG_W, @"Ignoring malformed parameter set NALU (type=%d, len=%d)", bufferType, length);
                }
            }
            
            // Data is NOT to be freed here. It's a direct usage of the caller's buffer.
            
            // No frame data to submit for these NALUs
            return DR_OK;
        }
        
        // Create the new format description when we get the first picture data buffer of an IDR frame.
        // This is the only way we know that there is no more CSD for this frame.
        //
        // NB: This logic depends on the fact that we submit all picture data in one buffer!
        if ((videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) &&
            !SLVideoHasParameterSets([parameterSetBuffers count])) {
            Log(LOG_W, @"Received IDR frame %d without parameter sets; requesting new IDR", du->frameNumber);
            [self clearParameterSetBuffers];
            free(data);
            return DR_NEED_IDR;
        }

        CMVideoFormatDescriptionRef newFormatDesc = NULL;
        if (videoFormat & VIDEO_FORMAT_MASK_H264) {
            // Construct parameter set arrays for the format description
            size_t parameterSetCount = [parameterSetBuffers count];
            const uint8_t* parameterSetPointers[parameterSetCount];
            size_t parameterSetSizes[parameterSetCount];
            for (size_t i = 0; i < parameterSetCount; i++) {
                NSData* parameterSet = parameterSetBuffers[i];
                parameterSetPointers[i] = parameterSet.bytes;
                parameterSetSizes[i] = parameterSet.length;
            }
            
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                         parameterSetCount,
                                                                         parameterSetPointers,
                                                                         parameterSetSizes,
                                                                         NAL_LENGTH_PREFIX_SIZE,
                                                                         &newFormatDesc);
            if (status != noErr) {
                Log(LOG_E, @"Failed to create H264 format description (params=%zu): %d", parameterSetCount, (int)status);
                newFormatDesc = NULL;
            } else {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(newFormatDesc);
                Log(LOG_I, @"Constructing new H264 format description (%dx%d, params=%zu)", dims.width, dims.height, parameterSetCount);
            }
            
            // Free parameter set buffers after submission
            [self clearParameterSetBuffers];
        }
        else if (videoFormat & VIDEO_FORMAT_MASK_H265) {
            // Construct parameter set arrays for the format description
            size_t parameterSetCount = [parameterSetBuffers count];
            const uint8_t* parameterSetPointers[parameterSetCount];
            size_t parameterSetSizes[parameterSetCount];
            for (size_t i = 0; i < parameterSetCount; i++) {
                NSData* parameterSet = parameterSetBuffers[i];
                parameterSetPointers[i] = parameterSet.bytes;
                parameterSetSizes[i] = parameterSet.length;
            }
            
            NSMutableDictionary* videoFormatParams = [[NSMutableDictionary alloc] init];

            os_unfair_lock_lock(&_hdrLock);
            NSData *localCll = contentLightLevelInfo;
            NSData *localMdcv = masteringDisplayColorVolume;
            os_unfair_lock_unlock(&_hdrLock);

            if (localCll) {
                [videoFormatParams setObject:localCll forKey:(__bridge NSString*)kCMFormatDescriptionExtension_ContentLightLevelInfo];
            }
            
            if (localMdcv) {
                [videoFormatParams setObject:localMdcv forKey:(__bridge NSString*)kCMFormatDescriptionExtension_MasteringDisplayColorVolume];
            }
            
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
                                                                         parameterSetCount,
                                                                         parameterSetPointers,
                                                                         parameterSetSizes,
                                                                         NAL_LENGTH_PREFIX_SIZE,
                                                                         (__bridge CFDictionaryRef)videoFormatParams,
                                                                         &newFormatDesc);
            
            if (status != noErr) {
                Log(LOG_E, @"Failed to create HEVC format description (params=%zu): %d", parameterSetCount, (int)status);
                newFormatDesc = NULL;
            } else {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(newFormatDesc);
                Log(LOG_I, @"Constructing new HEVC format description (%dx%d, params=%zu)", dims.width, dims.height, parameterSetCount);
            }
            
            // Free parameter set buffers after submission
            [self clearParameterSetBuffers];
        }
        else if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
            NSData* fullFrameData = [NSData dataWithBytesNoCopy:data length:length freeWhenDone:NO];
            
            Log(LOG_I, @"Constructing new AV1 format description");
            newFormatDesc = [self createAV1FormatDescriptionForIDRFrame:fullFrameData];
            [self clearParameterSetBuffers];
        }
        else {
            // Unsupported codec!
            abort();
        }

        // Always replace the previous format description so a failed rebuild forces a fresh IDR.
        if (formatDesc != NULL) {
            CFRelease(formatDesc);
        }
        formatDesc = newFormatDesc;
    }
    
    if (formatDesc == NULL) {
        // Can't decode if we haven't gotten our parameter sets yet
        free(data);
        return DR_NEED_IDR;
    }

    if (du->frameType == FRAME_TYPE_IDR) {
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(formatDesc);
        BOOL layerFailed = (displayLayer == nil || displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed);
        BOOL sizeChanged = (dimensions.width > 0 && dimensions.height > 0 &&
                            (dimensions.width != _videoWidth || dimensions.height != _videoHeight));
        if (SLVideoShouldReinitializeDisplayLayer(_videoWidth, _videoHeight, dimensions.width, dimensions.height, layerFailed)) {
            Log(LOG_I, @"Reinitializing display layer: %dx%d -> %dx%d (failed=%d, error=%@)",
                _videoWidth, _videoHeight, dimensions.width, dimensions.height,
                (int)layerFailed, displayLayer.error);
            if (dimensions.width > 0 && dimensions.height > 0) {
                _videoWidth = dimensions.width;
                _videoHeight = dimensions.height;
                _streamAspectRatio = (float)dimensions.width / dimensions.height;
            }
            [self reinitializeDisplayLayerKeepingFormatDesc:YES];
            if (sizeChanged && [_callbacks respondsToSelector:@selector(videoSizeChangedWithWidth:height:)]) {
                [_callbacks videoSizeChangedWithWidth:dimensions.width height:dimensions.height];
            }
        }
    }

    BOOL needsFlush = NO;
    if (@available(iOS 17.0, tvOS 17.0, *)) {
        needsFlush = displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        needsFlush = displayLayer.requiresFlushToResumeDecoding;
#pragma clang diagnostic pop
    }
    if (needsFlush) {
        Log(LOG_I, @"Flushing display layer to resume decoding (requiresFlush=1, idr=%d)", du->frameType == FRAME_TYPE_IDR);
        [displayLayer flush];
        if (du->frameType != FRAME_TYPE_IDR) {
            free(data);
            return DR_NEED_IDR;
        }
    }
    
    // Now we're decoding actual frame data here
    CMBlockBufferRef frameBlockBuffer;
    CMBlockBufferRef dataBlockBuffer;
    
    status = CMBlockBufferCreateWithMemoryBlock(NULL, data, length, kCFAllocatorDefault, NULL, 0, length, 0, &dataBlockBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateWithMemoryBlock failed: %d", (int)status);
        free(data);
        return DR_NEED_IDR;
    }
    
    // From now on, CMBlockBuffer owns the data pointer and will free it when it's dereferenced
    
    status = CMBlockBufferCreateEmpty(NULL, 0, 0, &frameBlockBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateEmpty failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        return DR_NEED_IDR;
    }
    
    // H.264 and HEVC formats require NAL prefix fixups from Annex B to length-delimited
    if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) {
        int lastOffset = -1;
        for (int i = 0; i < length - NALU_START_PREFIX_SIZE; i++) {
            // Search for a NALU
            if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1) {
                // It's the start of a new NALU
                if (lastOffset != -1) {
                    // We've seen a start before this so enqueue that NALU
                    [self updateAnnexBBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:i - lastOffset];
                }
                
                lastOffset = i;
            }
        }
        
        if (lastOffset != -1) {
            // Enqueue the remaining data
            [self updateAnnexBBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:length - lastOffset];
        }
    }
    else {
        // For formats that require no length-changing fixups, just append a reference to the raw data block
        status = CMBlockBufferAppendBufferReference(frameBlockBuffer, dataBlockBuffer, 0, length, 0);
        if (status != noErr) {
            Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
            return DR_NEED_IDR;
        }
    }
        
    CMSampleBufferRef sampleBuffer;
    
    CMSampleTimingInfo sampleTiming = {kCMTimeInvalid, CMTimeMake(du->presentationTimeUs, 1000000), kCMTimeInvalid};
    
    status = CMSampleBufferCreateReady(kCFAllocatorDefault,
                                  frameBlockBuffer,
                                  formatDesc, 1, 1,
                                  &sampleTiming, 0, NULL,
                                  &sampleBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMSampleBufferCreate failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        CFRelease(frameBlockBuffer);
        return DR_NEED_IDR;
    }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    if (attachments != NULL && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }

    // Enqueue the next frame
    [self->displayLayer enqueueSampleBuffer:sampleBuffer];

    if (self->displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        Log(LOG_E, @"Display layer failed after enqueue (frame=%d, idr=%d, %dx%d): %@",
            du->frameNumber, du->frameType == FRAME_TYPE_IDR, _videoWidth, _videoHeight, self->displayLayer.error);
        [self reinitializeDisplayLayerKeepingFormatDesc:NO];
        [self clearParameterSetBuffers];
        CFRelease(dataBlockBuffer);
        CFRelease(frameBlockBuffer);
        CFRelease(sampleBuffer);
        return DR_NEED_IDR;
    }
    
    if (du->frameType == FRAME_TYPE_IDR) {
        // Ensure the layer is visible now without an implicit fade animation.
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self->displayLayer.hidden = NO;
        [CATransaction commit];
        
        // Tell our parent VC to hide the progress indicator
        [self->_callbacks videoContentShown];
    }
    
    // Dereference the buffers
    CFRelease(dataBlockBuffer);
    CFRelease(frameBlockBuffer);
    CFRelease(sampleBuffer);
    
    return DR_OK;
}

- (void)setHdrMode:(BOOL)enabled {
    SS_HDR_METADATA hdrMetadata;

    BOOL hasMetadata = enabled && LiGetHdrMetadata(&hdrMetadata);
    NSData *newMdcv = nil;
    NSData *newCll = nil;

    if (hasMetadata && hdrMetadata.displayPrimaries[0].x != 0 && hdrMetadata.maxDisplayLuminance != 0) {
        // This data is all in big-endian
        struct {
          vector_ushort2 primaries[3];
          vector_ushort2 white_point;
          uint32_t luminance_max;
          uint32_t luminance_min;
        } __attribute__((packed, aligned(4))) mdcv;

        // mdcv is in GBR order while SS_HDR_METADATA is in RGB order
        mdcv.primaries[0].x = __builtin_bswap16(hdrMetadata.displayPrimaries[1].x);
        mdcv.primaries[0].y = __builtin_bswap16(hdrMetadata.displayPrimaries[1].y);
        mdcv.primaries[1].x = __builtin_bswap16(hdrMetadata.displayPrimaries[2].x);
        mdcv.primaries[1].y = __builtin_bswap16(hdrMetadata.displayPrimaries[2].y);
        mdcv.primaries[2].x = __builtin_bswap16(hdrMetadata.displayPrimaries[0].x);
        mdcv.primaries[2].y = __builtin_bswap16(hdrMetadata.displayPrimaries[0].y);

        mdcv.white_point.x = __builtin_bswap16(hdrMetadata.whitePoint.x);
        mdcv.white_point.y = __builtin_bswap16(hdrMetadata.whitePoint.y);

        // These luminance values are in 10000ths of a nit
        mdcv.luminance_max = __builtin_bswap32((uint32_t)hdrMetadata.maxDisplayLuminance * 10000);
        mdcv.luminance_min = __builtin_bswap32(hdrMetadata.minDisplayLuminance);

        newMdcv = [NSData dataWithBytes:&mdcv length:sizeof(mdcv)];
    }

    if (hasMetadata && hdrMetadata.maxContentLightLevel != 0 && hdrMetadata.maxFrameAverageLightLevel != 0) {
        // This data is all in big-endian
        struct {
            uint16_t max_content_light_level;
            uint16_t max_frame_average_light_level;
        } __attribute__((packed, aligned(2))) cll;

        cll.max_content_light_level = __builtin_bswap16(hdrMetadata.maxContentLightLevel);
        cll.max_frame_average_light_level = __builtin_bswap16(hdrMetadata.maxFrameAverageLightLevel);

        newCll = [NSData dataWithBytes:&cll length:sizeof(cll)];
    }

    BOOL hdrChanged = NO;
    os_unfair_lock_lock(&_hdrLock);
    if (_hdrModeEnabled != enabled) {
        _hdrModeEnabled = enabled;
        hdrChanged = YES;
    }
    if ((newMdcv == nil) != (masteringDisplayColorVolume == nil) ||
        (newMdcv != nil && ![newMdcv isEqualToData:masteringDisplayColorVolume])) {
        masteringDisplayColorVolume = newMdcv;
        hdrChanged = YES;
    }
    if ((newCll == nil) != (contentLightLevelInfo == nil) ||
        (newCll != nil && ![newCll isEqualToData:contentLightLevelInfo])) {
        contentLightLevelInfo = newCll;
        hdrChanged = YES;
    }
    os_unfair_lock_unlock(&_hdrLock);

    // If HDR state or metadata changed, request an IDR frame to re-create the CMVideoFormatDescription
    if (hdrChanged) {
        LiRequestIdrFrame();
    }
}

@end
