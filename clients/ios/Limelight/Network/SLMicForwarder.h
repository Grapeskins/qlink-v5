/**
 * @file SLMicForwarder.h
 * @brief iOS/iPadOS mTLS WebSocket microphone forwarder, AVAudioEngine VoiceProcessingIO capture, and Opus encoder.
 */

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#if !TARGET_OS_TV
#import <AVFoundation/AVFoundation.h>
#endif
#import "SLMicProtocol.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * @brief Audio session routing configuration derived from user Bluetooth A2DP preference.
 */
typedef struct {
    BOOL useVoiceChatMode;     ///< YES to use AVAudioSessionModeVoiceChat; NO for AVAudioSessionModeDefault.
    BOOL allowBluetoothHFP;    ///< YES to allow HFP Bluetooth mic/headset routing.
    BOOL allowBluetoothA2DP;   ///< YES to allow high-quality A2DP Bluetooth playback.
    BOOL preferBuiltInMic;     ///< YES to explicitly prefer AVAudioSessionPortBuiltInMic.
    BOOL enableVoiceProcessing;///< Disabled while SDL2 AudioQueue drives output (reserved; always NO).
} SLMicAudioRouteConfig;

/**
 * @brief Manages `/sidelantern/v1/stream-modes` capability probing, pinned mTLS WSS `/sidelantern/v1/mic`
 *        transport, on-demand Opus capture, hardware AEC, and AirPods A2DP/HFP protection.
 */
@interface SLMicForwarder : NSObject

@property (nonatomic, readonly) SLMicStatusSnapshot *statusSnapshot;
@property (nonatomic, copy, nullable) void (^statusChangedHandler)(SLMicStatusSnapshot *snapshot);

/**
 * @brief Returns YES while any microphone forwarder instance holds active capture ownership.
 */
+ (BOOL)isAudioCaptureActive;

/**
 * @brief Returns the current process-wide active capture ownership refcount.
 */
+ (int)activeCaptureRefCount;

/**
 * @brief Acquire a process-wide capture ownership reference for an instance flag.
 */
+ (BOOL)acquireCaptureOwnership:(BOOL *)ownedFlag;

/**
 * @brief Release a process-wide capture ownership reference; returns YES when count drops to 0.
 */
+ (BOOL)releaseCaptureOwnership:(BOOL *)ownedFlag;

/**
 * @brief Compute audio session routing configuration for the given Keep Bluetooth A2DP setting.
 */
+ (SLMicAudioRouteConfig)audioRouteConfigForKeepBluetoothA2DP:(BOOL)keepA2DP
                                       bluetoothA2DPOutputActive:(BOOL)a2dpOutputActive;

/**
 * @brief Re-apply active `PlayAndRecord` category/mode/options if SDL2 audio device open altered them.
 */
+ (void)reapplyActiveAudioSessionCategoryIfNeeded;

#if !TARGET_OS_TV
/**
 * @brief Extract channel-0 mono 48 kHz float32 PCM samples from an `AVAudioEngine` input buffer,
 *        using zero-copy pass-through at 48 kHz or a lazily created 1-channel `AVAudioConverter`.
 *
 * @param buffer Incoming audio tap buffer.
 * @param cachedInputFormat In/out cached 1-channel float32 source format matching `buffer.format.sampleRate`.
 * @param cachedConverter In/out cached 1-channel `AVAudioConverter` targeting 48 kHz mono float32.
 * @param outError Optional error output populated if sample-rate conversion fails.
 * @return Packed 48 kHz mono float32 PCM bytes, or nil if no valid frames are produced.
 */
+ (nullable NSData *)extractMonoFloat32Channel0FromBuffer:(nullable AVAudioPCMBuffer *)buffer
                                        cachedInputFormat:(AVAudioFormat * _Nullable * _Nonnull)cachedInputFormat
                                          cachedConverter:(AVAudioConverter * _Nullable * _Nonnull)cachedConverter
                                                 outError:(NSError * _Nullable * _Nullable)outError;
#endif

/**
 * @brief Verify a TLS server trust against an exact pinned DER certificate (fail-closed).
 *
 * @param serverTrust Server trust object from `NSURLAuthenticationChallenge`.
 * @param expectedCert Expected DER-encoded host certificate bytes.
 * @return YES only when `expectedCert` is non-empty and matches the single presented leaf certificate.
 */
+ (BOOL)evaluatePinnedServerTrust:(nullable SecTrustRef)serverTrust
                  expectedDERCert:(nullable NSData *)expectedCert;

/**
 * @brief Initialize a microphone forwarder for an active stream session.
 *
 * @param hostAddress Target host address (LAN IP, overlay IP, or loopback proxy address).
 * @param httpsPort Target GameStream HTTPS port.
 * @param serverCert Pinned DER-encoded host certificate.
 * @param remoteRoute YES when streaming over an overlay or remote transport.
 * @return Initialized forwarder instance.
 */
- (instancetype)initWithHostAddress:(NSString *)hostAddress
                          httpsPort:(unsigned short)httpsPort
                         serverCert:(nullable NSData *)serverCert
                        remoteRoute:(BOOL)remoteRoute NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/**
 * @brief Probe host capability and start `/sidelantern/v1/mic` WSS forwarding if supported.
 */
- (void)start;

/**
 * @brief Gracefully stop capture, close the WSS session, and restore playback audio session.
 */
- (void)stop;

/**
 * @brief Immediately stop capture and pause WSS when entering background.
 */
- (void)pauseForBackground;

/**
 * @brief Reconnect WSS and resume normal mode behavior when returning to foreground.
 */
- (void)resumeFromBackground;

/**
 * @brief Update user microphone mode (`Auto`, `Manual`, or `Off`) live and persist preference.
 */
- (void)setMode:(SLMicMode)mode;

/**
 * @brief Toggle mute (in Auto) or active capture (in Manual), or switch from Off to active Manual.
 */
- (void)toggleMuteOrManual;

/**
 * @brief Update preference to keep Bluetooth A2DP output (using built-in device microphone).
 */
- (void)setKeepBluetoothA2DP:(BOOL)keepA2DP;

@end

NS_ASSUME_NONNULL_END
