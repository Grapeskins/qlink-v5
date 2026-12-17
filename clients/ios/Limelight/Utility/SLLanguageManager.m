#import "SLLanguageManager.h"
#import <objc/runtime.h>

NSString * const SLLanguageCodeSystem = @"system";
NSString * const SLLanguageCodeZhHans = @"zh-Hans";
NSString * const SLLanguageCodeEnglish = @"en";

NSString * const SLLanguageDefaultsKey = @"SideLanternAppLanguage";
NSString * const SLLanguageDidChangeNotification = @"SLLanguageDidChangeNotification";
NSString * const SLLanguageCodeUserInfoKey = @"languageCode";
NSString * const SLGitCommitInfoKey = @"SLGitCommit";

static NSString * const SLAppleLanguagesDefaultsKey = @"AppleLanguages";
static NSString * const SLLocalizedMissingSentinel = @"__SL_LOCALIZED_KEY_MISSING_SENTINEL__";

static const void *kSLAssociatedLanguageManagerKey = &kSLAssociatedLanguageManagerKey;
static const void *kSLAssociatedSubBundleCacheKey = &kSLAssociatedSubBundleCacheKey;

@interface SLWeakManagerBox : NSObject
@property (atomic, weak) SLLanguageManager *manager;
@end

@implementation SLWeakManagerBox
@end

@interface SLLanguageManager ()
@property (nonatomic, strong) NSUserDefaults *userDefaults;
@property (nonatomic, strong) NSBundle *baseBundle;
@property (nonatomic, copy) NSString *cachedLanguageCode;
@property (nonatomic, strong) NSRecursiveLock *lock;
- (NSString *)activeLanguageCodeForBundleLookup;
- (nullable NSArray<NSString *> *)systemPreferredLanguages;
@end

@implementation SLLocalizedBundle

- (NSString *)localizedStringForKey:(NSString *)key value:(nullable NSString *)value table:(nullable NSString *)tableName {
    if (key == nil) {
        return [super localizedStringForKey:key value:value table:tableName];
    }

    SLWeakManagerBox *box = objc_getAssociatedObject(self, kSLAssociatedLanguageManagerKey);
    SLLanguageManager *manager = box.manager;
    if (manager == nil) {
        manager = [SLLanguageManager sharedManager];
    }

    NSString *languageCode = [manager activeLanguageCodeForBundleLookup];
    NSString *resolvedLocalization = nil;
    if (languageCode.length == 0 || [languageCode isEqualToString:SLLanguageCodeSystem]) {
        NSArray<NSString *> *systemPrefs = [manager systemPreferredLanguages];
        if (systemPrefs.count > 0) {
            NSArray<NSString *> *matched = [NSBundle preferredLocalizationsFromArray:self.localizations
                                                                      forPreferences:systemPrefs];
            resolvedLocalization = matched.firstObject;
        }
    } else {
        resolvedLocalization = languageCode;
    }

    if (resolvedLocalization.length == 0) {
        return [super localizedStringForKey:key value:value table:tableName];
    }

    NSBundle *subBundle = [self sl_subBundleForLanguageCode:resolvedLocalization];
    if (subBundle == nil || subBundle == self || [subBundle isKindOfClass:[SLLocalizedBundle class]]) {
        return [super localizedStringForKey:key value:value table:tableName];
    }

    NSString *resolved = [subBundle localizedStringForKey:key value:SLLocalizedMissingSentinel table:tableName];
    if (resolved != nil && ![resolved isEqualToString:SLLocalizedMissingSentinel]) {
        return resolved;
    }

    return [super localizedStringForKey:key value:value table:tableName];
}

- (nullable NSBundle *)sl_subBundleForLanguageCode:(NSString *)languageCode {
    @synchronized(self) {
        NSMutableDictionary<NSString *, id> *cache = objc_getAssociatedObject(self, kSLAssociatedSubBundleCacheKey);
        if (cache == nil) {
            cache = [NSMutableDictionary dictionary];
            objc_setAssociatedObject(self, kSLAssociatedSubBundleCacheKey, cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        id cached = cache[languageCode];
        if (cached != nil) {
            return (cached == NSNull.null) ? nil : (NSBundle *)cached;
        }

        NSString *lprojPath = [self pathForResource:languageCode ofType:@"lproj"];
        NSBundle *subBundle = (lprojPath.length > 0) ? [NSBundle bundleWithPath:lprojPath] : nil;
        if (subBundle != nil && subBundle != self && ![subBundle isKindOfClass:[SLLocalizedBundle class]]) {
            cache[languageCode] = subBundle;
            return subBundle;
        }

        cache[languageCode] = NSNull.null;
        return nil;
    }
}

@end

@implementation SLLanguageManager

+ (instancetype)sharedManager {
    static SLLanguageManager *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[SLLanguageManager alloc] initWithUserDefaults:[NSUserDefaults standardUserDefaults]
                                                      baseBundle:[NSBundle mainBundle]];
    });
    return shared;
}

+ (void)installBundleOverrideIfNeeded {
    [[self sharedManager] installBundleOverride];
}

+ (NSString *)languageCodeForOption:(SLLanguageOption)option {
    switch (option) {
        case SLLanguageOptionZhHans:
            return SLLanguageCodeZhHans;
        case SLLanguageOptionEnglish:
            return SLLanguageCodeEnglish;
        case SLLanguageOptionSystem:
        default:
            return SLLanguageCodeSystem;
    }
}

+ (SLLanguageOption)languageOptionForCode:(nullable NSString *)code {
    NSString *normalized = [self normalizedLanguageCodeForCode:code];
    if ([normalized isEqualToString:SLLanguageCodeZhHans]) {
        return SLLanguageOptionZhHans;
    }
    if ([normalized isEqualToString:SLLanguageCodeEnglish]) {
        return SLLanguageOptionEnglish;
    }
    return SLLanguageOptionSystem;
}

+ (NSString *)normalizedLanguageCodeForCode:(nullable NSString *)code {
    if (![code isKindOfClass:[NSString class]]) {
        return SLLanguageCodeSystem;
    }
    NSString *trimmed = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed caseInsensitiveCompare:SLLanguageCodeZhHans] == NSOrderedSame ||
        [trimmed isEqualToString:@"zh"] ||
        [trimmed hasPrefix:@"zh-Hans"]) {
        return SLLanguageCodeZhHans;
    }
    if ([trimmed caseInsensitiveCompare:SLLanguageCodeEnglish] == NSOrderedSame ||
        [trimmed hasPrefix:@"en-"] ||
        [trimmed hasPrefix:@"en_"]) {
        return SLLanguageCodeEnglish;
    }
    return SLLanguageCodeSystem;
}

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults baseBundle:(NSBundle *)baseBundle {
    if ((self = [super init])) {
        _userDefaults = userDefaults ?: [NSUserDefaults standardUserDefaults];
        _baseBundle = baseBundle ?: [NSBundle mainBundle];
        _lock = [[NSRecursiveLock alloc] init];
        NSString *stored = [_userDefaults stringForKey:SLLanguageDefaultsKey];
        _cachedLanguageCode = [SLLanguageManager normalizedLanguageCodeForCode:stored];
    }
    return self;
}

- (void)installBundleOverride {
    NSBundle *targetBundle = self.baseBundle;
    if (targetBundle == nil) {
        return;
    }
    @synchronized([SLLocalizedBundle class]) {
        SLWeakManagerBox *box = [[SLWeakManagerBox alloc] init];
        box.manager = self;
        objc_setAssociatedObject(targetBundle, kSLAssociatedLanguageManagerKey, box, OBJC_ASSOCIATION_RETAIN);
        if (object_getClass(targetBundle) != [SLLocalizedBundle class]) {
            object_setClass(targetBundle, [SLLocalizedBundle class]);
        }
    }
}

- (NSString *)activeLanguageCodeForBundleLookup {
    [_lock lock];
    NSString *code = _cachedLanguageCode;
    [_lock unlock];
    return code ?: SLLanguageCodeSystem;
}

- (nullable NSArray<NSString *> *)systemPreferredLanguages {
    NSArray<NSString *> *prefs = [self.userDefaults stringArrayForKey:SLAppleLanguagesDefaultsKey];
    if (prefs.count > 0) {
        return prefs;
    }
    return [NSLocale preferredLanguages];
}

- (NSString *)selectedLanguageCode {
    return [self activeLanguageCodeForBundleLookup];
}

- (SLLanguageOption)selectedLanguageOption {
    return [SLLanguageManager languageOptionForCode:[self selectedLanguageCode]];
}

- (void)setSelectedLanguageOption:(SLLanguageOption)option {
    [self setSelectedLanguageCode:[SLLanguageManager languageCodeForOption:option]];
}

- (void)setSelectedLanguageCode:(nullable NSString *)code {
    NSString *normalized = [SLLanguageManager normalizedLanguageCodeForCode:code];
    BOOL didChange = NO;

    [_lock lock];
    if (![_cachedLanguageCode isEqualToString:normalized]) {
        _cachedLanguageCode = [normalized copy];
        didChange = YES;
    }
    [self.userDefaults setObject:normalized forKey:SLLanguageDefaultsKey];
    if ([normalized isEqualToString:SLLanguageCodeSystem]) {
        [self.userDefaults removeObjectForKey:SLAppleLanguagesDefaultsKey];
    } else {
        [self.userDefaults setObject:@[normalized] forKey:SLAppleLanguagesDefaultsKey];
    }
    [self.userDefaults synchronize];
    [_lock unlock];

    if (didChange) {
        NSDictionary *userInfo = @{ SLLanguageCodeUserInfoKey: normalized };
        void (^notifyBlock)(void) = ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SLLanguageDidChangeNotification
                                                              object:self
                                                            userInfo:userInfo];
        };
        if ([NSThread isMainThread]) {
            notifyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), notifyBlock);
        }
    }
}

#pragma mark - Build Info Helpers

static NSString * _Nullable SLTrimmedInfoString(NSDictionary<NSString *, id> * _Nullable info, NSString *key) {
    id value = info[key];
    if (![value isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0 ? trimmed : nil;
}

+ (NSString *)appVersionDisplayString {
    return [self appVersionDisplayStringForInfoDictionary:[NSBundle mainBundle].infoDictionary];
}

+ (NSString *)gitCommitDisplayString {
    return [self gitCommitDisplayStringForInfoDictionary:[NSBundle mainBundle].infoDictionary];
}

+ (NSString *)copyableBuildSummary {
    return [self copyableBuildSummaryForInfoDictionary:[NSBundle mainBundle].infoDictionary];
}

+ (NSString *)appVersionDisplayStringForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info {
    NSString *shortVersion = SLTrimmedInfoString(info, @"CFBundleShortVersionString");
    NSString *buildVersion = SLTrimmedInfoString(info, @"CFBundleVersion");
    if (shortVersion.length > 0 && buildVersion.length > 0) {
        return [NSString stringWithFormat:@"%@ (%@)", shortVersion, buildVersion];
    }
    if (shortVersion.length > 0) {
        return shortVersion;
    }
    if (buildVersion.length > 0) {
        return buildVersion;
    }
    return @"unknown";
}

+ (NSString *)gitCommitDisplayStringForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info {
    NSString *commit = SLTrimmedInfoString(info, SLGitCommitInfoKey);
    return commit.length > 0 ? commit : @"unknown";
}

+ (NSString *)copyableBuildSummaryForInfoDictionary:(nullable NSDictionary<NSString *, id> *)info {
    NSString *version = [self appVersionDisplayStringForInfoDictionary:info];
    NSString *commit = [self gitCommitDisplayStringForInfoDictionary:info];
    return [NSString stringWithFormat:@"SideLantern %@ · %@", version, commit];
}

@end
