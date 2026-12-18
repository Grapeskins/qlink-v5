#import "SLEasyTierManager.h"
#import "SLNetworkRouter.h"
#import <Security/Security.h>
#import <pthread.h>

#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#import <Network/Network.h>
#endif

#if TARGET_OS_IOS && (defined(__arm64__) || defined(__aarch64__)) && __has_include(<EasytierMobile/easytier_mobile.h>)
#import <EasytierMobile/easytier_mobile.h>
#define SIDELANTERN_HAS_EASYTIER 1
#elif TARGET_OS_IOS && (defined(__arm64__) || defined(__aarch64__)) && __has_include(<easytier_mobile.h>)
#import <easytier_mobile.h>
#define SIDELANTERN_HAS_EASYTIER 1
#elif TARGET_OS_IOS && (defined(__arm64__) || defined(__aarch64__)) && __has_include("easytier_mobile.h")
#include "easytier_mobile.h"
#define SIDELANTERN_HAS_EASYTIER 1
#else
#define SIDELANTERN_HAS_EASYTIER 0
#endif

NSNotificationName const SLEasyTierManagerDidUpdateStateNotification = @"SideLanternEasyTierManagerDidUpdateStateNotification";
NSString *const SLEasyTierProviderId = @"easytier";

static NSString *const kEasyTierEnabledDefaultsKey = @"SideLanternEasyTierEnabled";
static NSString *const kEasyTierNetworkNameDefaultsKey = @"SideLanternEasyTierNetworkName";
static NSString *const kEasyTierCustomPeersDefaultsKey = @"SideLanternEasyTierCustomPeers";
static NSString *const kEasyTierLastTargetUuidDefaultsKey = @"SideLanternEasyTierLastTargetUuid";
static NSString *const kEasyTierLastTargetIPDefaultsKey = @"SideLanternEasyTierLastTargetIP";
static NSString *const kEasyTierKeychainService = @"com.sidelantern.easytier";
static NSString *const kEasyTierSecretAccount = @"networkSecret";
static const int64_t kEasyTierPathDebounceNsec = 600 * NSEC_PER_MSEC;

static NSString *SLEasyTierLocalized(NSString *key, NSString *fallback) {
    NSString *value = NSLocalizedStringFromTable(key, @"Devices", nil);
    if (value.length == 0 || [value isEqualToString:key]) {
        return fallback;
    }
    return value;
}

static NSString *SLEasyTierRandomHex(NSUInteger byteCount) {
    uint8_t bytes[32];
    NSUInteger count = MIN(byteCount, sizeof(bytes));
    if (SecRandomCopyBytes(kSecRandomDefault, count, bytes) != errSecSuccess) {
        arc4random_buf(bytes, count);
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:count * 2];
    for (NSUInteger i = 0; i < count; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return [hex copy];
}

static NSString *SLEasyTierNormalizedHostName(NSString * _Nullable name) {
    NSString *trimmed = [[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString] ?: @"";
    if ([trimmed hasSuffix:@"-sl-server"] && trimmed.length > 10) {
        return [trimmed substringToIndex:trimmed.length - 10];
    }
    if ([trimmed hasSuffix:@"-sl-desktop"] && trimmed.length > 11) {
        return [trimmed substringToIndex:trimmed.length - 11];
    }
    return trimmed;
}

#if SIDELANTERN_HAS_EASYTIER
static NSString * _Nullable SLEasyTierStateDirectory(NSError **error) {
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (base == nil) {
        return nil;
    }
    NSURL *dir = [base URLByAppendingPathComponent:@"SideLanternEasyTier" isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:error]) {
        return nil;
    }
    [dir setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return dir.path;
}

static NSString * _Nullable SLEasyTierConsumeCString(char *ptr) {
    if (ptr == NULL) {
        return nil;
    }
    NSString *str = [NSString stringWithUTF8String:ptr];
    sl_et_string_free(ptr);
    return str;
}
#endif

@implementation SLEasyTierKeychainSecretStore {
    NSString *_service;
}

- (instancetype)initWithService:(NSString *)service {
    if ((self = [super init])) {
        _service = [service copy] ?: kEasyTierKeychainService;
    }
    return self;
}

- (nullable NSURL *)fallbackFileURLForAccount:(NSString *)account {
    if (account.length == 0) {
        return nil;
    }
    NSURL *appSupport = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject;
    if (!appSupport) {
        return nil;
    }
    NSURL *dir = [[appSupport URLByAppendingPathComponent:@"SideLantern" isDirectory:YES]
                  URLByAppendingPathComponent:@"easytier" isDirectory:YES];
    NSString *safeName = [[account componentsSeparatedByCharactersInSet:
                           [NSCharacterSet characterSetWithCharactersInString:@"/\\:"]] componentsJoinedByString:@"_"];
    return [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"secret-%@.dat", safeName] isDirectory:NO];
}

- (nullable NSString *)loadFallbackSecretForAccount:(NSString *)account status:(OSStatus * _Nullable)statusOut {
    NSURL *url = [self fallbackFileURLForAccount:account];
    if (!url || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        if (statusOut) *statusOut = errSecItemNotFound;
        return nil;
    }
    NSError *readErr = nil;
    NSString *secret = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&readErr];
    secret = [secret stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (readErr || secret.length == 0) {
        if (statusOut) *statusOut = readErr ? errSecIO : errSecItemNotFound;
        return nil;
    }
    if (statusOut) *statusOut = errSecSuccess;
    return secret;
}

- (BOOL)saveFallbackSecret:(NSString *)secret forAccount:(NSString *)account {
    NSURL *url = [self fallbackFileURLForAccount:account];
    if (!url) {
        return NO;
    }
    NSURL *dir = [url URLByDeletingLastPathComponent];
    NSError *err = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir
                                withIntermediateDirectories:YES
                                                 attributes:@{NSFilePosixPermissions: @(0700)}
                                                      error:&err]) {
        return NO;
    }
    NSData *data = [secret dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length == 0) {
        return NO;
    }
    NSDataWritingOptions opts = NSDataWritingAtomic;
#if TARGET_OS_IOS
    opts |= NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication;
#endif
    if (![data writeToURL:url options:opts error:&err]) {
        return NO;
    }
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:url.path error:nil];
    [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return YES;
}

- (nullable NSString *)loadSecretForAccount:(NSString *)account status:(OSStatus * _Nullable)statusOut {
    if (account.length == 0) {
        if (statusOut) *statusOut = errSecParam;
        return nil;
    }
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: _service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecMissingEntitlement) {
        if (result != NULL) {
            CFRelease(result);
        }
        return [self loadFallbackSecretForAccount:account status:statusOut];
    }
    if (statusOut) {
        *statusOut = status;
    }
    if (status != errSecSuccess || result == NULL) {
        if (result != NULL) {
            CFRelease(result);
        }
        return nil;
    }
    NSData *data = (__bridge_transfer NSData *)result;
    NSString *secret = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (secret.length == 0) {
        if (statusOut) *statusOut = errSecItemNotFound;
        return nil;
    }
    return secret;
}

- (BOOL)saveSecret:(NSString *)secret forAccount:(NSString *)account {
    if (account.length == 0 || secret.length == 0) {
        return NO;
    }
    NSData *data = [secret dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length == 0) {
        return NO;
    }
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: _service,
        (__bridge id)kSecAttrAccount: account,
    };
    NSDictionary *updateAttrs = @{
        (__bridge id)kSecValueData: data,
    };
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)updateAttrs);
    if (status == errSecSuccess) {
        return YES;
    }
    if (status == errSecMissingEntitlement) {
        return [self saveFallbackSecret:secret forAccount:account];
    }
    if (status != errSecItemNotFound) {
        return NO;
    }
    NSMutableDictionary *addQuery = [query mutableCopy];
    addQuery[(__bridge id)kSecValueData] = data;
#if TARGET_OS_IOS
    addQuery[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
#endif
    status = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
    if (status == errSecMissingEntitlement) {
        return [self saveFallbackSecret:secret forAccount:account];
    }
    return status == errSecSuccess;
}

- (void)deleteSecretForAccount:(NSString *)account {
    if (account.length == 0) {
        return;
    }
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: _service,
        (__bridge id)kSecAttrAccount: account,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    NSURL *fallbackURL = [self fallbackFileURLForAccount:account];
    if (fallbackURL) {
        [NSFileManager.defaultManager removeItemAtURL:fallbackURL error:nil];
    }
}

@end

#if SIDELANTERN_HAS_EASYTIER
@interface SLEasyTierCallbackBox : NSObject
@property (nonatomic, weak) SLEasyTierManager *manager;
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@end

@implementation SLEasyTierCallbackBox
@end

@interface SLEasyTierManager ()
- (void)handleNativeStateJSON:(NSString *)stateJSON;
@end

static void SLEasyTierStateCallback(void *user_data, const char *state_json) {
    if (user_data == NULL || state_json == NULL) {
        return;
    }
    @autoreleasepool {
        // Copy immediately: native buffer must not be retained after callback returns.
        NSString *copied = [NSString stringWithUTF8String:state_json];
        if (copied.length == 0) {
            return;
        }
        SLEasyTierCallbackBox *box = (__bridge SLEasyTierCallbackBox *)user_data;
        SLEasyTierManager *manager = box.manager;
        if (manager == nil) {
            return;
        }
        dispatch_queue_t stateQueue = box.stateQueue ?: dispatch_get_main_queue();
        dispatch_async(stateQueue, ^{
            [manager handleNativeStateJSON:copied];
        });
    }
}
#endif

@implementation SLEasyTierManager {
    dispatch_queue_t _queue;
    dispatch_queue_t _stateQueue;
    pthread_rwlock_t _handleLock;
    NSUserDefaults *_defaults;
    id<SLEasyTierSecretStore> _secretStore;
    SLNetworkRouter *_router;
    SLEasyTierState *_state;
    NSString *_networkName;
    NSString *_networkSecret;
    NSArray<NSString *> *_customPeers;
    NSString *_activeTargetIP;
    NSString *_activeTargetName;
    NSString *_activeTargetUuid;
    NSString *_lastActiveTargetIP;
    NSString *_lastActiveTargetUuid;
    NSMutableArray<void (^)(NSError * _Nullable)> *_recoveryCompletions;
    uint64_t _targetGeneration;
    BOOL _targetCleared;
    BOOL _enabled;
    BOOL _isRecovering;
    BOOL _needsRecovery;
    BOOL _inBackground;
    BOOL _shutdown;
    NSUInteger _streamBackgroundGraceCount;
    BOOL _deferredBackgroundSuspend;
#if TARGET_OS_IOS
    nw_path_monitor_t _pathMonitor;
    dispatch_queue_t _pathMonitorQueue;
    NSString *_lastPathSignature;
    dispatch_block_t _pendingPathRecoveryBlock;
#endif
#if SIDELANTERN_HAS_EASYTIER
    void *_nativeHandle;
    void *_callbackBoxPtr;
#endif
}

+ (instancetype)sharedManager {
    static SLEasyTierManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SLEasyTierManager alloc] initWithUserDefaults:NSUserDefaults.standardUserDefaults
                                                       secretStore:nil
                                                            router:SLNetworkRouter.sharedRouter
                                             enableSystemObservers:YES];
    });
    return instance;
}

- (instancetype)init {
    return [self initWithUserDefaults:NSUserDefaults.standardUserDefaults
                          secretStore:nil
                               router:SLNetworkRouter.sharedRouter
                enableSystemObservers:YES];
}

- (instancetype)initWithUserDefaults:(NSUserDefaults *)userDefaults
                         secretStore:(nullable id<SLEasyTierSecretStore>)secretStore
                              router:(nullable SLNetworkRouter *)router
               enableSystemObservers:(BOOL)enableSystemObservers {
    if ((self = [super init])) {
        _defaults = userDefaults ?: NSUserDefaults.standardUserDefaults;
        _secretStore = secretStore ?: [[SLEasyTierKeychainSecretStore alloc] initWithService:kEasyTierKeychainService];
        _router = router ?: SLNetworkRouter.sharedRouter;
        _queue = dispatch_queue_create("SideLantern.EasyTierManager", DISPATCH_QUEUE_SERIAL);
        _stateQueue = dispatch_queue_create("SideLantern.EasyTierState", DISPATCH_QUEUE_SERIAL);
        pthread_rwlock_init(&_handleLock, NULL);
        _state = [SLEasyTierState stoppedState];
        _recoveryCompletions = [NSMutableArray array];

        // Load persisted custom peers (sanitized).
        id savedPeers = [_defaults arrayForKey:kEasyTierCustomPeersDefaultsKey];
        if ([savedPeers isKindOfClass:NSArray.class]) {
            NSMutableArray<NSString *> *validPeers = [NSMutableArray array];
            for (id item in (NSArray *)savedPeers) {
                if ([item isKindOfClass:NSString.class]) {
                    NSString *validated = SLEasyTierValidatePeerURL((NSString *)item, nil);
                    if (validated.length > 0 && ![validPeers containsObject:validated]) {
                        [validPeers addObject:validated];
                    }
                }
            }
            _customPeers = [validPeers copy];
        } else {
            _customPeers = @[];
        }

        // Load or auto-generate credentials (networkName in NSUserDefaults, networkSecret in Keychain).
        NSString *savedName = [_defaults stringForKey:kEasyTierNetworkNameDefaultsKey];
        if (savedName.length == 0) {
            _networkName = [[@"sl-" stringByAppendingString:SLEasyTierRandomHex(8)] copy];
            [_defaults setObject:_networkName forKey:kEasyTierNetworkNameDefaultsKey];
        } else {
            _networkName = [savedName copy];
        }

        OSStatus secretStatus = errSecSuccess;
        NSString *savedSecret = [_secretStore loadSecretForAccount:kEasyTierSecretAccount status:&secretStatus];
        if (savedSecret.length > 0) {
            _networkSecret = [savedSecret copy];
        } else if (secretStatus == errSecItemNotFound) {
            NSString *generatedSecret = SLEasyTierRandomHex(16);
            if ([_secretStore saveSecret:generatedSecret forAccount:kEasyTierSecretAccount]) {
                _networkSecret = [generatedSecret copy];
            } else {
                _networkSecret = @"";
            }
        } else {
            // Transient Keychain error (e.g. errSecInteractionNotAllowed while locked):
            // do NOT overwrite or rotate the existing secret.
            _networkSecret = @"";
        }

        // BYO Node startup guard: disable stale enabled=YES if customPeers is empty.
        BOOL savedEnabled = [_defaults boolForKey:kEasyTierEnabledDefaultsKey];
        if (savedEnabled && _customPeers.count == 0) {
            savedEnabled = NO;
            [_defaults setBool:NO forKey:kEasyTierEnabledDefaultsKey];
        }
        _enabled = savedEnabled;

        NSString *savedUuid = [_defaults stringForKey:kEasyTierLastTargetUuidDefaultsKey];
        NSString *savedIP = [_defaults stringForKey:kEasyTierLastTargetIPDefaultsKey];
        _lastActiveTargetUuid = savedUuid.length > 0 ? [savedUuid copy] : nil;
        _lastActiveTargetIP = savedIP.length > 0 ? [savedIP copy] : nil;

#if TARGET_OS_IOS
        if (enableSystemObservers) {
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleDidEnterBackground)
                                                       name:UIApplicationDidEnterBackgroundNotification
                                                     object:nil];
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleWillEnterForeground)
                                                       name:UIApplicationWillEnterForegroundNotification
                                                     object:nil];
            [NSNotificationCenter.defaultCenter addObserver:self
                                                   selector:@selector(handleDidBecomeActive)
                                                       name:UIApplicationDidBecomeActiveNotification
                                                     object:nil];
            [self startPathMonitor];
        }
#else
        (void)enableSystemObservers;
#endif
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
#if TARGET_OS_IOS
    if (_pendingPathRecoveryBlock != nil) {
        dispatch_block_cancel(_pendingPathRecoveryBlock);
        _pendingPathRecoveryBlock = nil;
    }
    if (_pathMonitor != nil) {
        nw_path_monitor_cancel(_pathMonitor);
        _pathMonitor = nil;
    }
#endif
    [self shutdown];
    pthread_rwlock_destroy(&_handleLock);
}

- (void)shutdown {
    @synchronized(self) {
        _shutdown = YES;
    }
#if SIDELANTERN_HAS_EASYTIER
    // Cancel in-flight operations first under rdlock so wrlock is never starved.
    pthread_rwlock_rdlock(&_handleLock);
    if (_nativeHandle != NULL) {
        sl_et_stop(_nativeHandle);
    }
    pthread_rwlock_unlock(&_handleLock);

    void *handleToDestroy = NULL;
    void *boxToRelease = NULL;
    pthread_rwlock_wrlock(&_handleLock);
    handleToDestroy = _nativeHandle;
    _nativeHandle = NULL;
    boxToRelease = _callbackBoxPtr;
    _callbackBoxPtr = NULL;
    pthread_rwlock_unlock(&_handleLock);

    if (handleToDestroy != NULL) {
        // Guarantees callback will never fire again after sl_et_destroy returns.
        sl_et_destroy(handleToDestroy);
    }
    if (boxToRelease != NULL) {
        CFBridgingRelease(boxToRelease);
    }
#endif
}

#if TARGET_OS_IOS
- (void)startPathMonitor {
    _pathMonitorQueue = dispatch_queue_create("SideLantern.EasyTierPathMonitor", DISPATCH_QUEUE_SERIAL);
    _pathMonitor = nw_path_monitor_create();
    __weak typeof(self) weakSelf = self;
    nw_path_monitor_set_update_handler(_pathMonitor, ^(nw_path_t path) {
        SLEasyTierManager *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        nw_path_status_t status = nw_path_get_status(path);
        BOOL wifi = nw_path_uses_interface_type(path, nw_interface_type_wifi);
        BOOL cellular = nw_path_uses_interface_type(path, nw_interface_type_cellular);
        BOOL wired = nw_path_uses_interface_type(path, nw_interface_type_wired);
        NSString *signature = [NSString stringWithFormat:@"%d-%d-%d-%d", (int)status, wifi, cellular, wired];

        BOOL shouldTrigger = NO;
        @synchronized(strongSelf) {
            if (strongSelf->_lastPathSignature == nil) {
                strongSelf->_lastPathSignature = signature;
                return;
            }
            if ([strongSelf->_lastPathSignature isEqualToString:signature]) {
                return;
            }
            strongSelf->_lastPathSignature = signature;
            shouldTrigger = (status == nw_path_status_satisfied && !strongSelf->_inBackground && strongSelf->_enabled);
        }
        if (shouldTrigger) {
            [strongSelf scheduleDebouncedNetworkRecovery];
        }
    });
    nw_path_monitor_set_queue(_pathMonitor, _pathMonitorQueue);
    nw_path_monitor_start(_pathMonitor);
}

- (void)scheduleDebouncedNetworkRecovery {
    @synchronized(self) {
        if (_pendingPathRecoveryBlock != nil) {
            dispatch_block_cancel(_pendingPathRecoveryBlock);
            _pendingPathRecoveryBlock = nil;
        }
        __weak typeof(self) weakSelf = self;
        dispatch_block_t block = dispatch_block_create(0, ^{
            SLEasyTierManager *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            BOOL shouldRecover = NO;
            @synchronized(strongSelf) {
                strongSelf->_pendingPathRecoveryBlock = nil;
                if (!strongSelf->_inBackground && strongSelf->_enabled) {
                    strongSelf->_needsRecovery = YES;
                    shouldRecover = YES;
                }
            }
            if (shouldRecover) {
                [strongSelf recoverIfNeededWithCompletion:nil];
            }
        });
        _pendingPathRecoveryBlock = block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kEasyTierPathDebounceNsec), _pathMonitorQueue, block);
    }
}
#endif

- (BOOL)isStreamBackgroundGraceActive {
    @synchronized(self) {
        return _streamBackgroundGraceCount > 0;
    }
}

- (void)beginStreamBackgroundGrace {
    @synchronized(self) {
        _streamBackgroundGraceCount++;
    }
}

- (void)endStreamBackgroundGraceWithStillInBackground:(BOOL)stillInBackground {
    @synchronized(self) {
        if (_streamBackgroundGraceCount > 0) {
            _streamBackgroundGraceCount--;
        }
        if (_streamBackgroundGraceCount == 0) {
            if (stillInBackground && (_deferredBackgroundSuspend || _inBackground) && _enabled) {
                _needsRecovery = YES;
            }
            _deferredBackgroundSuspend = NO;
        }
    }
}

- (void)handleDidEnterBackground {
    @synchronized(self) {
        _inBackground = YES;
        if (_enabled) {
            if (_streamBackgroundGraceCount > 0) {
                _deferredBackgroundSuspend = YES;
            } else {
                _needsRecovery = YES;
            }
        }
#if TARGET_OS_IOS
        if (_pendingPathRecoveryBlock != nil) {
            dispatch_block_cancel(_pendingPathRecoveryBlock);
            _pendingPathRecoveryBlock = nil;
        }
#endif
    }
}

- (void)handleWillEnterForeground {
    BOOL shouldRecover = NO;
    @synchronized(self) {
        _inBackground = NO;
        _deferredBackgroundSuspend = NO;
        shouldRecover = _enabled && _needsRecovery;
    }
    if (!self.enabled) {
        return;
    }
    if (shouldRecover) {
        [self recoverIfNeededWithCompletion:nil];
    } else if (self.state.isConnected) {
        [self refreshPeersWithCompletion:nil];
    }
}

- (void)handleDidBecomeActive {
    BOOL shouldRecover = NO;
    @synchronized(self) {
        _inBackground = NO;
        _deferredBackgroundSuspend = NO;
        shouldRecover = _enabled && _needsRecovery;
    }
    if (shouldRecover) {
        [self recoverIfNeededWithCompletion:nil];
    }
}

#pragma mark - Properties

- (BOOL)isAvailable {
#if SIDELANTERN_HAS_EASYTIER
    return YES;
#else
    return NO;
#endif
}

- (SLEasyTierState *)state {
    @synchronized(self) {
        return _state;
    }
}

- (BOOL)enabled {
    @synchronized(self) {
        return _enabled;
    }
}

- (BOOL)isRecovering {
    @synchronized(self) {
        return _isRecovering;
    }
}

- (BOOL)needsRecovery {
    @synchronized(self) {
        return _needsRecovery;
    }
}

- (void)markNeedsRecovery {
    @synchronized(self) {
        if (_enabled) {
            _needsRecovery = YES;
        }
    }
}

- (NSString *)networkName {
    @synchronized(self) {
        return [_networkName copy];
    }
}

- (NSString *)networkSecret {
    @synchronized(self) {
        return [_networkSecret copy];
    }
}

- (NSArray<NSString *> *)customPeers {
    @synchronized(self) {
        return [_customPeers copy];
    }
}

- (nullable NSString *)activeTargetIP {
    @synchronized(self) {
        return [_activeTargetIP copy];
    }
}

- (nullable NSString *)activeTargetName {
    @synchronized(self) {
        return [_activeTargetName copy];
    }
}

- (nullable NSString *)activeTargetUuid {
    @synchronized(self) {
        return [_activeTargetUuid copy];
    }
}

- (nullable NSString *)lastActiveTargetIP {
    @synchronized(self) {
        return [_lastActiveTargetIP copy];
    }
}

- (nullable NSString *)lastActiveTargetUuid {
    @synchronized(self) {
        return [_lastActiveTargetUuid copy];
    }
}

#pragma mark - Credentials & BYO Node Configuration

- (BOOL)setCustomPeers:(NSArray<NSString *> *)peers error:(NSError * _Nullable * _Nullable)error {
    NSArray<NSString *> *normalized = SLEasyTierNormalizeCustomPeers(peers, error);
    if (normalized == nil) {
        return NO;
    }
    BOOL wasEnabled = NO;
    @synchronized(self) {
        _customPeers = [normalized copy];
        [_defaults setObject:_customPeers forKey:kEasyTierCustomPeersDefaultsKey];
        wasEnabled = _enabled;
    }
    if (wasEnabled) {
        if (normalized.count == 0) {
            [self setEnabled:NO completion:nil];
        } else {
            [self setEnabled:YES completion:nil];
        }
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SLEasyTierManagerDidUpdateStateNotification object:self];
        });
    }
    return YES;
}

- (NSString *)ensureNetworkSecretLoadedLocked {
    if (_networkSecret.length > 0) {
        return _networkSecret;
    }
    OSStatus status = errSecSuccess;
    NSString *loaded = [_secretStore loadSecretForAccount:kEasyTierSecretAccount status:&status];
    if (loaded.length > 0) {
        _networkSecret = [loaded copy];
    }
    return _networkSecret ?: @"";
}

- (void)regenerateCredentialsWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    NSString *newName = [@"sl-" stringByAppendingString:SLEasyTierRandomHex(8)];
    NSString *newSecret = SLEasyTierRandomHex(16);
    BOOL saved = NO;
    BOOL shouldRestart = NO;
    @synchronized(self) {
        saved = [_secretStore saveSecret:newSecret forAccount:kEasyTierSecretAccount];
        if (saved) {
            _networkName = newName;
            _networkSecret = newSecret;
            [_defaults setObject:_networkName forKey:kEasyTierNetworkNameDefaultsKey];
            shouldRestart = _enabled && _customPeers.count > 0;
        }
    }
    if (!saved) {
        NSError *keychainErr = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                   code:500
                                               userInfo:@{
            NSLocalizedDescriptionKey: @"Failed to persist EasyTier network secret to Keychain."
        }];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(keychainErr);
            });
        }
        return;
    }
    if (shouldRestart) {
        [self setEnabled:YES completion:completion];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SLEasyTierManagerDidUpdateStateNotification object:self];
            if (completion) {
                completion(nil);
            }
        });
    }
}

- (BOOL)importInviteToken:(NSString *)rawToken
                    error:(NSError * _Nullable * _Nullable)error
               completion:(nullable void (^)(NSError * _Nullable startError))completion {
    SLEasyTierInvitePayload *payload = SLEasyTierDecodeInviteToken(rawToken, error);
    if (payload == nil) {
        return NO;
    }
    BOOL saved = NO;
    @synchronized(self) {
        saved = [_secretStore saveSecret:payload.networkSecret forAccount:kEasyTierSecretAccount];
        if (saved) {
            _networkName = [payload.networkName copy];
            _networkSecret = [payload.networkSecret copy];
            _customPeers = [payload.peers copy];
            [_defaults setObject:_networkName forKey:kEasyTierNetworkNameDefaultsKey];
            [_defaults setObject:_customPeers forKey:kEasyTierCustomPeersDefaultsKey];
        }
    }
    if (!saved) {
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:500
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to persist EasyTier network secret to Keychain."
            }];
        }
        return NO;
    }
    [self setEnabled:YES completion:completion];
    return YES;
}

- (nullable NSString *)exportInviteTokenWithError:(NSError * _Nullable * _Nullable)error {
    SLEasyTierInvitePayload *payload = nil;
    @synchronized(self) {
        if (_customPeers.count == 0) {
            if (error) {
                *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                             code:400
                                         userInfo:@{
                    NSLocalizedDescriptionKey: SLEasyTierLocalized(@"easytier.error.no_peers_for_invite",
                                                                   @"Configure at least one EasyTier node address before generating an invite token.")
                }];
            }
            return nil;
        }
        NSString *secret = [self ensureNetworkSecretLoadedLocked];
        if (secret.length == 0) {
            if (error) {
                *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                             code:503
                                         userInfo:@{
                    NSLocalizedDescriptionKey: @"EasyTier network secret is temporarily unavailable in Keychain."
                }];
            }
            return nil;
        }
        payload = [[SLEasyTierInvitePayload alloc] initWithNetworkName:_networkName
                                                         networkSecret:secret
                                                                 peers:_customPeers];
    }
    return SLEasyTierEncodeInviteToken(payload, error);
}

#pragma mark - Native Engine Bridge

#if SIDELANTERN_HAS_EASYTIER
- (BOOL)ensureNativeHandleWithError:(NSError **)error {
    pthread_rwlock_rdlock(&_handleLock);
    BOOL hasHandle = (_nativeHandle != NULL);
    pthread_rwlock_unlock(&_handleLock);
    if (hasHandle) {
        return YES;
    }

    @synchronized(self) {
        if (_shutdown) {
            return NO;
        }
    }

    NSString *stateDir = SLEasyTierStateDirectory(error);
    SLEasyTierCallbackBox *box = [[SLEasyTierCallbackBox alloc] init];
    box.manager = self;
    box.stateQueue = _stateQueue;
    void *boxPtr = (void *)CFBridgingRetain(box);
    void *created = sl_et_create(stateDir.length > 0 ? stateDir.UTF8String : "",
                                 SLEasyTierStateCallback,
                                 boxPtr);
    if (created == NULL) {
        CFBridgingRelease(boxPtr);
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:500
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to initialize embedded EasyTier runtime."}];
        }
        return NO;
    }

    void *discardHandle = NULL;
    void *discardBoxPtr = NULL;
    BOOL available = NO;
    pthread_rwlock_wrlock(&_handleLock);
    BOOL isShuttingDown = NO;
    @synchronized(self) {
        isShuttingDown = _shutdown;
    }
    if (isShuttingDown) {
        discardHandle = created;
        discardBoxPtr = boxPtr;
        available = NO;
    } else if (_nativeHandle == NULL) {
        _nativeHandle = created;
        _callbackBoxPtr = boxPtr;
        available = YES;
    } else {
        discardHandle = created;
        discardBoxPtr = boxPtr;
        available = YES;
    }
    pthread_rwlock_unlock(&_handleLock);

    if (discardHandle != NULL) {
        sl_et_destroy(discardHandle);
    }
    if (discardBoxPtr != NULL) {
        CFBridgingRelease(discardBoxPtr);
    }
    return available;
}

- (NSString * _Nullable)buildStartConfigJSONWithError:(NSError **)error {
    NSString *name = nil;
    NSString *secret = nil;
    NSArray<NSString *> *peers = nil;
    @synchronized(self) {
        name = [_networkName copy];
        secret = [[self ensureNetworkSecretLoadedLocked] copy];
        peers = [_customPeers copy];
    }
    if (secret.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:503
                                     userInfo:@{NSLocalizedDescriptionKey: @"EasyTier network secret is temporarily unavailable in Keychain."}];
        }
        return nil;
    }
    NSString *deviceName = nil;
#if TARGET_OS_IOS
    deviceName = UIDevice.currentDevice.name;
#endif
    NSDictionary<NSString *, id> *config = @{
        @"networkName": name ?: @"",
        @"networkSecret": secret ?: @"",
        @"peers": peers ?: @[],
        @"hostname": SLEasyTierFormatHostname(deviceName),
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:config options:0 error:error];
    if (data.length == 0) {
        return nil;
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (void)handleNativeStateJSON:(NSString *)stateJSON {
    SLEasyTierState *parsed = [SLEasyTierState stateFromJSONString:stateJSON];
    [self publishState:parsed];
}

- (nullable NSString *)copyNativeStateJSON {
    NSString *json = nil;
    pthread_rwlock_rdlock(&_handleLock);
    if (_nativeHandle != NULL) {
        json = SLEasyTierConsumeCString(sl_et_state_json(_nativeHandle));
    }
    pthread_rwlock_unlock(&_handleLock);
    return json;
}

- (void)pollAndPublishNativeState {
    NSString *json = [self copyNativeStateJSON];
    if (json.length > 0) {
        [self publishState:[SLEasyTierState stateFromJSONString:json]];
    }
}
#endif

#pragma mark - State Publishing & Router Sync

- (void)publishState:(SLEasyTierState *)newState {
    if (newState == nil) {
        return;
    }
    NSString *routerTargetIP = nil;
    NSString *routerTargetUUID = nil;
    BOOL connected = NO;
    BOOL wasConnected = NO;
    BOOL recovering = NO;
    @synchronized(self) {
        wasConnected = _state.isConnected;
        recovering = _isRecovering;
        _state = newState;
        connected = newState.isConnected;
        if (newState.targetIP.length > 0) {
            if (!_targetCleared) {
                _activeTargetIP = [newState.targetIP copy];
                _lastActiveTargetIP = [newState.targetIP copy];
                [_defaults setObject:_lastActiveTargetIP forKey:kEasyTierLastTargetIPDefaultsKey];
            }
        } else if (!_isRecovering) {
            _activeTargetIP = nil;
            _activeTargetName = nil;
            _activeTargetUuid = nil;
        }
        routerTargetIP = connected ? [_activeTargetIP copy] : nil;
        routerTargetUUID = [_activeTargetUuid copy];
    }

    if (routerTargetIP.length > 0) {
        [_router noteActiveTargetForHostUUID:routerTargetUUID
                                  providerId:SLEasyTierProviderId
                                    targetIP:routerTargetIP];
    } else if (!recovering) {
        [_router clearActiveTargetForProviderId:SLEasyTierProviderId];
    }

    // Update router routes for any host currently owned by EasyTier, or clear stale routes when disconnected.
    if (connected) {
        for (SLEasyTierPeer *peer in newState.peers) {
            if (!peer.online || peer.ip.length == 0) continue;
            NSString *uuid = peer.uniqueId;
            if (uuid.length > 0 && [[_router hostProviderIdForUUID:uuid] isEqualToString:SLEasyTierProviderId]) {
                SLHostRoute route = [peer.connectionMode isEqualToString:@"direct"]
                    ? SLHostRouteMeshDirect
                    : SLHostRouteMeshRelay;
                (void)[_router setHostRoute:route
                                 providerId:SLEasyTierProviderId
                                      relay:peer.relay
                                    forUUID:uuid
                       preservingProviderId:SLEasyTierProviderId];
            }
        }
        if (routerTargetUUID.length > 0 && routerTargetIP.length > 0 &&
            [[_router hostProviderIdForUUID:routerTargetUUID] isEqualToString:SLEasyTierProviderId]) {
            NSString *relay = nil;
            NSString *mode = [self connectionModeForIP:routerTargetIP inState:newState relayOut:&relay];
            if ([mode isEqualToString:@"direct"] || [mode isEqualToString:@"relay"]) {
                SLHostRoute route = [mode isEqualToString:@"direct"]
                    ? SLHostRouteMeshDirect
                    : SLHostRouteMeshRelay;
                (void)[_router setHostRoute:route
                                 providerId:SLEasyTierProviderId
                                      relay:relay
                                    forUUID:routerTargetUUID
                       preservingProviderId:SLEasyTierProviderId];
            }
        }
    } else if (wasConnected || !recovering) {
        [_router clearHostRoutesForProviderId:SLEasyTierProviderId];
    }

    [_router notifyProviderStateChangedForProviderId:SLEasyTierProviderId];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SLEasyTierManagerDidUpdateStateNotification object:self];
    });
}

#pragma mark - Lifecycle

- (void)startIfEnabled {
    if (!self.enabled || !self.isAvailable) {
        return;
    }
    if (self.customPeers.count == 0) {
        @synchronized(self) {
            _enabled = NO;
            [_defaults setBool:NO forKey:kEasyTierEnabledDefaultsKey];
        }
        return;
    }
    [self setEnabled:YES completion:nil];
}

- (void)setEnabled:(BOOL)enabled completion:(nullable void (^)(NSError * _Nullable error))completion {
    if (enabled) {
        NSArray<NSString *> *peers = self.customPeers;
        if (peers.count == 0) {
            NSError *noPeersErr = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                      code:400
                                                  userInfo:@{
                NSLocalizedDescriptionKey: SLEasyTierLocalized(@"easytier.error.no_peers",
                                                               @"Please add at least one EasyTier node address (e.g. tcp://host:11010) before enabling.")
            }];
            @synchronized(self) {
                _enabled = NO;
                [_defaults setBool:NO forKey:kEasyTierEnabledDefaultsKey];
            }
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(noPeersErr); });
            }
            return;
        }
    }

    @synchronized(self) {
        _enabled = enabled;
        if (!enabled) {
            _needsRecovery = NO;
            _deferredBackgroundSuspend = NO;
        }
    }
    [_defaults setBool:enabled forKey:kEasyTierEnabledDefaultsKey];

    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_EASYTIER
        if (enabled) {
            if ([self ensureNativeHandleWithError:&error]) {
                NSString *configJSON = [self buildStartConfigJSONWithError:&error];
                if (configJSON.length > 0) {
                    NSString *startErrMsg = nil;
                    pthread_rwlock_rdlock(&self->_handleLock);
                    if (self->_nativeHandle != NULL) {
                        startErrMsg = SLEasyTierConsumeCString(sl_et_start(self->_nativeHandle, configJSON.UTF8String));
                    }
                    pthread_rwlock_unlock(&self->_handleLock);
                    if (startErrMsg.length > 0) {
                        error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                    code:500
                                                userInfo:@{NSLocalizedDescriptionKey: startErrMsg}];
                    }
                    [self pollAndPublishNativeState];
                }
            }
        } else {
            BOOL hadHandle = NO;
            pthread_rwlock_rdlock(&self->_handleLock);
            if (self->_nativeHandle != NULL) {
                hadHandle = YES;
                sl_et_clear_target(self->_nativeHandle);
                sl_et_stop(self->_nativeHandle);
            }
            pthread_rwlock_unlock(&self->_handleLock);
            if (hadHandle) {
                [self pollAndPublishNativeState];
            } else {
                [self publishState:[SLEasyTierState stoppedState]];
            }
            @synchronized(self) {
                self->_activeTargetIP = nil;
                self->_activeTargetName = nil;
                self->_activeTargetUuid = nil;
                self->_lastActiveTargetIP = nil;
                self->_lastActiveTargetUuid = nil;
                [self->_defaults removeObjectForKey:kEasyTierLastTargetIPDefaultsKey];
                [self->_defaults removeObjectForKey:kEasyTierLastTargetUuidDefaultsKey];
            }
            [self->_router clearActiveTargetForProviderId:SLEasyTierProviderId];
            [self->_router clearHostRoutesForProviderId:SLEasyTierProviderId];
        }
#else
        if (!enabled) {
            [self publishState:[SLEasyTierState stoppedState]];
            @synchronized(self) {
                self->_activeTargetIP = nil;
                self->_activeTargetName = nil;
                self->_activeTargetUuid = nil;
            }
            [self->_router clearActiveTargetForProviderId:SLEasyTierProviderId];
            [self->_router clearHostRoutesForProviderId:SLEasyTierProviderId];
        } else {
            error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                        code:501
                                    userInfo:@{NSLocalizedDescriptionKey: @"Embedded EasyTier framework is not bundled in this build."}];
        }
#endif
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        }
    });
}

- (void)recoverIfNeededWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    NSString *savedTargetIP = nil;
    NSString *savedTargetUuid = nil;
    NSInteger savedBasePort = SLEasyTierDefaultBasePort;
    uint64_t recoveryTargetGeneration = 0;

    @synchronized(self) {
        if (!_enabled || _customPeers.count == 0) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
            }
            return;
        }
        if (!self.isAvailable) {
            if (completion) {
                NSError *unavail = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                       code:501
                                                   userInfo:@{NSLocalizedDescriptionKey: @"Embedded EasyTier framework is not bundled in this build."}];
                dispatch_async(dispatch_get_main_queue(), ^{ completion(unavail); });
            }
            return;
        }
        if (_isRecovering) {
            if (completion) {
                [_recoveryCompletions addObject:[completion copy]];
            }
            return;
        }
        if (!_needsRecovery && _state.isConnected) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
            }
            return;
        }
        _isRecovering = YES;
        if (completion) {
            [_recoveryCompletions addObject:[completion copy]];
        }
        savedTargetIP = _activeTargetIP.length > 0 ? [_activeTargetIP copy] : [_lastActiveTargetIP copy];
        savedTargetUuid = _activeTargetUuid.length > 0 ? [_activeTargetUuid copy] : [_lastActiveTargetUuid copy];
        recoveryTargetGeneration = _targetGeneration;
        if (savedTargetUuid.length > 0) {
            SLMeshHostBinding *binding = [_router bindingForHostUUID:savedTargetUuid providerId:SLEasyTierProviderId];
            if (binding != nil && binding.basePort > 0) {
                savedBasePort = binding.basePort;
            }
        }
    }

    dispatch_async(_queue, ^{
        NSError *error = nil;
#if SIDELANTERN_HAS_EASYTIER
        if ([self ensureNativeHandleWithError:&error]) {
            SLEasyTierState *before = [SLEasyTierState stateFromJSONString:[self copyNativeStateJSON]];
            if (!before.isConnected) {
                NSString *configJSON = [self buildStartConfigJSONWithError:&error];
                if (configJSON.length > 0) {
                    NSString *startErr = nil;
                    pthread_rwlock_rdlock(&self->_handleLock);
                    if (self->_nativeHandle != NULL) {
                        startErr = SLEasyTierConsumeCString(sl_et_start(self->_nativeHandle, configJSON.UTF8String));
                    }
                    pthread_rwlock_unlock(&self->_handleLock);
                    if (startErr.length > 0) {
                        error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                    code:500
                                                userInfo:@{NSLocalizedDescriptionKey: startErr}];
                    }
                }
            } else {
                pthread_rwlock_rdlock(&self->_handleLock);
                if (self->_nativeHandle != NULL) {
                    sl_et_refresh_peers(self->_nativeHandle);
                }
                pthread_rwlock_unlock(&self->_handleLock);
            }

            SLEasyTierState *fresh = [SLEasyTierState stateFromJSONString:[self copyNativeStateJSON]];
            if (error == nil && !fresh.isConnected &&
                (fresh.phase == SLEasyTierPhaseStarting || fresh.phase == SLEasyTierPhaseReconnecting)) {
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
                while (!fresh.isConnected && deadline.timeIntervalSinceNow > 0) {
                    [NSThread sleepForTimeInterval:0.15];
                    fresh = [SLEasyTierState stateFromJSONString:[self copyNativeStateJSON]];
                }
            }

            if (error == nil && fresh.isConnected && savedTargetIP.length > 0 && fresh.targetIP.length == 0) {
                NSString *activeOwner = self->_router.activeProviderId;
                BOOL anotherProviderOwnsLoopback = (activeOwner.length > 0 &&
                                                    ![activeOwner isEqualToString:SLEasyTierProviderId]);
                BOOL shouldRestore = NO;
                @synchronized(self) {
                    shouldRestore = (self->_targetGeneration == recoveryTargetGeneration &&
                                     !self->_targetCleared &&
                                     !anotherProviderOwnsLoopback);
                }
                if (shouldRestore) {
                    NSString *selErr = nil;
                    pthread_rwlock_rdlock(&self->_handleLock);
                    if (self->_nativeHandle != NULL) {
                        selErr = SLEasyTierConsumeCString(sl_et_select_target(self->_nativeHandle, savedTargetIP.UTF8String, (int32_t)savedBasePort));
                    }
                    pthread_rwlock_unlock(&self->_handleLock);
                    if (selErr.length == 0) {
                        fresh = [SLEasyTierState stateFromJSONString:[self copyNativeStateJSON]];
                    }
                }
            }

            @synchronized(self) {
                self->_isRecovering = NO;
                if (error == nil && fresh.isConnected) {
                    self->_needsRecovery = NO;
                    if (fresh.targetIP.length > 0 && savedTargetUuid.length > 0 && self->_activeTargetUuid.length == 0) {
                        self->_activeTargetUuid = [savedTargetUuid copy];
                    }
                } else if (error == nil && (fresh.phase == SLEasyTierPhaseStarting || fresh.phase == SLEasyTierPhaseReconnecting)) {
                    self->_needsRecovery = NO;
                } else {
                    self->_needsRecovery = YES;
                }
            }
            [self publishState:fresh];
        } else {
            @synchronized(self) {
                self->_isRecovering = NO;
                self->_needsRecovery = YES;
            }
        }
#else
        (void)savedTargetIP;
        (void)savedTargetUuid;
        (void)savedBasePort;
        (void)recoveryTargetGeneration;
        @synchronized(self) {
            self->_isRecovering = NO;
        }
#endif
        NSArray<void (^)(NSError * _Nullable)> *callbacks = nil;
        @synchronized(self) {
            callbacks = [self->_recoveryCompletions copy];
            [self->_recoveryCompletions removeAllObjects];
        }
        if (callbacks.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(NSError * _Nullable) in callbacks) {
                    cb(error);
                }
            });
        }
    });
}

#pragma mark - Peers, Probing, Warmup & Loopback Target

- (void)refreshPeersWithCompletion:(nullable void (^)(NSError * _Nullable error))completion {
    dispatch_async(_queue, ^{
#if SIDELANTERN_HAS_EASYTIER
        BOOL refreshed = NO;
        pthread_rwlock_rdlock(&self->_handleLock);
        if (self->_nativeHandle != NULL) {
            sl_et_refresh_peers(self->_nativeHandle);
            refreshed = YES;
        }
        pthread_rwlock_unlock(&self->_handleLock);
        if (refreshed) {
            [self pollAndPublishNativeState];
        }
#endif
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        }
    });
}

- (void)warmupPeers:(NSArray<NSString *> *)ips {
    if (ips.count == 0 || !self.enabled) {
        return;
    }
    NSMutableOrderedSet<NSString *> *cleaned = [NSMutableOrderedSet orderedSetWithCapacity:ips.count];
    for (id item in ips) {
        if (![item isKindOfClass:NSString.class]) continue;
        NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0 && ![[self connectionModeForIP:trimmed] isEqualToString:@"direct"]) {
            [cleaned addObject:trimmed];
        }
    }
    if (cleaned.count == 0) {
        return;
    }
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:cleaned.array options:0 error:nil];
    NSString *ipsJSON = jsonData.length > 0 ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : nil;
    if (ipsJSON.length == 0) {
        return;
    }
    dispatch_async(_queue, ^{
#if SIDELANTERN_HAS_EASYTIER
        BOOL ready = NO;
        @synchronized(self) {
            ready = self->_enabled && self->_state.isConnected && !self->_isRecovering;
        }
        if (ready) {
            pthread_rwlock_rdlock(&self->_handleLock);
            if (self->_nativeHandle != NULL) {
                sl_et_warmup_peers(self->_nativeHandle, ipsJSON.UTF8String);
            }
            pthread_rwlock_unlock(&self->_handleLock);
        }
#else
        (void)ipsJSON;
#endif
    });
}

- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP
                                   inState:(SLEasyTierState *)state
                                  relayOut:(NSString * _Nullable * _Nullable)relayOut {
    NSString *trimmed = [SLStripPortFromAddress(targetIP) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || state == nil) {
        if (relayOut) *relayOut = nil;
        return nil;
    }
    NSString *mode = nil;
    NSString *relay = nil;
    for (SLEasyTierPeer *peer in state.peers) {
        if ([peer.ip isEqualToString:trimmed]) {
            mode = peer.connectionMode;
            relay = peer.relay;
            break;
        }
    }
    if ([trimmed isEqualToString:state.targetIP] &&
        state.connectionMode.length > 0 &&
        ![state.connectionMode isEqualToString:@"idle"]) {
        mode = state.connectionMode;
        if (state.relay.length > 0) {
            relay = state.relay;
        }
    }
    if (relayOut) {
        *relayOut = relay.length > 0 ? relay : nil;
    }
    return mode.length > 0 ? mode : @"idle";
}

- (nullable NSString *)connectionModeForIP:(nullable NSString *)targetIP {
    return [self connectionModeForIP:targetIP inState:self.state relayOut:nil];
}

- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(NSInteger)timeoutMs {
    NSString *trimmed = SLStripPortFromAddress(targetIP);
    if (trimmed.length == 0) {
        return @"idle";
    }
    NSInteger clampedTimeout = MAX(0, MIN(3000, timeoutMs));
    NSString *currentMode = [self connectionModeForIP:trimmed] ?: @"idle";
    if ([currentMode isEqualToString:@"direct"]) {
        return @"direct";
    }
    if ([NSThread isMainThread]) {
        return currentMode;
    }
#if SIDELANTERN_HAS_EASYTIER
    BOOL ready = NO;
    @synchronized(self) {
        ready = _enabled && !_isRecovering && !_needsRecovery && _state.isConnected;
    }
    if (ready) {
        NSString *result = nil;
        BOOL ran = NO;
        pthread_rwlock_rdlock(&_handleLock);
        if (_nativeHandle != NULL) {
            result = SLEasyTierConsumeCString(sl_et_wait_for_direct(_nativeHandle, trimmed.UTF8String, (int32_t)clampedTimeout));
            ran = YES;
        }
        pthread_rwlock_unlock(&_handleLock);
        if (ran) {
            [self pollAndPublishNativeState];
            if (result.length > 0) {
                return result.lowercaseString;
            }
            return [self connectionModeForIP:trimmed] ?: @"idle";
        }
    }
#else
    (void)clampedTimeout;
#endif
    return currentMode;
}

- (BOOL)probeHostIP:(NSString *)targetIP
           basePort:(NSInteger)basePort
          timeoutMs:(NSInteger)timeoutMs
              error:(NSError * _Nullable * _Nullable)error {
    NSString *trimmed = SLStripPortFromAddress(targetIP);
    if (trimmed.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:400
                                     userInfo:@{NSLocalizedDescriptionKey: @"Target IP is empty."}];
        }
        return NO;
    }
#if SIDELANTERN_HAS_EASYTIER
    BOOL blocked = NO;
    @synchronized(self) {
        blocked = !_enabled || _isRecovering || _needsRecovery || !_state.isConnected;
    }
    if (blocked) {
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:503
                                     userInfo:@{NSLocalizedDescriptionKey: @"EasyTier channel is not ready."}];
        }
        return NO;
    }
    NSInteger resolvedPort = (basePort >= 1029 && basePort <= 65514) ? basePort : SLEasyTierDefaultBasePort;
    NSInteger resolvedTimeout = timeoutMs > 0 ? timeoutMs : 2500;
    BOOL hasHandle = NO;
    int32_t ok = 0;
    pthread_rwlock_rdlock(&_handleLock);
    if (_nativeHandle != NULL) {
        hasHandle = YES;
        ok = sl_et_probe_host(_nativeHandle, trimmed.UTF8String, (int32_t)resolvedPort, (int32_t)resolvedTimeout);
    }
    pthread_rwlock_unlock(&_handleLock);
    if (!hasHandle) {
        if (error) {
            *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                         code:503
                                     userInfo:@{NSLocalizedDescriptionKey: @"EasyTier channel is not ready."}];
        }
        return NO;
    }
    if (ok == 1) {
        return YES;
    }
    if (error) {
        *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                     code:404
                                 userInfo:@{NSLocalizedDescriptionKey: @"EasyTier host did not respond to probe."}];
    }
    return NO;
#else
    (void)basePort;
    (void)timeoutMs;
    if (error) {
        *error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                     code:501
                                 userInfo:@{NSLocalizedDescriptionKey: @"Embedded EasyTier framework is not bundled in this build."}];
    }
    return NO;
#endif
}

- (void)selectTargetIP:(NSString *)targetIP
              basePort:(NSInteger)basePort
            targetName:(nullable NSString *)targetName
            completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    NSString *trimmedIP = [SLStripPortFromAddress(targetIP) copy];
    NSString *resolvedName = [targetName copy] ?: trimmedIP;
    NSInteger resolvedPort = (basePort >= 1029 && basePort <= 65514) ? basePort : SLEasyTierDefaultBasePort;
    uint64_t generation = 0;
    @synchronized(self) {
        generation = ++_targetGeneration;
        _targetCleared = NO;
    }
    dispatch_async(_queue, ^{
        NSError *error = nil;
        NSString *loopback = nil;
#if SIDELANTERN_HAS_EASYTIER
        if (trimmedIP.length > 0 && [self ensureNativeHandleWithError:&error]) {
            BOOL stillCurrent = NO;
            @synchronized(self) {
                stillCurrent = (self->_targetGeneration == generation);
            }
            if (stillCurrent) {
                NSString *selErr = nil;
                BOOL executed = NO;
                pthread_rwlock_rdlock(&self->_handleLock);
                if (self->_nativeHandle != NULL) {
                    executed = YES;
                    selErr = SLEasyTierConsumeCString(sl_et_select_target(self->_nativeHandle, trimmedIP.UTF8String, (int32_t)resolvedPort));
                }
                pthread_rwlock_unlock(&self->_handleLock);
                if (!executed) {
                    error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                code:503
                                            userInfo:@{NSLocalizedDescriptionKey: @"EasyTier runtime has been shut down."}];
                } else if (selErr.length > 0) {
                    error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                                code:500
                                            userInfo:@{NSLocalizedDescriptionKey: selErr}];
                } else {
                    BOOL committed = NO;
                    @synchronized(self) {
                        if (self->_targetGeneration == generation) {
                            if (![self->_activeTargetIP isEqualToString:trimmedIP]) {
                                self->_activeTargetUuid = nil;
                            }
                            self->_activeTargetIP = trimmedIP;
                            self->_activeTargetName = resolvedName;
                            self->_lastActiveTargetIP = trimmedIP;
                            self->_targetCleared = NO;
                            [self->_defaults setObject:trimmedIP forKey:kEasyTierLastTargetIPDefaultsKey];
                            committed = YES;
                        }
                    }
                    if (committed) {
                        loopback = (resolvedPort != SLEasyTierDefaultBasePort)
                            ? [NSString stringWithFormat:@"127.0.0.1:%ld", (long)resolvedPort]
                            : @"127.0.0.1";
                        [self pollAndPublishNativeState];
                    } else {
                        pthread_rwlock_rdlock(&self->_handleLock);
                        if (self->_nativeHandle != NULL) {
                            sl_et_clear_target(self->_nativeHandle);
                        }
                        pthread_rwlock_unlock(&self->_handleLock);
                    }
                }
            }
        }
#else
        (void)generation;
        (void)resolvedName;
        (void)resolvedPort;
        error = [NSError errorWithDomain:SLEasyTierErrorDomain
                                    code:501
                                userInfo:@{NSLocalizedDescriptionKey: @"Embedded EasyTier framework is not bundled in this build."}];
#endif
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(loopback, error);
            });
        }
    });
}

- (void)selectPeer:(SLEasyTierPeer *)peer
        completion:(void (^)(NSString * _Nullable loopbackAddress, NSError * _Nullable error))completion {
    if (peer == nil || peer.ip.length == 0) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, [NSError errorWithDomain:SLEasyTierErrorDomain
                                                   code:400
                                               userInfo:@{NSLocalizedDescriptionKey: @"EasyTier peer has no IP address."}]);
            });
        }
        return;
    }
    NSInteger port = [peer resolvedBasePortWithFallback:SLEasyTierDefaultBasePort];
    [self selectTargetIP:peer.ip basePort:port targetName:peer.displayName completion:completion];
}

- (void)clearTarget {
    [self clearTargetWithCompletion:nil];
}

- (void)clearTargetWithCompletion:(nullable dispatch_block_t)completion {
    uint64_t generation = 0;
    @synchronized(self) {
        generation = ++_targetGeneration;
        _targetCleared = YES;
        _activeTargetIP = nil;
        _activeTargetName = nil;
        _activeTargetUuid = nil;
        _lastActiveTargetIP = nil;
        _lastActiveTargetUuid = nil;
        [_defaults removeObjectForKey:kEasyTierLastTargetIPDefaultsKey];
        [_defaults removeObjectForKey:kEasyTierLastTargetUuidDefaultsKey];
    }
    [_router clearActiveTargetForProviderId:SLEasyTierProviderId];
    dispatch_async(_queue, ^{
        BOOL stillCurrent = NO;
        @synchronized(self) {
            stillCurrent = (self->_targetGeneration == generation);
        }
        if (stillCurrent) {
#if SIDELANTERN_HAS_EASYTIER
            BOOL cleared = NO;
            pthread_rwlock_rdlock(&self->_handleLock);
            if (self->_nativeHandle != NULL) {
                sl_et_clear_target(self->_nativeHandle);
                cleared = YES;
            }
            pthread_rwlock_unlock(&self->_handleLock);
            if (cleared) {
                [self pollAndPublishNativeState];
            }
#endif
        }
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
    });
}

- (void)setActiveTargetUuid:(nullable NSString *)uuid {
    NSString *syncedTargetIP = nil;
    NSString *syncedUUID = nil;
    BOOL connected = NO;
    @synchronized(self) {
        _activeTargetUuid = uuid.length > 0 ? [uuid copy] : nil;
        if (_activeTargetUuid.length > 0) {
            _lastActiveTargetUuid = [_activeTargetUuid copy];
            [_defaults setObject:_lastActiveTargetUuid forKey:kEasyTierLastTargetUuidDefaultsKey];
        }
        syncedTargetIP = [_activeTargetIP copy];
        syncedUUID = [_activeTargetUuid copy];
        connected = _state.isConnected;
    }
    if (syncedTargetIP.length > 0 && connected) {
        [_router noteActiveTargetForHostUUID:syncedUUID
                                  providerId:SLEasyTierProviderId
                                    targetIP:syncedTargetIP];
    } else {
        [_router clearActiveTargetForProviderId:SLEasyTierProviderId];
    }
}

- (BOOL)isProxyingHostUUID:(nullable NSString *)uuid {
    if (uuid.length == 0) {
        return NO;
    }
    @synchronized(self) {
        return _activeTargetIP.length > 0 &&
               _state.isConnected &&
               !_isRecovering &&
               !_needsRecovery &&
               _activeTargetUuid.length > 0 &&
               [_activeTargetUuid caseInsensitiveCompare:uuid] == NSOrderedSame;
    }
}

- (BOOL)isProxiedLoopbackAddress:(nullable NSString *)addressPortString {
    if (!SLIsLoopbackAddressString(addressPortString)) {
        return NO;
    }
    @synchronized(self) {
        return _activeTargetIP.length > 0 &&
               _state.isConnected &&
               !_isRecovering &&
               !_needsRecovery;
    }
}

- (BOOL)isOverlayAddress:(nullable NSString *)addressPortString {
    NSString *stripped = SLStripPortFromAddress(addressPortString);
    if (stripped.length == 0) {
        return NO;
    }
    SLEasyTierState *snapshot = self.state;
    if (snapshot.ip.length > 0 && [snapshot.ip isEqualToString:stripped]) {
        return YES;
    }
    NSString *cidr = snapshot.cidr.length > 0 ? snapshot.cidr : SLEasyTierDefaultCIDR;
    if (SLEasyTierAddressMatchesCIDR(stripped, cidr)) {
        return YES;
    }
    for (SLEasyTierPeer *peer in snapshot.peers) {
        if (peer.ip.length > 0 && [peer.ip isEqualToString:stripped]) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - Zero Re-Pairing & Host Matching

- (void)bindHostUUID:(NSString *)uuid toPeer:(SLEasyTierPeer *)peer {
    if (uuid.length == 0 || peer == nil || peer.ip.length == 0) {
        return;
    }
    SLMeshHostBinding *existing = [_router bindingForHostUUID:uuid providerId:SLEasyTierProviderId];
    NSInteger resolvedPort = [peer resolvedBasePortWithFallback:existing != nil ? existing.basePort : 0];
    SLMeshHostBinding *binding = [[SLMeshHostBinding alloc] initWithProviderId:SLEasyTierProviderId
                                                                        peerIP:peer.ip
                                                                        peerID:peer.peerID
                                                                      hostname:peer.hostname
                                                                      basePort:resolvedPort];
    [_router bindHostUUID:uuid binding:binding];
}

- (NSUInteger)syncBindingsForKnownHostUUIDs:(NSArray<NSString *> *)knownHostUUIDs {
    if (knownHostUUIDs.count == 0) {
        return 0;
    }
    SLEasyTierState *snapshot = self.state;
    if (!snapshot.isConnected || snapshot.peers.count == 0) {
        return 0;
    }
    NSMutableDictionary<NSString *, NSString *> *lowerToCanonical = [NSMutableDictionary dictionaryWithCapacity:knownHostUUIDs.count];
    for (NSString *uuid in knownHostUUIDs) {
        NSString *trimmed = [uuid stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0) {
            lowerToCanonical[trimmed.lowercaseString] = trimmed;
        }
    }
    if (lowerToCanonical.count == 0) {
        return 0;
    }
    NSUInteger boundCount = 0;
    for (SLEasyTierPeer *peer in snapshot.peers) {
        if (!peer.online || peer.ip.length == 0 || peer.uniqueId.length == 0) {
            continue;
        }
        NSString *canonicalUUID = lowerToCanonical[peer.uniqueId.lowercaseString];
        if (canonicalUUID.length == 0) {
            continue;
        }
        [self bindHostUUID:canonicalUUID toPeer:peer];
        boundCount++;
    }
    return boundCount;
}

- (nullable SLEasyTierPeer *)matchingOnlinePeerForHostUUID:(nullable NSString *)uuid
                                                  hostName:(nullable NSString *)hostName
                                               hostAddress:(nullable NSString *)hostAddress {
    SLEasyTierState *snapshot = self.state;
    if (!snapshot.isConnected || snapshot.peers.count == 0) {
        return nil;
    }

    // 1. Highest priority: exact case-insensitive uniqueId match (zero re-pairing across transports).
    if (uuid.length > 0) {
        for (SLEasyTierPeer *peer in snapshot.peers) {
            if (peer.online && peer.ip.length > 0 && peer.uniqueId.length > 0 &&
                [peer.uniqueId caseInsensitiveCompare:uuid] == NSOrderedSame) {
                return peer;
            }
        }
    }

    // 2. Persisted EasyTier binding in SLNetworkRouter (peerIP first, then peerID).
    SLMeshHostBinding *binding = [_router bindingForHostUUID:uuid providerId:SLEasyTierProviderId];
    if (binding != nil) {
        if (binding.peerIP.length > 0) {
            for (SLEasyTierPeer *peer in snapshot.peers) {
                if (peer.online && peer.ip.length > 0 && [peer.ip isEqualToString:binding.peerIP]) {
                    return peer;
                }
            }
        }
        if (binding.peerID.length > 0) {
            for (SLEasyTierPeer *peer in snapshot.peers) {
                if (peer.online && peer.ip.length > 0 && [peer.peerID isEqualToString:binding.peerID]) {
                    return peer;
                }
            }
        }
    }

    // 3. Stored hostAddress matches an online EasyTier overlay peer IP.
    NSString *strippedAddress = SLStripPortFromAddress(hostAddress);
    if (strippedAddress.length > 0) {
        for (SLEasyTierPeer *peer in snapshot.peers) {
            if (peer.online && peer.ip.length > 0 && [peer.ip isEqualToString:strippedAddress]) {
                return peer;
            }
        }
    }

    // 4. Normalized hostname match against online SideLantern peers.
    NSString *normalizedHost = SLEasyTierNormalizedHostName(hostName);
    if (normalizedHost.length > 0) {
        for (SLEasyTierPeer *peer in snapshot.peers) {
            if (!peer.online || peer.ip.length == 0) continue;
            NSString *normalizedPeer = SLEasyTierNormalizedHostName(peer.hostname);
            if (normalizedPeer.length > 0 && [normalizedPeer isEqualToString:normalizedHost]) {
                return peer;
            }
        }
        for (SLEasyTierPeer *peer in snapshot.peers) {
            if (!peer.online || peer.ip.length == 0 || !peer.isSideLantern) continue;
            NSString *peerLower = peer.hostname.lowercaseString ?: @"";
            if ([peerLower containsString:normalizedHost]) {
                return peer;
            }
        }
    }

    return nil;
}

- (BOOL)hasEasyTierAssociationForHostUUID:(nullable NSString *)uuid
                                 hostName:(nullable NSString *)hostName
                              hostAddress:(nullable NSString *)hostAddress
                            activeAddress:(nullable NSString *)activeAddress {
    if (uuid.length > 0 && [_router bindingForHostUUID:uuid providerId:SLEasyTierProviderId] != nil) {
        return YES;
    }
    if ([[_router hostProviderIdForUUID:uuid] isEqualToString:SLEasyTierProviderId]) {
        return YES;
    }
    if ([self isOverlayAddress:hostAddress] || [self isProxiedLoopbackAddress:activeAddress]) {
        return YES;
    }
    @synchronized(self) {
        if (uuid.length > 0 &&
            ((_activeTargetUuid.length > 0 && [_activeTargetUuid caseInsensitiveCompare:uuid] == NSOrderedSame) ||
             (_lastActiveTargetUuid.length > 0 && [_lastActiveTargetUuid caseInsensitiveCompare:uuid] == NSOrderedSame))) {
            return YES;
        }
    }
    return [self matchingOnlinePeerForHostUUID:uuid hostName:hostName hostAddress:hostAddress] != nil;
}

- (NSArray<NSString *> *)knownEasyTierIPsForHostUUID:(nullable NSString *)uuid
                                            hostName:(nullable NSString *)hostName
                                         hostAddress:(nullable NSString *)hostAddress {
    NSMutableOrderedSet<NSString *> *ips = [NSMutableOrderedSet orderedSet];
    SLMeshHostBinding *binding = [_router bindingForHostUUID:uuid providerId:SLEasyTierProviderId];
    if (binding.peerIP.length > 0) {
        [ips addObject:binding.peerIP];
    }
    SLEasyTierPeer *peer = [self matchingOnlinePeerForHostUUID:uuid hostName:hostName hostAddress:hostAddress];
    if (peer.ip.length > 0) {
        [ips addObject:peer.ip];
    }
    NSString *stripped = SLStripPortFromAddress(hostAddress);
    if (stripped.length > 0 && [self isOverlayAddress:stripped]) {
        [ips addObject:stripped];
    }
    return ips.array;
}

@end
