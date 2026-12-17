#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "SLLanguageManager.h"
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

        printf("AppSettingsCheck passed all assertions.\n");
    }
    return 0;
}
