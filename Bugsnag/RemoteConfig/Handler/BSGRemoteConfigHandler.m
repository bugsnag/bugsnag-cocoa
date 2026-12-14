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

// YES only when the device definitely has no network connection (e.g. airplane mode), checked before a request is
// sent. An unknown state counts as online, as for event delivery. A network that is up but cannot reach the internet
// (a captive portal, say) counts as online, so its failures still back off.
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
/// The expired config still cached, kept only so its ETag can be sent (If-None-Match) and a 304 can confirm it.
/// Its rules never apply until a 304 renews it.
@property (nonatomic, strong) BSGRemoteConfiguration *expiredConfig;
/// The ETag sent with the request in flight, or nil when none was sent.
@property (nonatomic, copy) NSString *requestedETag;
/// Whether the attempt in progress has already used its one retry after a 304 with nothing cached.
@property (nonatomic) BOOL didRetryAfterNotModified;
@property (nonatomic, strong) BSGRemoteConfigFetchState *fetchState;
@property (nonatomic) NSUInteger configurationGeneration;
@property (nonatomic) BOOL didReadLocalConfig;
@property (nonatomic) BOOL didLoadFetchState;
@property (nonatomic) BOOL isLoadingRemoteConfig;
@property (nonatomic) BOOL didClearLocalStore;
/// Whether the device is offline. Replaceable in tests.
@property (nonatomic, copy) BOOL (^isDeviceOffline)(void);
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
        self.didRetryAfterNotModified = NO;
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
    NSString *etag = nil;
    @synchronized (self) {
        if (self.isDeviceOffline()) {
            // The network went away during the first-fetch delay or before the retry after a 304. Not a failure.
            bsg_log_debug(@"Skipping remote config fetch because there is no network connection");
            if (self.fetchState.attemptInProgress) {
                // Set by the request before the retry: clear it, or the next launch would count it as a failure.
                self.fetchState.attemptInProgress = NO;
                if (![self persistFetchState]) {
                    [self.store clearFetchState];
                }
            }
            self.isLoadingRemoteConfig = NO;
            return;
        }
        // Persisted before the request so an attempt interrupted by process death is counted as a failure on next launch.
        self.fetchState.attemptInProgress = YES;
        [self persistFetchState];
        // Sent so the service can answer 304 if the expired cached config is still current.
        self.requestedETag = self.expiredConfig.configurationTag.length > 0 ? self.expiredConfig.configurationTag : nil;
        etag = self.requestedETag;
    }
    // One request per attempt; the only second request is the single delayed retry after a 304 with nothing cached.
    [self.service loadRemoteConfigWithETag:etag completion:^(BSGRemoteConfigServiceResponse *response) {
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
            case BSGRemoteConfigServiceResponseTypeSuccess:
                if (response.configuration == nil) {
                    bsg_log_debug(@"Received invalid remote config");
                    break;
                }
                [self applyFetchedConfiguration:response.configuration];
                didSucceed = YES;
                break;
            case BSGRemoteConfigServiceResponseTypeNotModified: {
                // The service checked the 304 carries the ETag that was sent; check it is still the cached config's.
                BSGRemoteConfiguration *expired = self.expiredConfig;
                if (!expired || !response.expiryDate || !self.requestedETag ||
                    ![response.configurationTag isEqualToString:self.requestedETag] ||
                    ![expired.configurationTag isEqualToString:self.requestedETag]) {
                    bsg_log_debug(@"Received a 304 that does not match the cached remote config");
                    break;
                }
                // The service confirmed the cached config is unchanged: its rules apply again until the new expiry.
                BSGRemoteConfiguration *renewed = [BSGRemoteConfiguration configFromJson:[expired toJson]];
                renewed.expiryDate = response.expiryDate;
                if (renewed) {
                    [self applyFetchedConfiguration:renewed];
                    didSucceed = YES;
                }
                break;
            }
            case BSGRemoteConfigServiceResponseTypeError:
                break;
        }
        self.requestedETag = nil;
        if (didSucceed) {
            [self recordFetchSuccess];
        } else if (response.networkUnavailable) {
            [self recordNoConnection];
        } else if (response.notModifiedWithoutCachedConfig && !self.didRetryAfterNotModified) {
            // A 304 with nothing cached confirms nothing. Ask once more for the full config after a random delay;
            // if that also fails, the cooldown starts. The attempt stays in progress until then.
            [self retryAfterNotModifiedWithoutCachedConfig];
            return;
        } else {
            // Every other failure starts the cooldown, including a request that was sent and then failed because
            // the device lost its network (or timed out) before the answer arrived.
            [self recordFetchFailure];
        }
        self.isLoadingRemoteConfig = NO;
    }
}

// Must be called with the lock held.
- (void)applyFetchedConfiguration:(BSGRemoteConfiguration *)configuration {
    configuration.fetchedAt = [NSDate date];
    self.expiredConfig = nil;
    BSGRemoteConfiguration *storedConfiguration = [self.store saveConfiguration:configuration];
    if (storedConfiguration) {
        self.remoteConfig = storedConfiguration;
    } else {
        // The config applies for this run. A file can only hold an older config, which has expired (a fetch is only
        // made when no valid config is cached) or was fetched while the clock was ahead. Remove it anyway, so a later
        // clock change cannot make it apply again. Removing a file usually works even when the disk is too full to
        // write one, but not when the directory is read-only; the old config then stays on disk, but its rules still
        // never apply.
        bsg_log_warn(@"Unable to persist remote config; it will be used until the app exits");
        self.remoteConfig = configuration;
        [self.store clear];
    }
}

// Must be called with the lock held. The one retry of an attempt, sent after a random 0 to
// remoteConfigFirstFetchJitter seconds (10 by default), and always asynchronously.
- (void)retryAfterNotModifiedWithoutCachedConfig {
    self.didRetryAfterNotModified = YES;
    double randomFraction = (double)arc4random() / (double)UINT32_MAX;
    NSTimeInterval delay = MAX(0, self.configuration.remoteConfigFirstFetchJitter) * randomFraction;
    bsg_log_debug(@"Remote config response is 304 but no config is cached; asking again in %.1f s", delay);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf sendRemoteConfigRequest];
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
        if (self.remoteConfig) {
            if (BSGRemoteConfigWasFetchedWhileClockWasAhead(self.remoteConfig)) {
                bsg_log_debug(@"Remote config was fetched while the device clock was ahead; fetching it again");
            }
            if (self.remoteConfig.configurationTag.length > 0) {
                // Its rules stop now. It is kept only so the next request can send its ETag and a 304 can renew it.
                [self keepExpiredConfig:self.remoteConfig];
            } else {
                [self.store clear];
            }
        }
        self.remoteConfig = nil;
    }
}

// Keeps an expired config for its ETag. The file is rewritten with an expiry long past, so setting the device clock
// back can never make it look valid on a later launch: only a 304 brings its rules back.
- (void)keepExpiredConfig:(BSGRemoteConfiguration *)config {
    NSDate *longPast = [NSDate dateWithTimeIntervalSince1970:0];
    if ([config.expiryDate compare:longPast] == NSOrderedDescending) {
        BSGRemoteConfiguration *expired = [BSGRemoteConfiguration configFromJson:[config toJson]];
        expired.expiryDate = longPast;
        if (expired && [self.store saveConfiguration:expired]) {
            config = expired;
        } else {
            // It can still be renewed during this run, but its file must not outlive it.
            [self.store clear];
        }
    }
    self.expiredConfig = config;
}

- (void)clearLocalStore {
    [self.store clear];
    self.remoteConfig = nil;
    self.expiredConfig = nil;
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

// The system refused to send the request because the device had no usable connection ("no internet", or roaming
// or mobile data turned off for the app). The request never left the device, so it is not a failure and there is
// no wait: the next error fetches again. A request that was sent and then lost its connection is a failure.
- (void)recordNoConnection {
    bsg_log_debug(@"Remote config request was not sent because there is no internet connection; not starting backoff");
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
