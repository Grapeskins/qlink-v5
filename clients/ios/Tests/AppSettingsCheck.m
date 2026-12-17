#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "SLLanguageManager.h"
#import "SLDiagnosticsLog.h"
#import "Logger.h"
#include <assert.h>

static NSString *CreateTempLocalizationBundle(NSString *iosRoot) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundlePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"SLAppSettingsTest-%@.bundle", NSUUID.UUID.UUIDString]];
    NSString *enDir = [bundlePath stringByAppendingPathComponent:@"en.lproj"];
    NSString *zhDir = [bundlePath stringByAppendingPathComponent:@"zh-Hans.lproj"];
    NSError *err = nil;
    assert([fm createDirectoryAtPath:enDir withIntermediateDirectories:YES attributes:nil error:&err]);
    assert([fm createDirectoryAtPath:zhDir withIntermediateDirectories:YES attributes:nil error:&err]);

    NSString *srcEn = [iosRoot stringByAppendingPathComponent:@"Limelight/en.lproj/Devices.strings"];
    NSString *srcZh = [iosRoot stringByAppendingPathComponent:@"Limelight/zh-Hans.lproj/Devices.strings"];
    assert([fm copyItemAtPath:srcEn toPath:[enDir stringByAppendingPathComponent:@"Devices.strings"] error:&err]);
    assert([fm copyItemAtPath:srcZh toPath:[zhDir stringByAppendingPathComponent:@"Devices.strings"] error:&err]);

    // Minimal Info.plist so NSBundle treats it as a proper localized bundle
    NSDictionary *infoPlist = @{
        @"CFBundleIdentifier": @"com.sidelantern.test.localization",
        @"CFBundleName": @"SLTest",
        @"CFBundleDevelopmentRegion": @"en",
        @"CFBundlePackageType": @"BNDL",
    };
    assert([infoPlist writeToFile:[bundlePath stringByAppendingPathComponent:@"Info.plist"] atomically:YES]);
    return bundlePath;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc >= 2);
        NSString *iosRoot = [NSString stringWithUTF8String:argv[1]];

        // 1. Verify both Devices.strings parse and contain all required app_settings.* keys
        {
            NSString *enPath = [iosRoot stringByAppendingPathComponent:@"Limelight/en.lproj/Devices.strings"];
            NSString *zhPath = [iosRoot stringByAppendingPathComponent:@"Limelight/zh-Hans.lproj/Devices.strings"];
            NSDictionary *enStrings = [NSDictionary dictionaryWithContentsOfFile:enPath];
            NSDictionary *zhStrings = [NSDictionary dictionaryWithContentsOfFile:zhPath];
            assert(enStrings != nil);
            assert(zhStrings != nil);
            NSArray<NSString *> *requiredKeys = @[
                @"app_settings.title",
                @"app_settings.section.language",
                @"app_settings.language.system",
                @"app_settings.language.zh_hans",
                @"app_settings.language.en",
                @"app_settings.language.footer",
                @"app_settings.section.diagnostics",
                @"app_settings.diagnostics.export_logs",
                @"app_settings.diagnostics.export_logs.subtitle",
                @"app_settings.diagnostics.export_logs.exporting",
                @"app_settings.diagnostics.footer",
                @"app_settings.diagnostics.export_failed.title",
                @"app_settings.diagnostics.export_failed.message",
                @"app_settings.section.about",
                @"app_settings.about.app",
                @"app_settings.about.version",
                @"app_settings.about.commit",
                @"app_settings.about.footer",
                @"app_settings.about.copied",
            ];
            for (NSString *key in requiredKeys) {
                assert([enStrings[key] isKindOfClass:NSString.class] && [enStrings[key] length] > 0);
                assert([zhStrings[key] isKindOfClass:NSString.class] && [zhStrings[key] length] > 0);
            }
            assert([enStrings[@"devices.title"] isEqualToString:@"Devices"]);
            assert([zhStrings[@"devices.title"] isEqualToString:@"我的设备"]);
        }

        // 2. Option <-> code mapping & normalization
        {
            assert([[SLLanguageManager languageCodeForOption:SLLanguageOptionSystem] isEqualToString:@"system"]);
            assert([[SLLanguageManager languageCodeForOption:SLLanguageOptionZhHans] isEqualToString:@"zh-Hans"]);
            assert([[SLLanguageManager languageCodeForOption:SLLanguageOptionEnglish] isEqualToString:@"en"]);

            assert([SLLanguageManager languageOptionForCode:@"system"] == SLLanguageOptionSystem);
            assert([SLLanguageManager languageOptionForCode:@"zh-Hans"] == SLLanguageOptionZhHans);
            assert([SLLanguageManager languageOptionForCode:@"zh-Hans-CN"] == SLLanguageOptionZhHans);
            assert([SLLanguageManager languageOptionForCode:@"en"] == SLLanguageOptionEnglish);
            assert([SLLanguageManager languageOptionForCode:@"en-US"] == SLLanguageOptionEnglish);
            assert([SLLanguageManager languageOptionForCode:nil] == SLLanguageOptionSystem);
            assert([SLLanguageManager languageOptionForCode:@""] == SLLanguageOptionSystem);
            assert([SLLanguageManager languageOptionForCode:@"fr"] == SLLanguageOptionSystem);
        }

        // 3. Persistence, AppleLanguages sync, notification delivery, and SLLocalizedBundle live switching
        NSString *suiteName = [NSString stringWithFormat:@"com.sidelantern.appsettings.check.%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
        [defaults removePersistentDomainForName:suiteName];

        NSString *tempBundlePath = CreateTempLocalizationBundle(iosRoot);
        NSBundle *testBundle = [NSBundle bundleWithPath:tempBundlePath];
        assert(testBundle != nil);

        SLLanguageManager *manager = [[SLLanguageManager alloc] initWithUserDefaults:defaults baseBundle:testBundle];
        assert(manager.selectedLanguageOption == SLLanguageOptionSystem);
        assert([manager.selectedLanguageCode isEqualToString:@"system"]);

        // Install bundle override (idempotent)
        [manager installBundleOverride];
        [manager installBundleOverride];
        assert(object_getClass(testBundle) == [SLLocalizedBundle class]);

        __block NSUInteger notificationCount = 0;
        __block NSString *lastNotifiedCode = nil;
        __block BOOL notifiedOnMainThread = NO;
        id observer = [NSNotificationCenter.defaultCenter addObserverForName:SLLanguageDidChangeNotification
                                                                      object:manager
                                                                       queue:nil
                                                                  usingBlock:^(NSNotification * _Nonnull note) {
            notificationCount++;
            lastNotifiedCode = note.userInfo[SLLanguageCodeUserInfoKey];
            notifiedOnMainThread = NSThread.isMainThread;
        }];

        // Switch to zh-Hans
        [manager setSelectedLanguageOption:SLLanguageOptionZhHans];
        assert(manager.selectedLanguageOption == SLLanguageOptionZhHans);
        assert([manager.selectedLanguageCode isEqualToString:@"zh-Hans"]);
        assert([[defaults stringForKey:SLLanguageDefaultsKey] isEqualToString:@"zh-Hans"]);
        assert([[defaults objectForKey:@"AppleLanguages"] isEqualToArray:@[@"zh-Hans"]]);
        assert([[[defaults persistentDomainForName:suiteName] objectForKey:@"AppleLanguages"] isEqualToArray:@[@"zh-Hans"]]);
        assert(notificationCount == 1);
        assert([lastNotifiedCode isEqualToString:@"zh-Hans"]);
        assert(notifiedOnMainThread == YES);

        assert([[testBundle localizedStringForKey:@"devices.title" value:nil table:@"Devices"] isEqualToString:@"我的设备"]);
        assert([[testBundle localizedStringForKey:@"tailscale.button" value:nil table:@"Devices"] isEqualToString:@"远程"]);
        assert([[testBundle localizedStringForKey:@"devices.all" value:nil table:@"Devices"] isEqualToString:@"全部设备"]);
        assert([[testBundle localizedStringForKey:@"devices.online_only" value:nil table:@"Devices"] isEqualToString:@"仅在线"]);
        assert([[testBundle localizedStringForKey:@"app_settings.title" value:nil table:@"Devices"] isEqualToString:@"应用设置"]);
        assert([[testBundle localizedStringForKey:@"app_settings.section.diagnostics" value:nil table:@"Devices"] isEqualToString:@"诊断"]);
        assert([[testBundle localizedStringForKey:@"app_settings.diagnostics.export_logs" value:nil table:@"Devices"] isEqualToString:@"导出日志"]);

        // Re-selecting same language should NOT re-fire notification
        [manager setSelectedLanguageOption:SLLanguageOptionZhHans];
        assert(notificationCount == 1);

        // Fresh manager instance reading persisted defaults
        SLLanguageManager *reloadedManager = [[SLLanguageManager alloc] initWithUserDefaults:defaults baseBundle:testBundle];
        assert(reloadedManager.selectedLanguageOption == SLLanguageOptionZhHans);
        assert([reloadedManager.selectedLanguageCode isEqualToString:@"zh-Hans"]);

        // Switch to English
        [manager setSelectedLanguageOption:SLLanguageOptionEnglish];
        assert(manager.selectedLanguageOption == SLLanguageOptionEnglish);
        assert([manager.selectedLanguageCode isEqualToString:@"en"]);
        assert([[defaults stringForKey:SLLanguageDefaultsKey] isEqualToString:@"en"]);
        assert([[defaults objectForKey:@"AppleLanguages"] isEqualToArray:@[@"en"]]);
        assert(notificationCount == 2);
        assert([lastNotifiedCode isEqualToString:@"en"]);

        assert([[testBundle localizedStringForKey:@"devices.title" value:nil table:@"Devices"] isEqualToString:@"Devices"]);
        assert([[testBundle localizedStringForKey:@"tailscale.button" value:nil table:@"Devices"] isEqualToString:@"Remote"]);
        assert([[testBundle localizedStringForKey:@"devices.all" value:nil table:@"Devices"] isEqualToString:@"All devices"]);
        assert([[testBundle localizedStringForKey:@"devices.online_only" value:nil table:@"Devices"] isEqualToString:@"Online only"]);
        assert([[testBundle localizedStringForKey:@"app_settings.title" value:nil table:@"Devices"] isEqualToString:@"App Settings"]);
        assert([[testBundle localizedStringForKey:@"app_settings.section.diagnostics" value:nil table:@"Devices"] isEqualToString:@"Diagnostics"]);
        assert([[testBundle localizedStringForKey:@"app_settings.diagnostics.export_logs" value:nil table:@"Devices"] isEqualToString:@"Export Logs"]);

        // Missing key falls back cleanly without recursion
        assert([[testBundle localizedStringForKey:@"nonexistent.key.xyz" value:@"FallbackVal" table:@"Devices"] isEqualToString:@"FallbackVal"]);
        assert([[testBundle localizedStringForKey:@"nonexistent.key.xyz" value:nil table:@"Devices"] isEqualToString:@"nonexistent.key.xyz"]);

        // Switch back to System -> AppleLanguages removed from suite domain, super handles lookup
        [manager setSelectedLanguageOption:SLLanguageOptionSystem];
        assert(manager.selectedLanguageOption == SLLanguageOptionSystem);
        assert([manager.selectedLanguageCode isEqualToString:@"system"]);
        assert([[defaults stringForKey:SLLanguageDefaultsKey] isEqualToString:@"system"]);
        assert([[defaults persistentDomainForName:suiteName] objectForKey:@"AppleLanguages"] == nil);
        assert(notificationCount == 3);
        assert([lastNotifiedCode isEqualToString:@"system"]);

        NSString *systemTitle = [testBundle localizedStringForKey:@"devices.title" value:nil table:@"Devices"];
        assert([systemTitle isEqualToString:@"Devices"] || [systemTitle isEqualToString:@"我的设备"]);

        // Background thread language update still delivers notification on main thread
        notifiedOnMainThread = NO;
        dispatch_semaphore_t bgDone = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [manager setSelectedLanguageOption:SLLanguageOptionZhHans];
            dispatch_semaphore_signal(bgDone);
        });
        assert(dispatch_semaphore_wait(bgDone, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        // Pump main runloop briefly for dispatched notification
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
        while (notificationCount < 4 && [deadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        assert(notificationCount == 4);
        assert(notifiedOnMainThread == YES);
        assert([lastNotifiedCode isEqualToString:@"zh-Hans"]);

        // Concurrent thread safety smoke check
        dispatch_group_t group = dispatch_group_create();
        for (int i = 0; i < 4; i++) {
            dispatch_group_async(group, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                for (int j = 0; j < 50; j++) {
                    NSString *val = [testBundle localizedStringForKey:@"devices.title" value:nil table:@"Devices"];
                    assert([val isEqualToString:@"Devices"] || [val isEqualToString:@"我的设备"]);
                }
            });
        }
        assert(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);

        [NSNotificationCenter.defaultCenter removeObserver:observer];
        [defaults removePersistentDomainForName:suiteName];
        [[NSFileManager defaultManager] removeItemAtPath:tempBundlePath error:nil];

        // 4. Build info formatting helpers
        {
            NSDictionary *fullInfo = @{
                @"CFBundleShortVersionString": @"0.0.4",
                @"CFBundleVersion": @"7",
                SLGitCommitInfoKey: @"40fc06041",
            };
            assert([[SLLanguageManager appVersionDisplayStringForInfoDictionary:fullInfo] isEqualToString:@"0.0.4 (7)"]);
            assert([[SLLanguageManager gitCommitDisplayStringForInfoDictionary:fullInfo] isEqualToString:@"40fc06041"]);
            assert([[SLLanguageManager copyableBuildSummaryForInfoDictionary:fullInfo] isEqualToString:@"SideLantern 0.0.4 (7) · 40fc06041"]);

            NSDictionary *dirtyInfo = @{
                @"CFBundleShortVersionString": @"1.2.3",
                @"CFBundleVersion": @"42",
                SLGitCommitInfoKey: @"  abc1234-dirty\n",
            };
            assert([[SLLanguageManager gitCommitDisplayStringForInfoDictionary:dirtyInfo] isEqualToString:@"abc1234-dirty"]);
            assert([[SLLanguageManager copyableBuildSummaryForInfoDictionary:dirtyInfo] isEqualToString:@"SideLantern 1.2.3 (42) · abc1234-dirty"]);

            NSDictionary *missingCommitInfo = @{
                @"CFBundleShortVersionString": @"0.0.4",
            };
            assert([[SLLanguageManager appVersionDisplayStringForInfoDictionary:missingCommitInfo] isEqualToString:@"0.0.4"]);
            assert([[SLLanguageManager gitCommitDisplayStringForInfoDictionary:missingCommitInfo] isEqualToString:@"unknown"]);
            assert([[SLLanguageManager copyableBuildSummaryForInfoDictionary:missingCommitInfo] isEqualToString:@"SideLantern 0.0.4 · unknown"]);

            assert([[SLLanguageManager appVersionDisplayStringForInfoDictionary:nil] isEqualToString:@"unknown"]);
            assert([[SLLanguageManager gitCommitDisplayStringForInfoDictionary:@{ SLGitCommitInfoKey: @"   " }] isEqualToString:@"unknown"]);
        }

        // 5. SLDiagnosticsLog secret redaction
        {
            NSString *rawSample =
                @"launch?appid=1&rikey=0123456789abcdef0123456789abcdef&rikeyid=42\n"
                @"stream riKeyHex=deadbeefcafebabe status=ok\n"
                @"{\"riKeyHex\":\"feedface12345678\",\"rikey\":\"aabbccddeeff0011\",\"networkSecret\":\"et-secret-999\",\"network_secret\":\"et_secret_888\"}\n"
                @"peer config networkSecret=topSecretAlpha network_secret=top_secret_beta\n"
                @"invite token: sl-et://v1/eyJuIjoic2wtbWVzaCIsInMiOiJzdXBlclNlY3JldCIsInAiOlsidGNwOi8vMS4yLjMuNDoxMTAxMCJdfQ\n"
                @"auth password=myPass123! \"password\":\"jsonPass456\" pin=9876 \"pin\":\"4321\" \"pin\": 1357\n"
                @"Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig\n"
                @"{\"Authorization\":\"Bearer another.jwt.token\"}\n"
                @"-----BEGIN RSA PRIVATE KEY-----\n"
                @"MIIEpAIBAAKCAQEA0123456789abcdefSECRETKEYBODY\n"
                @"-----END RSA PRIVATE KEY-----\n"
                @"peer=10.126.126.1 mode=Direct · 7 ms commit=40fc06041\n";

            NSString *redacted = [SLDiagnosticsLog redactLogText:rawSample];
            // Idempotent under second pass (write + export double redaction)
            assert([[SLDiagnosticsLog redactLogText:redacted] isEqualToString:redacted]);

            // Zero leaked secrets
            NSArray<NSString *> *forbiddenSecrets = @[
                @"0123456789abcdef0123456789abcdef",
                @"deadbeefcafebabe",
                @"feedface12345678",
                @"aabbccddeeff0011",
                @"et-secret-999",
                @"et_secret_888",
                @"topSecretAlpha",
                @"top_secret_beta",
                @"eyJuIjoic2wtbWVzaCIsInMiOiJzdXBlclNlY3JldCIsInAiOlsidGNwOi8vMS4yLjMuNDoxMTAxMCJdfQ",
                @"myPass123!",
                @"jsonPass456",
                @"9876",
                @"4321",
                @"1357",
                @"eyJhbGciOiJIUzI1NiJ9.payload.sig",
                @"another.jwt.token",
                @"MIIEpAIBAAKCAQEA0123456789abcdefSECRETKEYBODY",
                @"BEGIN RSA PRIVATE KEY",
            ];
            for (NSString *secret in forbiddenSecrets) {
                assert(![redacted containsString:secret]);
            }

            // Preserves normal diagnostic lines & safe fields
            assert([redacted containsString:@"10.126.126.1"]);
            assert([redacted containsString:@"Direct · 7 ms"]);
            assert([redacted containsString:@"40fc06041"]);
            assert([redacted containsString:@"rikeyid=42"]);
            assert([redacted containsString:@"rikey=[REDACTED]"]);
            assert([redacted containsString:@"riKeyHex=[REDACTED]"]);
            assert([redacted containsString:@"\"riKeyHex\":\"[REDACTED]\""]);
            assert([redacted containsString:@"\"rikey\":\"[REDACTED]\""]);
            assert([redacted containsString:@"sl-et://v1/[REDACTED]"]);
            assert([redacted containsString:@"Authorization: Bearer [REDACTED]"]);
            assert([redacted containsString:@"[REDACTED_PRIVATE_KEY]"]);

            // Node URL sanitization keeps only host:port
            assert([[SLDiagnosticsLog sanitizedHostPortFromNodeURL:@"tcp://node.example.com:11010"] isEqualToString:@"node.example.com:11010"]);
            assert([[SLDiagnosticsLog sanitizedHostPortFromNodeURL:@"udp://[240e:1234::1]:11010"] isEqualToString:@"[240e:1234::1]:11010"]);
            assert([[SLDiagnosticsLog sanitizedHostPortFromNodeURL:@"tcp://user:verySecret@node.example.com:11010?networkSecret=leak"] isEqualToString:@"node.example.com:11010"]);

            // Additional code-review regression cases & double-pass idempotency
            struct {
                NSString *input;
                NSString *expected;
                NSString *forbidden;
            } cases[] = {
                {
                    @"password=\"it'sMySecret\"",
                    @"password=\"[REDACTED]\"",
                    @"it'sMySecret",
                },
                {
                    @"password='say \"hi\" and \\'bye\\''",
                    @"password='[REDACTED]'",
                    @"say \"hi\"",
                },
                {
                    @"{\"password\":\"my\\\"secretPass123\"}",
                    @"{\"password\":\"[REDACTED]\"}",
                    @"secretPass123",
                },
                {
                    @"-----BEGIN PKCS8 PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCsecret\n-----END PKCS8 PRIVATE KEY-----",
                    @"[REDACTED_PRIVATE_KEY]",
                    @"BEGIN PKCS8 PRIVATE KEY",
                },
                {
                    @"Authorization=Bearer tok",
                    @"Authorization=Bearer [REDACTED]",
                    @"tok",
                },
                {
                    @"'Authorization': 'Bearer singleQuotedTok'&next=1",
                    @"'Authorization': 'Bearer [REDACTED]'&next=1",
                    @"singleQuotedTok",
                },
                {
                    @"rikey%3Ddeadbeef%26foo=1",
                    @"rikey%3D[REDACTED]%26foo=1",
                    @"deadbeef",
                },
                {
                    @"password%3Dsecret%26bar=2 password%3AcolonSecret%26baz=3",
                    @"password%3D[REDACTED]%26bar=2 password%3A[REDACTED]%26baz=3",
                    @"colonSecret",
                },
                {
                    @"tcp://user:secretPass@host:11010",
                    @"tcp://user:[REDACTED]@host:11010",
                    @"secretPass",
                },
                {
                    @"sl-et://v1/abc+def/ghi==",
                    @"sl-et://v1/[REDACTED]",
                    @"abc+def/ghi==",
                },
                {
                    @"(pin=1234)",
                    @"(pin=[REDACTED])",
                    @"1234",
                },
                {
                    @"clientpairingsecret=abcd1234&serverchallengeresp=ef567890",
                    @"clientpairingsecret=[REDACTED]&serverchallengeresp=[REDACTED]",
                    @"abcd1234",
                },
            };
            size_t caseCount = sizeof(cases) / sizeof(cases[0]);
            for (size_t i = 0; i < caseCount; i++) {
                NSString *pass1 = [SLDiagnosticsLog redactLogText:cases[i].input];
                NSString *pass2 = [SLDiagnosticsLog redactLogText:pass1];
                assert([pass1 isEqualToString:cases[i].expected]);
                assert(![pass1 containsString:cases[i].forbidden]);
                assert([pass2 isEqualToString:pass1]);
            }
            assert(![[SLDiagnosticsLog redactLogText:@"clientpairingsecret=abcd1234&serverchallengeresp=ef567890"] containsString:@"ef567890"]);
            assert(![[SLDiagnosticsLog redactLogText:@"password%3Dsecret%26bar=2"] containsString:@"secret"]);
        }

        // 6. Rotating file recorder & export bundle builder
        {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *baseTmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"SLDiagnosticsTest-%@", NSUUID.UUID.UUIDString]];
            NSURL *logDir = [[NSURL fileURLWithPath:baseTmp isDirectory:YES] URLByAppendingPathComponent:@"Logs" isDirectory:YES];
            NSURL *exportDir = [[NSURL fileURLWithPath:baseTmp isDirectory:YES] URLByAppendingPathComponent:@"Exports" isDirectory:YES];

            SLDiagnosticsLog *diagLog = [[SLDiagnosticsLog alloc] initWithLogDirectoryURL:logDir
                                                                       exportDirectoryURL:exportDir
                                                                         maxFileSizeBytes:512];

            // Record enough lines to trigger rotation into sidelantern.log.1 + sidelantern.log
            for (int i = 0; i < 12; i++) {
                [diagLog recordLogLine:[NSString stringWithFormat:@"<INFO> [test-%02d] peer=10.126.126.1 Direct · 7 ms rikey=0123456789abcdef%02d sl-et://v1/SecretToken%02d", i, i, i]];
            }
            [diagLog flushSynchronously];

            NSURL *activeFile = [logDir URLByAppendingPathComponent:@"sidelantern.log"];
            NSURL *rotatedFile = [logDir URLByAppendingPathComponent:@"sidelantern.log.1"];
            assert([fm fileExistsAtPath:activeFile.path]);
            assert([fm fileExistsAtPath:rotatedFile.path]);

            // Verify backup exclusion attribute
            NSNumber *dirExcluded = nil;
            assert([logDir getResourceValue:&dirExcluded forKey:NSURLIsExcludedFromBackupKey error:nil]);
            assert(dirExcluded.boolValue == YES);

            // Verify secrets are redacted on disk BEFORE export
            NSString *activeContent = [NSString stringWithContentsOfURL:activeFile encoding:NSUTF8StringEncoding error:nil];
            NSString *rotatedContent = [NSString stringWithContentsOfURL:rotatedFile encoding:NSUTF8StringEncoding error:nil];
            assert(activeContent.length > 0 && rotatedContent.length > 0);
            assert(![activeContent containsString:@"0123456789abcdef"]);
            assert(![rotatedContent containsString:@"0123456789abcdef"]);
            assert(![activeContent containsString:@"SecretToken"]);
            assert(![rotatedContent containsString:@"SecretToken"]);
            assert([activeContent containsString:@"rikey=[REDACTED]"]);
            assert([rotatedContent containsString:@"sl-et://v1/[REDACTED]"]);

            // Export 5 times to verify export content, main-thread completion, and pruning to latest 3
            __block NSURL *lastExportURL = nil;
            for (int run = 0; run < 5; run++) {
                __block BOOL done = NO;
                __block BOOL callbackOnMain = NO;
                __block NSURL *exportedURL = nil;
                __block NSError *exportError = nil;

                [diagLog exportRedactedLogFileWithCompletion:^(NSURL * _Nullable fileURL, NSError * _Nullable error) {
                    callbackOnMain = NSThread.isMainThread;
                    exportedURL = fileURL;
                    exportError = error;
                    done = YES;
                }];

                NSDate *exportDeadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
                while (!done && [exportDeadline timeIntervalSinceNow] > 0) {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
                }
                assert(done == YES);
                assert(callbackOnMain == YES);
                assert(exportError == nil);
                assert(exportedURL != nil);
                assert([fm fileExistsAtPath:exportedURL.path]);
                assert([exportedURL.lastPathComponent hasPrefix:@"sidelantern-ios-"]);
                assert([exportedURL.pathExtension isEqualToString:@"log"]);
                lastExportURL = exportedURL;
            }

            // Pruning keeps at most SLDiagnosticsLogMaxRetainedExports (3) files
            NSArray<NSURL *> *retained = [fm contentsOfDirectoryAtURL:exportDir
                                           includingPropertiesForKeys:nil
                                                              options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                error:nil];
            assert(retained.count == SLDiagnosticsLogMaxRetainedExports);

            // Inspect exported bundle contents
            NSString *bundleText = [NSString stringWithContentsOfURL:lastExportURL encoding:NSUTF8StringEncoding error:nil];
            assert(bundleText.length > 0);
            assert([bundleText containsString:@"=== SideLantern Diagnostics Snapshot ==="]);
            assert([bundleText containsString:@"App: SideLantern"]);
            assert([bundleText containsString:@"Version:"]);
            assert([bundleText containsString:@"Git Commit:"]);
            assert([bundleText containsString:@"Device / OS:"]);
            assert([bundleText containsString:@"App Language:"]);
            assert([bundleText containsString:@"Timestamp (UTC):"]);
            assert([bundleText containsString:@"Timestamp (Local):"]);
            assert([bundleText containsString:@"=== Network / Mesh Summary ==="]);
            assert([bundleText containsString:@"=== App Logger Buffer ==="]);
            assert([bundleText containsString:@"10.126.126.1"]);
            assert([bundleText containsString:@"Direct · 7 ms"]);
            assert([bundleText containsString:@"rikey=[REDACTED]"]);
            assert([bundleText containsString:@"sl-et://v1/[REDACTED]"]);
            assert(![bundleText containsString:@"0123456789abcdef"]);
            assert(![bundleText containsString:@"SecretToken"]);

            // Smoke test Logger.m -> SLDiagnosticsLog hook (must not crash and must redact)
            NSURL *sharedLogDir = [SLDiagnosticsLog sharedLog].logDirectoryURL;
            BOOL sharedExistedBefore = [fm fileExistsAtPath:sharedLogDir.path];
            NSString *smokeToken = [NSString stringWithFormat:@"smoke-%@", NSUUID.UUID.UUIDString];
            LogTag(LOG_I, @"AppSettingsCheck", @"%@ rikey=cafebabe00112233 peer=10.126.126.1", smokeToken);
            [[SLDiagnosticsLog sharedLog] flushSynchronously];
            NSString *sharedActive = [NSString stringWithContentsOfURL:[sharedLogDir URLByAppendingPathComponent:@"sidelantern.log"]
                                                              encoding:NSUTF8StringEncoding
                                                                 error:nil];
            assert([sharedActive containsString:smokeToken]);
            assert([sharedActive containsString:@"rikey=[REDACTED]"]);
            assert(![sharedActive containsString:@"cafebabe00112233"]);
            if (!sharedExistedBefore) {
                [fm removeItemAtURL:sharedLogDir error:nil];
            }

            [fm removeItemAtPath:baseTmp error:nil];
        }

        printf("AppSettingsCheck passed all assertions.\n");
    }
    return 0;
}
