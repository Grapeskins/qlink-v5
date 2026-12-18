#import <Foundation/Foundation.h>
#import "SLClipboardProtocol.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SLClipboardSyncState) {
    SLClipboardSyncStateStopped = 0,
    SLClipboardSyncStatePaused = 1,
    SLClipboardSyncStateRunning = 2,
    SLClipboardSyncStateHostDisabled = 3,
    SLClipboardSyncStateUnsupported = 4,
};

typedef NS_ENUM(NSInteger, SLClipboardSendResult) {
    SLClipboardSendResultSent = 0,
    SLClipboardSendResultUnchanged = 1,
    SLClipboardSendResultEmpty = 2,
    SLClipboardSendResultTooLarge = 3,
    SLClipboardSendResultInvalidPayload = 4,
    SLClipboardSendResultHostDisabled = 5,
    SLClipboardSendResultUnsupported = 6,
    SLClipboardSendResultNoActiveStream = 7,
    SLClipboardSendResultFailed = 8,
};

typedef void (^SLClipboardCancelBlock)(void);

typedef SLClipboardCancelBlock _Nullable (^SLClipboardTransportBlock)(
    NSString *method,
    uint64_t sinceRevision,
    BOOL metaOnly,
    NSString * _Nullable text,
    void (^completion)(SLClipboardResponse *response));

typedef void (^SLClipboardPasteboardWriteBlock)(NSString *text);
typedef NSString * _Nullable (^SLClipboardPasteboardReadBlock)(void);

/**
 * @brief Coordinates bidirectional UTF-8 clipboard sync with a SideLantern host during an active stream.
 *
 * Host -> iOS syncs automatically via single-flight polling after baseline priming.
 * iOS -> Host runs strictly on explicit user action (never polls UIPasteboard in the background).
 */
@interface SLClipboardSyncManager : NSObject

@property (nonatomic, readonly) SLClipboardSyncState state;
@property (nonatomic, readonly) uint64_t lastHostRevision;
@property (nonatomic, copy, readonly, nullable) NSString *lastAppliedHash;
@property (nonatomic, copy, readonly, nullable) NSString *lastSentHash;
@property (nonatomic, readonly) NSTimeInterval currentPollInterval;

/// Normal polling interval in seconds (default 0.75s / 750ms).
@property (nonatomic) NSTimeInterval pollInterval;

/// Backoff polling interval in seconds when host returns 403 clipboard_disabled (default 5.0s / 5000ms).
@property (nonatomic) NSTimeInterval disabledBackoffInterval;

/// Invoked on callbackQueue (main queue by default) whenever sync state transitions.
@property (nonatomic, copy, nullable) void (^stateChangedHandler)(SLClipboardSyncState state);

/// Optional cleanup hook invoked once on invalidate/dealloc (e.g. to invalidate NSURLSession).
@property (nonatomic, copy, nullable) void (^cleanupHandler)(void);

/**
 * @brief Returns whether clipboard sync is enabled in standard NSUserDefaults (defaults to YES when unset).
 */
+ (BOOL)isClipboardSyncEnabled;

/**
 * @brief Returns whether clipboard sync is enabled in the specified NSUserDefaults (defaults to YES when unset).
 */
+ (BOOL)isClipboardSyncEnabledInUserDefaults:(NSUserDefaults *)userDefaults;

/**
 * @brief Persists the clipboard sync toggle to standard NSUserDefaults.
 */
+ (void)setClipboardSyncEnabled:(BOOL)enabled;

/**
 * @brief Persists the clipboard sync toggle to the specified NSUserDefaults.
 */
+ (void)setClipboardSyncEnabled:(BOOL)enabled inUserDefaults:(NSUserDefaults *)userDefaults;

/**
 * @brief Initializes a sync manager with injectable transport, pasteboard reader/writer, and callback queue.
 *
 * Pass nil for pasteboardWriter/pasteboardReader to use UIPasteboard on iOS/iPadOS (no-op on tvOS).
 * Pass nil for callbackQueue to use dispatch_get_main_queue().
 */
- (instancetype)initWithTransport:(SLClipboardTransportBlock)transport
                 pasteboardWriter:(nullable SLClipboardPasteboardWriteBlock)pasteboardWriter
                 pasteboardReader:(nullable SLClipboardPasteboardReadBlock)pasteboardReader
                    callbackQueue:(nullable dispatch_queue_t)callbackQueue NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithTransport:(SLClipboardTransportBlock)transport;
- (instancetype)init NS_UNAVAILABLE;

/**
 * @brief Starts baseline priming (`GET ?meta_only=1`) and automatic Host -> iOS polling.
 */
- (void)start;

/**
 * @brief Pauses polling while preserving baseline and revision state for seamless resume.
 */
- (void)pause;

/**
 * @brief Resumes polling after a prior pause without clobbering either clipboard.
 */
- (void)resume;

/**
 * @brief Stops polling and cancels in-flight poll requests without tearing down the transport.
 */
- (void)stop;

/**
 * @brief Stops all activity, cancels all in-flight requests, and invokes cleanupHandler once.
 */
- (void)invalidate;

/**
 * @brief Explicitly sends text to the host via `PUT /sidelantern/v1/clipboard`.
 *
 * Validates non-empty UTF-8 <= 1 MiB and updates revision/hash to prevent echo loops.
 */
- (void)sendTextToHost:(nullable NSString *)text
            completion:(nullable void (^)(SLClipboardSendResult result))completion;

/**
 * @brief Explicitly reads the local pasteboard on user action and sends its text to the host.
 *
 * This is the ONLY code path that invokes the pasteboard reader.
 */
- (void)sendCurrentPasteboardToHostWithCompletion:(nullable void (^)(SLClipboardSendResult result))completion;

@end

NS_ASSUME_NONNULL_END
