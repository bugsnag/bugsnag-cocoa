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
static NSTimeInterval const BSGRemoteConfigNetworkUnavailableRetryInterval = 5 * 60;
// The backoff delay reaches its cap at failure index 4 (15 min * 4^4 = 64 h > 24 h), so higher counts
// change nothing; the count stops growing here instead of increasing on every failure.
static NSUInteger const BSGRemoteConfigMaxFetchFailureCount = 5;
// A config is refreshed on an error during the last part of its lifetime, so new rules arrive before the
// current ones expire: the last hour, or the last 10% of a lifetime shorter than 10 hours.
static NSTimeInterval const BSGRemoteConfigRefreshWindow = 60 * 60;
static double const BSGRemoteConfigRefreshWindowFraction = 0.1;
static NSTimeInterval const BSGRemoteConfigNetworkLossGracePeriod = 0.5;
/// How far the device clock may be corrected (e.g. by NTP) before a cached config's age is no longer trusted.
static NSTimeInterval const BSGRemoteConfigClockSkewTolerance = 5 * 60;

/// A config cannot have been fetched in the future, and its expiry is never more than the maximum lifetime after
/// it was fetched. Either means the device clock was ahead when it was fetched and has since been set back (by the
/// user, or by a network time update), so the config's real age is unknown. The expiry date alone would keep it,
/// and its discard rules, for as long as the clock was ahead, past the maximum lifetime. The expiry check is
/// defensive: it covers a cached file without a fetch time (configs cached by older SDKs are stored under another
/// name and never read).
static BOOL BSGRemoteConfigWasFetchedWhileClockWasAhead(BSGRemoteConfiguration *config) {
    if (config.fetchedAt && [config.fetchedAt timeIntervalSinceNow] > BSGRemoteConfigClockSkewTolerance) {
        return YES;
    }
    return config.expiryDate &&
        [config.expiryDate timeIntervalSinceNow] > BSGRemoteConfigMaximumLifetime + BSGRemoteConfigClockSkewTolerance;
}

/// Whether a config's rules apply: it has not expired, and its age is known. One that fails is treated as expired:
/// it is revalidated with its tag, so a 304 restores it cheaply with an expiry from the current clock.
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
    // Spread a fleet's first fetches so devices whose first errors arrive together do not all fetch at once.
    // Errors are still delivered meanwhile; they just do not have discard rules yet.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(firstFetchDelay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf sendRemoteConfigRequest];
    });
}

- (void)sendRemoteConfigRequest {
    NSString *currentTag = nil;
    BSGRemoteConfiguration *requestConfiguration = nil;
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

        // The config whose tag the request sends; if the in-memory one was cleared after expiry, the persisted
        // one. A 304 confirms this config, so it goes with the request: the in-memory config can be cleared
        // while the request is in flight (it expires and the next event clears it).
        requestConfiguration = self.remoteConfig ?: [self.store loadConfiguration];
        currentTag = requestConfiguration.configurationTag;
    }
    [self loadRemoteConfigWithCurrentTag:currentTag
                    requestConfiguration:requestConfiguration
                allowsUnconditionalRetry:YES];
}

// A fetch made with no valid config: the first one for this app version and build, or one after the cached
// config expired. Expiry times are spread, but the errors that trigger these fetches can come at the same moment
// across a fleet (a backend outage, say), so they get a random delay. Retries are already spread by the backoff
// and refreshes before expiry by the expiry jitter, so neither is delayed.
- (BOOL)shouldDelayFetch {
    return self.remoteConfig == nil && self.fetchState.fetchFailureCount == 0;
}

- (void)loadRemoteConfigWithCurrentTag:(NSString *)currentTag
                  requestConfiguration:(BSGRemoteConfiguration *)requestConfiguration
              allowsUnconditionalRetry:(BOOL)allowsUnconditionalRetry {
    [self.service loadRemoteConfigWithCurrentTag:currentTag
                                      completion:^(BSGRemoteConfigServiceResponse *response) {
        // The completion runs on the URL session's delegate queue, which the host app's own requests on the
        // shared session also use. Handling the result takes the lock and writes files, so do it elsewhere.
        dispatch_queue_t queue = self.completionQueue;
        if (!queue) {
            [self handleResponse:response currentTag:currentTag requestConfiguration:requestConfiguration
                allowsUnconditionalRetry:allowsUnconditionalRetry];
            return;
        }
        dispatch_async(queue, ^{
            [self handleResponse:response currentTag:currentTag requestConfiguration:requestConfiguration
                allowsUnconditionalRetry:allowsUnconditionalRetry];
        });
    }];
}

- (void)handleResponse:(BSGRemoteConfigServiceResponse *)response
            currentTag:(NSString *)currentTag
  requestConfiguration:(BSGRemoteConfiguration *)requestConfiguration
allowsUnconditionalRetry:(BOOL)allowsUnconditionalRetry {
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
                    self.remoteConfig = response.configuration;
                    if ([self.store hasConfigurationWithTag:response.configuration.configurationTag]) {
                        // The file already holds this version, so its rules are the current ones: keep it. The next
                        // launch uses it until its own (older) expiry, then revalidates it with a 304 rather than
                        // downloading it again.
                        bsg_log_warn(@"Unable to persist remote config; it will be used until the app exits");
                    } else {
                        // The file holds an older version. Remove it, so the next launch fetches the current config
                        // instead of applying rules the server has replaced. Removing a file usually works even when
                        // the disk is too full to write one, but not when the directory is read-only; if removing
                        // fails too, the older config is used next launch until it expires.
                        bsg_log_warn(@"Unable to persist remote config; removing the outdated cached copy");
                        [self.store clear];
                    }
                }
                didSucceed = YES;
                break;
            }
            case BSGRemoteConfigServiceResponseTypeError:
                break;
            case BSGRemoteConfigServiceResponseTypeNotModified: {
                if (currentTag == nil) {
                    // A 304 is only valid for a request that sent a tag. One to a request that sent none (the
                    // first fetch, or the retry after a mismatched 304) confirms nothing, whatever ETag it names:
                    // after a mismatch the server has just said the cached version is out of date. It must not
                    // extend the cached config, so count it as a failure. The retry accepts only a 200.
                    bsg_log_debug(@"Remote config 304 for a request that sent no tag; ignoring it");
                    break;
                }
                // The service fills in the request's tag when the 304 has no ETag, so this is never nil.
                NSString *configurationTag = response.configurationTag ?: currentTag;
                NSDate *expiryDate = response.expiryDate;
                if (!expiryDate) {
                    // The 304 gave no lifetime (no positive max-age), so keep the confirmed config's own: a config
                    // the server said lasts an hour must not become a 26-hour one just because its 304 left out
                    // Cache-Control. It was shortened when first fetched, so it is not shortened again. Without a
                    // fetch time (a defensive case) its lifetime is unknown and the default applies.
                    NSTimeInterval previousLifetime = requestConfiguration.fetchedAt
                        ? [requestConfiguration.expiryDate timeIntervalSinceDate:requestConfiguration.fetchedAt] : 0;
                    expiryDate = previousLifetime > 0
                        ? [self.service expiryDateForLifetime:previousLifetime shortened:NO]
                        : [self.service expiryDateForLifetime:0 shortened:YES];
                }
                BSGRemoteConfiguration *revalidatedConfiguration = nil;
                BSGRemoteConfigExpiryUpdateResult result = [self.store updateExpiryDate:expiryDate
                                                                      configurationTag:configurationTag
                                                                   cachedConfiguration:requestConfiguration
                                                                         configuration:&revalidatedConfiguration];
                switch (result) {
                    case BSGRemoteConfigExpiryUpdateResultUpdated:
                        self.remoteConfig = revalidatedConfiguration;
                        didSucceed = YES;
                        break;
                    case BSGRemoteConfigExpiryUpdateResultWriteFailed:
                        // The server confirmed the cached config; only saving its new expiry failed.
                        // Keep it for this process rather than discarding it and fetching it again.
                        bsg_log_warn(@"Unable to persist revalidated remote config; it will be used until the app exits");
                        self.remoteConfig = revalidatedConfiguration;
                        didSucceed = YES;
                        break;
                    case BSGRemoteConfigExpiryUpdateResultMissing:
                        // The 304 confirms a config that is no longer cached, so there is nothing to keep:
                        // drop any leftovers and immediately request a full response once.
                        bsg_log_debug(@"Unable to revalidate cached remote config: it is missing");
                        self.remoteConfig = nil;
                        [self.store clear];
                        if (currentTag && allowsUnconditionalRetry) {
                            // The retry sends no tag, so only a 200 is accepted; a 304 to it counts as a failure.
                            [self loadRemoteConfigWithCurrentTag:nil
                                            requestConfiguration:nil
                                        allowsUnconditionalRetry:NO];
                            return;
                        }
                        break;
                    case BSGRemoteConfigExpiryUpdateResultTagMismatch: {
                        // The 304 confirms a different version than the cached one and carries no rules, so
                        // request a full response once. An unexpired cached config is kept until that response
                        // arrives: a successful one replaces it, and if the retry fails its rules keep applying
                        // until they expire, as after any other failed refresh. Its expiry is not extended.
                        bsg_log_debug(@"Unable to revalidate cached remote config: its ETag does not match");
                        // Judge the config whose tag the request sent, as the expiry update above did: it is the
                        // in-memory one (whose rules apply) or, if memory was empty, the copy on disk. After a
                        // failed write the copy on disk can be older (an expired expiry, or an older version), so
                        // it decides only when neither is available. The fallbacks are defensive: a request that
                        // reaches this point sent a tag, so it always has a config.
                        BSGRemoteConfiguration *cachedConfiguration = requestConfiguration ?: self.remoteConfig ?: [self.store loadConfiguration];
                        if (!BSGRemoteConfigIsUsable(cachedConfiguration)) {
                            // An expired config's rules no longer apply (nor do those of one whose age is unknown
                            // because it was fetched while the clock was ahead), so there is nothing to keep. Drop it so
                            // later attempts send no out-of-date tag and cost one request rather than two.
                            self.remoteConfig = nil;
                            [self.store clear];
                        }
                        if (currentTag && allowsUnconditionalRetry) {
                            // The retry sends no tag, so only a 200 is accepted; a 304 to it counts as a failure
                            // and the kept config's expiry is not extended.
                            [self loadRemoteConfigWithCurrentTag:nil
                                            requestConfiguration:nil
                                        allowsUnconditionalRetry:NO];
                            return;
                        }
                        break;
                    }
                }
                break;
            }
        }
        if (didSucceed) {
            [self recordFetchSuccess];
        } else if (response.networkUnavailable || response.failedWithoutResponse) {
            [self recordFailureWithoutResponse:response];
            return;
        } else {
            [self recordFetchFailureWithRetryAfter:response.retryAfter];
        }
        self.isLoadingRemoteConfig = NO;
    }
}

// The request failed before the config service answered. If that was because the device lost its network,
// it is not a config service failure, so no backoff is started. Must be called with the lock held; it
// clears isLoadingRemoteConfig once the outcome is recorded.
- (void)recordFailureWithoutResponse:(BSGRemoteConfigServiceResponse *)response {
    if (self.isDeviceOffline()) {
        [self recordNetworkLostForResponse:response];
        self.isLoadingRemoteConfig = NO;
        return;
    }
    if (response.networkUnavailable) {
        // The system said there was no connection, but the device now looks online.
        [self recordNetworkUnavailable];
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
                [strongSelf recordNetworkLostForResponse:response];
            } else {
                [strongSelf recordFetchFailureWithRetryAfter:response.retryAfter];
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
        if (![self recordFetchFailureWithRetryAfter:0]) {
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
            bsg_log_debug(@"Remote config was fetched while the device clock was ahead; revalidating it");
        }
        self.remoteConfig = nil;
    }
}

- (void)clearLocalStore {
    [self.store clear];
    self.remoteConfig = nil;
    self.didClearLocalStore = YES;
}

- (void)refreshConfigurationIfDue {
    @synchronized (self) {
        // Called for every event, so the cheap date check comes first; checking that remote config is
        // enabled parses the configuration URL.
        if (!self.isLoadingRemoteConfig && [self isRefreshDue] && [self isRemoteConfigEnabled]) {
            [self updateRemoteConfig];
        }
    }
}

- (void)updateRemoteConfigIfNeeded {
    if (!self.isLoadingRemoteConfig &&
        (self.remoteConfig == nil || [self isRefreshDue])) {
        [self updateRemoteConfig];
    }
}

// The cached config is still valid but is in the last part of its lifetime, so it is refreshed in the
// background while its rules keep applying.
- (BOOL)isRefreshDue {
    BSGRemoteConfiguration *config = self.remoteConfig;
    if (!config.expiryDate || !config.fetchedAt) {
        return NO;
    }
    NSTimeInterval lifetime = [config.expiryDate timeIntervalSinceDate:config.fetchedAt];
    NSTimeInterval remaining = [config.expiryDate timeIntervalSinceNow];
    NSTimeInterval window = MIN(BSGRemoteConfigRefreshWindow, lifetime * BSGRemoteConfigRefreshWindowFraction);
    return lifetime > 0 && remaining > 0 && remaining <= window;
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

- (BOOL)recordFetchFailureWithRetryAfter:(NSTimeInterval)retryAfter {
    NSUInteger failureIndex = self.fetchState.fetchFailureCount;
    double randomFraction = (double)arc4random() / (double)UINT32_MAX;
    NSTimeInterval wait = [[self class] backoffWaitForFailureIndex:failureIndex randomFraction:randomFraction];
    wait = MIN(BSGRemoteConfigBackoffCap, MAX(wait, retryAfter));

    self.fetchState.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:wait];
    self.fetchState.fetchFailureCount = MIN(failureIndex + 1, BSGRemoteConfigMaxFetchFailureCount);
    self.fetchState.attemptInProgress = NO;
    return [self persistFetchState];
}

// Being offline is not a config service failure, so retry soon without advancing the backoff.
- (void)recordNetworkUnavailable {
    self.fetchState.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:BSGRemoteConfigNetworkUnavailableRetryInterval];
    self.fetchState.attemptInProgress = NO;
    if (![self persistFetchState]) {
        // Being offline is not a failure, so do not leave an in-progress attempt for the next launch to count.
        [self.store clearFetchState];
    }
}

// A request that timed out may have reached the config service, which may be the reason it was slow, so it
// waits as briefly as an offline error before the next attempt. Other requests that failed when the network
// went away did not get that far and need no wait.
- (void)recordNetworkLostForResponse:(BSGRemoteConfigServiceResponse *)response {
    if ([response.error.domain isEqualToString:NSURLErrorDomain] && response.error.code == NSURLErrorTimedOut) {
        [self recordNetworkUnavailable];
    } else {
        [self recordNetworkLost];
    }
}

// The device lost its network during the request. Not a failure, and no wait is needed: while the device is
// offline no request is sent, and the next error once it is back online fetches straight away.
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
