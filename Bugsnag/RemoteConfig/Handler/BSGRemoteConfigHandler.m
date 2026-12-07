//
//  BSGRemoteConfigHandler.m
//  Bugsnag
//
//  Created by Robert Bartoszewski on 12/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <stdlib.h>
#import "BSGRemoteConfigHandler.h"
#import "BugsnagLogger.h"
#import "BugsnagConfiguration+Private.h"
#import "BSGDefines.h"

#if BSG_HAVE_REACHABILITY
#import <SystemConfiguration/SystemConfiguration.h>
#import <netinet/in.h>
#endif

// YES only when the device definitely has no network connection (e.g. airplane mode). An unknown state
// counts as online, as for event delivery. A network that is up but cannot reach the internet (a captive
// portal, say) counts as online, so its failures still back off.
static BOOL BSGRemoteConfigDeviceIsOffline(void) {
#if BSG_HAVE_REACHABILITY
    struct sockaddr_in zeroAddress = {0};
    zeroAddress.sin_len = sizeof(zeroAddress);
    zeroAddress.sin_family = AF_INET;
    SCNetworkReachabilityRef reachability = SCNetworkReachabilityCreateWithAddress(NULL, (const struct sockaddr *)&zeroAddress);
    if (!reachability) {
        return NO;
    }
    SCNetworkReachabilityFlags flags = 0;
    // Boolean (unsigned char), not BOOL: on x86_64 BOOL is a signed char, so assigning one to the other is a
    // sign conversion error.
    Boolean gotFlags = SCNetworkReachabilityGetFlags(reachability, &flags);
    CFRelease(reachability);
    return gotFlags != 0 && (flags & kSCNetworkReachabilityFlagsReachable) == 0;
#else
    return NO;
#endif
}

@interface BSGRemoteConfigHandler ()

@property (nonatomic, strong) BSGRemoteConfigService *service;
@property (nonatomic, strong) BSGRemoteConfigStore *store;
@property (nonatomic, strong) BugsnagConfiguration *configuration;
@property (nonatomic, strong) BSGRemoteConfiguration *remoteConfig;
@property (nonatomic, strong) BSGRemoteConfigFetchState *fetchState;
@property (nonatomic) NSUInteger configurationGeneration;
@property (nonatomic) BOOL didReadLocalConfig;
@property (nonatomic) BOOL didLoadFetchState;
@property (nonatomic) BOOL isLoadingRemoteConfig;
@property (nonatomic) BOOL didClearLocalStore;
/// Whether the device is offline. Replaceable in tests.
@property (nonatomic, copy) BOOL (^isDeviceOffline)(void);
/// How long to wait before re-checking the network after a request failed with no response. The system
/// can report a lost network a few milliseconds after the request that it broke has already failed.
@property (nonatomic) NSTimeInterval networkLossGracePeriod;
/// Where fetch results are handled. Nil handles them on the queue that delivered them (tests).
@property (nonatomic, strong) dispatch_queue_t completionQueue;

@end

@implementation BSGRemoteConfigHandler

// Keys written by the previous fixed 24h cooldown implementation.
static NSString * const BSGLegacyRemoteConfigCooldownPreference = @"com.bugsnag.remote-config.cooldown-until";
static NSString * const BSGLegacyRemoteConfigExpiryRefreshAttemptPreference = @"com.bugsnag.remote-config.expiry-refresh-attempt";

static NSTimeInterval const BSGRemoteConfigBackoffBase = 15 * 60;
static double const BSGRemoteConfigBackoffMultiplier = 4.0;
static NSTimeInterval const BSGRemoteConfigBackoffCap = 24 * 60 * 60;
// The backoff delay reaches its cap at failure index 4 (15 min * 4^4 = 64 h > 24 h), so higher counts
// change nothing; the count stops growing here instead of increasing on every failure.
static NSUInteger const BSGRemoteConfigMaxFetchFailureCount = 5;
static NSTimeInterval const BSGRemoteConfigNetworkLossGracePeriod = 0.5;
/// How far the device clock may be corrected (e.g. by NTP) before a cached config's age is no longer trusted.
static NSTimeInterval const BSGRemoteConfigClockSkewTolerance = 5 * 60;

/// A config cannot have been fetched in the future: one that was means the device clock was ahead when it was
/// fetched and has since been set back (by the user, or by a network time update), so its real age is unknown and
/// its expiry date alone would keep its discard rules for as long as the clock was ahead. This SDK always records
/// the fetch time; a file without one is judged by its expiry alone (configs cached by older SDKs are stored under
/// another name and never read).
static BOOL BSGRemoteConfigWasFetchedWhileClockWasAhead(BSGRemoteConfiguration *config) {
    return config.fetchedAt && [config.fetchedAt timeIntervalSinceNow] > BSGRemoteConfigClockSkewTolerance;
}

/// Whether a config's rules apply: it has not expired, and its age is known. One that fails is treated as expired,
/// so the next error fetches a new config.
static BOOL BSGRemoteConfigIsUsable(BSGRemoteConfiguration *config) {
    NSDate *expiryDate = config.expiryDate;
    return expiryDate && [expiryDate timeIntervalSinceNow] > 0 && !BSGRemoteConfigWasFetchedWhileClockWasAhead(config);
}

+ (instancetype)handlerWithService:(BSGRemoteConfigService *)service
                             store:(BSGRemoteConfigStore *)store
                     configuration:(BugsnagConfiguration *)configuration {
    return [[self alloc] initWithService:service store:store configuration:configuration];
}

- (instancetype)initWithService:(BSGRemoteConfigService *)service
                          store:(BSGRemoteConfigStore *)store
                  configuration:(BugsnagConfiguration *)configuration {
    self = [super init];
    if (self) {
        _service = service;
        _store = store;
        _configuration = configuration;
        _isDeviceOffline = ^{ return BSGRemoteConfigDeviceIsOffline(); };
        _networkLossGracePeriod = BSGRemoteConfigNetworkLossGracePeriod;
        _completionQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    }
    return self;
}

- (void)initialize {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        @synchronized (strongSelf) {
            [strongSelf removeLegacyCooldownPreferences];
            if ([strongSelf isRemoteConfigEnabled]) {
                [strongSelf loadLocalConfigIfNeeded];
                [strongSelf loadFetchStateIfNeeded];
                [strongSelf clearConfigIfNotValid];
            } else {
                if (!strongSelf.didClearLocalStore) {
                    [strongSelf clearLocalStore];
                    [strongSelf.store clearFetchState];
                }
            }
        }
    });
}

- (BSGRemoteConfiguration *)currentConfiguration {
    @synchronized (self) {
        if (![self isRemoteConfigEnabled]) {
            return nil;
        }
        [self loadLocalConfigIfNeeded];
        [self loadFetchStateIfNeeded];
        [self clearConfigIfNotValid];
        [self updateRemoteConfigIfNeeded];
        return self.remoteConfig;
    }
}

- (void)setRemoteConfig:(BSGRemoteConfiguration *)remoteConfig {
    _remoteConfig = remoteConfig;
    // A counter rather than a timestamp: rules built from an older config must be rebuilt whatever the device
    // clock does (a timestamp comparison keeps old rules after the clock is set back).
    self.configurationGeneration++;
}

// Also read by the event upload thread while a fetch result may be changing the config on another thread.
- (BOOL)hasValidConfig {
    @synchronized (self) {
        return BSGRemoteConfigIsUsable(self.remoteConfig);
    }
}

- (NSUInteger)configurationGeneration {
    @synchronized (self) {
        return _configurationGeneration;
    }
}

#pragma mark - Backoff

+ (NSTimeInterval)backoffDelayForFailureIndex:(NSUInteger)failureIndex {
    NSTimeInterval delay = BSGRemoteConfigBackoffBase * pow(BSGRemoteConfigBackoffMultiplier, (double)failureIndex);
    return MIN(BSGRemoteConfigBackoffCap, delay);
}

+ (NSTimeInterval)backoffWaitForFailureIndex:(NSUInteger)failureIndex randomFraction:(double)randomFraction {
    NSTimeInterval halfDelay = [self backoffDelayForFailureIndex:failureIndex] / 2;
    double fraction = MIN(1.0, MAX(0.0, randomFraction));
    return halfDelay + halfDelay * fraction;
}

#pragma mark - Helpers

- (BOOL)isRemoteConfigEnabled {
    return self.configuration.configurationURL != nil;
}

- (void)updateRemoteConfig {
    NSTimeInterval firstFetchDelay = 0;
    @synchronized (self) {
        // Callers normally load it first; this keeps the cooldown and attempt tracking working for any other caller.
        [self loadFetchStateIfNeeded];
        if (self.isLoadingRemoteConfig || [self isCooldownActive]) {
            return;
        }
        if (self.isDeviceOffline()) {
            // Not a failure: the next error once the device is back online fetches straight away.
            bsg_log_debug(@"Skipping remote config fetch because there is no network connection");
            return;
        }
        self.isLoadingRemoteConfig = YES;
        if ([self shouldDelayFetch]) {
            double randomFraction = (double)arc4random() / (double)UINT32_MAX;
            firstFetchDelay = MAX(0, self.configuration.remoteConfigFirstFetchJitter) * randomFraction;
        }
    }
    if (firstFetchDelay <= 0) {
        [self sendRemoteConfigRequest];
        return;
    }
    // Spread a fleet's fetches so devices whose errors arrive together (or whose configs expire together) do not
    // all fetch at once. Errors are still delivered meanwhile; they just do not have discard rules yet.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(firstFetchDelay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf sendRemoteConfigRequest];
    });
}

- (void)sendRemoteConfigRequest {
    @synchronized (self) {
        if (self.isDeviceOffline()) {
            // The network went away during the first-fetch delay.
            bsg_log_debug(@"Skipping remote config fetch because there is no network connection");
            self.isLoadingRemoteConfig = NO;
            return;
        }
        // Persisted before the request so an attempt interrupted by process death is counted as a failure on next launch.
        self.fetchState.attemptInProgress = YES;
        [self persistFetchState];
    }
    // One request per attempt: whatever the outcome, no second request is sent straight away.
    [self.service loadRemoteConfigWithCompletion:^(BSGRemoteConfigServiceResponse *response) {
        // The completion runs on the URL session's delegate queue, which the host app's own requests on the
        // shared session also use. Handling the result takes the lock and writes files, so do it elsewhere.
        dispatch_queue_t queue = self.completionQueue;
        if (!queue) {
            [self handleResponse:response];
            return;
        }
        dispatch_async(queue, ^{
            [self handleResponse:response];
        });
    }];
}

// A fetch made with no valid config and no recent failure: the first one for this app version and build, or one
// after the cached config expired. The errors that trigger these fetches can come at the same moment across a
// fleet (devices whose configs expire together, or a backend outage), so they get a random delay. A fetch after a
// failure's cooldown is already spread by the backoff, so it is not delayed.
- (BOOL)shouldDelayFetch {
    return self.remoteConfig == nil && self.fetchState.fetchFailureCount == 0;
}

- (void)handleResponse:(BSGRemoteConfigServiceResponse *)response {
    @synchronized (self) {
        BOOL didSucceed = NO;
        switch (response.type) {
            case BSGRemoteConfigServiceResponseTypeSuccess: {
                if (response.configuration == nil) {
                    bsg_log_debug(@"Received invalid remote config");
                    break;
                }
                response.configuration.fetchedAt = [NSDate date];
                BSGRemoteConfiguration *storedConfiguration = [self.store saveConfiguration:response.configuration];
                if (storedConfiguration) {
                    self.remoteConfig = storedConfiguration;
                } else {
                    // The new config applies for this run. A file can only hold an older config, which has expired (a
                    // fetch is only made when no valid config is cached) or was fetched while the clock was ahead.
                    // Remove it anyway, so a later clock change cannot make it apply again. Removing a file usually
                    // works even when the disk is too full to write one, but not when the directory is read-only; the
                    // old config then stays on disk, but its rules still never apply.
                    bsg_log_warn(@"Unable to persist remote config; it will be used until the app exits");
                    self.remoteConfig = response.configuration;
                    [self.store clear];
                }
                didSucceed = YES;
                break;
            }
            case BSGRemoteConfigServiceResponseTypeError:
                break;
        }
        if (didSucceed) {
            [self recordFetchSuccess];
        } else if (response.networkUnavailable || response.failedWithoutResponse) {
            [self recordFailureWithoutResponse:response];
            return;
        } else {
            [self recordFetchFailure];
        }
        self.isLoadingRemoteConfig = NO;
    }
}

// The request failed before the config service answered. If that was because the device lost its network,
// it is not a config service failure, so no backoff is started. Must be called with the lock held; it
// clears isLoadingRemoteConfig once the outcome is recorded.
- (void)recordFailureWithoutResponse:(BSGRemoteConfigServiceResponse *)response {
    // The system said the device has no usable connection (including when it looks online but roaming or mobile
    // data is turned off for the app), or the device is offline now: the request never reached the service.
    if (response.networkUnavailable || self.isDeviceOffline()) {
        [self recordNetworkLost];
        self.isLoadingRemoteConfig = NO;
        return;
    }
    // The device still looks online, but the system may not have reported the lost network yet.
    // Check once more after a short wait; the request stays in progress until then.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.networkLossGracePeriod * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        @synchronized (strongSelf) {
            if (strongSelf.isDeviceOffline()) {
                [strongSelf recordNetworkLost];
            } else {
                [strongSelf recordFetchFailure];
            }
            strongSelf.isLoadingRemoteConfig = NO;
        }
    });
}

- (void)loadLocalConfigIfNeeded {
    if (self.remoteConfig || self.didReadLocalConfig) {
        return;
    }
    self.remoteConfig = [self.store loadConfiguration];
    if (self.remoteConfig == nil) {
        [self clearLocalStore];
    }

    self.didReadLocalConfig = YES;
}

- (void)loadFetchStateIfNeeded {
    if (self.didLoadFetchState) {
        return;
    }
    self.didLoadFetchState = YES;

    NSString *appVersion = self.configuration.appVersion;
    NSString *bundleVersion = self.configuration.bundleVersion;
    NSString *sourceIdentifier = [self.store configurationSourceIdentifier];
    BSGRemoteConfigFetchState *state = [self.store loadFetchState];
    if (state && (![state.appVersion ?: @"" isEqualToString:appVersion ?: @""] ||
                  ![state.bundleVersion ?: @"" isEqualToString:bundleVersion ?: @""] ||
                  ![state.sourceIdentifier ?: @"" isEqualToString:sourceIdentifier])) {
        // Retry state is scoped like the cached config: to the app version and build, so a new binary is not
        // locked out by a previous one's cooldown, and to the API key, configuration URL and release stage, so a
        // cooldown earned by another project, config service (or a mistyped URL) or stage does not delay this
        // one's fetch.
        [self.store clearFetchState];
        state = nil;
    }
    if (state == nil) {
        state = [BSGRemoteConfigFetchState new];
        state.appVersion = appVersion;
        state.bundleVersion = bundleVersion;
        state.sourceIdentifier = sourceIdentifier;
    }
    self.fetchState = state;

    if (state.attemptInProgress) {
        // The previous process ended before the attempt's outcome was recorded (e.g. a crash during the fetch).
        if (![self recordFetchFailure]) {
            // The file still says an attempt is in progress, so every launch would count this same attempt
            // again and start in a cooldown. Remove it; the backoff recorded above still applies to this run.
            [self.store clearFetchState];
        }
    } else {
        [self capCooldown];
    }
}

// A cooldown never lasts longer than the backoff cap. One further away was set while the device clock was ahead
// and the clock has since been corrected. Applied both to the state loaded at launch and to the in-memory state
// on every check, so a long-running process is not locked out for as long as the clock was wrong.
- (void)capCooldown {
    NSDate *nextAllowedFetchAt = self.fetchState.nextAllowedFetchAt;
    if (nextAllowedFetchAt && [nextAllowedFetchAt timeIntervalSinceNow] > BSGRemoteConfigBackoffCap) {
        self.fetchState.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:BSGRemoteConfigBackoffCap];
        [self persistFetchState];
    }
}

- (void)clearConfigIfNotValid {
    if (![self hasValidConfig]) {
        if (self.remoteConfig && BSGRemoteConfigWasFetchedWhileClockWasAhead(self.remoteConfig)) {
            bsg_log_debug(@"Remote config was fetched while the device clock was ahead; fetching it again");
        }
        self.remoteConfig = nil;
    }
}

- (void)clearLocalStore {
    [self.store clear];
    self.remoteConfig = nil;
    self.didClearLocalStore = YES;
}

- (void)updateRemoteConfigIfNeeded {
    // Only when no valid config is cached: a config is not refreshed before it expires.
    if (!self.isLoadingRemoteConfig && self.remoteConfig == nil) {
        [self updateRemoteConfig];
    }
}

- (BOOL)isCooldownActive {
    [self capCooldown];
    NSDate *nextAllowedFetchAt = self.fetchState.nextAllowedFetchAt;
    return nextAllowedFetchAt && [nextAllowedFetchAt timeIntervalSinceNow] > 0;
}

- (void)recordFetchSuccess {
    self.fetchState.fetchFailureCount = 0;
    self.fetchState.nextAllowedFetchAt = nil;
    self.fetchState.attemptInProgress = NO;
    if (![self persistFetchState]) {
        // Otherwise the file may still say an attempt is in progress, and the next launch would count
        // this successful fetch as a failure.
        [self.store clearFetchState];
    }
}

- (BOOL)recordFetchFailure {
    NSUInteger failureIndex = self.fetchState.fetchFailureCount;
    double randomFraction = (double)arc4random() / (double)UINT32_MAX;
    NSTimeInterval wait = [[self class] backoffWaitForFailureIndex:failureIndex randomFraction:randomFraction];

    self.fetchState.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:wait];
    self.fetchState.fetchFailureCount = MIN(failureIndex + 1, BSGRemoteConfigMaxFetchFailureCount);
    self.fetchState.attemptInProgress = NO;
    return [self persistFetchState];
}

// The request failed because of the device's own connection: it had none ("no internet", roaming or mobile data
// turned off for the app), or lost it during the request (including a request that timed out because of it). Not
// a failure, and no wait: the service never saw the request, and the next error fetches again (while the device is
// offline no request is sent). A timeout while the device is still online is a failure (see
// -recordFailureWithoutResponse:).
- (void)recordNetworkLost {
    bsg_log_debug(@"Remote config request failed after the network connection was lost; not starting backoff");
    self.fetchState.attemptInProgress = NO;
    if (![self persistFetchState]) {
        // Do not leave an in-progress attempt for the next launch to count as a failure.
        [self.store clearFetchState];
    }
}

// The in-memory fetch state always governs this process; the file only carries it to the next launch.
- (BOOL)persistFetchState {
    if ([self.store saveFetchState:self.fetchState]) {
        return YES;
    }
    bsg_log_warn(@"Unable to save remote config retry state; the retry backoff applies until the app exits but will not carry over to the next launch");
    return NO;
}

- (void)removeLegacyCooldownPreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in @[BSGLegacyRemoteConfigCooldownPreference,
                            BSGLegacyRemoteConfigExpiryRefreshAttemptPreference]) {
        if ([defaults objectForKey:key]) {
            [defaults removeObjectForKey:key];
        }
    }
}

@end
