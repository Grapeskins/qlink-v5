#import "SLDiagnosticsLog.h"
#import "SLLanguageManager.h"
#import <TargetConditionals.h>
#import <sys/utsname.h>

#if TARGET_OS_IOS && !TARGET_OS_TV
#import <UIKit/UIKit.h>
#import <OSLog/OSLog.h>
#import "TailscaleManager.h"
#import "SLEasyTierManager.h"
#import "SLNetworkRouter.h"
#endif

NSUInteger const SLDiagnosticsLogDefaultMaxFileSizeBytes = 512 * 1024;
NSUInteger const SLDiagnosticsLogMaxRetainedExports = 3;

static NSString * const SLDiagnosticsLogErrorDomain = @"com.sidelantern.diagnostics.log";
static NSString * const SLDiagnosticsActiveLogFilename = @"sidelantern.log";
static NSString * const SLDiagnosticsRotatedLogFilename = @"sidelantern.log.1";
static NSUInteger const SLDiagnosticsOSLogMaxEntries = 1000;
static NSUInteger const SLDiagnosticsOSLogMaxScannedEntries = 50000;
static NSTimeInterval const SLDiagnosticsOSLogWindowSeconds = 2.0 * 60.0 * 60.0;
static NSTimeInterval const SLDiagnosticsOSLogMaxScanSeconds = 2.5;

@interface SLRedactionRule : NSObject
@property (nonatomic, strong) NSRegularExpression *regex;
@property (nonatomic, copy) NSString *replacement;
+ (nullable instancetype)ruleWithPattern:(NSString *)pattern
                                 options:(NSRegularExpressionOptions)options
                             replacement:(NSString *)replacement;
@end

@implementation SLRedactionRule

+ (nullable instancetype)ruleWithPattern:(NSString *)pattern
                                 options:(NSRegularExpressionOptions)options
                             replacement:(NSString *)replacement {
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                           options:options
                                                                             error:&error];
    if (regex == nil) {
        return nil;
    }
    SLRedactionRule *rule = [[SLRedactionRule alloc] init];
    rule.regex = regex;
    rule.replacement = replacement;
    return rule;
}

@end

@interface SLDiagnosticsLog ()
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, strong) NSDateFormatter *lineTimestampFormatter;
@end

@implementation SLDiagnosticsLog

+ (instancetype)sharedLog {
    static SLDiagnosticsLog *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *cachesDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        if (cachesDir.length == 0) {
            cachesDir = NSTemporaryDirectory();
        }
        NSURL *logDirURL = [[NSURL fileURLWithPath:cachesDir isDirectory:YES]
                            URLByAppendingPathComponent:@"SideLanternLogs" isDirectory:YES];
        NSURL *exportDirURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                               URLByAppendingPathComponent:@"SideLanternDiagnostics" isDirectory:YES];
        shared = [[SLDiagnosticsLog alloc] initWithLogDirectoryURL:logDirURL
                                                exportDirectoryURL:exportDirURL
                                                  maxFileSizeBytes:SLDiagnosticsLogDefaultMaxFileSizeBytes];
    });
    return shared;
}

- (instancetype)initWithLogDirectoryURL:(NSURL *)logDirectoryURL
                     exportDirectoryURL:(NSURL *)exportDirectoryURL
                       maxFileSizeBytes:(NSUInteger)maxFileSizeBytes {
    if ((self = [super init])) {
        _logDirectoryURL = [logDirectoryURL copy];
        _exportDirectoryURL = [exportDirectoryURL copy];
        _maxFileSizeBytes = (maxFileSizeBytes > 0) ? maxFileSizeBytes : SLDiagnosticsLogDefaultMaxFileSizeBytes;
        _ioQueue = dispatch_queue_create("com.sidelantern.diagnostics.log", DISPATCH_QUEUE_SERIAL);

        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
        _lineTimestampFormatter = formatter;
    }
    return self;
}

#pragma mark - Secret Redaction

+ (NSArray<SLRedactionRule *> *)redactionRules {
    static NSArray<SLRedactionRule *> *rules = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<SLRedactionRule *> *list = [NSMutableArray array];
        void (^addRule)(NSString *, NSRegularExpressionOptions, NSString *) =
            ^(NSString *pattern, NSRegularExpressionOptions options, NSString *replacement) {
                SLRedactionRule *rule = [SLRedactionRule ruleWithPattern:pattern options:options replacement:replacement];
                if (rule != nil) {
                    [list addObject:rule];
                }
            };

        NSString * const sensitiveKeys =
            @"rikey|rikeyhex|networksecret|network_secret|password|pin|clientpairingsecret|serverchallengeresp";

        // 1. PEM private keys (multiline, including PKCS8 / EC / RSA)
        addRule(@"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
                0,
                @"[REDACTED_PRIVATE_KEY]");

        // 2. EasyTier invite tokens (sl-et://v1/...)
        addRule(@"sl-et://v1/(?!\\[REDACTED\\])[^\\s\"'<>\\)\\]},;]+",
                NSRegularExpressionCaseInsensitive,
                @"sl-et://v1/[REDACTED]");

        // 3. URL userinfo credentials (scheme://user:pass@host)
        addRule(@"(://[^/\\s:@]+:)(?!\\[REDACTED\\])([^/\\s@]+)(@)",
                0,
                @"$1[REDACTED]$3");

        // 4. Authorization: Bearer ... (raw header, query/KV, or JSON)
        addRule(@"([\"']?Authorization[\"']?\\s*[:=]\\s*[\"']?Bearer\\s+)(?!\\[REDACTED\\])[^\\s\"',;\\}\\]&]+",
                NSRegularExpressionCaseInsensitive,
                @"$1[REDACTED]");

        // 5. JSON quoted sensitive keys (handles escaped quotes cleanly without catastrophic backtracking)
        addRule([NSString stringWithFormat:@"(\"(?:%@)\"\\s*:\\s*\")([^\"\\\\]*(?:\\\\.[^\"\\\\]*)*)(\")", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1[REDACTED]$3");

        // 6. JSON unquoted sensitive values (e.g. "pin": 1234)
        addRule([NSString stringWithFormat:@"(\"(?:%@)\"\\s*:\\s*)(?!\\[REDACTED\\])([^\\s\"',;\\}\\]\\)]+)", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1[REDACTED]");

        // 7. key="value" / key='value' (also handles URL-encoded %3D, opposite quotes, and escaped quotes)
        addRule([NSString stringWithFormat:@"(\\b(?:%@)\\s*(?:=|%%3D)\\s*)([\"'])((?:\\\\.|(?!\\2)[^\\\\])*)\\2", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1$2[REDACTED]$2");

        // 8. Query / key=value (unquoted; handles URL-encoded %3D and stops before & or %26 and closing delimiters)
        addRule([NSString stringWithFormat:@"(\\b(?:%@)\\s*(?:=|%%3D)\\s*)(?!\\[REDACTED\\])((?:(?!%%26)[^\\s\"'&,;\\}\\]\\)])+)", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1[REDACTED]");

        // 9. Non-JSON key: "value" / key: 'value' (also handles URL-encoded %3A, opposite quotes, and escaped quotes)
        addRule([NSString stringWithFormat:@"(\\b(?:%@)\\s*(?::|%%3A)\\s*)([\"'])((?:\\\\.|(?!\\2)[^\\\\])*)\\2", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1$2[REDACTED]$2");

        // 10. Non-JSON key: value (unquoted; handles URL-encoded %3A and stops before & or %26 and closing delimiters)
        addRule([NSString stringWithFormat:@"(\\b(?:%@)\\s*(?::|%%3A)\\s*)(?!\\[REDACTED\\])((?:(?!%%26)[^\\s\"'&,;\\}\\]\\)])+)", sensitiveKeys],
                NSRegularExpressionCaseInsensitive,
                @"$1[REDACTED]");

        rules = [list copy];
    });
    return rules;
}

+ (NSString *)redactLogText:(nullable NSString *)text {
    if (text.length == 0) {
        return @"";
    }
    NSMutableString *mutable = [text mutableCopy];
    for (SLRedactionRule *rule in [self redactionRules]) {
        [rule.regex replaceMatchesInString:mutable
                                   options:0
                                     range:NSMakeRange(0, mutable.length)
                              withTemplate:rule.replacement];
    }
    return [mutable copy];
}

+ (NSString *)sanitizedHostPortFromNodeURL:(nullable NSString *)rawURL {
    if (![rawURL isKindOfClass:[NSString class]]) {
        return @"[invalid-node]";
    }
    NSString *trimmed = [rawURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        return @"[invalid-node]";
    }

    NSString *parseTarget = [trimmed containsString:@"://"]
        ? trimmed
        : [NSString stringWithFormat:@"tcp://%@", trimmed];
    NSURLComponents *components = [NSURLComponents componentsWithString:parseTarget];
    NSString *host = components.host;
    if (host.length == 0) {
        return @"[invalid-node]";
    }
    if ([host containsString:@":"] && !([host hasPrefix:@"["] && [host hasSuffix:@"]"])) {
        host = [NSString stringWithFormat:@"[%@]", host];
    }
    if (components.port != nil) {
        return [NSString stringWithFormat:@"%@:%@", host, components.port];
    }
    return host;
}

#pragma mark - Rotating File Recorder

+ (void)recordLogLine:(NSString *)line {
    [[self sharedLog] recordLogLine:line];
}

- (void)recordLogLine:(NSString *)line {
    if (line.length == 0) {
        return;
    }
    NSDate *now = [NSDate date];
    NSString *lineCopy = [line copy];
    dispatch_async(self.ioQueue, ^{
        @autoreleasepool {
            [self appendLineOnIOQueue:lineCopy timestamp:now];
        }
    });
}

- (void)flushSynchronously {
    dispatch_sync(self.ioQueue, ^{});
}

- (NSURL *)activeLogFileURL {
    return [self.logDirectoryURL URLByAppendingPathComponent:SLDiagnosticsActiveLogFilename isDirectory:NO];
}

- (NSURL *)rotatedLogFileURL {
    return [self.logDirectoryURL URLByAppendingPathComponent:SLDiagnosticsRotatedLogFilename isDirectory:NO];
}

- (BOOL)ensureDirectoryExcludedFromBackup:(NSURL *)dirURL error:(NSError * _Nullable * _Nullable)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtURL:dirURL withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    [dirURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return YES;
}

- (void)appendLineOnIOQueue:(NSString *)rawLine timestamp:(NSDate *)timestamp {
    if (![self ensureDirectoryExcludedFromBackup:self.logDirectoryURL error:nil]) {
        return;
    }

    NSString *redacted = [SLDiagnosticsLog redactLogText:rawLine];
    NSString *trimmed = [redacted stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (trimmed.length == 0) {
        return;
    }

    NSString *ts = [self.lineTimestampFormatter stringFromDate:timestamp];
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", ts, trimmed];
    NSData *entryData = [entry dataUsingEncoding:NSUTF8StringEncoding];
    if (entryData.length == 0) {
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *activeURL = [self activeLogFileURL];
    NSURL *rotatedURL = [self rotatedLogFileURL];

    NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:activeURL.path error:nil];
    unsigned long long currentSize = [attrs fileSize];

    if (currentSize > 0 && (currentSize + (unsigned long long)entryData.length) > (unsigned long long)self.maxFileSizeBytes) {
        [fm removeItemAtURL:rotatedURL error:nil];
        [fm moveItemAtURL:activeURL toURL:rotatedURL error:nil];
        [rotatedURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    }

    if (![fm fileExistsAtPath:activeURL.path]) {
        if ([entryData writeToURL:activeURL atomically:NO]) {
            [activeURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        }
        return;
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:activeURL error:nil];
    if (handle == nil) {
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:entryData];
    } @catch (NSException *exception) {
        // Ignore I/O failures to avoid impacting runtime logging
    } @finally {
        [handle closeFile];
    }
}

- (NSString *)readBufferedLogsOnIOQueue {
    NSMutableString *combined = [NSMutableString string];
    NSArray<NSURL *> *files = @[[self rotatedLogFileURL], [self activeLogFileURL]];
    for (NSURL *fileURL in files) {
        NSData *data = [NSData dataWithContentsOfURL:fileURL];
        if (data.length == 0) {
            continue;
        }
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (chunk == nil) {
            chunk = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        }
        if (chunk.length > 0) {
            if (combined.length > 0 && ![combined hasSuffix:@"\n"]) {
                [combined appendString:@"\n"];
            }
            [combined appendString:chunk];
        }
    }
    return [combined copy];
}

#pragma mark - Export Bundle Builder

+ (void)exportRedactedLogFileWithCompletion:(void (^)(NSURL * _Nullable fileURL, NSError * _Nullable error))completion {
    [[self sharedLog] exportRedactedLogFileWithCompletion:completion];
}

+ (NSString *)hardwareMachineIdentifier {
    struct utsname systemInfo;
    if (uname(&systemInfo) == 0) {
        NSString *machine = [NSString stringWithUTF8String:systemInfo.machine];
        if (machine.length > 0) {
            return machine;
        }
    }
    return @"unknown";
}

+ (NSDateFormatter *)utcISO8601Formatter {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    return formatter;
}

+ (NSDateFormatter *)localTimestampFormatter {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    formatter.timeZone = [NSTimeZone localTimeZone];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss ZZZZ";
    return formatter;
}

+ (NSDateFormatter *)exportFilenameFormatter {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    formatter.timeZone = [NSTimeZone localTimeZone];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    return formatter;
}

- (NSString *)buildHeaderSnapshotWithDeviceSummary:(NSString *)deviceSummary exportDate:(NSDate *)exportDate {
    NSString *version = [SLLanguageManager appVersionDisplayString];
    NSString *commit = [SLLanguageManager gitCommitDisplayString];
    NSString *selectedLang = SLLanguageManager.sharedManager.selectedLanguageCode ?: @"system";
    NSArray<NSString *> *preferred = [NSLocale preferredLanguages];
    NSString *preferredSummary = preferred.count > 0 ? [preferred componentsJoinedByString:@", "] : @"unknown";

    NSString *utcTime = [[SLDiagnosticsLog utcISO8601Formatter] stringFromDate:exportDate];
    NSString *localTime = [[SLDiagnosticsLog localTimestampFormatter] stringFromDate:exportDate];

    NSMutableString *out = [NSMutableString string];
    [out appendString:@"=== SideLantern Diagnostics Snapshot ===\n"];
    [out appendFormat:@"App: SideLantern\n"];
    [out appendFormat:@"Version: %@\n", version];
    [out appendFormat:@"Git Commit: %@\n", commit];
    [out appendFormat:@"Device / OS: %@\n", deviceSummary];
    [out appendFormat:@"App Language: %@ (system preferred: %@)\n", selectedLang, preferredSummary];
    [out appendFormat:@"Timestamp (UTC): %@\n", utcTime];
    [out appendFormat:@"Timestamp (Local): %@\n", localTime];
    return [out copy];
}

- (NSString *)buildNetworkMeshSummary {
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"\n=== Network / Mesh Summary ===\n"];

#if TARGET_OS_IOS && !TARGET_OS_TV
    SLNetworkRouter *router = [SLNetworkRouter sharedRouter];
    NSString *activeProvider = router.activeProviderId.length > 0 ? router.activeProviderId : @"none";
    NSString *activeTargetIP = router.activeTargetIP.length > 0 ? router.activeTargetIP : @"none";
    [out appendFormat:@"SLNetworkRouter: activeProviderId=%@, activeTargetIP=%@\n", activeProvider, activeTargetIP];

    TailscaleManager *ts = [TailscaleManager sharedManager];
    TailscaleState *tsState = ts.state;
    NSUInteger tsOnlinePeers = 0;
    for (TailscalePeer *peer in tsState.peers) {
        if (peer.online) {
            tsOnlinePeers++;
        }
    }
    [out appendFormat:@"Tailscale: enabled=%@, available=%@, phase=%@, ip=%@, connectionMode=%@, relay=%@, peers=%lu (online=%lu)\n",
     ts.enabled ? @"YES" : @"NO",
     ts.isAvailable ? @"YES" : @"NO",
     tsState.phaseString.length > 0 ? tsState.phaseString : @"stopped",
     tsState.ip.length > 0 ? tsState.ip : @"none",
     tsState.connectionMode.length > 0 ? tsState.connectionMode : @"none",
     tsState.relay.length > 0 ? tsState.relay : @"none",
     (unsigned long)tsState.peers.count,
     (unsigned long)tsOnlinePeers];

    SLEasyTierManager *et = [SLEasyTierManager sharedManager];
    SLEasyTierState *etState = et.state;
    NSUInteger etOnlinePeers = 0;
    for (SLEasyTierPeer *peer in etState.peers) {
        if (peer.online) {
            etOnlinePeers++;
        }
    }
    NSMutableArray<NSString *> *sanitizedNodes = [NSMutableArray array];
    for (NSString *rawNode in et.customPeers) {
        [sanitizedNodes addObject:[SLDiagnosticsLog sanitizedHostPortFromNodeURL:rawNode]];
    }
    NSString *nodeList = sanitizedNodes.count > 0 ? [sanitizedNodes componentsJoinedByString:@", "] : @"none";
    [out appendFormat:@"EasyTier: enabled=%@, available=%@, phase=%@, signalingConnected=%@, ip=%@, connectionMode=%@, directIpFamily=%@, relay=%@, peers=%lu (online=%lu), nodes=[%@]\n",
     et.enabled ? @"YES" : @"NO",
     et.isAvailable ? @"YES" : @"NO",
     etState.phaseString.length > 0 ? etState.phaseString : @"stopped",
     etState.signalingConnected ? @"YES" : @"NO",
     etState.ip.length > 0 ? etState.ip : @"none",
     etState.connectionMode.length > 0 ? etState.connectionMode : @"none",
     etState.directIpFamily.length > 0 ? etState.directIpFamily : @"none",
     etState.relay.length > 0 ? etState.relay : @"none",
     (unsigned long)etState.peers.count,
     (unsigned long)etOnlinePeers,
     nodeList];
#else
    [out appendString:@"SLNetworkRouter: unavailable on non-iOS build\n"];
    [out appendString:@"Tailscale: unavailable on non-iOS build\n"];
    [out appendString:@"EasyTier: unavailable on non-iOS build\n"];
#endif

    return [out copy];
}

#if TARGET_OS_IOS && !TARGET_OS_TV
static NSString *SLOSLogLevelName(OSLogEntryLogLevel level) {
    switch (level) {
        case OSLogEntryLogLevelDebug:
            return @"DEBUG";
        case OSLogEntryLogLevelInfo:
            return @"INFO";
        case OSLogEntryLogLevelNotice:
            return @"NOTICE";
        case OSLogEntryLogLevelError:
            return @"ERROR";
        case OSLogEntryLogLevelFault:
            return @"FAULT";
        case OSLogEntryLogLevelUndefined:
        default:
            return @"LOG";
    }
}
#endif

- (NSString *)buildProcessOSLogSection {
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"\n=== Process OSLogStore (Last 2h, up to 1000 entries) ===\n"];

#if TARGET_OS_IOS && !TARGET_OS_TV
    if (@available(iOS 15.0, *)) {
        @try {
            NSError *storeError = nil;
            OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:&storeError];
            if (store == nil) {
                [out appendFormat:@"(OSLogStore unavailable: %@)\n", storeError.localizedDescription ?: @"unknown error"];
                return [out copy];
            }

            NSDate *sinceDate = [NSDate dateWithTimeIntervalSinceNow:-SLDiagnosticsOSLogWindowSeconds];
            NSError *enumError = nil;
            OSLogEnumerator *enumerator = [store entriesEnumeratorWithOptions:OSLogEnumeratorReverse
                                                                     position:nil
                                                                    predicate:nil
                                                                        error:&enumError];
            if (enumerator == nil) {
                [out appendFormat:@"(OSLogStore enumeration failed: %@)\n", enumError.localizedDescription ?: @"unknown error"];
                return [out copy];
            }

            NSMutableArray<OSLogEntryLog *> *collected = [NSMutableArray arrayWithCapacity:SLDiagnosticsOSLogMaxEntries];
            NSUInteger scanned = 0;
            NSTimeInterval scanStart = NSProcessInfo.processInfo.systemUptime;
            BOOL hitEntryCap = NO;
            BOOL hitScanCap = NO;
            BOOL hitTimeCap = NO;

            while (YES) {
                @autoreleasepool {
                    OSLogEntry *entry = [enumerator nextObject];
                    if (entry == nil) {
                        break;
                    }
                    scanned++;
                    if (entry.date != nil && [entry.date compare:sinceDate] == NSOrderedAscending) {
                        break;
                    }
                    if ([entry isKindOfClass:[OSLogEntryLog class]]) {
                        [collected addObject:(OSLogEntryLog *)entry];
                        if (collected.count >= SLDiagnosticsOSLogMaxEntries) {
                            hitEntryCap = YES;
                            break;
                        }
                    }
                    if (scanned >= SLDiagnosticsOSLogMaxScannedEntries) {
                        hitScanCap = YES;
                        break;
                    }
                    if ((NSProcessInfo.processInfo.systemUptime - scanStart) >= SLDiagnosticsOSLogMaxScanSeconds) {
                        hitTimeCap = YES;
                        break;
                    }
                }
            }

            if (collected.count == 0) {
                [out appendString:@"(no OSLog entries captured in the past 2 hours)\n"];
                return [out copy];
            }

            if (hitEntryCap || hitScanCap || hitTimeCap) {
                [out appendFormat:@"(captured latest %lu entries; scanned %lu records%@)\n",
                 (unsigned long)collected.count,
                 (unsigned long)scanned,
                 hitTimeCap ? @", time cap reached" : (hitScanCap ? @", scan cap reached" : @"")];
            }

            NSDateFormatter *tsFormatter = [SLDiagnosticsLog utcISO8601Formatter];
            for (NSInteger i = (NSInteger)collected.count - 1; i >= 0; i--) {
                @autoreleasepool {
                    OSLogEntryLog *logEntry = collected[(NSUInteger)i];
                    NSString *ts = [tsFormatter stringFromDate:logEntry.date] ?: @"-";
                    NSString *level = SLOSLogLevelName(logEntry.level);
                    NSString *subsystem = logEntry.subsystem.length > 0 ? logEntry.subsystem : @"-";
                    NSString *category = logEntry.category.length > 0 ? logEntry.category : @"-";
                    NSString *msg = [SLDiagnosticsLog redactLogText:logEntry.composedMessage];
                    [out appendFormat:@"%@ [%@] [%@/%@] %@\n", ts, level, subsystem, category, msg];
                }
            }
        } @catch (NSException *exception) {
            [out appendFormat:@"(OSLogStore exception: %@ - %@)\n", exception.name, exception.reason ?: @""];
        }
    } else {
        [out appendString:@"(OSLogStore requires iOS 15.0 or later)\n"];
    }
#else
    [out appendString:@"(OSLogStore skipped on non-iOS build)\n"];
#endif

    return [out copy];
}

- (void)pruneOldExportFilesKeepingLatest:(NSUInteger)maxKeep {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:self.exportDirectoryURL
                                includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLCreationDateKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    if (items.count <= maxKeep) {
        return;
    }

    NSMutableArray<NSURL *> *logFiles = [NSMutableArray array];
    for (NSURL *url in items) {
        if ([url.pathExtension.lowercaseString isEqualToString:@"log"]) {
            [logFiles addObject:url];
        }
    }
    if (logFiles.count <= maxKeep) {
        return;
    }

    [logFiles sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *dateA = nil;
        NSDate *dateB = nil;
        [a getResourceValue:&dateA forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&dateB forKey:NSURLContentModificationDateKey error:nil];
        if (dateA == nil) {
            [a getResourceValue:&dateA forKey:NSURLCreationDateKey error:nil];
        }
        if (dateB == nil) {
            [b getResourceValue:&dateB forKey:NSURLCreationDateKey error:nil];
        }
        NSComparisonResult dateCmp = [dateB compare:dateA];
        if (dateCmp != NSOrderedSame) {
            return dateCmp;
        }
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];

    for (NSUInteger i = maxKeep; i < logFiles.count; i++) {
        [fm removeItemAtURL:logFiles[i] error:nil];
    }
}

- (void)exportRedactedLogFileWithCompletion:(void (^)(NSURL * _Nullable fileURL, NSError * _Nullable error))completion {
    // Capture UIKit device metadata safely on main thread when available
    NSString *machine = [SLDiagnosticsLog hardwareMachineIdentifier];
    NSString *deviceSummary = nil;
#if TARGET_OS_IOS && !TARGET_OS_TV
    if ([NSThread isMainThread]) {
        UIDevice *dev = UIDevice.currentDevice;
        deviceSummary = [NSString stringWithFormat:@"%@ %@ · %@ (%@)",
                         dev.systemName ?: @"iOS",
                         dev.systemVersion ?: @"unknown",
                         dev.model ?: @"iOS Device",
                         machine];
    }
#endif
    if (deviceSummary == nil) {
        deviceSummary = [NSString stringWithFormat:@"%@ (%@)",
                         NSProcessInfo.processInfo.operatingSystemVersionString ?: @"unknown",
                         machine];
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            // 1. Drain serial recorder queue and snapshot buffered log files
            __block NSString *bufferedLogs = @"";
            dispatch_sync(self.ioQueue, ^{
                bufferedLogs = [self readBufferedLogsOnIOQueue];
            });

            // 2. Build all sections
            NSDate *exportDate = [NSDate date];
            NSMutableString *bundle = [NSMutableString string];
            [bundle appendString:[self buildHeaderSnapshotWithDeviceSummary:deviceSummary exportDate:exportDate]];
            [bundle appendString:[self buildNetworkMeshSummary]];

            [bundle appendString:@"\n=== App Logger Buffer ===\n"];
            if (bufferedLogs.length > 0) {
                [bundle appendString:[SLDiagnosticsLog redactLogText:bufferedLogs]];
                if (![bundle hasSuffix:@"\n"]) {
                    [bundle appendString:@"\n"];
                }
            } else {
                [bundle appendString:@"(no buffered app log lines)\n"];
            }

            [bundle appendString:[self buildProcessOSLogSection]];

            // Defense-in-depth final redaction pass across the entire exported bundle
            NSString *finalRedacted = [SLDiagnosticsLog redactLogText:bundle];
            NSData *utf8Data = [finalRedacted dataUsingEncoding:NSUTF8StringEncoding];

            NSError *ioError = nil;
            if (![self ensureDirectoryExcludedFromBackup:self.exportDirectoryURL error:&ioError]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion != nil) {
                        completion(nil, ioError);
                    }
                });
                return;
            }

            NSString *stamp = [[SLDiagnosticsLog exportFilenameFormatter] stringFromDate:exportDate];
            NSString *baseName = [NSString stringWithFormat:@"sidelantern-ios-%@", stamp];
            NSFileManager *fm = [NSFileManager defaultManager];
            NSURL *targetURL = [self.exportDirectoryURL URLByAppendingPathComponent:[baseName stringByAppendingString:@".log"]
                                                                        isDirectory:NO];
            NSUInteger collisionSuffix = 1;
            while ([fm fileExistsAtPath:targetURL.path]) {
                NSString *candidate = [NSString stringWithFormat:@"%@-%lu.log", baseName, (unsigned long)collisionSuffix];
                targetURL = [self.exportDirectoryURL URLByAppendingPathComponent:candidate isDirectory:NO];
                collisionSuffix++;
            }

            if (utf8Data == nil) {
                ioError = [NSError errorWithDomain:SLDiagnosticsLogErrorDomain
                                              code:1
                                          userInfo:@{NSLocalizedDescriptionKey: @"Failed to encode diagnostic logs as UTF-8."}];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion != nil) {
                        completion(nil, ioError);
                    }
                });
                return;
            }

            BOOL wrote = [utf8Data writeToURL:targetURL options:NSDataWritingAtomic error:&ioError];
            if (!wrote) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion != nil) {
                        completion(nil, ioError);
                    }
                });
                return;
            }

            [targetURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            [self pruneOldExportFilesKeepingLatest:SLDiagnosticsLogMaxRetainedExports];

            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion != nil) {
                    completion(targetURL, nil);
                }
            });
        }
    });
}

@end
