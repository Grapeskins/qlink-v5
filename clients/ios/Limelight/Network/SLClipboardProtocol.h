#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const NSUInteger SLClipboardMaxTextBytes;
FOUNDATION_EXPORT const NSUInteger SLClipboardMaxRequestBodyBytes;
FOUNDATION_EXPORT NSString * const SLClipboardEndpointPath;
FOUNDATION_EXPORT NSString * const SLClipboardSyncEnabledDefaultsKey;

typedef NS_ENUM(NSInteger, SLClipboardPayloadValidationResult) {
    SLClipboardPayloadValid = 0,
    SLClipboardPayloadEmpty = 1,
    SLClipboardPayloadTooLarge = 2,
    SLClipboardPayloadInvalid = 3,
};

/**
 * @brief Computes the 64-character lowercase hexadecimal SHA-256 digest of raw bytes.
 *
 * @param data Input bytes. Returns an empty string if nil.
 * @return Lowercase hexadecimal SHA-256 string, or empty string if data is nil.
 */
FOUNDATION_EXPORT NSString *SLClipboardSHA256HexForData(NSData * _Nullable data);

/**
 * @brief Computes the 64-character lowercase hexadecimal SHA-256 digest of a UTF-8 string.
 *
 * @param text Input string. Returns an empty string if nil, empty, or not encodable as UTF-8.
 * @return Lowercase hexadecimal SHA-256 string, or empty string when empty/invalid.
 */
FOUNDATION_EXPORT NSString *SLClipboardSHA256HexForString(NSString * _Nullable text);

/**
 * @brief Builds the HTTPS URL for `/sidelantern/v1/clipboard`.
 *
 * @param baseURL Paired HTTPS base URL (must use the `https` scheme and a non-empty host).
 * @param sinceRevision Optional revision cursor (`since=<rev>` appended when > 0).
 * @param metaOnly Whether to append `meta_only=1` (used during baseline priming).
 * @return Constructed endpoint URL, or nil if baseURL is invalid.
 */
FOUNDATION_EXPORT NSURL * _Nullable SLClipboardURL(NSURL *baseURL, uint64_t sinceRevision, BOOL metaOnly);

/**
 * @brief Validates UTF-8 text and encodes the JSON request body `{"text":"..."}` for PUT.
 *
 * Rejects empty text, embedded NUL bytes, malformed UTF-8, text exceeding 1 MiB UTF-8,
 * or serialized JSON exceeding 1.5 MiB.
 *
 * @param text Clipboard text to encode.
 * @param validationOut Optional out-parameter receiving the validation result.
 * @return Encoded JSON data, or nil if validation failed.
 */
FOUNDATION_EXPORT NSData * _Nullable SLClipboardEncodePutPayload(NSString * _Nullable text,
                                                                 SLClipboardPayloadValidationResult * _Nullable validationOut);

/**
 * @brief Builds a `GET /sidelantern/v1/clipboard` URL request.
 *
 * @param baseURL Paired HTTPS base URL.
 * @param sinceRevision Last observed host revision (`> 0` appends `since=<rev>`).
 * @param metaOnly Whether to request metadata only (`meta_only=1`).
 * @param timeout Request timeout in seconds (defaults to 10s when `<= 0`).
 * @return Configured URL request, or nil if baseURL is invalid.
 */
FOUNDATION_EXPORT NSURLRequest * _Nullable SLClipboardGetRequest(NSURL *baseURL,
                                                                 uint64_t sinceRevision,
                                                                 BOOL metaOnly,
                                                                 NSTimeInterval timeout);

/**
 * @brief Builds a `PUT /sidelantern/v1/clipboard` URL request with JSON payload.
 *
 * @param baseURL Paired HTTPS base URL.
 * @param text Clipboard text to send.
 * @param timeout Request timeout in seconds (defaults to 10s when `<= 0`).
 * @param validationOut Optional out-parameter receiving payload validation result.
 * @return Configured URL request, or nil if baseURL or payload is invalid.
 */
FOUNDATION_EXPORT NSURLRequest * _Nullable SLClipboardPutRequest(NSURL *baseURL,
                                                                 NSString * _Nullable text,
                                                                 NSTimeInterval timeout,
                                                                 SLClipboardPayloadValidationResult * _Nullable validationOut);

/**
 * @brief Parsed response from `/sidelantern/v1/clipboard` (`GET` or `PUT`).
 */
@interface SLClipboardResponse : NSObject

@property (nonatomic, readonly) NSInteger statusCode;
@property (nonatomic, readonly) uint64_t revision;
@property (nonatomic, readonly) BOOL hasText;
@property (nonatomic, copy, readonly, nullable) NSString *contentHash;
@property (nonatomic, copy, readonly, nullable) NSString *text;
@property (nonatomic, copy, readonly, nullable) NSString *errorCode;
@property (nonatomic, readonly) BOOL applied;
@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) BOOL valid;

/**
 * @brief Parses an HTTP clipboard response from NSURLSession callback values.
 */
+ (instancetype)parseWithData:(nullable NSData *)data
                     response:(nullable NSHTTPURLResponse *)response
                        error:(nullable NSError *)error;

/**
 * @brief Parses an HTTP clipboard response from explicit status code, headers, data, and error.
 */
+ (instancetype)parseWithStatusCode:(NSInteger)statusCode
                            headers:(nullable NSDictionary *)headers
                               data:(nullable NSData *)data
                              error:(nullable NSError *)error;

@end

NS_ASSUME_NONNULL_END
