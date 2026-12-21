/**
 * @file SLMicProtocol.h
 * @brief Cross-platform SideLantern microphone forwarding protocol, framing, and deterministic state machine.
 */

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern const uint8_t SLMicProtocolVersion;
extern const int SLMicSampleRateHz;
extern const int SLMicChannels;
extern const int SLMicFrameDurationMs;
extern const NSUInteger SLMicFrameSamples;
extern const NSUInteger SLMicAudioHeaderBytes;
extern const NSUInteger SLMicMaxOpusPacketBytes;
extern const int SLMicOpusBitrateBps;
extern const uint32_t SLMicDefaultHoldHintMs;
extern const NSTimeInterval SLMicPingIntervalSeconds;

extern const uint8_t SLMicFlagVadSpeech;
extern const uint8_t SLMicFlagDtxSilence;
extern const uint8_t SLMicFlagEndOfUtterance;

extern NSString * const SLMicModeDefaultsKey;
extern NSString * const SLMicKeepBluetoothA2DPDefaultsKey;

/**
 * @brief User-selectable client microphone forwarding mode.
 */
typedef NS_ENUM(NSInteger, SLMicMode) {
    SLMicModeAuto = 0,   ///< Capture automatically on host mic_demand with hold grace window.
    SLMicModeManual = 1, ///< Capture only when toggled active manually.
    SLMicModeOff = 2,    ///< Microphone forwarding disabled locally.
};

/**
 * @brief Derived HUD presentation state for microphone forwarding.
 */
typedef NS_ENUM(NSInteger, SLMicUiState) {
    SLMicUiStateUnavailable = 0,   ///< Host does not advertise /sidelantern/v1/mic capability.
    SLMicUiStateDisabled = 1,      ///< Host mic_forwarding toggle or local mode is Off.
    SLMicUiStateDriverMissing = 2, ///< Host virtual microphone driver is not installed/ready.
    SLMicUiStateIdle = 3,          ///< Connected and ready; waiting for demand or manual trigger.
    SLMicUiStateDemandedActive = 4,///< Actively capturing due to host mic_demand.
    SLMicUiStateManualActive = 5,  ///< Actively capturing due to manual toggle.
    SLMicUiStateMuted = 6,         ///< User muted local mic despite active demand or manual toggle.
    SLMicUiStateError = 7,         ///< Permission denied or local capture initialization failed.
};

/**
 * @brief Specific error cause when `SLMicUiStateError` is active.
 */
typedef NS_ENUM(NSInteger, SLMicErrorReason) {
    SLMicErrorReasonNone = 0,             ///< No error.
    SLMicErrorReasonPermissionDenied = 1, ///< iOS microphone recording permission was denied.
    SLMicErrorReasonCaptureFailed = 2,    ///< Audio session or AVAudioEngine capture failed to start.
};

/**
 * @brief Inbound WebSocket JSON control message type from host.
 */
typedef NS_ENUM(NSInteger, SLMicControlMessageType) {
    SLMicControlMessageTypeUnknown = 0,   ///< Unrecognized or non-object JSON message.
    SLMicControlMessageTypeHello = 1,     ///< Initial/updated capability handshake.
    SLMicControlMessageTypeMicDemand = 2, ///< Host application capture demand signal.
    SLMicControlMessageTypeStatus = 3,    ///< Host relay status summary.
    SLMicControlMessageTypePong = 4,      ///< Keepalive pong reply.
};

/**
 * @brief Parsed 8-byte binary header of a `/sidelantern/v1/mic` audio frame.
 */
typedef struct {
    uint8_t version;      ///< Protocol version nibble (must equal SLMicProtocolVersion).
    uint8_t flags;        ///< Frame flag bits (SLMicFlag*).
    uint16_t sequence;    ///< Monotonic wrapping 16-bit sequence number.
    uint32_t timestampMs; ///< Monotonic relative capture timestamp in milliseconds.
} SLMicAudioFrameHeader;

/**
 * @brief Parsed host-to-client WebSocket JSON control message.
 */
@interface SLMicControlMessage : NSObject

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

/**
 * @brief Parse a UTF-8 JSON control message received from the host over WSS.
 *
 * @param jsonString Raw JSON text frame payload.
 * @return Parsed control message, or nil if the payload is not valid JSON.
 */
+ (nullable instancetype)parseJSONString:(nullable NSString *)jsonString;

/**
 * @brief Parse a UTF-8 JSON control message from raw bytes.
 *
 * @param jsonData Raw UTF-8 JSON data.
 * @return Parsed control message, or nil if the payload is not valid JSON.
 */
+ (nullable instancetype)parseJSONData:(nullable NSData *)jsonData;

@end

/**
 * @brief Immutable snapshot of current microphone forwarding state for HUD and settings UI.
 */
@interface SLMicStatusSnapshot : NSObject <NSCopying>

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

/**
 * @brief Deterministic state machine governing Auto/Manual/Off modes, hold window, mute, and errors.
 */
@interface SLMicStateMachine : NSObject

@property (nonatomic, readonly) SLMicMode mode;
@property (nonatomic, readonly) BOOL supported;
@property (nonatomic, readonly) BOOL hostEnabled;
@property (nonatomic, readonly) BOOL driverReady;
@property (nonatomic, readonly) BOOL autoTrigger;
@property (nonatomic, readonly) BOOL wsConnected;
@property (nonatomic, readonly) BOOL muted;
@property (nonatomic, readonly) BOOL permissionPending;
@property (nonatomic, readonly) BOOL permissionDenied;
@property (nonatomic, readonly) BOOL captureError;

/**
 * @brief Construct a state machine in the requested initial mode.
 *
 * @param initialMode Initial microphone forwarding mode.
 * @return Initialized state machine.
 */
- (instancetype)initWithInitialMode:(SLMicMode)initialMode NS_DESIGNATED_INITIALIZER;

/**
 * @brief Update host capability flags from `/sidelantern/v1/stream-modes`, `hello`, or `status`.
 */
- (void)setSupported:(BOOL)supported
         hostEnabled:(BOOL)hostEnabled
         driverReady:(BOOL)driverReady
         autoTrigger:(BOOL)autoTrigger;

/**
 * @brief Update WebSocket connection state.
 */
- (void)setWsConnected:(BOOL)connected;

/**
 * @brief Set user mode (`Auto`, `Manual`, or `Off`).
 */
- (void)setMode:(SLMicMode)mode;

/**
 * @brief Toggle local mute (in Auto) or active capture (in Manual), or switch from Off to active Manual.
 */
- (void)toggleMuteOrManual;

/**
 * @brief Set explicit local mute state.
 */
- (void)setMuted:(BOOL)muted;

/**
 * @brief Record whether the system microphone permission prompt is currently awaiting user response.
 */
- (void)setPermissionPending:(BOOL)pending;

/**
 * @brief Record whether iOS microphone recording permission was denied.
 */
- (void)setPermissionDenied:(BOOL)denied;

/**
 * @brief Record whether opening local audio capture failed.
 */
- (void)setCaptureError:(BOOL)failed;

/**
 * @brief Apply a host `mic_demand` update at monotonic timestamp `now`.
 *
 * @param active True when a host app started capturing; false when capture stopped.
 * @param holdHintMs Grace hold duration in ms when `active == NO`.
 * @param now Monotonic timestamp in seconds.
 */
- (void)onHostDemandActive:(BOOL)active holdHintMs:(uint32_t)holdHintMs atTime:(NSTimeInterval)now;

/**
 * @brief Advance time to expire any elapsed hold window and compute whether capture should run.
 *
 * @param now Monotonic timestamp in seconds.
 * @return True when local microphone capture should run.
 */
- (BOOL)evaluateCaptureAtTime:(NSTimeInterval)now;

/**
 * @brief Build an immutable UI snapshot at monotonic timestamp `now`.
 *
 * @param now Monotonic timestamp in seconds.
 * @param inputLevel Normalized live input level in `[0.0, 1.0]`.
 * @return Status snapshot for UI rendering.
 */
- (SLMicStatusSnapshot *)snapshotAtTime:(NSTimeInterval)now inputLevel:(float)inputLevel;

@end

/**
 * @brief Objective-C facade for microphone protocol helpers and NSUserDefaults preferences.
 */
@interface SLMicProtocol : NSObject

+ (SLMicMode)modeFromString:(nullable NSString *)text;
+ (NSString *)modeToString:(SLMicMode)mode;
+ (nullable NSURL *)webSocketURLFromBaseURL:(nullable NSURL *)baseHTTPSURL;
+ (NSData *)buildAudioFrameWithFlags:(uint8_t)flags
                            sequence:(uint16_t)sequence
                         timestampMs:(uint32_t)timestampMs
                         opusPayload:(nullable NSData *)opusPayload;
+ (BOOL)parseAudioFrame:(nullable NSData *)frameData
              headerOut:(SLMicAudioFrameHeader * _Nullable)headerOut
         opusPayloadOut:(NSData * _Nullable * _Nullable)opusPayloadOut;
+ (NSString *)buildMicStateJSONWithCapturing:(BOOL)capturing mode:(SLMicMode)mode;
+ (NSString *)buildPingJSONWithTimestampMs:(uint64_t)timestampMs;
+ (SLMicMode)loadModePreference:(nullable NSUserDefaults *)defaults;
+ (void)saveModePreference:(SLMicMode)mode defaults:(nullable NSUserDefaults *)defaults;
+ (BOOL)loadKeepBluetoothA2DPPreference:(nullable NSUserDefaults *)defaults;
+ (void)saveKeepBluetoothA2DPPreference:(BOOL)keepA2DP defaults:(nullable NSUserDefaults *)defaults;

@end

/**
 * @brief Parse a protocol mode string (`"auto"`, `"manual"`, `"off"`) into `SLMicMode`.
 */
SLMicMode SLMicModeFromString(NSString * _Nullable text);

/**
 * @brief Convert `SLMicMode` into the canonical protocol string (`"auto"`, `"manual"`, `"off"`).
 */
NSString *SLMicModeToString(SLMicMode mode);

/**
 * @brief Build the `wss://...` `/sidelantern/v1/mic` WebSocket URL from a base HTTPS URL.
 *
 * @param baseHTTPSURL Paired host HTTPS base URL (e.g. `https://127.0.0.1:47984`).
 * @return WebSocket URL (`wss://.../sidelantern/v1/mic`), or nil if invalid.
 */
NSURL * _Nullable SLMicWebSocketURLFromBaseURL(NSURL * _Nullable baseHTTPSURL);

/**
 * @brief Encode an 8-byte binary microphone frame header followed by the raw Opus packet.
 *
 * @param flags Frame flags (`SLMicFlag*`).
 * @param sequence Wrapping 16-bit sequence number.
 * @param timestampMs Monotonic relative capture timestamp in milliseconds.
 * @param opusPayload Raw Opus packet bytes (may be nil/empty when `SLMicFlagDtxSilence` is set).
 * @return Wire-formatted binary WebSocket message payload.
 */
NSData *SLMicBuildAudioFrame(uint8_t flags,
                             uint16_t sequence,
                             uint32_t timestampMs,
                             NSData * _Nullable opusPayload);

/**
 * @brief Parse an 8-byte binary microphone frame header and extract the Opus payload slice.
 *
 * @param frameData Raw WebSocket binary frame payload.
 * @param headerOut Receives parsed header fields on success.
 * @param opusPayloadOut Optional pointer receiving the Opus payload bytes on success.
 * @return YES if the frame header and payload constraints are valid.
 */
BOOL SLMicParseAudioFrame(NSData * _Nullable frameData,
                          SLMicAudioFrameHeader * _Nullable headerOut,
                          NSData * _Nullable * _Nullable opusPayloadOut);

/**
 * @brief Serialize a `mic_state` JSON control message (`Client -> Host`).
 */
NSString *SLMicBuildMicStateJSON(BOOL capturing, SLMicMode mode);

/**
 * @brief Serialize a `ping` JSON keepalive message (`Client -> Host`).
 */
NSString *SLMicBuildPingJSON(uint64_t timestampMs);

/**
 * @brief Load the persisted `SLMicMode` from `NSUserDefaults` (defaults to `SLMicModeAuto`).
 */
SLMicMode SLMicLoadModePreference(NSUserDefaults * _Nullable defaults);

/**
 * @brief Persist `SLMicMode` to `NSUserDefaults`.
 */
void SLMicSaveModePreference(SLMicMode mode, NSUserDefaults * _Nullable defaults);

/**
 * @brief Load whether Bluetooth A2DP output should be preserved (using built-in device mic).
 */
BOOL SLMicLoadKeepBluetoothA2DPPreference(NSUserDefaults * _Nullable defaults);

/**
 * @brief Persist whether Bluetooth A2DP output should be preserved.
 */
void SLMicSaveKeepBluetoothA2DPPreference(BOOL keepA2DP, NSUserDefaults * _Nullable defaults);

NS_ASSUME_NONNULL_END
