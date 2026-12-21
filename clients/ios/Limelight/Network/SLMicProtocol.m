/**
 * @file SLMicProtocol.m
 * @brief Cross-platform SideLantern microphone forwarding protocol, framing, and deterministic state machine.
 */

#import "SLMicProtocol.h"

const uint8_t SLMicProtocolVersion = 1;
const int SLMicSampleRateHz = 48000;
const int SLMicChannels = 1;
const int SLMicFrameDurationMs = 20;
const NSUInteger SLMicFrameSamples = 960;
const NSUInteger SLMicAudioHeaderBytes = 8;
const NSUInteger SLMicMaxOpusPacketBytes = 1500;
const int SLMicOpusBitrateBps = 32000;
const uint32_t SLMicDefaultHoldHintMs = 10000;
const NSTimeInterval SLMicPingIntervalSeconds = 5.0;

const uint8_t SLMicFlagVadSpeech = 0x01;
const uint8_t SLMicFlagDtxSilence = 0x02;
const uint8_t SLMicFlagEndOfUtterance = 0x04;

NSString * const SLMicModeDefaultsKey = @"SideLantern.MicForwarding.Mode";
NSString * const SLMicKeepBluetoothA2DPDefaultsKey = @"SideLantern.MicForwarding.KeepBluetoothA2DP";

static const NSTimeInterval SLMicFirstAutoBannerDurationSeconds = 4.0;

@interface SLMicControlMessage ()
@property (nonatomic, readwrite) SLMicControlMessageType type;
@property (nonatomic, readwrite) NSInteger protocolVersion;
@property (nonatomic, readwrite) NSInteger sampleRate;
@property (nonatomic, readwrite) NSInteger channels;
@property (nonatomic, readwrite) NSInteger frameMs;
@property (nonatomic, readwrite) BOOL driverReady;
@property (nonatomic, readwrite) BOOL hasDriverReady;
@property (nonatomic, readwrite) BOOL autoTrigger;
@property (nonatomic, readwrite) BOOL hasAutoTrigger;
@property (nonatomic, readwrite) BOOL demandActive;
@property (nonatomic, copy, readwrite, nullable) NSString *demandReason;
@property (nonatomic, readwrite) uint32_t holdHintMs;
@property (nonatomic, copy, readwrite, nullable) NSString *statusState;
@property (nonatomic, readwrite) uint64_t droppedFrames;
@property (nonatomic, readwrite) uint64_t timestampMs;
@end

@implementation SLMicControlMessage

+ (nullable instancetype)parseJSONString:(nullable NSString *)jsonString {
    if (jsonString.length == 0) {
        return nil;
    }
    NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    return [self parseJSONData:data];
}

+ (nullable instancetype)parseJSONData:(nullable NSData *)jsonData {
    if (jsonData.length == 0) {
        return nil;
    }
    NSError *error = nil;
    id raw = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&error];
    if (error != nil || ![raw isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    NSDictionary *dict = (NSDictionary *)raw;
    id typeObj = dict[@"type"];
    if (![typeObj isKindOfClass:NSString.class]) {
        return nil;
    }
    NSString *typeStr = (NSString *)typeObj;
    SLMicControlMessage *msg = [[SLMicControlMessage alloc] init];
    if ([typeStr isEqualToString:@"hello"]) {
        msg.type = SLMicControlMessageTypeHello;
        msg.protocolVersion = [dict[@"version"] respondsToSelector:@selector(integerValue)]
            ? [dict[@"version"] integerValue]
            : SLMicProtocolVersion;
        msg.sampleRate = [dict[@"sample_rate"] respondsToSelector:@selector(integerValue)]
            ? [dict[@"sample_rate"] integerValue]
            : SLMicSampleRateHz;
        msg.channels = [dict[@"channels"] respondsToSelector:@selector(integerValue)]
            ? [dict[@"channels"] integerValue]
            : SLMicChannels;
        msg.frameMs = [dict[@"frame_ms"] respondsToSelector:@selector(integerValue)]
            ? [dict[@"frame_ms"] integerValue]
            : SLMicFrameDurationMs;
        id driverReadyObj = dict[@"driver_ready"];
        if ([driverReadyObj respondsToSelector:@selector(boolValue)]) {
            msg.hasDriverReady = YES;
            msg.driverReady = [driverReadyObj boolValue];
        }
        id autoTriggerObj = dict[@"auto_trigger"];
        if ([autoTriggerObj respondsToSelector:@selector(boolValue)]) {
            msg.hasAutoTrigger = YES;
            msg.autoTrigger = [autoTriggerObj boolValue];
        }
    } else if ([typeStr isEqualToString:@"mic_demand"]) {
        msg.type = SLMicControlMessageTypeMicDemand;
        msg.demandActive = [dict[@"active"] respondsToSelector:@selector(boolValue)] && [dict[@"active"] boolValue];
        if ([dict[@"reason"] isKindOfClass:NSString.class]) {
            msg.demandReason = dict[@"reason"];
        }
        id holdObj = dict[@"hold_hint_ms"];
        if ([holdObj respondsToSelector:@selector(unsignedIntValue)]) {
            msg.holdHintMs = [holdObj unsignedIntValue];
        } else {
            msg.holdHintMs = SLMicDefaultHoldHintMs;
        }
    } else if ([typeStr isEqualToString:@"status"]) {
        msg.type = SLMicControlMessageTypeStatus;
        if ([dict[@"state"] isKindOfClass:NSString.class]) {
            msg.statusState = dict[@"state"];
        }
        if ([dict[@"dropped_frames"] respondsToSelector:@selector(unsignedLongLongValue)]) {
            msg.droppedFrames = [dict[@"dropped_frames"] unsignedLongLongValue];
        }
    } else if ([typeStr isEqualToString:@"pong"]) {
        msg.type = SLMicControlMessageTypePong;
        if ([dict[@"ts"] respondsToSelector:@selector(unsignedLongLongValue)]) {
            msg.timestampMs = [dict[@"ts"] unsignedLongLongValue];
        }
    } else {
        msg.type = SLMicControlMessageTypeUnknown;
    }
    return msg;
}

@end

@interface SLMicStatusSnapshot ()
@property (nonatomic, readwrite) BOOL supported;
@property (nonatomic, readwrite) BOOL hostEnabled;
@property (nonatomic, readwrite) BOOL driverReady;
@property (nonatomic, readwrite) BOOL autoTrigger;
@property (nonatomic, readwrite) BOOL wsConnected;
@property (nonatomic, readwrite) BOOL hostDemanded;
@property (nonatomic, readwrite) BOOL capturing;
@property (nonatomic, readwrite) BOOL muted;
@property (nonatomic, readwrite) BOOL permissionDenied;
@property (nonatomic, readwrite) BOOL firstAutoBanner;
@property (nonatomic, readwrite) float inputLevel;
@property (nonatomic, readwrite) SLMicMode mode;
@property (nonatomic, readwrite) SLMicUiState uiState;
@property (nonatomic, readwrite) SLMicErrorReason errorReason;
@end

@implementation SLMicStatusSnapshot

- (id)copyWithZone:(NSZone *)zone {
    SLMicStatusSnapshot *copy = [[SLMicStatusSnapshot allocWithZone:zone] init];
    copy.supported = self.supported;
    copy.hostEnabled = self.hostEnabled;
    copy.driverReady = self.driverReady;
    copy.autoTrigger = self.autoTrigger;
    copy.wsConnected = self.wsConnected;
    copy.hostDemanded = self.hostDemanded;
    copy.capturing = self.capturing;
    copy.muted = self.muted;
    copy.permissionDenied = self.permissionDenied;
    copy.firstAutoBanner = self.firstAutoBanner;
    copy.inputLevel = self.inputLevel;
    copy.mode = self.mode;
    copy.uiState = self.uiState;
    copy.errorReason = self.errorReason;
    return copy;
}

@end

@implementation SLMicStateMachine {
    BOOL _manualActive;
    BOOL _hostDemanded;
    BOOL _holdActive;
    NSTimeInterval _holdUntil;
    BOOL _firstAutoSeen;
    BOOL _firstAutoBanner;
    NSTimeInterval _firstAutoBannerUntil;
}

- (instancetype)init {
    return [self initWithInitialMode:SLMicModeAuto];
}

- (instancetype)initWithInitialMode:(SLMicMode)initialMode {
    self = [super init];
    if (self) {
        _mode = initialMode;
    }
    return self;
}

- (void)setSupported:(BOOL)supported
         hostEnabled:(BOOL)hostEnabled
         driverReady:(BOOL)driverReady
         autoTrigger:(BOOL)autoTrigger {
    _supported = supported;
    _hostEnabled = hostEnabled;
    _driverReady = driverReady;
    _autoTrigger = autoTrigger;
}

- (void)setWsConnected:(BOOL)connected {
    _wsConnected = connected;
    if (!connected) {
        _hostDemanded = NO;
        _holdActive = NO;
        _captureError = NO;
    }
}

- (void)setMode:(SLMicMode)mode {
    if (_mode == mode) {
        return;
    }
    _mode = mode;
    if (mode != SLMicModeManual) {
        _manualActive = NO;
    }
    if (mode != SLMicModeOff) {
        _muted = NO;
    }
}

- (void)toggleMuteOrManual {
    if (_mode == SLMicModeManual) {
        if (_muted) {
            _muted = NO;
            _manualActive = YES;
        } else {
            _manualActive = !_manualActive;
        }
        return;
    }
    if (_mode == SLMicModeOff) {
        _mode = SLMicModeManual;
        _muted = NO;
        _manualActive = YES;
        return;
    }
    _muted = !_muted;
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
}

- (void)setPermissionPending:(BOOL)pending {
    _permissionPending = pending;
}

- (void)setPermissionDenied:(BOOL)denied {
    _permissionDenied = denied;
    if (denied) {
        _permissionPending = NO;
    }
}

- (void)setCaptureError:(BOOL)failed {
    _captureError = failed;
}

- (void)onHostDemandActive:(BOOL)active holdHintMs:(uint32_t)holdHintMs atTime:(NSTimeInterval)now {
    BOOL wasDemanded = _hostDemanded;
    _hostDemanded = active;
    if (active) {
        _holdActive = NO;
    } else if (wasDemanded && holdHintMs > 0) {
        _holdActive = YES;
        _holdUntil = now + ((NSTimeInterval)holdHintMs / 1000.0);
    } else {
        _holdActive = NO;
    }
}

- (BOOL)evaluateCaptureAtTime:(NSTimeInterval)now {
    if (_holdActive && now >= _holdUntil) {
        _holdActive = NO;
    }
    if (_firstAutoBanner && now >= _firstAutoBannerUntil) {
        _firstAutoBanner = NO;
    }
    if (!_supported || !_hostEnabled || !_driverReady || !_wsConnected || _muted || _permissionDenied) {
        return NO;
    }
    switch (_mode) {
        case SLMicModeAuto:
            return _hostDemanded || _holdActive;
        case SLMicModeManual:
            return _manualActive;
        case SLMicModeOff:
            return NO;
    }
    return NO;
}

- (SLMicStatusSnapshot *)snapshotAtTime:(NSTimeInterval)now inputLevel:(float)inputLevel {
    BOOL wantCapture = [self evaluateCaptureAtTime:now];
    if (!wantCapture) {
        _captureError = NO;
    }
    BOOL capturing = wantCapture && !_captureError && !_permissionPending;
    if (capturing && _mode == SLMicModeAuto && !_firstAutoSeen) {
        _firstAutoSeen = YES;
        _firstAutoBanner = YES;
        _firstAutoBannerUntil = now + SLMicFirstAutoBannerDurationSeconds;
    }

    SLMicStatusSnapshot *snap = [[SLMicStatusSnapshot alloc] init];
    snap.supported = _supported;
    snap.hostEnabled = _hostEnabled;
    snap.driverReady = _driverReady;
    snap.autoTrigger = _autoTrigger;
    snap.wsConnected = _wsConnected;
    snap.hostDemanded = _hostDemanded;
    snap.capturing = capturing;
    snap.muted = _muted;
    snap.permissionDenied = _permissionDenied;
    snap.firstAutoBanner = _firstAutoBanner && capturing;
    float clampedLevel = inputLevel;
    if (!isfinite(clampedLevel) || clampedLevel < 0.0f) {
        clampedLevel = 0.0f;
    } else if (clampedLevel > 1.0f) {
        clampedLevel = 1.0f;
    }
    snap.inputLevel = capturing ? clampedLevel : 0.0f;
    snap.mode = _mode;

    if (!_supported) {
        snap.uiState = SLMicUiStateUnavailable;
        snap.errorReason = SLMicErrorReasonNone;
    } else if (!_hostEnabled || _mode == SLMicModeOff) {
        snap.uiState = SLMicUiStateDisabled;
        snap.errorReason = SLMicErrorReasonNone;
    } else if (!_driverReady) {
        snap.uiState = SLMicUiStateDriverMissing;
        snap.errorReason = SLMicErrorReasonNone;
    } else if (_permissionDenied) {
        snap.uiState = SLMicUiStateError;
        snap.errorReason = SLMicErrorReasonPermissionDenied;
    } else if (_muted && (_hostDemanded || _holdActive || _mode == SLMicModeManual)) {
        snap.uiState = SLMicUiStateMuted;
        snap.errorReason = SLMicErrorReasonNone;
    } else if (wantCapture && _captureError) {
        snap.uiState = SLMicUiStateError;
        snap.errorReason = SLMicErrorReasonCaptureFailed;
    } else if (capturing) {
        snap.uiState = (_mode == SLMicModeManual) ? SLMicUiStateManualActive : SLMicUiStateDemandedActive;
        snap.errorReason = SLMicErrorReasonNone;
    } else {
        snap.uiState = SLMicUiStateIdle;
        snap.errorReason = SLMicErrorReasonNone;
    }

    return snap;
}

@end

@implementation SLMicProtocol

+ (SLMicMode)modeFromString:(nullable NSString *)text {
    return SLMicModeFromString(text);
}

+ (NSString *)modeToString:(SLMicMode)mode {
    return SLMicModeToString(mode);
}

+ (nullable NSURL *)webSocketURLFromBaseURL:(nullable NSURL *)baseHTTPSURL {
    return SLMicWebSocketURLFromBaseURL(baseHTTPSURL);
}

+ (NSData *)buildAudioFrameWithFlags:(uint8_t)flags
                            sequence:(uint16_t)sequence
                         timestampMs:(uint32_t)timestampMs
                         opusPayload:(nullable NSData *)opusPayload {
    return SLMicBuildAudioFrame(flags, sequence, timestampMs, opusPayload);
}

+ (BOOL)parseAudioFrame:(nullable NSData *)frameData
              headerOut:(SLMicAudioFrameHeader * _Nullable)headerOut
         opusPayloadOut:(NSData * _Nullable * _Nullable)opusPayloadOut {
    return SLMicParseAudioFrame(frameData, headerOut, opusPayloadOut);
}

+ (NSString *)buildMicStateJSONWithCapturing:(BOOL)capturing mode:(SLMicMode)mode {
    return SLMicBuildMicStateJSON(capturing, mode);
}

+ (NSString *)buildPingJSONWithTimestampMs:(uint64_t)timestampMs {
    return SLMicBuildPingJSON(timestampMs);
}

+ (SLMicMode)loadModePreference:(nullable NSUserDefaults *)defaults {
    return SLMicLoadModePreference(defaults);
}

+ (void)saveModePreference:(SLMicMode)mode defaults:(nullable NSUserDefaults *)defaults {
    SLMicSaveModePreference(mode, defaults);
}

+ (BOOL)loadKeepBluetoothA2DPPreference:(nullable NSUserDefaults *)defaults {
    return SLMicLoadKeepBluetoothA2DPPreference(defaults);
}

+ (void)saveKeepBluetoothA2DPPreference:(BOOL)keepA2DP defaults:(nullable NSUserDefaults *)defaults {
    SLMicSaveKeepBluetoothA2DPPreference(keepA2DP, defaults);
}

@end

SLMicMode SLMicModeFromString(NSString * _Nullable text) {
    NSString *lower = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if ([lower isEqualToString:@"manual"] || [lower isEqualToString:@"ptt"]) {
        return SLMicModeManual;
    }
    if ([lower isEqualToString:@"off"] || [lower isEqualToString:@"disabled"]) {
        return SLMicModeOff;
    }
    return SLMicModeAuto;
}

NSString *SLMicModeToString(SLMicMode mode) {
    switch (mode) {
        case SLMicModeAuto:
            return @"auto";
        case SLMicModeManual:
            return @"manual";
        case SLMicModeOff:
            return @"off";
    }
    return @"auto";
}

NSURL * _Nullable SLMicWebSocketURLFromBaseURL(NSURL * _Nullable baseHTTPSURL) {
    if (baseHTTPSURL == nil || baseHTTPSURL.host.length == 0) {
        return nil;
    }
    NSURLComponents *components = [NSURLComponents componentsWithURL:baseHTTPSURL resolvingAgainstBaseURL:NO];
    if (components == nil) {
        return nil;
    }
    NSString *scheme = components.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"] && ![scheme isEqualToString:@"wss"]) {
        return nil;
    }
    components.scheme = @"wss";
    components.path = @"/sidelantern/v1/mic";
    components.query = nil;
    components.fragment = nil;
    return components.URL;
}

NSData *SLMicBuildAudioFrame(uint8_t flags,
                             uint16_t sequence,
                             uint32_t timestampMs,
                             NSData * _Nullable opusPayload) {
    NSMutableData *out = [NSMutableData dataWithCapacity:SLMicAudioHeaderBytes + opusPayload.length];
    uint8_t header[8];
    header[0] = (uint8_t)(((SLMicProtocolVersion & 0x0FU) << 4) | (flags & 0x0FU));
    header[1] = 0;
    header[2] = (uint8_t)((sequence >> 8) & 0xFFU);
    header[3] = (uint8_t)(sequence & 0xFFU);
    header[4] = (uint8_t)((timestampMs >> 24) & 0xFFU);
    header[5] = (uint8_t)((timestampMs >> 16) & 0xFFU);
    header[6] = (uint8_t)((timestampMs >> 8) & 0xFFU);
    header[7] = (uint8_t)(timestampMs & 0xFFU);
    [out appendBytes:header length:sizeof(header)];
    if (opusPayload.length > 0) {
        [out appendData:opusPayload];
    }
    return [out copy];
}

BOOL SLMicParseAudioFrame(NSData * _Nullable frameData,
                          SLMicAudioFrameHeader * _Nullable headerOut,
                          NSData * _Nullable * _Nullable opusPayloadOut) {
    if (frameData == nil || frameData.length < SLMicAudioHeaderBytes) {
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)frameData.bytes;
    uint8_t version = (uint8_t)((bytes[0] >> 4) & 0x0FU);
    if (version != SLMicProtocolVersion) {
        return NO;
    }
    uint8_t flags = (uint8_t)(bytes[0] & 0x0FU);
    NSUInteger payloadLength = frameData.length - SLMicAudioHeaderBytes;
    if (payloadLength > SLMicMaxOpusPacketBytes) {
        return NO;
    }
    if (payloadLength == 0 && (flags & SLMicFlagDtxSilence) == 0) {
        return NO;
    }
    if (headerOut != NULL) {
        headerOut->version = version;
        headerOut->flags = flags;
        headerOut->sequence = (uint16_t)(((uint16_t)bytes[2] << 8) | (uint16_t)bytes[3]);
        headerOut->timestampMs = ((uint32_t)bytes[4] << 24) |
                                 ((uint32_t)bytes[5] << 16) |
                                 ((uint32_t)bytes[6] << 8) |
                                 (uint32_t)bytes[7];
    }
    if (opusPayloadOut != NULL) {
        *opusPayloadOut = payloadLength > 0
            ? [frameData subdataWithRange:NSMakeRange(SLMicAudioHeaderBytes, payloadLength)]
            : [NSData data];
    }
    return YES;
}

NSString *SLMicBuildMicStateJSON(BOOL capturing, SLMicMode mode) {
    NSDictionary *payload = @{
        @"type": @"mic_state",
        @"capturing": @(capturing),
        @"mode": SLMicModeToString(mode),
        @"sample_rate": @(SLMicSampleRateHz),
        @"channels": @(SLMicChannels),
        @"frame_ms": @(SLMicFrameDurationMs),
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
}

NSString *SLMicBuildPingJSON(uint64_t timestampMs) {
    NSDictionary *payload = @{
        @"type": @"ping",
        @"ts": @(timestampMs),
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
}

SLMicMode SLMicLoadModePreference(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *target = defaults ?: NSUserDefaults.standardUserDefaults;
    id raw = [target objectForKey:SLMicModeDefaultsKey];
    if ([raw isKindOfClass:NSString.class]) {
        return SLMicModeFromString((NSString *)raw);
    }
    if ([raw isKindOfClass:NSNumber.class]) {
        NSInteger val = [(NSNumber *)raw integerValue];
        if (val == SLMicModeManual) {
            return SLMicModeManual;
        }
        if (val == SLMicModeOff) {
            return SLMicModeOff;
        }
    }
    return SLMicModeAuto;
}

void SLMicSaveModePreference(SLMicMode mode, NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *target = defaults ?: NSUserDefaults.standardUserDefaults;
    [target setObject:SLMicModeToString(mode) forKey:SLMicModeDefaultsKey];
}

BOOL SLMicLoadKeepBluetoothA2DPPreference(NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *target = defaults ?: NSUserDefaults.standardUserDefaults;
    id raw = [target objectForKey:SLMicKeepBluetoothA2DPDefaultsKey];
    if ([raw isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)raw boolValue];
    }
    return NO;
}

void SLMicSaveKeepBluetoothA2DPPreference(BOOL keepA2DP, NSUserDefaults * _Nullable defaults) {
    NSUserDefaults *target = defaults ?: NSUserDefaults.standardUserDefaults;
    [target setBool:keepA2DP forKey:SLMicKeepBluetoothA2DPDefaultsKey];
}
