#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSUInteger const SLDiagnosticsLogDefaultMaxFileSizeBytes;
FOUNDATION_EXPORT NSUInteger const SLDiagnosticsLogMaxRetainedExports;

@interface SLDiagnosticsLog : NSObject

@property (nonatomic, copy, readonly) NSURL *logDirectoryURL;
@property (nonatomic, copy, readonly) NSURL *exportDirectoryURL;
@property (nonatomic, readonly) NSUInteger maxFileSizeBytes;

+ (instancetype)sharedLog;

- (instancetype)initWithLogDirectoryURL:(NSURL *)logDirectoryURL
                     exportDirectoryURL:(NSURL *)exportDirectoryURL
                       maxFileSizeBytes:(NSUInteger)maxFileSizeBytes NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Scrubs secrets (stream keys, network secrets, invite tokens, passwords, PINs, bearer tokens, private keys).
+ (NSString *)redactLogText:(nullable NSString *)text;

/// Extracts only host:port from an EasyTier node URL, stripping scheme/userinfo/query/secrets.
+ (NSString *)sanitizedHostPortFromNodeURL:(nullable NSString *)rawURL;

/// Appends a formatted log line asynchronously to the rotating file recorder (redacted before write).
+ (void)recordLogLine:(NSString *)line;
- (void)recordLogLine:(NSString *)line;

/// Drains pending asynchronous file writes.
- (void)flushSynchronously;

/// Builds a redacted UTF-8 diagnostic .log file off the main thread and invokes completion on the main queue.
+ (void)exportRedactedLogFileWithCompletion:(void (^)(NSURL * _Nullable fileURL, NSError * _Nullable error))completion;
- (void)exportRedactedLogFileWithCompletion:(void (^)(NSURL * _Nullable fileURL, NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
