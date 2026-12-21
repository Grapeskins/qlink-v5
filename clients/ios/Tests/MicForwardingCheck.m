#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <unistd.h>
#include "opus.h"
#import "SLMicProtocol.h"
#import "SLMicForwarder.h"

@interface SLMicControlMessageTestFacade : NSObject
+ (nullable instancetype)parseJSONString:(nullable NSString *)jsonString;
@property (nonatomic, readonly) SLMicControlMessageType type;
@property (nonatomic, readonly) NSInteger protocolVersion;
@property (nonatomic, readonly) NSInteger sampleRate;
@property (nonatomic, readonly) NSInteger channels;
@property (nonatomic, readonly) NSInteger frameMs;
@property (nonatomic, readonly) BOOL driverReady;
@property (nonatomic, readonly) BOOL hasDriverReady;
@property (nonatomic, readonly) BOOL autoTrigger;
@property (nonatomic, readonly) BOOL hasAutoTrigger;
@property (nonatomic, readonly) BOOL demandActive;
@property (nonatomic, copy, readonly, nullable) NSString *demandReason;
@property (nonatomic, readonly) uint32_t holdHintMs;
@property (nonatomic, copy, readonly, nullable) NSString *statusState;
@property (nonatomic, readonly) uint64_t droppedFrames;
@property (nonatomic, readonly) uint64_t timestampMs;
@end

@interface SLMicStatusSnapshotTestFacade : NSObject
@property (nonatomic, readonly) BOOL supported;
@property (nonatomic, readonly) BOOL hostEnabled;
@property (nonatomic, readonly) BOOL driverReady;
@property (nonatomic, readonly) BOOL autoTrigger;
@property (nonatomic, readonly) BOOL wsConnected;
@property (nonatomic, readonly) BOOL hostDemanded;
@property (nonatomic, readonly) BOOL capturing;
@property (nonatomic, readonly) BOOL muted;
@property (nonatomic, readonly) BOOL permissionDenied;
@property (nonatomic, readonly) BOOL firstAutoBanner;
@property (nonatomic, readonly) float inputLevel;
@property (nonatomic, readonly) SLMicMode mode;
@property (nonatomic, readonly) SLMicUiState uiState;
@property (nonatomic, readonly) SLMicErrorReason errorReason;
@end

@interface SLMicStateMachineTestFacade : NSObject
- (instancetype)initWithInitialMode:(SLMicMode)initialMode;
- (void)setSupported:(BOOL)supported
         hostEnabled:(BOOL)hostEnabled
         driverReady:(BOOL)driverReady
         autoTrigger:(BOOL)autoTrigger;
- (void)setWsConnected:(BOOL)connected;
- (void)setMode:(SLMicMode)mode;
- (void)toggleMuteOrManual;
- (void)setMuted:(BOOL)muted;
- (void)setPermissionPending:(BOOL)pending;
- (void)setPermissionDenied:(BOOL)denied;
- (void)setCaptureError:(BOOL)failed;
- (void)onHostDemandActive:(BOOL)active holdHintMs:(uint32_t)holdHintMs atTime:(NSTimeInterval)now;
- (BOOL)evaluateCaptureAtTime:(NSTimeInterval)now;
- (SLMicStatusSnapshotTestFacade *)snapshotAtTime:(NSTimeInterval)now inputLevel:(float)inputLevel;
@end

@interface SLStreamModesTestFacade : NSObject
- (void)populateWithData:(NSData *)data;
@property (nonatomic, readonly) BOOL supportsMicForwarding;
@property (nonatomic, readonly) NSInteger micVersion;
@property (nonatomic, readonly) BOOL micEnabled;
@property (nonatomic, readonly) BOOL micDriverReady;
@property (nonatomic, readonly) BOOL micAutoTrigger;
@end

@interface SLMicForwarderTestFacade : NSObject
+ (BOOL)evaluatePinnedServerTrust:(nullable SecTrustRef)serverTrust expectedDERCert:(nullable NSData *)expectedCert;
+ (BOOL)isAudioCaptureActive;
+ (int)activeCaptureRefCount;
+ (BOOL)acquireCaptureOwnership:(BOOL *)ownedFlag;
+ (BOOL)releaseCaptureOwnership:(BOOL *)ownedFlag;
+ (SLMicAudioRouteConfig)audioRouteConfigForKeepBluetoothA2DP:(BOOL)keepA2DP
                                       bluetoothA2DPOutputActive:(BOOL)a2dpOutputActive;
+ (nullable NSData *)extractMonoFloat32Channel0FromBuffer:(nullable AVAudioPCMBuffer *)buffer
                                        cachedInputFormat:(AVAudioFormat * _Nullable * _Nonnull)cachedInputFormat
                                          cachedConverter:(AVAudioConverter * _Nullable * _Nonnull)cachedConverter
                                                 outError:(NSError * _Nullable * _Nullable)outError;
@end

@interface SLHttpManagerTestFacade : NSObject
+ (NSURLSessionConfiguration *)ephemeralDirectSessionConfiguration;
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        @throw [NSException exceptionWithName:@"MicForwardingCheckFailed" reason:message userInfo:nil];
    }
}

static Class RequireClass(NSString *name) {
    Class cls = NSClassFromString(name);
    Require(cls != Nil, [NSString stringWithFormat:@"Missing class %@ in app binary", name]);
    return cls;
}

static void TestBinaryFramePackingAndUnpacking(void) {
    Class proto = RequireClass(@"SLMicProtocol");

    const uint8_t payloadBytes[3] = {0xAA, 0xBB, 0xCC};
    NSData *payload = [NSData dataWithBytes:payloadBytes length:sizeof(payloadBytes)];
    NSData *frame = [proto buildAudioFrameWithFlags:(0x01 | 0x04)
                                           sequence:0xABCD
                                        timestampMs:0x12345678
                                        opusPayload:payload];
    const uint8_t expected[11] = {
        0x15, 0x00,
        0xAB, 0xCD,
        0x12, 0x34, 0x56, 0x78,
        0xAA, 0xBB, 0xCC
    };
    Require(frame.length == sizeof(expected), @"Binary frame length mismatch");
    Require(memcmp(frame.bytes, expected, sizeof(expected)) == 0, @"Binary frame header/payload byte mismatch");

    SLMicAudioFrameHeader header = {0};
    NSData *parsedPayload = nil;
    Require([proto parseAudioFrame:frame headerOut:&header opusPayloadOut:&parsedPayload], @"Valid binary frame failed to parse");
    Require(header.version == 1, @"Expected version 1");
    Require(header.flags == 0x05, @"Expected flags 0x05");
    Require(header.sequence == 0xABCD, @"Expected sequence 0xABCD");
    Require(header.timestampMs == 0x12345678, @"Expected timestamp 0x12345678");
    Require([parsedPayload isEqualToData:payload], @"Parsed Opus payload mismatch");

    // Empty payload is allowed when FLAG_DTX_SILENCE (0x02) is set.
    NSData *eouFrame = [proto buildAudioFrameWithFlags:(0x02 | 0x04) sequence:42 timestampMs:999 opusPayload:nil];
    Require(eouFrame.length == 8, @"EOU DTX frame should be 8 bytes");
    Require([proto parseAudioFrame:eouFrame headerOut:&header opusPayloadOut:&parsedPayload], @"DTX empty frame should parse");
    Require(header.sequence == 42 && header.timestampMs == 999 && parsedPayload.length == 0, @"DTX empty frame header mismatch");

    // Empty payload without DTX flag must fail.
    NSData *emptyNonDtx = [proto buildAudioFrameWithFlags:0x01 sequence:1 timestampMs:1 opusPayload:nil];
    Require(![proto parseAudioFrame:emptyNonDtx headerOut:&header opusPayloadOut:&parsedPayload], @"Non-DTX empty payload must fail");

    // Truncated frame must fail.
    Require(![proto parseAudioFrame:[frame subdataWithRange:NSMakeRange(0, 7)] headerOut:&header opusPayloadOut:&parsedPayload],
            @"Truncated frame must fail");

    // Wrong version nibble (2 instead of 1) must fail.
    uint8_t badVersionBytes[9] = {0x21, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x10, 0xFF};
    Require(![proto parseAudioFrame:[NSData dataWithBytes:badVersionBytes length:sizeof(badVersionBytes)]
                         headerOut:&header
                    opusPayloadOut:&parsedPayload],
            @"Unsupported protocol version nibble must fail");

    // Oversized (> 1500 byte) Opus payload must fail.
    NSMutableData *oversizedPayload = [NSMutableData dataWithLength:1501];
    NSData *oversizedFrame = [proto buildAudioFrameWithFlags:0x01 sequence:1 timestampMs:1 opusPayload:oversizedPayload];
    Require(![proto parseAudioFrame:oversizedFrame headerOut:&header opusPayloadOut:&parsedPayload],
            @"Oversized Opus payload (>1500 bytes) must fail");
}

static void TestJSONControlMessages(void) {
    Class proto = RequireClass(@"SLMicProtocol");
    Class msgCls = RequireClass(@"SLMicControlMessage");

    SLMicControlMessageTestFacade *hello = [msgCls parseJSONString:
        @"{\"type\":\"hello\",\"version\":1,\"sample_rate\":48000,\"channels\":1,\"frame_ms\":20,\"driver_ready\":true,\"auto_trigger\":true}"];
    Require(hello != nil && hello.type == SLMicControlMessageTypeHello, @"Failed to parse hello");
    Require(hello.protocolVersion == 1 && hello.sampleRate == 48000 && hello.channels == 1 && hello.frameMs == 20, @"hello codec fields mismatch");
    Require(hello.hasDriverReady && hello.driverReady && hello.hasAutoTrigger && hello.autoTrigger, @"hello capability flags mismatch");

    SLMicControlMessageTestFacade *helloNoDriver = [msgCls parseJSONString:
        @"{\"type\":\"hello\",\"version\":1,\"driver_ready\":false,\"auto_trigger\":false}"];
    Require(helloNoDriver != nil && helloNoDriver.hasDriverReady && !helloNoDriver.driverReady, @"hello driver_ready=false mismatch");

    SLMicControlMessageTestFacade *demandOn = [msgCls parseJSONString:
        @"{\"type\":\"mic_demand\",\"active\":true,\"reason\":\"host_app_capture\",\"hold_hint_ms\":10000}"];
    Require(demandOn != nil && demandOn.type == SLMicControlMessageTypeMicDemand, @"Failed to parse mic_demand");
    Require(demandOn.demandActive && [demandOn.demandReason isEqualToString:@"host_app_capture"] && demandOn.holdHintMs == 10000,
            @"mic_demand fields mismatch");

    SLMicControlMessageTestFacade *demandOffDefaultHold = [msgCls parseJSONString:@"{\"type\":\"mic_demand\",\"active\":false}"];
    Require(demandOffDefaultHold != nil && !demandOffDefaultHold.demandActive && demandOffDefaultHold.holdHintMs == 10000,
            @"mic_demand default hold_hint_ms mismatch");

    SLMicControlMessageTestFacade *statusMsg = [msgCls parseJSONString:
        @"{\"type\":\"status\",\"state\":\"driver_missing\",\"dropped_frames\":7}"];
    Require(statusMsg != nil && statusMsg.type == SLMicControlMessageTypeStatus, @"Failed to parse status");
    Require([statusMsg.statusState isEqualToString:@"driver_missing"] && statusMsg.droppedFrames == 7, @"status fields mismatch");

    SLMicControlMessageTestFacade *pongMsg = [msgCls parseJSONString:@"{\"type\":\"pong\",\"ts\":987654321}"];
    Require(pongMsg != nil && pongMsg.type == SLMicControlMessageTypePong && pongMsg.timestampMs == 987654321ULL, @"pong fields mismatch");

    Require([msgCls parseJSONString:@"not-json"] == nil, @"Malformed JSON should return nil");
    Require([msgCls parseJSONString:@"[]"] == nil, @"Non-object JSON should return nil");

    // Serialize mic_state
    NSString *stateJSON = [proto buildMicStateJSONWithCapturing:YES mode:SLMicModeAuto];
    NSDictionary *stateDict = [NSJSONSerialization JSONObjectWithData:[stateJSON dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    Require([stateDict[@"type"] isEqualToString:@"mic_state"], @"mic_state type mismatch");
    Require([stateDict[@"capturing"] boolValue] == YES, @"mic_state capturing mismatch");
    Require([stateDict[@"mode"] isEqualToString:@"auto"], @"mic_state mode mismatch");
    Require([stateDict[@"sample_rate"] integerValue] == 48000, @"mic_state sample_rate mismatch");
    Require([stateDict[@"channels"] integerValue] == 1, @"mic_state channels mismatch");
    Require([stateDict[@"frame_ms"] integerValue] == 20, @"mic_state frame_ms mismatch");

    // Serialize ping
    NSString *pingJSON = [proto buildPingJSONWithTimestampMs:123456789ULL];
    NSDictionary *pingDict = [NSJSONSerialization JSONObjectWithData:[pingJSON dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    Require([pingDict[@"type"] isEqualToString:@"ping"] && [pingDict[@"ts"] unsignedLongLongValue] == 123456789ULL,
            @"ping serialization mismatch");
}

static void TestStreamModesParsing(void) {
    Class respCls = RequireClass(@"StreamModesResponse");

    NSString *xmlSupported =
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<root status_code=\"200\" version=\"1\" mic_version=\"1\" mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
        "<mode id=\"primary\" available=\"1\" reason=\"\" />"
        "<mode id=\"secondary\" available=\"0\" reason=\"secondary_display_unavailable\" />"
        "<mode id=\"extend\" available=\"1\" reason=\"\" />"
        "</root>";
    SLStreamModesTestFacade *supportedResp = [[respCls alloc] init];
    [supportedResp populateWithData:[xmlSupported dataUsingEncoding:NSUTF8StringEncoding]];
    Require(supportedResp.supportsMicForwarding && supportedResp.micVersion == 1, @"Expected supportsMicForwarding");
    Require(supportedResp.micEnabled && supportedResp.micDriverReady && supportedResp.micAutoTrigger, @"Expected all mic flags enabled");

    NSString *xmlStock =
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<root status_code=\"200\" version=\"1\">"
        "<mode id=\"primary\" available=\"1\" reason=\"\" />"
        "<mode id=\"secondary\" available=\"0\" reason=\"secondary_display_unavailable\" />"
        "<mode id=\"extend\" available=\"0\" reason=\"unsupported_platform\" />"
        "</root>";
    SLStreamModesTestFacade *stockResp = [[respCls alloc] init];
    [stockResp populateWithData:[xmlStock dataUsingEncoding:NSUTF8StringEncoding]];
    Require(!stockResp.supportsMicForwarding && stockResp.micVersion == 0 && !stockResp.micEnabled,
            @"Stock host without mic_version must disable mic forwarding");
}

static void TestStateMachine(void) {
    Class smCls = RequireClass(@"SLMicStateMachine");

    NSTimeInterval t = 100.0;
    SLMicStateMachineTestFacade *sm = [[smCls alloc] initWithInitialMode:SLMicModeAuto];
    Require([sm snapshotAtTime:t inputLevel:0.0f].uiState == SLMicUiStateUnavailable, @"Initially unsupported -> Unavailable");

    [sm setSupported:YES hostEnabled:YES driverReady:YES autoTrigger:YES];
    [sm setWsConnected:YES];
    SLMicStatusSnapshotTestFacade *snap = [sm snapshotAtTime:t inputLevel:0.0f];
    Require(snap.uiState == SLMicUiStateIdle && !snap.capturing, @"Connected with no demand -> Idle");

    // Idle mic_demand(active: false) must NOT start a hold window
    [sm onHostDemandActive:NO holdHintMs:10000 atTime:t];
    Require(![sm evaluateCaptureAtTime:t], @"Idle mic_demand(false) must not trigger hold capture");
    snap = [sm snapshotAtTime:t inputLevel:0.0f];
    Require(!snap.capturing && snap.uiState == SLMicUiStateIdle, @"Expected Idle after unsolicited mic_demand(false)");

    // Permission pending must NOT report Live or arm firstAutoBanner before grant
    SLMicStateMachineTestFacade *permSM = [[smCls alloc] initWithInitialMode:SLMicModeAuto];
    [permSM setSupported:YES hostEnabled:YES driverReady:YES autoTrigger:YES];
    [permSM setWsConnected:YES];
    [permSM setPermissionPending:YES];
    [permSM onHostDemandActive:YES holdHintMs:10000 atTime:t];
    snap = [permSM snapshotAtTime:t inputLevel:0.5f];
    Require(!snap.capturing && !snap.firstAutoBanner && snap.uiState == SLMicUiStateIdle,
            @"Pending permission must not report capturing or firstAutoBanner");
    [permSM setPermissionPending:NO];
    snap = [permSM snapshotAtTime:t + 0.5 inputLevel:0.5f];
    Require(snap.capturing && snap.firstAutoBanner && snap.uiState == SLMicUiStateDemandedActive,
            @"Granting permission should activate capture and firstAutoBanner");

    // Host demand active -> DemandedActive + firstAutoBanner
    [sm onHostDemandActive:YES holdHintMs:10000 atTime:t];
    snap = [sm snapshotAtTime:t inputLevel:0.5f];
    Require(snap.capturing && snap.uiState == SLMicUiStateDemandedActive && snap.firstAutoBanner && fabsf(snap.inputLevel - 0.5f) < 0.01f,
            @"Auto demand active failed");

    // First auto banner expires after 4s
    t += 4.5;
    snap = [sm snapshotAtTime:t inputLevel:0.3f];
    Require(snap.capturing && !snap.firstAutoBanner, @"firstAutoBanner should expire after 4s");

    // Demand stops with 10s hold window -> stays capturing inside window, stops after expiry
    [sm onHostDemandActive:NO holdHintMs:10000 atTime:t];
    Require([sm evaluateCaptureAtTime:t + 9.9], @"Hold window should keep capture active at 9.9s");
    Require(![sm evaluateCaptureAtTime:t + 10.0], @"Hold window must expire at 10.0s");
    snap = [sm snapshotAtTime:t + 10.0 inputLevel:0.8f];
    Require(!snap.capturing && snap.uiState == SLMicUiStateIdle && snap.inputLevel == 0.0f, @"Expected Idle after hold expiry");

    // Manual mute override in Auto mode
    t += 11.0;
    [sm onHostDemandActive:YES holdHintMs:10000 atTime:t];
    Require([sm evaluateCaptureAtTime:t], @"Should capture on demand");
    [sm toggleMuteOrManual];
    snap = [sm snapshotAtTime:t inputLevel:0.4f];
    Require(!snap.capturing && snap.muted && snap.uiState == SLMicUiStateMuted, @"Mute override in Auto failed");
    [sm toggleMuteOrManual];
    snap = [sm snapshotAtTime:t inputLevel:0.4f];
    Require(snap.capturing && !snap.muted && snap.uiState == SLMicUiStateDemandedActive, @"Unmute in Auto failed");

    // Manual mode ignores host demand and toggles manually
    [sm onHostDemandActive:NO holdHintMs:0 atTime:t];
    [sm setMode:SLMicModeManual];
    [sm onHostDemandActive:YES holdHintMs:10000 atTime:t];
    Require(![sm evaluateCaptureAtTime:t], @"Manual mode must ignore host demand");
    [sm toggleMuteOrManual];
    snap = [sm snapshotAtTime:t inputLevel:0.6f];
    Require(snap.capturing && snap.uiState == SLMicUiStateManualActive, @"Manual toggle ON failed");
    [sm toggleMuteOrManual];
    Require(![sm evaluateCaptureAtTime:t], @"Manual toggle OFF failed");

    // Off mode ignores host demand; toggle promotes to active Manual
    [sm setMode:SLMicModeOff];
    snap = [sm snapshotAtTime:t inputLevel:0.0f];
    Require(!snap.capturing && snap.uiState == SLMicUiStateDisabled, @"Off mode must be Disabled");
    [sm toggleMuteOrManual];
    snap = [sm snapshotAtTime:t inputLevel:0.2f];
    Require(snap.mode == SLMicModeManual && snap.capturing && snap.uiState == SLMicUiStateManualActive,
            @"Toggle from Off should activate Manual");

    // Host driver_ready=false -> DriverMissing & no capture
    [sm setMode:SLMicModeAuto];
    [sm setSupported:YES hostEnabled:YES driverReady:NO autoTrigger:YES];
    [sm onHostDemandActive:YES holdHintMs:10000 atTime:t];
    snap = [sm snapshotAtTime:t inputLevel:0.5f];
    Require(!snap.capturing && !snap.driverReady && snap.uiState == SLMicUiStateDriverMissing,
            @"driver_ready=false must yield DriverMissing and stop capture");

    // Recover driver_ready=true, then test permissionDenied error state
    [sm setSupported:YES hostEnabled:YES driverReady:YES autoTrigger:YES];
    [sm setPermissionDenied:YES];
    snap = [sm snapshotAtTime:t inputLevel:0.5f];
    Require(!snap.capturing && snap.permissionDenied && snap.uiState == SLMicUiStateError &&
            snap.errorReason == SLMicErrorReasonPermissionDenied,
            @"Permission denied state failed");

    // Transient captureError state
    [sm setPermissionDenied:NO];
    [sm setCaptureError:YES];
    snap = [sm snapshotAtTime:t inputLevel:0.5f];
    Require(!snap.capturing && snap.uiState == SLMicUiStateError && snap.errorReason == SLMicErrorReasonCaptureFailed,
            @"Capture failed error state failed");
}

static void TestPreferencesURLPinningAndInfoPlist(void) {
    Class proto = RequireClass(@"SLMicProtocol");
    Class fwdCls = RequireClass(@"SLMicForwarder");
    Class httpCls = RequireClass(@"HttpManager");

    NSString *suiteName = [NSString stringWithFormat:@"com.sidelantern.mic.test.%u", arc4random()];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
    @try {
        Require([proto loadModePreference:defaults] == SLMicModeAuto, @"Default mic mode must be Auto");
        [proto saveModePreference:SLMicModeManual defaults:defaults];
        Require([proto loadModePreference:defaults] == SLMicModeManual, @"Saved Manual mode mismatch");
        [proto saveModePreference:SLMicModeOff defaults:defaults];
        Require([proto loadModePreference:defaults] == SLMicModeOff, @"Saved Off mode mismatch");

        Require(![proto loadKeepBluetoothA2DPPreference:defaults], @"Default KeepBluetoothA2DP must be NO");
        [proto saveKeepBluetoothA2DPPreference:YES defaults:defaults];
        Require([proto loadKeepBluetoothA2DPPreference:defaults], @"Saved KeepBluetoothA2DP mismatch");
    } @finally {
        [defaults removePersistentDomainForName:suiteName];
    }

    NSURL *lanWSS = [proto webSocketURLFromBaseURL:[NSURL URLWithString:@"https://192.168.1.25:47984"]];
    Require([lanWSS.absoluteString isEqualToString:@"wss://192.168.1.25:47984/sidelantern/v1/mic"], @"LAN WSS URL mismatch");

    NSURL *loopbackWSS = [proto webSocketURLFromBaseURL:[NSURL URLWithString:@"https://127.0.0.1:51234"]];
    Require([loopbackWSS.absoluteString isEqualToString:@"wss://127.0.0.1:51234/sidelantern/v1/mic"], @"Loopback WSS URL mismatch");

    NSURL *ipv6WSS = [proto webSocketURLFromBaseURL:[NSURL URLWithString:@"https://[::1]:47984"]];
    Require([ipv6WSS.absoluteString isEqualToString:@"wss://[::1]:47984/sidelantern/v1/mic"], @"IPv6 WSS URL mismatch");

    // Fail-closed cert pinning checks
    Require(![fwdCls evaluatePinnedServerTrust:NULL expectedDERCert:[NSData dataWithBytes:"abc" length:3]],
            @"NULL trust must fail closed");
    Require(![fwdCls evaluatePinnedServerTrust:NULL expectedDERCert:nil],
            @"Empty cert must fail closed");

    // No-proxy URLSession configuration check
    NSURLSessionConfiguration *cfg = [httpCls ephemeralDirectSessionConfiguration];
    Require(cfg.connectionProxyDictionary != nil && cfg.connectionProxyDictionary.count == 0,
            @"ephemeralDirectSessionConfiguration must set connectionProxyDictionary = @{}");

    // Info.plist NSMicrophoneUsageDescription check (base + en + zh-Hans)
    NSString *micDesc = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"];
    Require(micDesc.length > 0, @"Missing NSMicrophoneUsageDescription in app Info.plist");
    NSString *zhInfoPlist = [NSBundle.mainBundle pathForResource:@"InfoPlist" ofType:@"strings" inDirectory:nil forLocalization:@"zh-Hans"];
    Require(zhInfoPlist.length > 0, @"Missing zh-Hans InfoPlist.strings in app bundle");
    NSDictionary *zhStrings = [NSDictionary dictionaryWithContentsOfFile:zhInfoPlist];
    Require([zhStrings[@"NSMicrophoneUsageDescription"] length] > 0,
            @"Missing localized NSMicrophoneUsageDescription in zh-Hans InfoPlist.strings");

    // Refcounted capture ownership checks (P1-6)
    BOOL owner1 = NO;
    BOOL owner2 = NO;
    int baselineCount = [fwdCls activeCaptureRefCount];
    Require(baselineCount == 0 && ![fwdCls isAudioCaptureActive], @"Expected 0 active capture refcount initially");
    Require([fwdCls acquireCaptureOwnership:&owner1] && owner1, @"First owner should acquire");
    Require(![fwdCls acquireCaptureOwnership:&owner1], @"Duplicate acquire by same owner must be idempotent");
    Require([fwdCls activeCaptureRefCount] == 1 && [fwdCls isAudioCaptureActive], @"Refcount should be 1");
    Require([fwdCls acquireCaptureOwnership:&owner2] && owner2, @"Second owner should acquire");
    Require([fwdCls activeCaptureRefCount] == 2, @"Refcount should be 2");
    BOOL unowned = NO;
    Require(![fwdCls releaseCaptureOwnership:&unowned] && [fwdCls activeCaptureRefCount] == 2,
            @"Non-owner release must not decrement refcount or restore playback");
    Require(![fwdCls releaseCaptureOwnership:&owner1] && !owner1 && [fwdCls activeCaptureRefCount] == 1,
            @"Releasing owner1 while owner2 active must NOT restore playback");
    Require([fwdCls releaseCaptureOwnership:&owner2] && !owner2 && [fwdCls activeCaptureRefCount] == 0,
            @"Releasing final owner2 must return YES to restore playback");
    Require(![fwdCls isAudioCaptureActive], @"Expected inactive after final release");

    // Keep Bluetooth A2DP routing & detached VoiceProcessingIO disable checks
    SLMicAudioRouteConfig defaultCfg = [fwdCls audioRouteConfigForKeepBluetoothA2DP:NO bluetoothA2DPOutputActive:NO];
    Require(defaultCfg.useVoiceChatMode && defaultCfg.allowBluetoothHFP && !defaultCfg.allowBluetoothA2DP &&
            !defaultCfg.preferBuiltInMic && !defaultCfg.enableVoiceProcessing,
            @"Default mic routing should enable VoiceChat + HFP and keep detached VoiceProcessingIO disabled");

    SLMicAudioRouteConfig keepA2DPCfg = [fwdCls audioRouteConfigForKeepBluetoothA2DP:YES bluetoothA2DPOutputActive:YES];
    Require(!keepA2DPCfg.useVoiceChatMode && !keepA2DPCfg.allowBluetoothHFP && keepA2DPCfg.allowBluetoothA2DP &&
            keepA2DPCfg.preferBuiltInMic && !keepA2DPCfg.enableVoiceProcessing,
            @"Keep A2DP routing must use Default mode, BuiltInMic, A2DP output, and disable VoiceChat/HFP/VoiceProcessing");
}

static void TestMonoChannel0ExtractionAndConverter(void) {
    Class fwdCls = RequireClass(@"SLMicForwarder");

    AVAudioFormat *cachedFmt = nil;
    AVAudioConverter *cachedConv = nil;
    NSError *err = nil;

    // 1. Null / empty guard
    Require([fwdCls extractMonoFloat32Channel0FromBuffer:nil cachedInputFormat:&cachedFmt cachedConverter:&cachedConv outError:&err] == nil,
            @"nil buffer should return nil");

    // 2. 48 kHz 2-channel buffer: isolates channel 0 cleanly with ZERO AVAudioConverter created.
    AVAudioFormat *fmt48Stereo = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                  sampleRate:48000.0
                                                                    channels:2
                                                                 interleaved:NO];
    AVAudioPCMBuffer *buf48 = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt48Stereo frameCapacity:4];
    buf48.frameLength = 4;
    buf48.floatChannelData[0][0] = 0.25f;
    buf48.floatChannelData[0][1] = -0.50f;
    buf48.floatChannelData[0][2] = 0.75f;
    buf48.floatChannelData[0][3] = -0.125f;
    buf48.floatChannelData[1][0] = -0.99f;
    buf48.floatChannelData[1][1] = 0.99f;
    buf48.floatChannelData[1][2] = 0.88f;
    buf48.floatChannelData[1][3] = -0.77f;

    NSData *pcm48 = [fwdCls extractMonoFloat32Channel0FromBuffer:buf48 cachedInputFormat:&cachedFmt cachedConverter:&cachedConv outError:&err];
    Require(pcm48.length == 4 * sizeof(float), @"Expected 4 float samples at 48 kHz fast path");
    Require(cachedConv == nil && cachedFmt == nil, @"48 kHz fast path must not allocate AVAudioConverter");
    const float *out48 = (const float *)pcm48.bytes;
    Require(fabsf(out48[0] - 0.25f) < 1e-6f && fabsf(out48[1] + 0.50f) < 1e-6f &&
            fabsf(out48[2] - 0.75f) < 1e-6f && fabsf(out48[3] + 0.125f) < 1e-6f,
            @"48 kHz fast path must preserve channel 0 and ignore channel 1");

    // 3. 24 kHz 2-channel buffer (VoiceChat route): lazily creates 1ch converter and resamples to ~2x frames.
    AVAudioFormat *fmt24Stereo = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                  sampleRate:24000.0
                                                                    channels:2
                                                                 interleaved:NO];
    AVAudioPCMBuffer *buf24 = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt24Stereo frameCapacity:480];
    buf24.frameLength = 480;
    for (AVAudioFrameCount i = 0; i < 480; i++) {
        buf24.floatChannelData[0][i] = 0.4f;
        buf24.floatChannelData[1][i] = -0.9f;
    }
    NSData *pcm24 = [fwdCls extractMonoFloat32Channel0FromBuffer:buf24 cachedInputFormat:&cachedFmt cachedConverter:&cachedConv outError:&err];
    Require(err == nil && pcm24.length >= 900 * sizeof(float), @"24 kHz -> 48 kHz conversion failed");
    Require(cachedFmt != nil && cachedFmt.channelCount == 1 && fabs(cachedFmt.sampleRate - 24000.0) < 0.5,
            @"Cached mono input format must be 1ch 24 kHz");
    AVAudioConverter *firstConv = cachedConv;
    Require(firstConv != nil, @"Expected lazy AVAudioConverter creation");

    // Subsequent 24 kHz buffer reuses exact cached converter instance.
    NSData *pcm24Second = [fwdCls extractMonoFloat32Channel0FromBuffer:buf24 cachedInputFormat:&cachedFmt cachedConverter:&cachedConv outError:&err];
    Require(pcm24Second.length >= 900 * sizeof(float) && cachedConv == firstConv,
            @"Subsequent same-rate buffer must reuse cached AVAudioConverter");

    // 4. Sample rate change to 44.1 kHz recreates converter cleanly.
    AVAudioFormat *fmt441 = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                             sampleRate:44100.0
                                                               channels:2
                                                            interleaved:NO];
    AVAudioPCMBuffer *buf441 = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt441 frameCapacity:441];
    buf441.frameLength = 441;
    for (AVAudioFrameCount i = 0; i < 441; i++) {
        buf441.floatChannelData[0][i] = 0.25f;
        buf441.floatChannelData[1][i] = -0.75f;
    }
    NSData *pcm441 = [fwdCls extractMonoFloat32Channel0FromBuffer:buf441 cachedInputFormat:&cachedFmt cachedConverter:&cachedConv outError:&err];
    Require(err == nil && pcm441.length >= 440 * sizeof(float), @"44.1 kHz -> 48 kHz conversion failed");
    Require(cachedConv != firstConv && fabs(cachedFmt.sampleRate - 44100.0) < 0.5,
            @"Sample rate change must recreate cached AVAudioConverter");

    // 5. Interleaved stereo 48 kHz buffer isolates channel 0 (no converter created) without interleaving ch1.
    cachedFmt = nil;
    cachedConv = nil;
    AVAudioFormat *fmt48Interleaved = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                       sampleRate:48000.0
                                                                         channels:2
                                                                      interleaved:YES];
    AVAudioPCMBuffer *buf48Interleaved = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt48Interleaved frameCapacity:4];
    buf48Interleaved.frameLength = 4;
    float *inter48 = buf48Interleaved.floatChannelData[0];
    inter48[0] = 0.25f;  inter48[1] = -0.99f;
    inter48[2] = -0.50f; inter48[3] = 0.99f;
    inter48[4] = 0.75f;  inter48[5] = 0.88f;
    inter48[6] = -0.125f;inter48[7] = -0.77f;

    NSData *pcm48Inter = [fwdCls extractMonoFloat32Channel0FromBuffer:buf48Interleaved
                                                      cachedInputFormat:&cachedFmt
                                                        cachedConverter:&cachedConv
                                                               outError:&err];
    Require(err == nil && pcm48Inter.length == 4 * sizeof(float) && cachedConv == nil,
            @"Interleaved 48 kHz buffer must extract ch0 cleanly without AVAudioConverter");
    const float *out48Inter = (const float *)pcm48Inter.bytes;
    Require(fabsf(out48Inter[0] - 0.25f) < 1e-6f && fabsf(out48Inter[1] + 0.50f) < 1e-6f &&
            fabsf(out48Inter[2] - 0.75f) < 1e-6f && fabsf(out48Inter[3] + 0.125f) < 1e-6f,
            @"Interleaved 48 kHz extraction must ignore ch1 values");

    // 6. Interleaved stereo 24 kHz buffer extracts ch0 (+0.4f) cleanly before AVAudioConverter resampling.
    AVAudioFormat *fmt24Interleaved = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                       sampleRate:24000.0
                                                                         channels:2
                                                                      interleaved:YES];
    AVAudioPCMBuffer *buf24Interleaved = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt24Interleaved frameCapacity:240];
    buf24Interleaved.frameLength = 240;
    float *inter24 = buf24Interleaved.floatChannelData[0];
    for (AVAudioFrameCount i = 0; i < 240; i++) {
        inter24[i * 2] = 0.4f;
        inter24[i * 2 + 1] = -0.9f;
    }
    NSData *pcm24Inter = [fwdCls extractMonoFloat32Channel0FromBuffer:buf24Interleaved
                                                      cachedInputFormat:&cachedFmt
                                                        cachedConverter:&cachedConv
                                                               outError:&err];
    Require(err == nil && pcm24Inter.length >= 440 * sizeof(float) && cachedConv != nil,
            @"Interleaved 24 kHz -> 48 kHz conversion failed");
    const float *out24Inter = (const float *)pcm24Inter.bytes;
    NSUInteger midIdx = (pcm24Inter.length / sizeof(float)) / 2;
    Require(fabsf(out24Inter[midIdx] - 0.4f) < 0.05f,
            @"Interleaved 24 kHz conversion must isolate ch0 (+0.4f) rather than interleaving ch1 (-0.9f)");
}

static void TestOpusRoundtripSmoke(void) {
    Class proto = RequireClass(@"SLMicProtocol");

    int encErr = OPUS_OK;
    OpusEncoder *encoder = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, &encErr);
    Require(encoder != NULL && encErr == OPUS_OK, @"opus_encoder_create failed");

    opus_encoder_ctl(encoder, OPUS_SET_BITRATE(32000));
    opus_encoder_ctl(encoder, OPUS_SET_VBR(1));
    opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(encoder, OPUS_SET_DTX(1));
    opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));

    int decErr = OPUS_OK;
    OpusDecoder *decoder = opus_decoder_create(48000, 1, &decErr);
    Require(decoder != NULL && decErr == OPUS_OK, @"opus_decoder_create failed");

    @try {
        float inputPCM[960];
        float outputPCM[960];
        uint8_t opusPacket[512];
        double decodedRms = 0.0;

        for (int frameIdx = 0; frameIdx < 3; frameIdx++) {
            for (int i = 0; i < 960; i++) {
                double t = (double)(frameIdx * 960 + i) / 48000.0;
                inputPCM[i] = 0.35f * sinf((float)(2.0 * M_PI * 440.0 * t));
            }
            opus_int32 encodedLen = opus_encode_float(encoder, inputPCM, 960, opusPacket, sizeof(opusPacket));
            Require(encodedLen > 0 && encodedLen <= 1500, @"Opus encode produced invalid packet length");

            NSData *rawPacket = [NSData dataWithBytes:opusPacket length:(NSUInteger)encodedLen];
            NSData *wireFrame = [proto buildAudioFrameWithFlags:0x01
                                                       sequence:(uint16_t)frameIdx
                                                    timestampMs:(uint32_t)(frameIdx * 20)
                                                    opusPayload:rawPacket];
            SLMicAudioFrameHeader hdr = {0};
            NSData *unpackedPayload = nil;
            Require([proto parseAudioFrame:wireFrame headerOut:&hdr opusPayloadOut:&unpackedPayload],
                    @"Wire frame roundtrip parse failed");
            Require(hdr.sequence == (uint16_t)frameIdx && hdr.timestampMs == (uint32_t)(frameIdx * 20),
                    @"Wire frame header sequence/timestamp mismatch");

            int decodedSamples = opus_decode_float(decoder,
                                                   (const unsigned char *)unpackedPayload.bytes,
                                                   (opus_int32)unpackedPayload.length,
                                                   outputPCM,
                                                   960,
                                                   0);
            Require(decodedSamples == 960, @"opus_decode_float did not return 960 samples");

            double sumSq = 0.0;
            for (int i = 0; i < 960; i++) {
                sumSq += (double)outputPCM[i] * (double)outputPCM[i];
            }
            decodedRms = sqrt(sumSq / 960.0);
        }
        Require(decodedRms > 0.05, [NSString stringWithFormat:@"Decoded Opus sine wave RMS too low: %f", decodedRms]);
    } @finally {
        opus_decoder_destroy(decoder);
        opus_encoder_destroy(encoder);
    }
}

__attribute__((constructor)) static void StartMicForwardingCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            TestBinaryFramePackingAndUnpacking();
            TestJSONControlMessages();
            TestStreamModesParsing();
            TestStateMachine();
            TestPreferencesURLPinningAndInfoPlist();
            TestMonoChannel0ExtractionAndConverter();
            TestOpusRoundtripSmoke();
            puts("Mic forwarding checks passed: binary framing, JSON control messages, stream-modes caps, state machine, prefs/URL/pinning/Info.plist, and Opus 48kHz roundtrip.");
            fflush(stdout);
            _exit(0);
        } @catch (NSException *exception) {
            fprintf(stderr, "MicForwardingCheck failed: %s\n", exception.description.UTF8String);
            fflush(stderr);
            _exit(1);
        }
    });
}
