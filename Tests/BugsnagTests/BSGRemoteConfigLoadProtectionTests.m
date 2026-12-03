//
//  BSGRemoteConfigLoadProtectionTests.m
//  Bugsnag
//

#import <XCTest/XCTest.h>
#import <unistd.h>
#import "BugsnagConfiguration+Private.h"
#import "BugsnagTestConstants.h"
#import "BSGRemoteConfigHandler.h"
#import "BSGRemoteConfigService.h"
#import "BSGRemoteConfigStore.h"
#import "BugsnagApiClient.h"
#import "BSGFileLocations.h"
#import "BSGEventDiscardProcessor.h"
#import "BSGEventDiscardRulesetSource.h"
#import "BSGEventDiscardRuleFactory.h"
#import "BugsnagEndpointConfiguration.h"
#import <CommonCrypto/CommonDigest.h>

static NSString * const BSGLegacyRemoteConfigCooldownPreference = @"com.bugsnag.remote-config.cooldown-until";
static NSString * const BSGLegacyRemoteConfigExpiryRefreshAttemptPreference = @"com.bugsnag.remote-config.expiry-refresh-attempt";

static NSTimeInterval const Minute = 60;
/// The build every test handler runs as, unless a test changes it.
static NSString * const BSGTestBundleVersion = @"100";
static NSTimeInterval const Hour = 60 * 60;
// A SmartBear Hub API key (same value as BugsnagConfigurationTests).
static NSString * const BSGTestHubApiKey = @"00000abcdefabcdefabcdefabcdefabcd";

@interface BSGTestRemoteConfigConfiguration : BugsnagConfiguration
@property (nonatomic, strong) NSURL *testConfigurationURL;
@end
@implementation BSGTestRemoteConfigConfiguration
- (NSURL *)configurationURL { return self.testConfigurationURL; }
@end

@interface BSGRecordingRemoteConfigService : BSGRemoteConfigService
@property (nonatomic) NSUInteger requestCount;
@property (nonatomic, strong) NSString *currentTag;
@property (nonatomic, strong) BSGRemoteConfigServiceResponse *response;
/// Returned in order before falling back to `response`.
@property (nonatomic, strong) NSMutableArray<BSGRemoteConfigServiceResponse *> *queuedResponses;
@property (nonatomic, strong) NSMutableArray *requestedTags;
@end
@implementation BSGRecordingRemoteConfigService
- (void)loadRemoteConfigWithCurrentTag:(NSString *)tag completion:(BSGRemoteConfigServiceCompletion)completion {
    self.requestCount++;
    self.currentTag = tag;
    if (!self.requestedTags) { self.requestedTags = [NSMutableArray array]; }
    [self.requestedTags addObject:tag ?: [NSNull null]];
    BSGRemoteConfigServiceResponse *response = self.response;
    if (self.queuedResponses.count > 0) {
        response = self.queuedResponses.firstObject;
        [self.queuedResponses removeObjectAtIndex:0];
    }
    if (response) { completion(response); }
}
@end

@interface BSGInMemoryRemoteConfigStore : BSGRemoteConfigStore
@property (nonatomic, strong) BSGRemoteConfiguration *configuration;
@property (nonatomic, strong) NSDictionary *fetchStateJson;
@property (nonatomic) BOOL shouldFailSave;
@property (nonatomic) BOOL shouldFailExpiryUpdate;
/// Every fetch state write fails, as on a full or read-only disk.
@property (nonatomic) BOOL shouldFailFetchStateSave;
/// Only writes that record an outcome fail; the write made before a request succeeds.
@property (nonatomic) BOOL shouldFailFetchStateSaveAfterAttempt;
@property (nonatomic) BOOL attemptWasPersistedBeforeRequest;
@property (nonatomic) BOOL isUpdatingExpiry;
@end
@implementation BSGInMemoryRemoteConfigStore
// Like reading the file: each load is a new object, so changing it does not change the stored copy.
- (BSGRemoteConfiguration *)loadConfiguration {
    return self.configuration ? [BSGRemoteConfiguration configFromJson:[self.configuration toJson]] : nil;
}
- (BSGRemoteConfiguration *)saveConfiguration:(BSGRemoteConfiguration *)configuration {
    if (self.shouldFailSave || (self.shouldFailExpiryUpdate && self.isUpdatingExpiry)) {
        return nil;
    }
    self.configuration = configuration;
    return configuration;
}
- (void)clear { self.configuration = nil; }
// Runs the real store's logic (which config is compared, ETag normalisation, copying, the result), so the
// two cannot drift apart. It reads and writes only through loadConfiguration and saveConfiguration above.
- (BSGRemoteConfigExpiryUpdateResult)updateExpiryDate:(NSDate *)expiryDate
                                     configurationTag:(NSString *)configurationTag
                                  cachedConfiguration:(BSGRemoteConfiguration *)cachedConfiguration
                                        configuration:(BSGRemoteConfiguration *__autoreleasing *)revalidatedConfiguration {
    self.isUpdatingExpiry = YES;
    BSGRemoteConfigExpiryUpdateResult result = [super updateExpiryDate:expiryDate
                                                      configurationTag:configurationTag
                                                   cachedConfiguration:cachedConfiguration
                                                         configuration:revalidatedConfiguration];
    self.isUpdatingExpiry = NO;
    return result;
}
// Stored as JSON so each handler sees a fresh copy, as it would after a restart.
- (BSGRemoteConfigFetchState *)loadFetchState { return [BSGRemoteConfigFetchState stateFromJson:self.fetchStateJson]; }
- (BOOL)saveFetchState:(BSGRemoteConfigFetchState *)fetchState {
    if (fetchState.attemptInProgress) {
        self.attemptWasPersistedBeforeRequest = YES;
    }
    if (self.shouldFailFetchStateSave || (self.shouldFailFetchStateSaveAfterAttempt && !fetchState.attemptInProgress)) {
        return NO;
    }
    self.fetchStateJson = [fetchState toJson];
    return YES;
}
- (void)clearFetchState { self.fetchStateJson = nil; }
- (BSGRemoteConfigFetchState *)fetchState { return [self loadFetchState]; }
- (void)setFetchStateWithAppVersion:(NSString *)appVersion
                       failureCount:(NSUInteger)failureCount
                 nextAllowedFetchAt:(NSDate *)nextAllowedFetchAt
                  attemptInProgress:(BOOL)attemptInProgress {
    BSGRemoteConfigFetchState *state = [BSGRemoteConfigFetchState new];
    state.appVersion = appVersion;
    state.bundleVersion = BSGTestBundleVersion;
    // Written by this store's API key and configuration URL, as the handler would.
    state.sourceIdentifier = [self configurationSourceIdentifier];
    state.fetchFailureCount = failureCount;
    state.nextAllowedFetchAt = nextAllowedFetchAt;
    state.attemptInProgress = attemptInProgress;
    self.fetchStateJson = [state toJson];
}
@end

static BSGRemoteConfigServiceResponse *BSGResponseWithType(BSGRemoteConfigServiceResponseType type) {
    BSGRemoteConfigServiceResponse *response = [BSGRemoteConfigServiceResponse new];
    response.type = type;
    return response;
}

// Internal entry point, exercised directly to check it does not depend on its callers loading state first.
@interface BSGRemoteConfigHandler (LoadProtectionTesting)
- (void)updateRemoteConfig;
@property (nonatomic, copy) BOOL (^isDeviceOffline)(void);
@property (nonatomic) NSTimeInterval networkLossGracePeriod;
@property (nonatomic) BOOL isLoadingRemoteConfig;
@property (nonatomic, strong) dispatch_queue_t completionQueue;
@end

/// Runs `beforeCompletion` with the request's number before the response is delivered, to change state
/// while a request is in flight.
@interface BSGHookedRemoteConfigService : BSGRecordingRemoteConfigService
@property (nonatomic, copy) void (^beforeCompletion)(NSUInteger requestNumber);
@end
@implementation BSGHookedRemoteConfigService
- (void)loadRemoteConfigWithCurrentTag:(NSString *)tag completion:(BSGRemoteConfigServiceCompletion)completion {
    if (self.beforeCompletion) { self.beforeCompletion(self.requestCount + 1); }
    [super loadRemoteConfigWithCurrentTag:tag completion:completion];
}
@end

@interface BSGRemoteConfigLoadProtectionTests : XCTestCase
@end
@implementation BSGRemoteConfigLoadProtectionTests

- (void)setUp {
    [super setUp];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:BSGLegacyRemoteConfigCooldownPreference];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:BSGLegacyRemoteConfigExpiryRefreshAttemptPreference];
}
- (void)tearDown {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:BSGLegacyRemoteConfigCooldownPreference];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:BSGLegacyRemoteConfigExpiryRefreshAttemptPreference];
    [super tearDown];
}
- (BSGRemoteConfigHandler *)handlerWithService:(BSGRecordingRemoteConfigService *)service
                                         store:(BSGRemoteConfigStore *)store
                              configurationURL:(NSURL *)configurationURL
                                    appVersion:(NSString *)appVersion {
    return [self handlerWithService:service store:store configurationURL:configurationURL
                         appVersion:appVersion firstFetchJitter:0];
}
- (BSGRemoteConfigHandler *)handlerWithService:(BSGRecordingRemoteConfigService *)service
                                         store:(BSGRemoteConfigStore *)store
                              configurationURL:(NSURL *)configurationURL
                                    appVersion:(NSString *)appVersion
                              firstFetchJitter:(NSTimeInterval)firstFetchJitter {
    BSGTestRemoteConfigConfiguration *configuration =
        [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.testConfigurationURL = configurationURL;
    configuration.appVersion = appVersion;
    // Most tests check what a fetch does, so they fetch immediately; the first-fetch jitter tests opt in.
    configuration.remoteConfigFirstFetchJitter = firstFetchJitter;
    configuration.bundleVersion = BSGTestBundleVersion;
    BSGRemoteConfigHandler *handler = [BSGRemoteConfigHandler handlerWithService:service store:store configuration:configuration];
    // Tests must not depend on the network of the machine running them; the offline tests replace this.
    handler.isDeviceOffline = ^{ return NO; };
    // Results are handled as soon as the fake service returns them; the completion queue test opts in.
    handler.completionQueue = nil;
    return handler;
}
- (BSGRemoteConfigHandler *)jitteredHandlerWithService:(BSGRecordingRemoteConfigService *)service
                                                  store:(BSGRemoteConfigStore *)store
                                       firstFetchJitter:(NSTimeInterval)firstFetchJitter {
    return [self handlerWithService:service store:store
                   configurationURL:[NSURL URLWithString:@"https://example.com/config"]
                         appVersion:@"1.0" firstFetchJitter:firstFetchJitter];
}
- (void)waitFor:(NSTimeInterval)seconds {
    XCTestExpectation *expectation = [self expectationWithDescription:@"waited"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [expectation fulfill]; });
    [self waitForExpectations:@[expectation] timeout:seconds + 5];
}
- (BSGRemoteConfigHandler *)handlerWithService:(BSGRecordingRemoteConfigService *)service
                                         store:(BSGRemoteConfigStore *)store
                              configurationURL:(NSURL *)configurationURL {
    return [self handlerWithService:service store:store configurationURL:configurationURL appVersion:@"1.0"];
}
- (BSGRemoteConfigHandler *)enabledHandlerWithService:(BSGRecordingRemoteConfigService *)service
                                                 store:(BSGRemoteConfigStore *)store {
    return [self handlerWithService:service store:store configurationURL:[NSURL URLWithString:@"https://example.com/config"]];
}
- (void)waitForInitialization {
    XCTestExpectation *expectation = [self expectationWithDescription:@"initialization completed"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [expectation fulfill]; });
    [self waitForExpectations:@[expectation] timeout:1];
}
- (void)assertCooldownOfStore:(BSGInMemoryRemoteConfigStore *)store
                  isBetween:(NSTimeInterval)minimumWait
                        and:(NSTimeInterval)maximumWait
                      since:(NSDate *)beforeRequest
                      until:(NSDate *)afterRequest {
    NSDate *nextAllowedFetchAt = store.fetchState.nextAllowedFetchAt;
    XCTAssertNotNil(nextAllowedFetchAt);
    // Allow one second either side for the time taken between capturing the bounds and recording the cooldown.
    XCTAssertGreaterThanOrEqual([nextAllowedFetchAt timeIntervalSinceDate:beforeRequest], minimumWait - 1);
    XCTAssertLessThanOrEqual([nextAllowedFetchAt timeIntervalSinceDate:afterRequest], maximumWait + 1);
}

#pragma mark - Startup and trigger model

- (void)testInitializeDoesNotFetchRemoteConfig {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:[BSGInMemoryRemoteConfigStore new]];
    [handler initialize];
    [self waitForInitialization];
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testValidCachedConfigDoesNotFetchRemoteConfig {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"etag");
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testDisabledRemoteConfigDoesNotFetch {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self handlerWithService:service store:[BSGInMemoryRemoteConfigStore new] configurationURL:nil];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testDisabledRemoteConfigClearsFetchState {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:Hour] attemptInProgress:NO];
    BSGRemoteConfigHandler *handler = [self handlerWithService:[BSGRecordingRemoteConfigService new] store:store configurationURL:nil];
    [handler initialize];
    [self waitForInitialization];
    XCTAssertNil(store.fetchStateJson);
}
- (void)testRemoteConfigEnabledReflectsConfigurationURL {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    XCTAssertTrue([[self enabledHandlerWithService:service
                                             store:[BSGInMemoryRemoteConfigStore new]] isRemoteConfigEnabled]);
    XCTAssertFalse([[self handlerWithService:service
                                       store:[BSGInMemoryRemoteConfigStore new]
                            configurationURL:nil] isRemoteConfigEnabled]);
}
- (void)testConcurrentCacheMissesStartOnlyOneRequest {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service
                                                                 store:[BSGInMemoryRemoteConfigStore new]];

    dispatch_apply(100, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t __unused index) {
        [handler currentConfiguration];
    });

    XCTAssertEqual(service.requestCount, 1);
}
- (void)testAttemptIsPersistedBeforeRequestIsSent {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [[self enabledHandlerWithService:[BSGRecordingRemoteConfigService new] store:store] currentConfiguration];
    XCTAssertTrue(store.attemptWasPersistedBeforeRequest);
    XCTAssertTrue(store.fetchState.attemptInProgress);
}

#pragma mark - Backoff calculation

- (void)testBackoffDelayCeilings {
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:0], 15 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:1], 60 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:2], 240 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:3], 960 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:4], 24 * Hour);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:10], 24 * Hour);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:NSUIntegerMax], 24 * Hour);
}
- (void)testBackoffWaitBoundsUseEqualJitter {
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:0 randomFraction:0], 7.5 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:0 randomFraction:1], 15 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:2 randomFraction:0.5], 3 * Hour);
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:4 randomFraction:0], 12 * Hour);
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:4 randomFraction:1], 24 * Hour);
    // Out-of-range fractions are clamped so the floor and ceiling always hold.
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:1 randomFraction:-1], 30 * Minute);
    XCTAssertEqual([BSGRemoteConfigHandler backoffWaitForFailureIndex:1 randomFraction:2], 60 * Minute);
}
- (void)testSampledBackoffWaitsStayWithinFleetWindows {
    for (NSUInteger failureIndex = 0; failureIndex <= 5; failureIndex++) {
        NSTimeInterval delay = [BSGRemoteConfigHandler backoffDelayForFailureIndex:failureIndex];
        NSTimeInterval minimumSeen = DBL_MAX;
        NSTimeInterval maximumSeen = 0;
        for (int sample = 0; sample < 10000; sample++) {
            double fraction = (double)arc4random() / (double)UINT32_MAX;
            NSTimeInterval wait = [BSGRemoteConfigHandler backoffWaitForFailureIndex:failureIndex randomFraction:fraction];
            minimumSeen = MIN(minimumSeen, wait);
            maximumSeen = MAX(maximumSeen, wait);
        }
        XCTAssertGreaterThanOrEqual(minimumSeen, delay / 2);
        XCTAssertLessThanOrEqual(maximumSeen, delay);
        // Waits are spread across the window rather than clustered at one point.
        XCTAssertLessThan(minimumSeen, delay / 2 + delay * 0.05);
        XCTAssertGreaterThan(maximumSeen, delay - delay * 0.05);
    }
}

#pragma mark - Failure handling

- (void)testFailedFetchPersistsFirstBackoffWindow {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    NSDate *beforeRequest = [NSDate date];
    XCTAssertNil([[self enabledHandlerWithService:service store:store] currentConfiguration]);
    NSDate *afterRequest = [NSDate date];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertEqualObjects(store.fetchState.appVersion, @"1.0");
    [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:afterRequest];
}
- (void)testConsecutiveFailuresFollowExponentialBackoff {
    NSTimeInterval expectedWindows[][2] = {
        {7.5 * Minute, 15 * Minute},
        {30 * Minute, 60 * Minute},
        {2 * Hour, 4 * Hour},
        {8 * Hour, 16 * Hour},
        {12 * Hour, 24 * Hour},
        {12 * Hour, 24 * Hour},
    };
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    for (NSUInteger failureIndex = 0; failureIndex < 6; failureIndex++) {
        // Simulate the previous cooldown having elapsed.
        [store setFetchStateWithAppVersion:@"1.0"
                              failureCount:failureIndex
                        nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                         attemptInProgress:NO];
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
        NSDate *beforeRequest = [NSDate date];
        [[self enabledHandlerWithService:service store:store] currentConfiguration];
        NSDate *afterRequest = [NSDate date];

        XCTAssertEqual(service.requestCount, 1);
        // The count stops at 5 once the delay is capped; the wait stays in the capped window.
        XCTAssertEqual(store.fetchState.fetchFailureCount, MIN(failureIndex + 1, 5));
        [self assertCooldownOfStore:store
                          isBetween:expectedWindows[failureIndex][0]
                                and:expectedWindows[failureIndex][1]
                              since:beforeRequest
                              until:afterRequest];
    }
}
- (void)testInvalidConfigResponseCountsAsFailure {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.shouldFailSave = YES;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNil(store.configuration);
    XCTAssertFalse([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
}
- (void)testRetryAfterExtendsCooldown {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.retryAfter = 3 * Hour;
    service.response = response;
    NSDate *beforeRequest = [NSDate date];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    NSDate *afterRequest = [NSDate date];
    [self assertCooldownOfStore:store isBetween:3 * Hour and:3 * Hour since:beforeRequest until:afterRequest];
}
- (void)testRetryAfterIsCappedAt24Hours {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.retryAfter = 7 * 24 * Hour;
    service.response = response;
    NSDate *beforeRequest = [NSDate date];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    NSDate *afterRequest = [NSDate date];
    [self assertCooldownOfStore:store isBetween:24 * Hour and:24 * Hour since:beforeRequest until:afterRequest];
}

#pragma mark - Cooldown enforcement

- (void)testCooldownSuppressesFetchAcrossRestart {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *firstService = [BSGRecordingRemoteConfigService new];
    firstService.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    [[self enabledHandlerWithService:firstService store:store] currentConfiguration];
    XCTAssertEqual(firstService.requestCount, 1);

    BSGRecordingRemoteConfigService *secondService = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *secondHandler = [self enabledHandlerWithService:secondService store:store];
    XCTAssertNil([secondHandler currentConfiguration]);
    XCTAssertNil([secondHandler currentConfiguration]);
    XCTAssertEqual(secondService.requestCount, 0);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
}
- (void)testCooldownSuppressesFetchForExpiredCachedConfig {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"expired-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testElapsedCooldownAllowsFetch {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testFutureCooldownIsClampedTo24Hours {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:5 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:30 * 24 * Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertLessThanOrEqual([store.fetchState.nextAllowedFetchAt timeIntervalSinceNow], 24 * Hour + 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 5);
}

#pragma mark - Success handling

- (void)testSuccessfulFetchResetsBackoffState {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:3 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration], store.configuration);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testSuccessfulFetchDoesNotStartCooldown {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *firstService = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    firstService.response = response;
    [[self enabledHandlerWithService:firstService store:store] currentConfiguration];

    // Once the cached config expires, the next error can refresh it immediately.
    store.configuration.expiryDate = [NSDate dateWithTimeIntervalSinceNow:-1];
    BSGRecordingRemoteConfigService *secondService = [BSGRecordingRemoteConfigService new];
    [[self enabledHandlerWithService:secondService store:store] currentConfiguration];
    XCTAssertEqual(secondService.requestCount, 1);
    XCTAssertEqualObjects(secondService.currentTag, @"etag");
}
- (void)testEmptyConfigResponseIsStoredAsValidConfig {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:1 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"empty-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertEqual([handler currentConfiguration], store.configuration);
    XCTAssertEqual(store.configuration.discardRules.count, 0);
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testValidConfigRemainsActiveWhenPersistenceFails {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{}
                                                               eTag:@"memory-only-etag"
                                                         expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    service.response = response;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.shouldFailSave = YES;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration], response.configuration);
    XCTAssertNil(store.configuration);
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}

#pragma mark - 304 revalidation

- (void)testExpiredConfigUsesCachedETagFor304Revalidation {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = @"cached-etag";
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration], store.configuration);
    XCTAssertEqualObjects(service.currentTag, @"cached-etag");
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)test304RevalidationRetainsDiscardRules {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{
        @"discardRules": @[@{@"matchType": @"ALL"}],
    } eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];

    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = @"cached-etag";
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    service.response = response;

    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGRemoteConfiguration *configuration = [handler currentConfiguration];
    XCTAssertEqualObjects(service.currentTag, @"cached-etag");
    XCTAssertEqual(configuration.discardRules.count, 1);
    XCTAssertEqualObjects(configuration.discardRules.firstObject.matchType, @"ALL");
    XCTAssertTrue([handler hasValidConfig]);
}
- (void)testMismatched304RetriesOnceWithoutETag {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"different-etag";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    BSGRemoteConfigServiceResponse *success = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    success.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"different-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    service.queuedResponses = [@[notModified, success] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration], success.configuration);
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(service.requestedTags, (@[@"cached-etag", [NSNull null]]));
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testMismatched304RetryFailureBacksOffAfterOneRetry {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = @"different-etag";
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // The cached config had already expired, so its rules no longer apply and it is dropped.
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertNil(store.configuration);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testAttemptAfterAMismatched304ForAnExpiredConfigSendsOneRequest {
    // The server keeps answering the expired config's tag with a 304 for another version, and the retry
    // fails. The next attempt after the backoff must not resend the out-of-date tag (and pay for a second
    // mismatched 304 and retry): it sends one request without a tag.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *mismatched = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    mismatched.configurationTag = @"different-etag";
    mismatched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    service.queuedResponses = [@[mismatched, BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 2);

    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);

    // The backoff has passed (the app is launched again after it).
    [store setFetchStateWithAppVersion:@"1.0" failureCount:1 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    service.queuedResponses = [@[BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];

    XCTAssertEqual(service.requestCount, 3);
    XCTAssertEqualObjects(service.requestedTags, (@[@"cached-etag", [NSNull null], [NSNull null]]));
    XCTAssertEqual(store.fetchState.fetchFailureCount, 2);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testMismatched304KeepsUnexpiredRulesWhenTheRetryFails {
    // A refresh in the config's last hour gets a 304 for another version (e.g. from a CDN), and the retry
    // for the full config fails. The cached rules must keep applying until they expire, as after any
    // other failed refresh, rather than being deleted before the retry.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfiguration *cached = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    NSDate *cachedExpiry = cached.expiryDate;
    store.configuration = cached;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"v2";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.queuedResponses = [@[notModified, BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", [NSNull null]]));
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualObjects(store.configuration.configurationTag, @"v1");
    // The mismatched 304 did not confirm this config, so its expiry is not extended.
    XCTAssertEqualObjects(store.configuration.expiryDate, cachedExpiry);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);

    // The rules still apply, and the cooldown stops another request.
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 2);
}
- (void)testMismatched304KeepsRulesThatAreValidInMemoryWhenTheDiskCopyLooksExpired {
    // A 304 confirmed the config but saving its new expiry failed, so the copy on disk still has the old,
    // now past, expiry while the in-memory copy is valid and its rules apply. A later refresh gets a 304 for
    // another version and its retry fails: the rules must be kept, judged by the in-memory copy.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    store.shouldFailExpiryUpdate = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *confirmed = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    confirmed.configurationTag = @"v1";
    confirmed.expiryDate = [NSDate dateWithTimeIntervalSinceNow:30 * Minute];
    BSGRemoteConfigServiceResponse *mismatched = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    mismatched.configurationTag = @"v2";
    mismatched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.queuedResponses = [@[confirmed, mismatched, BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // The 304 revalidates the config in memory only; the disk copy keeps its expired date.
    BSGRemoteConfiguration *revalidated = [handler currentConfiguration];
    XCTAssertEqualObjects(revalidated.configurationTag, @"v1");
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertLessThan([store.configuration.expiryDate timeIntervalSinceNow], 0);
    // Put the in-memory config in its last hour so the next error refreshes it and gets the mismatched 304.
    revalidated.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-24 * Hour];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 3);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", @"v1", [NSNull null]]));
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertNotNil(store.configuration);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testMismatched304KeepsANewConfigWhoseSaveFailedWhenTheDiskCopyIsExpired {
    // A 200 brought a new config but saving it failed, so it applies only in memory and the older, expired
    // file is removed. A later refresh gets a 304 for another version and its retry fails: the new config's
    // rules must be kept, judged by the in-memory copy, and its expiry must not be extended.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    store.shouldFailSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *success = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    success.configuration = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                              eTag:@"v2"
                                                        expiryDate:[NSDate dateWithTimeIntervalSinceNow:30 * Minute]];
    BSGRemoteConfigServiceResponse *mismatched = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    mismatched.configurationTag = @"v3";
    mismatched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.queuedResponses = [@[success, mismatched, BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *fetched = [handler currentConfiguration];
    XCTAssertEqualObjects(fetched.configurationTag, @"v2");
    XCTAssertNil(store.configuration, @"the save failed, so the outdated v1 file is removed");
    NSDate *fetchedExpiry = fetched.expiryDate;
    // Put the in-memory config in its last hour so the next error refreshes it.
    fetched.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-24 * Hour];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 3);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", @"v2", [NSNull null]]));
    XCTAssertEqualObjects(current.configurationTag, @"v2");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualObjects(current.expiryDate, fetchedExpiry, @"the mismatched 304 did not confirm v2, so it is not extended");
    XCTAssertNil(store.configuration, @"nothing was written back to disk");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testConfigExpiringNowIsTreatedAsExpired {
    // The rules apply only while the expiry is in the future: one that expires now no longer applies, and is
    // revalidated with its tag.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    // Cached dates keep whole milliseconds, rounded to the nearest one, so an unrounded "now" can come back from
    // the store up to half a millisecond in the future. Round it down so the expiry read back is never after now.
    NSTimeInterval nowInMilliseconds = floor([NSDate date].timeIntervalSince1970 * 1000);
    NSDate *now = [NSDate dateWithTimeIntervalSince1970:nowInMilliseconds / 1000];
    BSGRemoteConfiguration *expiring = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                         eTag:@"v1"
                                                                   expiryDate:now];
    expiring.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-Hour];
    store.configuration = expiring;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertFalse([handler hasValidConfig]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1"]));
}
- (void)testMismatched304KeepsUnexpiredRulesWhenTheRetryIsAlsoMismatched {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"v2";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.response = notModified;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    // Only one retry, even though it gets the same mismatched 304.
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(store.configuration.configurationTag, @"v1");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testMismatched304ThenUntagged304DoesNotExtendTheCachedConfig {
    // A broken server or CDN answers the refresh with a 304 for another version, then answers the retry
    // (sent without If-None-Match) with a 304 that has no ETag. That 304 names no version, so it must not
    // extend the cached rules the server just said are out of date, nor count as a success.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    NSDate *cachedExpiry = store.configuration.expiryDate;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *mismatched = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    mismatched.configurationTag = @"v2";
    mismatched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    BSGRemoteConfigServiceResponse *untagged = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    untagged.expiryDate = [NSDate dateWithTimeIntervalSinceNow:7 * 24 * Hour];
    service.queuedResponses = [@[mismatched, untagged] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", [NSNull null]]));
    // The cached rules still apply until their original expiry, which is not extended.
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqualObjects(store.configuration.expiryDate, cachedExpiry);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (BSGRemoteConfigServiceResponse *)mismatchedNotModifiedResponse {
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = @"v2";
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    return response;
}
- (void)testMismatched304ThenRetry304NamingTheCachedVersionDoesNotExtendIt {
    // The refresh gets a 304 for v2, then the retry (sent without If-None-Match) gets a 304 naming the cached
    // v1. A 304 to a request that sent no tag confirms nothing, and the server has just said v1 is out of date,
    // so v1 must not be extended: the retry only accepts a 200.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    NSDate *cachedExpiry = store.configuration.expiryDate;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *cachedVersion = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    cachedVersion.configurationTag = @"v1";
    cachedVersion.expiryDate = [NSDate dateWithTimeIntervalSinceNow:7 * 24 * Hour];
    service.queuedResponses = [@[[self mismatchedNotModifiedResponse], cachedVersion] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", [NSNull null]]));
    // The cached rules still apply until their original expiry, which is not extended.
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualObjects(store.configuration.expiryDate, cachedExpiry);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)testMismatched304ThenRetryLostToTheNetworkKeepsRulesWithoutBackoff {
    // The device goes offline while the retry is in flight. That is not a config service failure: no backoff
    // starts, and the cached rules keep applying.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGHookedRemoteConfigService *service = [BSGHookedRemoteConfigService new];
    service.queuedResponses = [@[[self mismatchedNotModifiedResponse],
                                 [self failureWithoutResponseWithCode:NSURLErrorNotConnectedToInternet]] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };
    service.beforeCompletion = ^(NSUInteger requestNumber) {
        if (requestNumber == 2) {
            offline = YES;
        }
    };

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(store.configuration.configurationTag, @"v1");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}
- (void)testMismatched304ThenRetryWithRetryAfterKeepsRulesAndWaits {
    // The retry is refused with Retry-After: 3600 (a 429 or 503). The cooldown honours it and the cached
    // rules keep applying meanwhile.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *busy = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    busy.retryAfter = Hour;
    service.queuedResponses = [@[[self mismatchedNotModifiedResponse], busy] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    // Allow a second for the time taken between recording the cooldown and checking it.
    XCTAssertGreaterThanOrEqual([store.fetchState.nextAllowedFetchAt timeIntervalSinceNow], Hour - 1);

    // The rules still apply, and the cooldown stops another request.
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 2);
}
- (void)testRulesApplyWhileTheRetryAfterAMismatched304IsInFlight {
    // While the retry is in flight the cached rules keep applying, and errors start no third request. If the
    // process dies before the retry's outcome is recorded, the next launch counts the attempt as one failure.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGHookedRemoteConfigService *service = [BSGHookedRemoteConfigService new];
    // Only the mismatched 304 is answered; the retry never completes, as if the process were killed.
    service.queuedResponses = [@[[self mismatchedNotModifiedResponse]] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    __block BSGRemoteConfiguration *configDuringRetry = nil;
    __block BOOL attemptPersistedDuringRetry = NO;
    __weak BSGRemoteConfigHandler *weakHandler = handler;
    service.beforeCompletion = ^(NSUInteger requestNumber) {
        if (requestNumber == 2) {
            configDuringRetry = [weakHandler currentConfiguration];
            attemptPersistedDuringRetry = store.fetchState.attemptInProgress;
        }
    };

    [handler currentConfiguration];
    XCTAssertEqual(configDuringRetry.discardRules.count, 1);
    XCTAssertTrue(attemptPersistedDuringRetry);
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 2, @"no third request while the retry is in flight");

    // The next launch counts the interrupted attempt once, and its cooldown stops another request.
    service.beforeCompletion = nil;
    BSGRemoteConfigHandler *relaunched = [self enabledHandlerWithService:service store:store];
    XCTAssertEqual([relaunched currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertNotNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertEqual(service.requestCount, 2);
}
- (void)test304ConfirmingANewConfigWhoseSaveFailedIsAcceptedInOneRequest {
    // A 200 brought v2 but neither saving it nor removing the outdated file worked (a read-only disk), so
    // memory has v2 and the disk still has v1. The next refresh sends If-None-Match: v2 and gets a 304 for
    // v2. That confirms the in-memory config: it must be accepted and extended, not compared with the disk's
    // v1 and retried without an ETag.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    store.shouldFailSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *success = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    success.configuration = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                              eTag:@"v2"
                                                        expiryDate:[NSDate dateWithTimeIntervalSinceNow:30 * Minute]];
    BSGRemoteConfigServiceResponse *confirmed = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    confirmed.configurationTag = @"v2";
    confirmed.expiryDate = [NSDate dateWithTimeIntervalSinceNow:24 * Hour];
    service.queuedResponses = [@[success, confirmed] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *fetched = [handler currentConfiguration];
    XCTAssertEqualObjects(fetched.configurationTag, @"v2");
    // The test store's removal always works, so put the outdated v1 file back.
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    // Put the in-memory config in its last hour so the next error refreshes it.
    fetched.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-24 * Hour];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2, @"the 304 confirms v2, so no second request without an ETag");
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", @"v2"]));
    XCTAssertEqualObjects(current.configurationTag, @"v2");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualWithAccuracy(current.expiryDate.timeIntervalSince1970, confirmed.expiryDate.timeIntervalSince1970, 1,
                               @"the confirmed config's expiry is extended");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertFalse(store.fetchState.attemptInProgress);
}
- (void)test304IsComparedWithTheConfigTheRequestSentEvenIfItExpiresInFlight {
    // Saving v2 failed, so it is only in memory (the outdated file was removed). The refresh sends v2's tag,
    // then v2 expires while the request is in flight and the next event clears it from memory. The 304 still
    // confirms v2, the config the request named: it must not be treated as missing and retried without an ETag.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    BSGHookedRemoteConfigService *service = [BSGHookedRemoteConfigService new];
    BSGRemoteConfigServiceResponse *confirmed = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    confirmed.configurationTag = @"v2";
    confirmed.expiryDate = [NSDate dateWithTimeIntervalSinceNow:24 * Hour];
    service.queuedResponses = [@[[self successResponseWithTag:@"v2"], confirmed] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    store.shouldFailSave = YES;
    BSGRemoteConfiguration *fetched = [handler currentConfiguration];
    XCTAssertEqualObjects(fetched.configurationTag, @"v2");
    XCTAssertNil(store.configuration);
    fetched.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-24 * Hour];
    fetched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Minute];
    __weak BSGRemoteConfigHandler *weakHandler = handler;
    service.beforeCompletion = ^(NSUInteger requestNumber) {
        if (requestNumber == 2) {
            fetched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:-1];
            XCTAssertNil([weakHandler currentConfiguration], @"the expired config is cleared from memory");
        }
    };

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2, @"the 304 confirms v2, so no second request without an ETag");
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", @"v2"]));
    XCTAssertEqualObjects(current.configurationTag, @"v2");
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)testFailedSaveOfANewConfigRemovesTheOutdatedCopySoARelaunchDoesNotApplyIt {
    // v1 drops every event. The server replaces it with v2, which has no rules, but saving v2 fails. The
    // outdated v1 file is removed, so after a relaunch v1's rule is not applied again.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    store.shouldFailSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    [handler currentConfiguration];
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(current.configurationTag, @"v2", @"v2 applies in memory");
    XCTAssertEqual(current.discardRules.count, 0);
    XCTAssertNil(store.configuration, @"the outdated v1 file is removed");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0, @"the fetch itself succeeded");

    BSGRecordingRemoteConfigService *relaunchService = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *relaunched = [self enabledHandlerWithService:relaunchService store:store];
    XCTAssertNil([relaunched currentConfiguration], @"no outdated rules apply after a relaunch");
    XCTAssertEqual(relaunchService.requestCount, 1, @"the relaunch fetches the current config");
}
- (void)testFailedSaveAndFailedRemovalKeepTheOutdatedCopyOnlyUntilItExpires {
    // The real store with a read-only directory, where saving a file and removing one both fail. A refresh in v1's
    // last hour brings v2: v2 applies for the rest of the run, but the outdated v1 file stays. A relaunch therefore
    // applies v1 again, but only until v1's own expiry, which is at most the refresh window away (a config that is
    // not yet due for a refresh never triggers the fetch that brings a newer version).
    XCTSkipIf(geteuid() == 0, @"File permissions do not stop root from writing or removing files");
    BugsnagConfiguration *storeConfiguration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    storeConfiguration.appVersion = @"1.0";
    storeConfiguration.bundleVersion = BSGTestBundleVersion;
    BSGRemoteConfigStore *store = [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current]
                                                             configuration:storeConfiguration];
    [store clear];
    [store clearFetchState];
    BSGRemoteConfiguration *v1 = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    XCTAssertNotNil([store saveConfiguration:v1]);

    NSString *directory = [BSGFileLocations current].remoteConfigurations;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    void (^setReadOnly)(BOOL) = ^(BOOL readOnly) {
        XCTAssertTrue([fileManager setAttributes:@{NSFilePosixPermissions: readOnly ? @0555 : @0755}
                                    ofItemAtPath:directory error:nil]);
    };
    setReadOnly(YES);
    [self addTeardownBlock:^{
        [fileManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:directory error:nil];
        [store clear];
        [store clearFetchState];
    }];

    // The refresh brings v2. Saving it fails and so does removing v1.
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1"]));
    XCTAssertEqualObjects(current.configurationTag, @"v2", @"v2 applies for the rest of the run");
    XCTAssertEqual(current.discardRules.count, 0);
    BSGRemoteConfiguration *onDisk = [store loadConfiguration];
    XCTAssertEqualObjects(onDisk.configurationTag, @"v1", @"the outdated file could not be removed");
    XCTAssertEqual([store loadFetchState].fetchFailureCount, 0, @"the fetch itself succeeded");

    // Relaunch while v1 is still unexpired: its rules apply again, and as it is in its refresh window the first
    // error asks for the current config with v1's tag. This refresh fails, so v1 keeps applying until it expires.
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfiguration *afterRelaunch = [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertEqualObjects(afterRelaunch.configurationTag, @"v1");
    XCTAssertEqual(afterRelaunch.discardRules.count, 1, @"the known limitation: v1's rules apply after a relaunch");
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects(service.requestedTags.lastObject, @"v1");
    XCTAssertLessThanOrEqual([afterRelaunch.expiryDate timeIntervalSinceNow], Hour, @"but only until its own expiry");

    // Relaunch once v1 has expired: its rules no longer apply, and the current config is fetched with v1's tag.
    setReadOnly(NO);
    XCTAssertNotNil([store saveConfiguration:[self configFetchedAgo:24.5 * Hour expiringIn:-Minute]]);
    [store clearFetchState];
    setReadOnly(YES);
    BSGRemoteConfiguration *afterExpiry = [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertNil(afterExpiry, @"an expired v1 is never applied");
    XCTAssertEqual(service.requestCount, 3);
    XCTAssertEqualObjects(service.requestedTags.lastObject, @"v1");
}
- (void)test304WithoutALifetimeKeepsTheConfigsOwnLifetime {
    // The config was fetched with a 1-hour lifetime. Its refresh gets a 304 with no Cache-Control: it must last
    // another hour, not the 26-hour default, and it is not shortened again.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:55 * Minute expiringIn:5 * Minute];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *confirmed = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    confirmed.configurationTag = @"v1";
    service.response = confirmed;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualWithAccuracy([store.configuration.expiryDate timeIntervalSinceNow], Hour, 2);
    XCTAssertEqualWithAccuracy([store.configuration.fetchedAt timeIntervalSinceNow], 0, 2);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)test304WithoutALifetimeForAConfigWithoutAFetchTimeUsesTheDefaultLifetime {
    // Defensive: without a fetch time the config's lifetime is unknown, so the default (interval + tolerance,
    // shortened by up to 10%) applies.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-Minute]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    [service setValue:[[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1] forKey:@"configuration"];
    BSGRemoteConfigServiceResponse *confirmed = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    confirmed.configurationTag = @"v1";
    service.response = confirmed;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNotNil([handler currentConfiguration]);
    NSTimeInterval lifetime = [store.configuration.expiryDate timeIntervalSinceNow];
    XCTAssertGreaterThanOrEqual(lifetime, 26 * Hour * 0.9 - 2);
    XCTAssertLessThanOrEqual(lifetime, 26 * Hour + 2);
}
#pragma mark - Device clock corrections

/// A config fetched while the device clock was `ahead` ahead (24 h lifetime), after the clock was corrected.
- (BSGRemoteConfiguration *)configFetchedWithClockAheadBy:(NSTimeInterval)ahead {
    return [self configFetchedAgo:-ahead expiringIn:ahead + 24 * Hour];
}
- (BSGRemoteConfigServiceResponse *)notModifiedResponseWithTag:(NSString *)tag {
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = tag;
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:24 * Hour];
    return response;
}
- (void)testConfigFetchedWhileTheClockWasAheadIsRevalidatedNotAppliedForAYear {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedWithClockAheadBy:365 * 24 * Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self notModifiedResponseWithTag:@"v1"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    // Revalidated with its tag, so a 304 restores it with an expiry and fetch time from the current clock.
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1"]));
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqual(current.discardRules.count, 1);
    XCTAssertEqualWithAccuracy(current.expiryDate.timeIntervalSinceNow, 24 * Hour, 60);
    XCTAssertEqualWithAccuracy(current.fetchedAt.timeIntervalSinceNow, 0, 60);
    XCTAssertEqualWithAccuracy(store.configuration.expiryDate.timeIntervalSinceNow, 24 * Hour, 60);
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)testOlderConfigWithoutAFetchTimeAndAnExpiryBeyondTheMaximumLifetimeIsRevalidated {
    // Cached by an older SDK (no fetch time); an expiry more than the maximum lifetime away means the clock was ahead.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                            eTag:@"v1"
                                                      expiryDate:[NSDate dateWithTimeIntervalSinceNow:30 * 24 * Hour]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self notModifiedResponseWithTag:@"v1"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqualWithAccuracy([handler currentConfiguration].expiryDate.timeIntervalSinceNow, 24 * Hour, 60);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1"]));
}
- (void)testSmallClockCorrectionsAndAFullLifetimeDoNotInvalidateAConfig {
    // A fetch time a little in the future (an NTP correction) and an expiry a full maximum lifetime away are normal.
    for (BSGRemoteConfiguration *config in @[[self configFetchedAgo:-2 * Minute expiringIn:24 * Hour],
                                             [self configFetchedAgo:0 expiringIn:BSGRemoteConfigMaximumLifetime]]) {
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        store.configuration = config;
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
        XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
        XCTAssertTrue([handler hasValidConfig]);
        XCTAssertEqual(service.requestCount, 0);
    }
}
- (void)testConfigFetchedWhileTheClockWasAheadIsNotAppliedWhenItsRevalidationFails {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedWithClockAheadBy:365 * 24 * Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // Its age is unknown, so like an expired config its rules do not apply, and the failure backs off.
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertFalse([handler hasValidConfig]);
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1, @"the backoff stops another request");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
}
- (void)testConfigFetchedWhileTheClockWasAheadIsUsableWhenSavingItsRevalidationFails {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedWithClockAheadBy:365 * 24 * Hour];
    store.shouldFailExpiryUpdate = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self notModifiedResponseWithTag:@"v1"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // The revalidated copy, with an expiry from the current clock, applies for this process.
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(current.configurationTag, @"v1");
    XCTAssertEqualWithAccuracy(current.expiryDate.timeIntervalSinceNow, 24 * Hour, 60);
    XCTAssertTrue([handler hasValidConfig]);
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    // The copy on disk was not updated, so the next launch revalidates it again.
    XCTAssertGreaterThan(store.configuration.fetchedAt.timeIntervalSinceNow, Hour);
}
- (void)testMismatched304ForAConfigFetchedWhileTheClockWasAheadDropsIt {
    // Like an expired config: its rules no longer apply, so it is dropped rather than kept until its expiry.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedWithClockAheadBy:365 * 24 * Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.queuedResponses = [@[[self notModifiedResponseWithTag:@"v2"],
                                 BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError)] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", [NSNull null]]));
    XCTAssertNil(store.configuration);
}

- (void)testFailedSaveOfTheVersionAlreadyCachedKeepsTheCachedCopy {
    // The 200 carries the version already on disk (a server or CDN that answered without checking If-None-Match).
    // Saving it failed, but the file already holds these rules, so it is kept: the next launch revalidates it
    // with a 304 instead of downloading it again.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    store.shouldFailSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"W/\"v1\""];
    store.configuration.configurationTag = @"\"v1\"";
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(current.configurationTag, @"W/\"v1\"");
    XCTAssertEqualObjects(store.configuration.configurationTag, @"\"v1\"", @"the same version stays cached");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)test304WithoutETagStillConfirmsTheTagTheRequestSent {
    // Only a 304 that names no version at all is rejected. A normal refresh sends If-None-Match, so a 304
    // without an ETag confirms the tag that was sent and keeps working as before.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    NSDate *cachedExpiry = store.configuration.expiryDate;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *untagged = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    untagged.expiryDate = [NSDate dateWithTimeIntervalSinceNow:7 * 24 * Hour];
    service.response = untagged;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0, @"a 304 to a request that sent a tag confirms that tag");
    XCTAssertNotEqualObjects(store.configuration.expiryDate, cachedExpiry);
}
- (void)testMismatched304IsReplacedByTheRetrysNewConfig {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"v2";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.queuedResponses = [@[notModified, [self successResponseWithTag:@"v2"]] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v2");
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 0);
    XCTAssertEqualObjects(store.configuration.configurationTag, @"v2");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)test304WithoutCachedConfigDoesNotRetry {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:60];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // No ETag was sent, so a retry without one would be the same request.
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
}
- (void)test304WithExpiryWriteFailureKeepsConfigWithoutRetrying {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{
        @"discardRules": @[@{@"matchType": @"ALL"}],
    } eTag:@"cached-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    store.shouldFailExpiryUpdate = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    response.configurationTag = @"cached-etag";
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Hour];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *configuration = [handler currentConfiguration];
    XCTAssertEqualObjects(configuration.discardRules.firstObject.matchType, @"ALL");
    XCTAssertEqualObjects(configuration.expiryDate, response.expiryDate);
    XCTAssertTrue([handler hasValidConfig]);
    // Only one request, and the cached config on disk is kept rather than cleared.
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertNotNil(store.configuration);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}

#pragma mark - Fetch state write failures

- (void)testBackoffStillAppliesInMemoryWhenFetchStateCannotBeSaved {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.shouldFailFetchStateSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertNil(store.fetchStateJson);
}
- (void)testInterruptedAttemptIsNotCountedAgainWhenFailureCannotBeSaved {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:3 nextAllowedFetchAt:nil attemptInProgress:YES];
    store.shouldFailFetchStateSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    [handler currentConfiguration];
    // The interrupted attempt still starts a cooldown for this run...
    XCTAssertEqual(service.requestCount, 0);
    // ...but the stale file is removed, so the next launch does not count the same attempt again.
    XCTAssertNil(store.fetchStateJson);
}
- (void)testSuccessThatCannotBeSavedIsNotCountedAsFailureOnNextLaunch {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    store.shouldFailFetchStateSaveAfterAttempt = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]];
    service.response = response;

    XCTAssertNotNil([[self enabledHandlerWithService:service store:store] currentConfiguration]);
    XCTAssertTrue(store.attemptWasPersistedBeforeRequest);
    // The file that said an attempt was in progress is removed instead of being left behind.
    XCTAssertNil(store.fetchStateJson);

    // Next launch: no failure is counted and no cooldown applies.
    store.configuration = nil;
    store.shouldFailFetchStateSaveAfterAttempt = NO;
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)testOfflineResultThatCannotBeSavedIsNotCountedAsFailureOnNextLaunch {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.shouldFailFetchStateSaveAfterAttempt = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.networkUnavailable = YES;
    service.response = response;

    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    XCTAssertNil(store.fetchStateJson);
}

#pragma mark - Defensive state handling

- (void)testUpdateRemoteConfigLoadsFetchStateWhenCalledDirectly {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // Called without initialize or currentConfiguration having loaded the state.
    [handler updateRemoteConfig];

    // The saved cooldown is honoured, and the saved state is unchanged.
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 2);
}
- (void)testFailureCountStopsGrowingOnceBackoffIsCapped {
    // The delay is already capped at failure index 4, so a sixth failure must not make the wait longer.
    XCTAssertLessThan([BSGRemoteConfigHandler backoffDelayForFailureIndex:3], 24 * Hour);
    XCTAssertEqual([BSGRemoteConfigHandler backoffDelayForFailureIndex:4], 24 * Hour);

    for (NSNumber *storedCount in @[@4, @5, @50]) {
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        [store setFetchStateWithAppVersion:@"1.0" failureCount:storedCount.unsignedIntegerValue
                        nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
        NSDate *beforeRequest = [NSDate date];
        [[self enabledHandlerWithService:service store:store] currentConfiguration];
        NSDate *afterRequest = [NSDate date];

        XCTAssertEqual(service.requestCount, 1);
        XCTAssertEqual(store.fetchState.fetchFailureCount, 5, @"stored count %@", storedCount);
        [self assertCooldownOfStore:store isBetween:12 * Hour and:24 * Hour since:beforeRequest until:afterRequest];
    }
}

#pragma mark - Network unavailable

- (void)testNetworkUnavailableRetriesSoonWithoutAdvancingBackoff {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.networkUnavailable = YES;
    service.response = response;
    NSDate *beforeRequest = [NSDate date];
    [[self enabledHandlerWithService:service store:store] currentConfiguration];
    NSDate *afterRequest = [NSDate date];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 2);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    [self assertCooldownOfStore:store isBetween:5 * Minute and:5 * Minute since:beforeRequest until:afterRequest];
}
- (void)testNetworkUnavailableCooldownSuppressesFetch {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *firstService = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.networkUnavailable = YES;
    firstService.response = response;
    [[self enabledHandlerWithService:firstService store:store] currentConfiguration];

    BSGRecordingRemoteConfigService *secondService = [BSGRecordingRemoteConfigService new];
    [[self enabledHandlerWithService:secondService store:store] currentConfiguration];
    XCTAssertEqual(secondService.requestCount, 0);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}

#pragma mark - Version scope

- (void)testAppVersionChangeResetsBackoffState {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:4 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:12 * Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v2" expiryDate:[NSDate dateWithTimeIntervalSinceNow:60]];
    service.response = response;
    BSGRemoteConfigHandler *handler = [self handlerWithService:service
                                                         store:store
                                              configurationURL:[NSURL URLWithString:@"https://example.com/config"]
                                                    appVersion:@"2.0"];

    XCTAssertNotNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(store.fetchState.appVersion, @"2.0");
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testAppVersionChangeStartsBackoffFromFirstWindow {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:4 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:12 * Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    NSDate *beforeRequest = [NSDate date];
    [[self handlerWithService:service
                        store:store
             configurationURL:[NSURL URLWithString:@"https://example.com/config"]
                   appVersion:@"2.0"] currentConfiguration];
    NSDate *afterRequest = [NSDate date];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:afterRequest];
}

#pragma mark - Interrupted attempts

- (void)testInterruptedAttemptCountsAsFailureOnNextLaunch {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:0 nextAllowedFetchAt:nil attemptInProgress:YES];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    NSDate *beforeLaunch = [NSDate date];
    XCTAssertNil([[self enabledHandlerWithService:service store:store] currentConfiguration]);
    NSDate *afterLaunch = [NSDate date];

    XCTAssertEqual(service.requestCount, 0);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeLaunch until:afterLaunch];
}
- (void)testRepeatedlyInterruptedAttemptsBackOff {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    for (NSUInteger launch = 0; launch < 3; launch++) {
        // Each launch starts after the previous cooldown and dies before the fetch completes.
        BSGRemoteConfigFetchState *state = store.fetchState;
        [store setFetchStateWithAppVersion:@"1.0"
                              failureCount:state.fetchFailureCount
                        nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                         attemptInProgress:state.attemptInProgress];
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        [[self enabledHandlerWithService:service store:store] currentConfiguration];
        XCTAssertEqual(service.requestCount, launch == 0 ? 1 : 0);
        if (launch > 0) {
            XCTAssertEqual(store.fetchState.fetchFailureCount, launch);
            // Simulate the cooldown elapsing and the next attempt being interrupted too.
            [store setFetchStateWithAppVersion:@"1.0"
                                  failureCount:store.fetchState.fetchFailureCount
                            nextAllowedFetchAt:nil
                             attemptInProgress:YES];
        }
    }
    XCTAssertGreaterThanOrEqual(store.fetchState.fetchFailureCount, 2);
}

#pragma mark - Persistence

- (void)testFetchStateJsonRoundTrip {
    BSGRemoteConfigFetchState *state = [BSGRemoteConfigFetchState new];
    state.appVersion = @"2.1";
    state.sourceIdentifier = @"0123456789abcdef";
    state.fetchFailureCount = 3;
    state.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSince1970:1800000000];
    state.attemptInProgress = YES;

    BSGRemoteConfigFetchState *decoded = [BSGRemoteConfigFetchState stateFromJson:[state toJson]];
    XCTAssertEqualObjects(decoded.appVersion, @"2.1");
    XCTAssertEqualObjects(decoded.sourceIdentifier, @"0123456789abcdef");
    XCTAssertEqual(decoded.fetchFailureCount, 3);
    XCTAssertEqualObjects(decoded.nextAllowedFetchAt, state.nextAllowedFetchAt);
    XCTAssertTrue(decoded.attemptInProgress);
}
- (void)testFetchStateIgnoresMalformedJson {
    XCTAssertNil([BSGRemoteConfigFetchState stateFromJson:nil]);
    BSGRemoteConfigFetchState *decoded = [BSGRemoteConfigFetchState stateFromJson:@{
        @"appVersion": @1,
        @"fetchFailureCount": @"three",
        @"nextAllowedFetchAt": @"tomorrow",
        @"attemptInProgress": @"yes",
    }];
    XCTAssertNil(decoded.appVersion);
    XCTAssertEqual(decoded.fetchFailureCount, 0);
    XCTAssertNil(decoded.nextAllowedFetchAt);
    XCTAssertFalse(decoded.attemptInProgress);
}
#pragma mark - First-fetch jitter

- (void)testFirstFetchJitterDefaultsToTenSecondsAndIsCopied {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    XCTAssertEqual(configuration.remoteConfigFirstFetchJitter, 10);
    configuration.remoteConfigFirstFetchJitter = 3;
    XCTAssertEqual(((BugsnagConfiguration *)[configuration copy]).remoteConfigFirstFetchJitter, 3);
}
- (void)testMinimumLifetimeDefaultsToFifteenMinutesAndIsCopied {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    XCTAssertEqual(configuration.remoteConfigMinimumLifetime, 15 * Minute);
    configuration.remoteConfigMinimumLifetime = 7;
    XCTAssertEqual(((BugsnagConfiguration *)[configuration copy]).remoteConfigMinimumLifetime, 7);
}
- (void)testUpdateIntervalAndToleranceDefaultAndAreCopied {
    // Bugsnag.start copies the configuration, so values that are not copied silently revert to the defaults.
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    XCTAssertEqual(configuration.remoteConfigUpdateInterval, 24 * Hour);
    XCTAssertEqual(configuration.remoteConfigUpdateTolerance, 2 * Hour);
    configuration.remoteConfigUpdateInterval = 6 * Hour;
    configuration.remoteConfigUpdateTolerance = 30 * Minute;
    BugsnagConfiguration *copy = [configuration copy];
    XCTAssertEqual(copy.remoteConfigUpdateInterval, 6 * Hour);
    XCTAssertEqual(copy.remoteConfigUpdateTolerance, 30 * Minute);
}
- (void)testSettingTheApiKeyKeepsADisabledConfigurationEndpoint {
    // startWithApiKey: and initWithApiKey: set the key after the endpoints may have been set. With the default
    // notify and session endpoints the key used to replace every endpoint, turning remote config back on.
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.endpoints = [[BugsnagEndpointConfiguration alloc] initWithNotify:@"https://notify.bugsnag.com"
                                                                          sessions:@"https://sessions.bugsnag.com"
                                                                     configuration:nil];
    XCTAssertNil(configuration.configurationURL);
    configuration.apiKey = DUMMY_APIKEY_32CHAR_2;
    XCTAssertNil(configuration.configurationURL, @"remote config stays disabled");
    configuration.apiKey = BSGTestHubApiKey;
    XCTAssertNil(configuration.configurationURL, @"also when a Hub key moves the notify and session endpoints");
    XCTAssertEqualObjects(configuration.endpoints.notify, @"https://notify.bugsnag.smartbear.com");
}
- (void)testSettingTheApiKeyKeepsACustomConfigurationEndpoint {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.endpoints = [[BugsnagEndpointConfiguration alloc] initWithNotify:@"https://notify.bugsnag.com"
                                                                          sessions:@"https://sessions.bugsnag.com"
                                                                     configuration:@"https://config.example.com/error-config"];
    configuration.apiKey = BSGTestHubApiKey;
    XCTAssertEqualObjects(configuration.endpoints.configuration, @"https://config.example.com/error-config");
    XCTAssertEqualObjects(configuration.endpoints.sessions, @"https://sessions.bugsnag.smartbear.com");
}
- (void)testDiscardRulesAreRebuiltOnlyWhenTheConfigChanges {
    // Rules are reused while the config is unchanged and rebuilt as soon as it is replaced. This is decided by a
    // counter, not by comparing timestamps, so setting the device clock back cannot keep the old rules.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:Hour expiringIn:23 * Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGEventDiscardRulesetSource *source = [BSGEventDiscardRulesetSource sourceWithRemoteConfigHandler:handler
                                                                                     discardRuleFactory:[BSGEventDiscardRuleFactory new]];
    BSGEventDiscardRuleset *ruleset = [source currentRuleset];
    // The first build loads the cached config, which changes the generation once; the next build is stable.
    ruleset = [source currentRuleset];
    XCTAssertEqual(ruleset.rules.count, 1);
    XCTAssertTrue([source isRulesetValid:ruleset]);
    [handler currentConfiguration];
    XCTAssertTrue([source isRulesetValid:ruleset], @"reading the config does not change it");

    service.response = [self successResponseWithTag:@"v2"];
    [handler updateRemoteConfig];
    XCTAssertFalse([source isRulesetValid:ruleset], @"the config was replaced");
    XCTAssertEqual([source currentRuleset].rules.count, 0, @"the new config has no rules");
}
- (void)testConfigReadsAreSafeWhileFetchResultsArrive {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    // The upload thread reads the config while fetch results replace it on another thread. Both run for
    // the same period so that they overlap.
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:0.3];
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while ([end timeIntervalSinceNow] > 0) {
            (void)[handler hasValidConfig];
            (void)[handler configurationGeneration];
        }
    });
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; [end timeIntervalSinceNow] > 0; i++) {
            BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
            // Already expired, so every call clears the config and stores a new one.
            response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:[NSString stringWithFormat:@"v%d", i]
                                                                 expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
            service.response = response;
            [handler currentConfiguration];
        }
    });
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)), 0);
}
- (void)testFirstFetchIsDelayedWithinJitterWindow {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self jitteredHandlerWithService:service store:store firstFetchJitter:0.5];

    XCTAssertNil([handler currentConfiguration]);
    // The request has not started, so an app killed during the delay is not counted as a failed attempt.
    XCTAssertFalse(store.attemptWasPersistedBeforeRequest);
    [self waitFor:1.0];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertTrue(store.attemptWasPersistedBeforeRequest);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
}
- (void)testCacheMissesDuringFirstFetchDelayStartOnlyOneRequest {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self jitteredHandlerWithService:service
                                                                  store:[BSGInMemoryRemoteConfigStore new]
                                                       firstFetchJitter:0.3];
    dispatch_apply(100, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t __unused index) {
        [handler currentConfiguration];
    });
    [self waitFor:0.6];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testFetchAfterCachedConfigExpiredIsDelayed {
    // Devices whose configs expired at different times can all get an error at the same moment.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"expired-etag" expiryDate:[NSDate dateWithTimeIntervalSinceNow:-1]];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self jitteredHandlerWithService:service store:store firstFetchJitter:0.3];
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 0);
    [self waitFor:0.6];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(service.currentTag, @"expired-etag");
}
- (void)testRefreshBeforeExpiryIsNotDelayed {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:30 * Minute]];
    config.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-23.5 * Hour];
    store.configuration = config;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    [[self jitteredHandlerWithService:service store:store firstFetchJitter:60] currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testRetryAfterFailedFetchIsNotDelayed {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:1 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    [[self jitteredHandlerWithService:service store:store firstFetchJitter:60] currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
}

- (void)testLegacyCooldownPreferencesAreRemoved {
    [[NSUserDefaults standardUserDefaults] setObject:[NSDate dateWithTimeIntervalSinceNow:Hour]
                                              forKey:BSGLegacyRemoteConfigCooldownPreference];
    [[NSUserDefaults standardUserDefaults] setObject:@{@"configurationTag": @"old"}
                                              forKey:BSGLegacyRemoteConfigExpiryRefreshAttemptPreference];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:[BSGInMemoryRemoteConfigStore new]];
    [handler initialize];

    // initialize removes them on a background queue, which a busy machine can run late: wait until both are gone
    // rather than for a fixed time.
    NSPredicate *removed = [NSPredicate predicateWithBlock:^BOOL(id _Nullable object, NSDictionary *bindings) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        return ![defaults objectForKey:BSGLegacyRemoteConfigCooldownPreference] &&
               ![defaults objectForKey:BSGLegacyRemoteConfigExpiryRefreshAttemptPreference];
    }];
    [self waitForExpectations:@[[[XCTNSPredicateExpectation alloc] initWithPredicate:removed object:nil]] timeout:5];
    XCTAssertEqual(service.requestCount, 0);
}

#pragma mark - Offline

- (BSGRemoteConfigServiceResponse *)failureWithoutResponse {
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.failedWithoutResponse = YES;
    return response;
}
- (BSGRemoteConfigServiceResponse *)successResponseWithTag:(NSString *)tag {
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeSuccess);
    response.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:tag expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]];
    return response;
}

- (void)testErrorWhileOfflineSendsNoRequestAndStartsNoBackoff {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.isDeviceOffline = ^{ return YES; };

    for (int i = 0; i < 10; i++) {
        XCTAssertNil([handler currentConfiguration]);
    }
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertFalse(store.attemptWasPersistedBeforeRequest);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testFirstErrorBackOnlineFetchesStraightAway {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    __block BOOL offline = YES;
    handler.isDeviceOffline = ^{ return offline; };

    XCTAssertNil([handler currentConfiguration]);
    offline = NO;
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v1");
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testNetworkGoingAwayDuringFirstFetchDelaySkipsRequest {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self jitteredHandlerWithService:service store:store firstFetchJitter:0.3];
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    [handler currentConfiguration];
    offline = YES;
    [self waitFor:0.6];
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertFalse(store.attemptWasPersistedBeforeRequest);
    XCTAssertFalse(handler.isLoadingRemoteConfig);

    // Back online: the next error fetches.
    offline = NO;
    [handler currentConfiguration];
    [self waitFor:0.6];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testNetworkLostDuringRequestDoesNotStartBackoff {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponse];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.networkLossGracePeriod = 0.2;
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    // The request fails while the device still looks online; the system reports the lost network just after.
    [handler currentConfiguration];
    offline = YES;
    [self waitFor:0.5];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);

    // Back online, the next error fetches straight away.
    offline = NO;
    service.response = [self successResponseWithTag:@"v1"];
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v1");
    XCTAssertEqual(service.requestCount, 2);
}
- (void)testFailureWithoutResponseWhileStillOnlineStartsBackoffAfterReCheck {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponse];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.networkLossGracePeriod = 0.2;

    NSDate *beforeRequest = [NSDate date];
    [handler currentConfiguration];
    // Until the re-check, the attempt is still in progress, so further errors send no request.
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    [self waitFor:0.5];

    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
    [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:[NSDate date]];
}
- (void)testOfflineErrorCodeWhileDeviceIsOfflineStartsNoCooldown {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = [self failureWithoutResponse];
    response.networkUnavailable = YES;
    service.response = response;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    // Online for the two checks before the request, offline once the request has failed.
    __block NSUInteger checks = 0;
    handler.isDeviceOffline = ^{ return (BOOL)(++checks > 2); };

    [handler currentConfiguration];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    // No wait is needed: no request is sent while offline, and the first error back online fetches.
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}

- (void)testTimeoutThatEndsOfflineWaitsFiveMinutesWithoutCountingAFailure {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = [self failureWithoutResponse];
    response.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    service.response = response;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    // Online for the two checks before the request, offline once it has timed out.
    __block NSUInteger checks = 0;
    handler.isDeviceOffline = ^{ return (BOOL)(++checks > 2); };

    NSDate *beforeRequest = [NSDate date];
    [handler currentConfiguration];
    // The timed-out request may have reached a struggling service, so the next one waits.
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    [self assertCooldownOfStore:store isBetween:5 * Minute and:5 * Minute since:beforeRequest until:[NSDate date]];
}
#pragma mark Flaky network

// A flaky network repeats "request sent, network drops, back online, error" many times. These tests run that
// cycle several times in one process and check what each cycle costs and that no state gets stuck.
// The network-loss re-check runs after 0.05 s and each wait is 1 s, a 20x margin so a busy CI machine that runs
// the re-check late does not make them flaky.

- (BSGRemoteConfigServiceResponse *)failureWithoutResponseWithCode:(NSInteger)code {
    BSGRemoteConfigServiceResponse *response = [self failureWithoutResponse];
    response.error = [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil];
    return response;
}

- (void)testFlakyNetworkConnectionDropsAreNeverCountedAsFailures {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponseWithCode:NSURLErrorNetworkConnectionLost];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.networkLossGracePeriod = 0.05;
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    for (NSUInteger cycle = 1; cycle <= 5; cycle++) {
        // Back online: the next error sends a request.
        offline = NO;
        [handler currentConfiguration];
        XCTAssertEqual(service.requestCount, cycle);

        // The network drops while the request is in flight; the system reports it just after the failure.
        offline = YES;
        [self waitFor:1.0];
        XCTAssertEqual(store.fetchState.fetchFailureCount, 0, @"cycle %lu", (unsigned long)cycle);
        XCTAssertNil(store.fetchState.nextAllowedFetchAt, @"cycle %lu", (unsigned long)cycle);
        XCTAssertFalse(store.fetchState.attemptInProgress, @"cycle %lu", (unsigned long)cycle);
        XCTAssertFalse(handler.isLoadingRemoteConfig, @"cycle %lu", (unsigned long)cycle);

        // Errors while offline send nothing.
        [handler currentConfiguration];
        [handler currentConfiguration];
        XCTAssertEqual(service.requestCount, cycle);
    }

    // Once the network is stable, the next error fetches and applies the config.
    offline = NO;
    service.response = [self successResponseWithTag:@"v1"];
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v1");
    XCTAssertEqual(service.requestCount, 6);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}

- (void)testFlakyNetworkTimeoutsWaitFiveMinutesBetweenRequests {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponseWithCode:NSURLErrorTimedOut];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.networkLossGracePeriod = 0.05;
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    NSDate *beforeRequest = [NSDate date];
    [handler currentConfiguration];
    offline = YES;
    [self waitFor:1.0];
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    [self assertCooldownOfStore:store isBetween:5 * Minute and:5 * Minute since:beforeRequest until:[NSDate date]];

    // The network keeps coming back and dropping, with errors each time it is back: no request is sent
    // until the 5 minutes have passed, and the failure count is unchanged.
    for (int cycle = 0; cycle < 5; cycle++) {
        offline = NO;
        [handler currentConfiguration];
        offline = YES;
        [handler currentConfiguration];
    }
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}

- (void)testFlakyNetworkThatIsBackBeforeTheReCheckBacksOff {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponseWithCode:NSURLErrorNetworkConnectionLost];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.networkLossGracePeriod = 0.05;
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    // The drop is so short that the device is online again by the re-check, so it counts as a failure.
    NSDate *beforeRequest = [NSDate date];
    [handler currentConfiguration];
    [self waitFor:1.0];
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:[NSDate date]];

    // Further drops and reconnects send nothing while the backoff runs.
    for (int cycle = 0; cycle < 5; cycle++) {
        offline = YES;
        [handler currentConfiguration];
        offline = NO;
        [handler currentConfiguration];
    }
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}

- (void)testConnectionLostThatEndsOfflineNeedsNoWait {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = [self failureWithoutResponse];
    response.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    service.response = response;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    __block NSUInteger checks = 0;
    handler.isDeviceOffline = ^{ return (BOOL)(++checks > 2); };

    [handler currentConfiguration];
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)test304WaitingOnTheCompletionQueueConfirmsTheConfigTheRequestSent {
    // As in production, the response waits on the completion queue. Meanwhile the config whose tag the request
    // sent expires and the next event clears it from memory; saving it had failed, so the disk has no copy.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour expiringIn:-Minute];
    store.shouldFailSave = YES;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.queuedResponses = [@[[self successResponseWithTag:@"v2"], [self notModifiedResponseWithTag:@"v2"]] mutableCopy];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGRemoteConfiguration *fetched = [handler currentConfiguration];
    XCTAssertEqualObjects(fetched.configurationTag, @"v2");
    XCTAssertNil(store.configuration);
    fetched.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-24 * Hour];
    fetched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:Minute];

    dispatch_queue_t queue = dispatch_queue_create("com.bugsnag.test.remote-config-completion", DISPATCH_QUEUE_SERIAL);
    handler.completionQueue = queue;
    dispatch_suspend(queue);
    [handler currentConfiguration];
    XCTAssertEqualObjects(service.requestedTags, (@[@"v1", @"v2"]));
    fetched.expiryDate = [NSDate dateWithTimeIntervalSinceNow:-1];
    XCTAssertNil([handler currentConfiguration], @"the expired config is cleared while the response waits");
    dispatch_resume(queue);
    dispatch_sync(queue, ^{});

    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 2, @"the 304 confirms v2, so no second request without an ETag");
    XCTAssertEqualObjects(current.configurationTag, @"v2");
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}
- (void)testFetchResultsAreHandledOnTheCompletionQueue {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    dispatch_queue_t queue = dispatch_queue_create("com.bugsnag.test.remote-config-completion", DISPATCH_QUEUE_SERIAL);
    handler.completionQueue = queue;
    dispatch_suspend(queue);

    // The request has completed, but its result is waiting for the completion queue.
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertNil(store.configuration);
    XCTAssertTrue(handler.isLoadingRemoteConfig);
    // Further errors meanwhile send no request.
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);

    dispatch_resume(queue);
    dispatch_sync(queue, ^{});
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v1");
    XCTAssertFalse(handler.isLoadingRemoteConfig);
    XCTAssertEqual(service.requestCount, 1);
}

#pragma mark - Refresh before expiry

- (BSGRemoteConfiguration *)configFetchedAgo:(NSTimeInterval)age expiringIn:(NSTimeInterval)remaining {
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                       eTag:@"v1"
                                                                 expiryDate:[NSDate dateWithTimeIntervalSinceNow:remaining]];
    config.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-age];
    return config;
}

- (void)testConfigIsRefreshedDuringItsLastHourWhileStillApplied {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"v1";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:24 * Hour];
    service.response = notModified;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    BSGRemoteConfiguration *config = [handler currentConfiguration];
    XCTAssertEqual(config.discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(service.currentTag, @"v1");
    XCTAssertGreaterThan([config.expiryDate timeIntervalSinceNow], 23 * Hour);

    // Refreshed, so later errors send no request.
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testRefreshStartsWhileRulesBuiltFromValidConfigAreReused {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *notModified = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeNotModified);
    notModified.configurationTag = @"v1";
    notModified.expiryDate = [NSDate dateWithTimeIntervalSinceNow:24 * Hour];
    service.response = notModified;
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:22 * Hour expiringIn:2 * Hour];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGEventDiscardProcessor *processor = [BSGEventDiscardProcessor new];
    processor.source = [BSGEventDiscardRulesetSource sourceWithRemoteConfigHandler:handler
                                                                discardRuleFactory:[BSGEventDiscardRuleFactory new]];
    NSDictionary *event = @{@"exceptions": @[@{@"errorClass": @"Error"}]};

    // Two hours left: the rules are built once and then reused for each event, with no request.
    XCTAssertTrue([processor shouldDiscardEvent:event]);
    XCTAssertTrue([processor shouldDiscardEvent:event]);
    XCTAssertEqual(service.requestCount, 0);

    // The app keeps running into the config's last hour.
    [handler currentConfiguration].expiryDate = [NSDate dateWithTimeIntervalSinceNow:30 * Minute];
    XCTAssertTrue([processor shouldDiscardEvent:event]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertGreaterThan([store.configuration.expiryDate timeIntervalSinceNow], 23 * Hour);

    // Refreshed: later events reuse the rules again without a request.
    XCTAssertTrue([processor shouldDiscardEvent:event]);
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testConfigWithMoreThanAnHourLeftIsNotRefreshed {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:21 * Hour expiringIn:3 * Hour];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testShortLivedConfigIsRefreshedInItsLastTenPercent {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    // A 100 s lifetime: refreshed in its last 10 s, not in its last hour.
    store.configuration = [self configFetchedAgo:50 expiringIn:50];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 0);

    store.configuration = [self configFetchedAgo:95 expiringIn:5];
    handler = [self enabledHandlerWithService:service store:store];
    [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testConfigWithoutFetchTimeIsNotRefreshedEarly {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    // Cached by an SDK that did not record the fetch time: used until it expires, as before.
    store.configuration = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:30 * Minute]];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNotNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testFailedEarlyRefreshKeepsCurrentRulesAndBacksOff {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);

    // The rules still apply, and the cooldown stops another refresh.
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testEarlyRefreshIsSkippedWhileOffline {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:23.5 * Hour expiringIn:30 * Minute];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    handler.isDeviceOffline = ^{ return YES; };

    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
}
- (void)testSuccessfulFetchRecordsFetchTime {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    [handler currentConfiguration];
    XCTAssertEqualWithAccuracy([store.configuration.fetchedAt timeIntervalSinceNow], 0, 5);
}

#pragma mark - Build scope

- (void)testBuildChangeResetsBackoffState {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigFetchState *state = [BSGRemoteConfigFetchState new];
    state.appVersion = @"1.0";
    state.bundleVersion = @"99";
    state.sourceIdentifier = [store configurationSourceIdentifier];
    state.fetchFailureCount = 4;
    state.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:12 * Hour];
    store.fetchStateJson = [state toJson];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    // Same app version, new build (BSGTestBundleVersion).
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNotNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(store.fetchState.bundleVersion, BSGTestBundleVersion);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)testSameBuildKeepsBackoffState {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:Hour] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 0);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 2);
}
- (void)testBackoffStateFromAnotherApiKeyOrConfigurationURLIsReset {
    // A cooldown earned under another API key or configuration URL (or a mistyped URL that has since been
    // corrected) must not delay this one's fetch: the cached config was already scoped away, so without a fetch
    // errors would be sent without discard rules for up to a day.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:4 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:12 * Hour] attemptInProgress:NO];
    NSMutableDictionary *json = [store.fetchStateJson mutableCopy];
    json[@"sourceIdentifier"] = @"0123456789abcdef";
    store.fetchStateJson = json;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    XCTAssertNotNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
    XCTAssertEqualObjects(store.fetchState.sourceIdentifier, [store configurationSourceIdentifier]);
}
- (void)testBackoffStateWithoutASourceIsReset {
    // State written before it was scoped to the API key and configuration URL names no source, so it is not
    // known to be this one's.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:4 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:12 * Hour] attemptInProgress:NO];
    NSMutableDictionary *json = [store.fetchStateJson mutableCopy];
    [json removeObjectForKey:@"sourceIdentifier"];
    store.fetchStateJson = json;
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v1"];

    XCTAssertNotNil([[self enabledHandlerWithService:service store:store] currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
}
- (void)testInMemoryCooldownIsCappedAt24Hours {
    // The device clock was ahead when a fetch failed, then was corrected, so the cooldown in memory is far in the
    // future. A long-running process must not be locked out for longer than the cap, as the copy loaded at the
    // next launch would not be.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);
    BSGRemoteConfigFetchState *inMemory = [handler valueForKey:@"fetchState"];
    inMemory.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSinceNow:30 * 24 * Hour];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1, @"the capped cooldown still applies");
    XCTAssertLessThanOrEqual([inMemory.nextAllowedFetchAt timeIntervalSinceNow], 24 * Hour);
    XCTAssertLessThanOrEqual([store.fetchState.nextAllowedFetchAt timeIntervalSinceNow], 24 * Hour, @"and is saved");
}

@end

#pragma mark - Store persistence (real files)

@interface BSGRemoteConfigFetchStatePersistenceTests : XCTestCase
@property (nonatomic, strong) BSGRemoteConfigStore *store;
@end
@implementation BSGRemoteConfigFetchStatePersistenceTests

- (void)setUp {
    [super setUp];
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.appVersion = @"1.0";
    self.store = [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current] configuration:configuration];
    // A run that crashed during the read-only directory test would otherwise leave the directory unwritable.
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0755}
                                     ofItemAtPath:[BSGFileLocations current].remoteConfigurations error:nil];
    [self.store clearFetchState];
}
- (void)tearDown {
    [self.store clearFetchState];
    [super tearDown];
}
- (BSGRemoteConfigFetchState *)stateWithFailureCount:(NSUInteger)failureCount {
    BSGRemoteConfigFetchState *state = [BSGRemoteConfigFetchState new];
    state.appVersion = @"1.0";
    state.fetchFailureCount = failureCount;
    state.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSince1970:1800000000];
    state.attemptInProgress = YES;
    return state;
}
- (void)testFetchStateIsWrittenToDiskAndReadBack {
    XCTAssertTrue([self.store saveFetchState:[self stateWithFailureCount:3]]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[BSGFileLocations current].remoteConfigFetchState]);

    // A new store instance reads what the previous process wrote.
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BSGRemoteConfigFetchState *loaded = [[BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current]
                                                                    configuration:configuration] loadFetchState];
    XCTAssertEqualObjects(loaded.appVersion, @"1.0");
    XCTAssertEqual(loaded.fetchFailureCount, 3);
    XCTAssertEqualObjects(loaded.nextAllowedFetchAt, [NSDate dateWithTimeIntervalSince1970:1800000000]);
    XCTAssertTrue(loaded.attemptInProgress);
}
- (void)testFetchStateFileIsOutsideConfigCacheDirectory {
    NSString *fetchStatePath = [BSGFileLocations current].remoteConfigFetchState;
    NSString *cacheDirectory = [BSGFileLocations current].remoteConfigurations;
    XCTAssertFalse([fetchStatePath hasPrefix:[cacheDirectory stringByAppendingString:@"/"]]);
}
- (void)testClearingConfigCacheKeepsFetchState {
    [self.store saveFetchState:[self stateWithFailureCount:2]];
    [self.store clear];
    XCTAssertEqual([self.store loadFetchState].fetchFailureCount, 2);
}
- (void)testClearFetchStateRemovesFile {
    [self.store saveFetchState:[self stateWithFailureCount:1]];
    [self.store clearFetchState];
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[BSGFileLocations current].remoteConfigFetchState]);
    XCTAssertNil([self.store loadFetchState]);
}
- (BSGRemoteConfiguration *)cachedConfigWithTag:(NSString *)tag {
    BSGRemoteConfiguration *configuration = [BSGRemoteConfiguration configFromJson:@{
        @"discardRules": @[@{@"matchType": @"ALL"}],
    } eTag:tag expiryDate:[NSDate dateWithTimeIntervalSinceNow:-60]];
    XCTAssertNotNil([self.store saveConfiguration:configuration]);
    return configuration;
}
- (void)testExpiryUpdateWithMatchingTagIsSaved {
    [self cachedConfigWithTag:@"\"v1\""];
    NSDate *expiry = [NSDate dateWithTimeIntervalSinceNow:Hour];
    BSGRemoteConfiguration *revalidated = nil;
    // A weak validator for the same tag still matches.
    XCTAssertEqual([self.store updateExpiryDate:expiry configurationTag:@"W/\"v1\"" cachedConfiguration:nil configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultUpdated);
    XCTAssertEqualWithAccuracy(revalidated.expiryDate.timeIntervalSince1970, expiry.timeIntervalSince1970, 0.01);
    XCTAssertEqualWithAccuracy([self.store loadConfiguration].expiryDate.timeIntervalSince1970, expiry.timeIntervalSince1970, 0.01);
    [self.store clear];
}
- (void)testExpiryUpdateWithDifferentTagIsAMismatch {
    [self cachedConfigWithTag:@"\"v1\""];
    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour] configurationTag:@"\"v2\"" cachedConfiguration:nil configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultTagMismatch);
    XCTAssertNil(revalidated);
    [self.store clear];
}
- (void)testExpiryUpdateNormalisesTheInMemoryConfigsTag {
    // The 304's weak validator for the in-memory version matches, though the disk has another version.
    [self cachedConfigWithTag:@"\"v1\""];
    BSGRemoteConfiguration *inMemory = [BSGRemoteConfiguration configFromJson:@{}
                                                                         eTag:@"\"v2\""
                                                                   expiryDate:[NSDate dateWithTimeIntervalSinceNow:Minute]];
    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour] configurationTag:@"W/\"v2\""
                            cachedConfiguration:inMemory configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultUpdated);
    XCTAssertEqualObjects(revalidated.configurationTag, @"\"v2\"");
    [self.store clear];
}
- (void)testExpiryUpdateKeepsTheInMemoryConfigWhenTheRealStoreCannotWrite {
    // A real write failure (the directory is read-only, as on a full or locked disk): the confirmed in-memory
    // config is returned with its new expiry, and the older copy on disk is left as it was.
    XCTSkipIf(geteuid() == 0, @"File permissions do not stop root from writing");
    [self cachedConfigWithTag:@"\"v1\""];
    NSString *directory = [BSGFileLocations current].remoteConfigurations;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    XCTAssertTrue([fileManager setAttributes:@{NSFilePosixPermissions: @0555} ofItemAtPath:directory error:nil]);
    [self addTeardownBlock:^{
        [fileManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:directory error:nil];
        [self.store clear];
    }];
    BSGRemoteConfiguration *inMemory = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                         eTag:@"\"v2\""
                                                                   expiryDate:[NSDate dateWithTimeIntervalSinceNow:Minute]];
    NSDate *expiry = [NSDate dateWithTimeIntervalSinceNow:Hour];
    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:expiry configurationTag:@"\"v2\"" cachedConfiguration:inMemory configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultWriteFailed);
    XCTAssertEqualObjects(revalidated.configurationTag, @"\"v2\"");
    XCTAssertEqual(revalidated.discardRules.count, 1);
    XCTAssertEqualWithAccuracy(revalidated.expiryDate.timeIntervalSince1970, expiry.timeIntervalSince1970, 0.01);
    XCTAssertEqualObjects([self.store loadConfiguration].configurationTag, @"\"v1\"", @"the disk copy is unchanged");
}
- (void)testExpiryUpdateComparesTheInMemoryConfigAndRepairsTheDiskCopy {
    // The disk has v1 because saving v2 failed; the 304 confirms v2, the config in memory.
    [self cachedConfigWithTag:@"\"v1\""];
    BSGRemoteConfiguration *inMemory = [BSGRemoteConfiguration configFromJson:@{}
                                                                         eTag:@"\"v2\""
                                                                   expiryDate:[NSDate dateWithTimeIntervalSinceNow:Minute]];
    NSDate *originalExpiry = inMemory.expiryDate;
    NSDate *expiry = [NSDate dateWithTimeIntervalSinceNow:Hour];
    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:expiry configurationTag:@"\"v2\"" cachedConfiguration:inMemory configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultUpdated);
    XCTAssertEqualObjects(revalidated.configurationTag, @"\"v2\"");
    XCTAssertEqual(revalidated.discardRules.count, 0);
    XCTAssertEqualWithAccuracy(revalidated.expiryDate.timeIntervalSince1970, expiry.timeIntervalSince1970, 0.01);
    XCTAssertEqualObjects(inMemory.expiryDate, originalExpiry, @"the caller's config is not modified");
    // The confirmed version replaces the older copy on disk.
    XCTAssertEqualObjects([self.store loadConfiguration].configurationTag, @"\"v2\"");

    // A 304 for the disk's v1 does not match the in-memory v2.
    XCTAssertEqual([self.store updateExpiryDate:expiry configurationTag:@"\"v1\"" cachedConfiguration:inMemory configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultTagMismatch);
    XCTAssertNil(revalidated);
    [self.store clear];
}
- (void)testHasConfigurationWithTagComparesNormalisedTags {
    [self.store clear];
    XCTAssertFalse([self.store hasConfigurationWithTag:@"\"v1\""], @"nothing is cached");
    [self cachedConfigWithTag:@"\"v1\""];
    XCTAssertTrue([self.store hasConfigurationWithTag:@"\"v1\""]);
    XCTAssertTrue([self.store hasConfigurationWithTag:@"W/\"v1\""], @"a weak validator for the same tag matches");
    XCTAssertTrue([self.store hasConfigurationWithTag:@"v1"]);
    XCTAssertFalse([self.store hasConfigurationWithTag:@"\"v2\""]);
    XCTAssertFalse([self.store hasConfigurationWithTag:nil]);
    [self.store clear];
}
- (void)testExpiryUpdateWithoutCachedConfigIsMissing {
    [self.store clear];
    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour] configurationTag:@"\"v1\"" cachedConfiguration:nil configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultMissing);
    XCTAssertNil(revalidated);
}
- (BSGRemoteConfigStore *)storeForAppVersion:(NSString *)appVersion bundleVersion:(NSString *)bundleVersion {
    return [self storeForAppVersion:appVersion bundleVersion:bundleVersion apiKey:DUMMY_APIKEY_32CHAR_1 configurationURL:nil];
}
- (BSGRemoteConfigStore *)storeForAppVersion:(NSString *)appVersion
                               bundleVersion:(NSString *)bundleVersion
                                      apiKey:(NSString *)apiKey
                            configurationURL:(NSString *)configurationURL {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:apiKey];
    configuration.appVersion = appVersion;
    configuration.bundleVersion = bundleVersion;
    if (configurationURL) {
        configuration.endpoints.configuration = configurationURL;
    }
    return [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current] configuration:configuration];
}
- (NSArray<NSString *> *)cachedConfigFileNames {
    return [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[BSGFileLocations current].remoteConfigurations error:nil];
}
- (void)assertFileName:(NSString *)fileName matches:(NSString *)pattern {
    NSPredicate *predicate = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", pattern];
    BOOL matches = [predicate evaluateWithObject:fileName];
    XCTAssertTrue(matches, @"%@ does not match %@", fileName, pattern);
}
- (void)testCachedConfigIsScopedToAppVersionAndBuild {
    BSGRemoteConfigStore *build7 = [self storeForAppVersion:@"1.0" bundleVersion:@"7"];
    [build7 clear];
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]];
    XCTAssertNotNil([build7 saveConfiguration:config]);
    NSArray<NSString *> *files = [self cachedConfigFileNames];
    XCTAssertEqual(files.count, 1);
    [self assertFileName:files.firstObject matches:@"core-1\\.0-7-[0-9a-f]{16}"];

    XCTAssertNotNil([[self storeForAppVersion:@"1.0" bundleVersion:@"7"] loadConfiguration]);
    XCTAssertNil([[self storeForAppVersion:@"1.0" bundleVersion:@"8"] loadConfiguration]);
    XCTAssertNil([[self storeForAppVersion:@"1.1" bundleVersion:@"7"] loadConfiguration]);
    [build7 clear];
}
- (void)testConfigWithoutBuildUsesAppVersionOnly {
    BSGRemoteConfigStore *store = [self storeForAppVersion:@"1.0" bundleVersion:nil];
    [store clear];
    XCTAssertNotNil([store saveConfiguration:[BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);
    NSArray<NSString *> *files = [self cachedConfigFileNames];
    XCTAssertEqual(files.count, 1);
    [self assertFileName:files.firstObject matches:@"core-1\\.0-[0-9a-f]{16}"];
    [store clear];
}
- (void)testCachedConfigIsScopedToApiKeyAndConfigurationURL {
    // An app that switches project (API key) or config service (URL) must not apply the other one's rules.
    BSGRemoteConfigStore *store = [self storeForAppVersion:@"1.0" bundleVersion:@"7"];
    [store clear];
    XCTAssertNotNil([store saveConfiguration:[BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                               eTag:@"v1"
                                                                         expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);

    XCTAssertNotNil([[self storeForAppVersion:@"1.0" bundleVersion:@"7"] loadConfiguration]);
    XCTAssertNil([[self storeForAppVersion:@"1.0" bundleVersion:@"7" apiKey:DUMMY_APIKEY_32CHAR_2 configurationURL:nil] loadConfiguration],
                 @"another project's config is not applied");
    XCTAssertNil([[self storeForAppVersion:@"1.0" bundleVersion:@"7" apiKey:DUMMY_APIKEY_32CHAR_1
                          configurationURL:@"https://config.example.com/error-config"] loadConfiguration],
                 @"another config service's config is not applied");
    // The API key itself is not written into the file name.
    XCTAssertFalse([[self cachedConfigFileNames].firstObject containsString:DUMMY_APIKEY_32CHAR_1]);
    [store clear];
}
- (BSGRemoteConfigStore *)storeForReleaseStage:(NSString *)releaseStage {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.appVersion = @"1.0";
    configuration.bundleVersion = @"7";
    configuration.releaseStage = releaseStage;
    return [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current] configuration:configuration];
}
- (void)testCachedConfigIsScopedToReleaseStage {
    // The release stage is sent with the request, so the service's rules can differ for it. Installing an App
    // Store build over a TestFlight build of the same version, or switching between Debug and Release, must not
    // apply the other stage's rules.
    BSGRemoteConfigStore *testflight = [self storeForReleaseStage:@"testflight"];
    [testflight clear];
    XCTAssertNotNil([testflight saveConfiguration:[BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                                    eTag:@"v1"
                                                                              expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);

    XCTAssertNotNil([[self storeForReleaseStage:@"testflight"] loadConfiguration]);
    XCTAssertNil([[self storeForReleaseStage:@"production"] loadConfiguration], @"another stage's config is not applied");
    XCTAssertNotEqualObjects([[self storeForReleaseStage:@"testflight"] configurationSourceIdentifier],
                             [[self storeForReleaseStage:@"production"] configurationSourceIdentifier],
                             @"the retry state is scoped to the stage too");
    [testflight clear];
}
- (void)testVersionAndBuildThatJoinToTheSameNameDoNotShareACachedConfig {
    // "1.0-2" with build "3" and "1.0" with build "2-3" have the same readable prefix (core-1.0-2-3), and so do
    // "1/2" and "1_2" once "/" is replaced; the identifier still keeps their caches apart.
    BSGRemoteConfigStore *store = [self storeForAppVersion:@"1.0-2" bundleVersion:@"3"];
    [store clear];
    XCTAssertNotNil([store saveConfiguration:[BSGRemoteConfiguration configFromJson:@{} eTag:@"v1"
                                                                         expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);
    XCTAssertNotNil([[self storeForAppVersion:@"1.0-2" bundleVersion:@"3"] loadConfiguration]);
    XCTAssertNil([[self storeForAppVersion:@"1.0" bundleVersion:@"2-3"] loadConfiguration]);
    [store clear];

    BSGRemoteConfigStore *slash = [self storeForAppVersion:@"1/2" bundleVersion:nil];
    XCTAssertNotNil([slash saveConfiguration:[BSGRemoteConfiguration configFromJson:@{} eTag:@"v1"
                                                                         expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);
    XCTAssertNil([[self storeForAppVersion:@"1_2" bundleVersion:nil] loadConfiguration]);
    [slash clear];
}
- (void)testCachedConfigWithDiscardRulesThatAreNotAnArrayLoadsWithoutThrowing {
    // A cache file whose discardRules is null, a string or a number used to throw when loaded at launch, before
    // the file could be cleared, so the app crashed on every launch.
    BSGRemoteConfigStore *store = [self storeForAppVersion:@"1.0" bundleVersion:@"7"];
    for (id value in @[[NSNull null], @"ALL", @5]) {
        [store clear];
        XCTAssertNotNil([store saveConfiguration:[BSGRemoteConfiguration configFromJson:@{} eTag:@"v1"
                                                                             expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]]]);
        NSString *path = [[BSGFileLocations current].remoteConfigurations
                          stringByAppendingPathComponent:[self cachedConfigFileNames].firstObject];
        NSMutableDictionary *json = [[NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:nil] mutableCopy];
        json[@"discardRules"] = value;
        XCTAssertTrue([[NSJSONSerialization dataWithJSONObject:json options:0 error:nil] writeToFile:path atomically:YES]);

        BSGRemoteConfiguration *loaded = nil;
        XCTAssertNoThrow(loaded = [store loadConfiguration], @"discardRules = %@", value);
        XCTAssertEqualObjects(loaded.configurationTag, @"v1", @"discardRules = %@", value);
        XCTAssertEqual(loaded.discardRules.count, 0, @"discardRules = %@", value);
    }
    [store clear];
}
- (void)testSourceIdentifierCoversThePayloadVersion {
    // A future SDK that asks for a new config format (a new payload version) must not reuse a config cached in
    // the old one, even in a rebuild that keeps the app version and build. The identifier is the SHA-256 of
    // every value the cache is scoped by, the payload version included.
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.appVersion = @"1.0";
    configuration.bundleVersion = @"7";
    configuration.releaseStage = @"production";
    BSGRemoteConfigStore *store = [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current] configuration:configuration];
    NSArray *values = @[DUMMY_APIKEY_32CHAR_1, configuration.endpoints.configuration, @"1.0", @"7", @"production",
                        BSGRemoteConfigPayloadVersion];
    NSData *data = [NSJSONSerialization dataWithJSONObject:values options:0 error:nil];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *expected = [NSMutableString string];
    for (int i = 0; i < 8; i++) {
        [expected appendFormat:@"%02x", digest[i]];
    }
    XCTAssertEqualObjects([store configurationSourceIdentifier], expected);
}
- (void)testConfigCachedUnderAnOlderFileNameIsNotReadAndIsCleared {
    // Configs cached by an earlier SDK have no API key and URL component in their name. They are not read, so an
    // upgrade fetches the config once, and clearing the store (as a launch that finds no cached config does)
    // removes them.
    BSGRemoteConfigStore *store = [self storeForAppVersion:@"1.0" bundleVersion:@"7"];
    [store clear];
    NSString *legacyPath = [[BSGFileLocations current].remoteConfigurations stringByAppendingPathComponent:@"core-1.0-7"];
    NSDictionary *legacyJson = [[BSGRemoteConfiguration configFromJson:@{} eTag:@"v1"
                                                            expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]] toJson];
    XCTAssertTrue([[NSJSONSerialization dataWithJSONObject:legacyJson options:0 error:nil] writeToFile:legacyPath atomically:YES]);

    XCTAssertNil([store loadConfiguration]);
    [store clear];
    XCTAssertEqual([self cachedConfigFileNames].count, 0);
}
- (void)testFetchTimeIsSavedAndUpdatedBy304 {
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]];
    config.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-Hour];
    XCTAssertNotNil([self.store saveConfiguration:config]);
    XCTAssertEqualWithAccuracy([self.store loadConfiguration].fetchedAt.timeIntervalSinceNow, -Hour, 1);

    BSGRemoteConfiguration *revalidated = nil;
    XCTAssertEqual([self.store updateExpiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour] configurationTag:@"v1" cachedConfiguration:nil configuration:&revalidated],
                   BSGRemoteConfigExpiryUpdateResultUpdated);
    XCTAssertEqualWithAccuracy([self.store loadConfiguration].fetchedAt.timeIntervalSinceNow, 0, 5);
    [self.store clear];
}
- (void)testFetchStateRecordsBuild {
    BSGRemoteConfigFetchState *state = [self stateWithFailureCount:1];
    state.bundleVersion = @"42";
    XCTAssertTrue([self.store saveFetchState:state]);
    XCTAssertEqualObjects([self.store loadFetchState].bundleVersion, @"42");
}
- (void)testCorruptFetchStateFileIsIgnored {
    [[@"not json" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[BSGFileLocations current].remoteConfigFetchState
                                                            atomically:YES];
    XCTAssertNil([self.store loadFetchState]);
}
@end

#pragma mark - Service (mocked network)

@interface BSGRemoteConfigDataTaskMock : NSObject
@property (nonatomic, copy) dispatch_block_t onResume;
@end
@implementation BSGRemoteConfigDataTaskMock
- (void)resume { self.onResume(); }
@end

@interface BSGRemoteConfigSessionMock : NSObject
@property (nonatomic, strong) NSURLRequest *lastRequest;
@property (nonatomic) NSInteger statusCode;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *body;
/// When set, the request fails with this error and no HTTP response.
@property (nonatomic, strong) NSError *error;
/// When set, the HTTP response (and any body) is delivered together with this error, as when the connection fails
/// after the headers arrived.
@property (nonatomic, strong) NSError *errorAfterHeaders;
/// When set, the body is delivered with a plain NSURLResponse, as for a URL that is not http or https.
@property (nonatomic) BOOL nonHTTPResponse;
@end
@implementation BSGRemoteConfigSessionMock
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
                            completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    self.lastRequest = request;
    if (self.error) {
        BSGRemoteConfigDataTaskMock *task = [BSGRemoteConfigDataTaskMock new];
        task.onResume = ^{ completionHandler(nil, nil, self.error); };
        return (NSURLSessionDataTask *)task;
    }
    NSURLResponse *response = self.nonHTTPResponse
        ? [[NSURLResponse alloc] initWithURL:request.URL MIMEType:@"application/json" expectedContentLength:-1 textEncodingName:nil]
        : [[NSHTTPURLResponse alloc] initWithURL:request.URL
                                      statusCode:self.statusCode
                                     HTTPVersion:@"HTTP/1.1"
                                    headerFields:self.headers];
    BSGRemoteConfigDataTaskMock *task = [BSGRemoteConfigDataTaskMock new];
    task.onResume = ^{ completionHandler(self.body, response, self.errorAfterHeaders); };
    return (NSURLSessionDataTask *)task;
}
@end

@interface BSGRemoteConfigServiceTests : XCTestCase
@end
@implementation BSGRemoteConfigServiceTests

- (BSGRemoteConfigServiceResponse *)responseForSession:(BSGRemoteConfigSessionMock *)session tag:(NSString *)tag {
    return [self responseForSession:session tag:tag device:[BugsnagDevice new]];
}
- (BSGRemoteConfigServiceResponse *)responseForSession:(BSGRemoteConfigSessionMock *)session
                                                   tag:(NSString *)tag
                                                device:(BugsnagDevice *)device {
    BSGTestRemoteConfigConfiguration *configuration =
        [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.testConfigurationURL = [NSURL URLWithString:@"https://example.com/config"];
    BSGRemoteConfigService *service = [BSGRemoteConfigService serviceWithSession:(NSURLSession *)session
                                                                   configuration:configuration
                                                                        notifier:[BugsnagNotifier new]
                                                                          device:device
                                                                             app:[BugsnagApp new]];
    __block BSGRemoteConfigServiceResponse *result = nil;
    [service loadRemoteConfigWithCurrentTag:tag completion:^(BSGRemoteConfigServiceResponse *response) {
        result = response;
    }];
    return result;
}
- (void)testRequestUsesTimeoutAndConditionalHeader {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1-xyz\""};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1-xyz\""];

    XCTAssertEqual(session.lastRequest.timeoutInterval, 30);
    XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1-xyz\"");
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified);
    XCTAssertEqual(response.retryAfter, 0);
}
- (void)testRequestSendsDeviceIdHeader {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    BugsnagDevice *device = [BugsnagDevice new];
    device.id = @"5f0c"; // same dummy device ID as EventApiValidationTest
    [self responseForSession:session tag:nil device:device];
    XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"Bugsnag-Device-Id"], device.id);
}
- (void)testRequestIsMarkedAsTheSDKsOwnForTheNetworkRequestPlugin {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    [self responseForSession:session tag:nil];
    // The literal is the key BugsnagNetworkRequestPlugin checks, so a rename on one side fails here.
    XCTAssertEqualObjects(BSGInternalRequestPropertyKey, @"com.bugsnag.internal-request");
    XCTAssertEqualObjects([NSURLProtocol propertyForKey:@"com.bugsnag.internal-request" inRequest:session.lastRequest], @YES);
    XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"com.bugsnag.internal-request"], @"the mark is not sent");
}
- (void)testRequestOmitsDeviceIdHeaderWithoutDeviceId {
    for (NSString *deviceId in @[[NSNull null], @""]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        BugsnagDevice *device = [BugsnagDevice new];
        device.id = [deviceId isKindOfClass:[NSString class]] ? (NSString *)deviceId : nil;
        [self responseForSession:session tag:nil device:device];
        XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"Bugsnag-Device-Id"]);
    }
}
- (void)testRetryAfterSecondsIsReadFromFailedResponse {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 503;
    session.headers = @{@"Retry-After": @" 120 "};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertEqual(response.retryAfter, 120);
}
- (void)testRetryAfterHeaderNameIsCaseInsensitive {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 429;
    session.headers = @{@"retry-after": @"60"};
    XCTAssertEqual([self responseForSession:session tag:nil].retryAfter, 60);
}
- (void)testRetryAfterIgnoresHTTPDateAndInvalidValues {
    for (NSString *value in @[@"Wed, 21 Oct 2026 07:28:00 GMT", @"-5", @"0", @"abc", @"10s"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 503;
        session.headers = @{@"Retry-After": value};
        XCTAssertEqual([self responseForSession:session tag:nil].retryAfter, 0, @"%@", value);
    }
}
- (void)testOfflineErrorsAreReportedAsNetworkUnavailable {
    for (NSNumber *code in @[@(NSURLErrorNotConnectedToInternet), @(NSURLErrorInternationalRoamingOff), @(NSURLErrorDataNotAllowed)]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.error = [NSError errorWithDomain:NSURLErrorDomain code:code.integerValue userInfo:nil];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", code);
        XCTAssertTrue(response.networkUnavailable, @"%@", code);
        XCTAssertTrue(response.failedWithoutResponse, @"%@", code);
    }
}
- (void)testTimeoutAndServerUnreachableAreFailures {
    for (NSNumber *code in @[@(NSURLErrorTimedOut), @(NSURLErrorCannotConnectToHost), @(NSURLErrorNetworkConnectionLost)]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.error = [NSError errorWithDomain:NSURLErrorDomain code:code.integerValue userInfo:nil];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", code);
        XCTAssertFalse(response.networkUnavailable, @"%@", code);
        // The device may have lost its network, so the handler re-checks before counting it.
        XCTAssertTrue(response.failedWithoutResponse, @"%@", code);
    }
}
- (void)testClientErrorIsReportedAsFailure {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 404;
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    // The service answered, so this is a failure of the service, counted without re-checking the network.
    XCTAssertFalse(response.failedWithoutResponse);
}
- (void)testJitteredLifetimeShortensByUpToTenPercent {
    XCTAssertEqualWithAccuracy([BSGRemoteConfigService jitteredLifetime:1000 randomFraction:0], 1000, 0.001);
    XCTAssertEqualWithAccuracy([BSGRemoteConfigService jitteredLifetime:1000 randomFraction:0.5], 950, 0.001);
    XCTAssertEqualWithAccuracy([BSGRemoteConfigService jitteredLifetime:1000 randomFraction:1], 900, 0.001);
    XCTAssertEqualWithAccuracy([BSGRemoteConfigService jitteredLifetime:1000 randomFraction:-1], 1000, 0.001);
    XCTAssertEqualWithAccuracy([BSGRemoteConfigService jitteredLifetime:1000 randomFraction:2], 900, 0.001);
}
- (void)testMaxAgeExpiryIsJitteredWithinTenPercent {
    NSMutableSet *lifetimes = [NSMutableSet set];
    for (int i = 0; i < 20; i++) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=86400"};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        NSTimeInterval lifetime = [response.configuration.expiryDate timeIntervalSinceDate:before];
        XCTAssertGreaterThanOrEqual(lifetime, 86400 * 0.9 - 1);
        XCTAssertLessThanOrEqual(lifetime, 86400 + 1);
        [lifetimes addObject:@((NSInteger)lifetime)];
    }
    // Devices fetching at the same moment should not all expire at the same moment.
    XCTAssertGreaterThan(lifetimes.count, 1);
}
- (void)testNotModifiedExpiryIsJittered {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=1000"};
    NSDate *before = [NSDate date];
    NSTimeInterval lifetime = [[self responseForSession:session tag:@"\"v1\""].expiryDate timeIntervalSinceDate:before];
    XCTAssertGreaterThanOrEqual(lifetime, 900 - 1);
    XCTAssertLessThanOrEqual(lifetime, 1000 + 1);
}
- (void)testDefaultExpiryWithoutMaxAgeIsJittered {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\""};
    NSDate *before = [NSDate date];
    NSTimeInterval lifetime = [[self responseForSession:session tag:nil].configuration.expiryDate timeIntervalSinceDate:before];
    NSTimeInterval defaultLifetime = 86400 + 7200;
    XCTAssertGreaterThanOrEqual(lifetime, defaultLifetime * 0.9 - 1);
    XCTAssertLessThanOrEqual(lifetime, defaultLifetime + 1);
}
- (BSGRemoteConfigServiceResponse *)responseForSession:(BSGRemoteConfigSessionMock *)session
                                                   tag:(NSString *)tag
                                             configure:(void (^)(BugsnagConfiguration *configuration))configure {
    BSGTestRemoteConfigConfiguration *configuration =
        [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.testConfigurationURL = [NSURL URLWithString:@"https://example.com/config"];
    configure(configuration);
    BSGRemoteConfigService *service = [BSGRemoteConfigService serviceWithSession:(NSURLSession *)session
                                                                   configuration:configuration
                                                                        notifier:[BugsnagNotifier new]
                                                                          device:[BugsnagDevice new]
                                                                             app:[BugsnagApp new]];
    __block BSGRemoteConfigServiceResponse *result = nil;
    [service loadRemoteConfigWithCurrentTag:tag completion:^(BSGRemoteConfigServiceResponse *response) {
        result = response;
    }];
    return result;
}
- (void)assertLifetimeOfExpiry:(NSDate *)expiryDate since:(NSDate *)before isAbout:(NSTimeInterval)lifetime {
    NSTimeInterval actual = [expiryDate timeIntervalSinceDate:before];
    XCTAssertGreaterThanOrEqual(actual, lifetime * 0.9 - 1);
    XCTAssertLessThanOrEqual(actual, lifetime + 1);
}
- (void)testShortMaxAgeIsRaisedToMinimumLifetime {
    for (NSString *maxAge in @[@"max-age=1", @"max-age=60", @"max-age=899"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": maxAge};
        NSDate *before = [NSDate date];
        [self assertLifetimeOfExpiry:[self responseForSession:session tag:nil].configuration.expiryDate
                               since:before isAbout:15 * Minute];
    }
}
- (void)testShortMaxAgeOn304IsRaisedToMinimumLifetime {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=1"};
    NSDate *before = [NSDate date];
    [self assertLifetimeOfExpiry:[self responseForSession:session tag:@"\"v1\""].expiryDate since:before isAbout:15 * Minute];
}
- (void)testTinyUpdateIntervalWithoutMaxAgeIsRaisedToMinimumLifetime {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\""};
    NSDate *before = [NSDate date];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil configure:^(BugsnagConfiguration *configuration) {
        configuration.remoteConfigUpdateInterval = 1;
        configuration.remoteConfigUpdateTolerance = 0;
    }];
    [self assertLifetimeOfExpiry:response.configuration.expiryDate since:before isAbout:15 * Minute];
}
- (void)testLongerMaxAgeIsNotChangedByMinimumLifetime {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    NSDate *before = [NSDate date];
    [self assertLifetimeOfExpiry:[self responseForSession:session tag:nil].configuration.expiryDate since:before isAbout:Hour];
}
- (void)testMinimumLifetimeOfZeroKeepsShortMaxAge {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=4"};
    NSDate *before = [NSDate date];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil configure:^(BugsnagConfiguration *configuration) {
        configuration.remoteConfigMinimumLifetime = 0;
    }];
    [self assertLifetimeOfExpiry:response.configuration.expiryDate since:before isAbout:4];
}
- (void)testVeryLongMaxAgeIsCappedAtSevenDays {
    for (NSString *maxAge in @[@"max-age=31536000", @"max-age=1e300"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": maxAge};
        NSDate *before = [NSDate date];
        [self assertLifetimeOfExpiry:[self responseForSession:session tag:nil].configuration.expiryDate
                               since:before isAbout:7 * 24 * Hour];
    }
}
- (void)testMaxAgeThatIsNotAFiniteNumberIsIgnored {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=1e999"};
    NSDate *before = [NSDate date];
    // Treated as missing: the default lifetime (update interval + tolerance).
    [self assertLifetimeOfExpiry:[self responseForSession:session tag:nil].configuration.expiryDate
                           since:before isAbout:86400 + 7200];
}
- (void)testVeryLongUpdateIntervalIsCappedAtSevenDays {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\""};
    NSDate *before = [NSDate date];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil configure:^(BugsnagConfiguration *configuration) {
        configuration.remoteConfigUpdateInterval = 365 * 24 * Hour;
    }];
    [self assertLifetimeOfExpiry:response.configuration.expiryDate since:before isAbout:7 * 24 * Hour];
}
- (void)testEmptySuccessBodyIsValidEmptyConfig {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"empty\"", @"Cache-Control": @"max-age=60"};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess);
    XCTAssertEqual(response.configuration.discardRules.count, 0);
}
- (void)testSuccessWithoutETagIsInvalidOnFirstFetch {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"Cache-Control": @"max-age=3600"};
    session.body = [@"{\"discardRules\":[{\"matchType\":\"ALL\"}]}" dataUsingEncoding:NSUTF8StringEncoding];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil(response.configuration);
}
- (void)testSuccessWithoutETagIsInvalidOnRefresh {
    // The rules are new, so they must not be labelled with the tag the request sent.
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"Cache-Control": @"max-age=3600"};
    session.body = [@"{\"discardRules\":[{\"matchType\":\"ALL\"}]}" dataUsingEncoding:NSUTF8StringEncoding];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1\"");
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil(response.configuration);
}
- (void)testEmptySuccessBodyWithoutETagIsInvalid {
    for (NSString *tag in @[[NSNull null], @"\"v1\""]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"Cache-Control": @"max-age=60"};
        BSGRemoteConfigServiceResponse *response =
            [self responseForSession:session tag:[tag isKindOfClass:[NSString class]] ? (NSString *)tag : nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"tag = %@", tag);
    }
}
- (void)testNotModifiedWithoutETagKeepsTheRequestTag {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"Cache-Control": @"max-age=3600"};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified);
    XCTAssertEqualObjects(response.configurationTag, @"\"v1\"");
}
- (void)testNotModifiedUsesItsOwnETagWhenPresent {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v2\""};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified);
    XCTAssertEqualObjects(response.configurationTag, @"\"v2\"");
}
#pragma mark Malformed responses and headers

- (BSGRemoteConfigServiceResponse *)successResponseWithBody:(NSString *)body {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    session.body = [body dataUsingEncoding:NSUTF8StringEncoding];
    return [self responseForSession:session tag:nil];
}
- (void)testDiscardRulesThatAreNotAnArrayDoNotThrow {
    // Iterating null, a string or a number throws, and nothing up the stack catches it, so this used to crash the
    // app. Such a value has no rules; the response is still a valid (empty) config.
    for (NSString *value in @[@"null", @"\"ALL\"", @"5", @"true", @"{\"matchType\":\"ALL\"}"]) {
        NSString *body = [NSString stringWithFormat:@"{\"discardRules\":%@}", value];
        BSGRemoteConfigServiceResponse *response = nil;
        XCTAssertNoThrow(response = [self successResponseWithBody:body], @"discardRules = %@", value);
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess, @"discardRules = %@", value);
        XCTAssertEqual(response.configuration.discardRules.count, 0, @"discardRules = %@", value);
    }
}
- (void)testSuccessBodyThatIsNotAJsonObjectIsAnError {
    // An HTML page (a captive portal), truncated JSON, a top-level array or null is not a config.
    for (NSString *body in @[@"<html>Sign in</html>", @"{\"discardRules\":[", @"[]", @"null", @"\"text\""]) {
        BSGRemoteConfigServiceResponse *response = [self successResponseWithBody:body];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"body = %@", body);
        XCTAssertNil(response.configuration, @"body = %@", body);
    }
}
- (void)testErrorAfterTheHeadersIsAFailureNotAnEmptyConfig {
    // The connection drops after a 200's headers: the body is missing, so the response must not become an empty
    // config that replaces the cached rules. It is a failure, checked for a lost network like any other.
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v2\"", @"Cache-Control": @"max-age=604800"};
    session.errorAfterHeaders = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil(response.configuration);
    XCTAssertTrue(response.failedWithoutResponse);
}
- (void)testErrorAfterA304sHeadersDoesNotConfirmTheConfig {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=604800"};
    session.errorAfterHeaders = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertTrue(response.failedWithoutResponse);
}
- (void)testErrorAfterTheHeadersKeepsRetryAfter {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 503;
    session.headers = @{@"Retry-After": @"600"};
    session.errorAfterHeaders = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertEqual(response.retryAfter, 600);
}
- (void)testBlankETagOnSuccessIsInvalid {
    for (NSString *etag in @[@"", @"   ", @"\t"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": etag, @"Cache-Control": @"max-age=3600"};
        session.body = [@"{\"discardRules\":[]}" dataUsingEncoding:NSUTF8StringEncoding];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"ETag = '%@'", etag);
    }
}
- (void)testBlankETagOn304KeepsTheRequestTag {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"  "};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified);
    XCTAssertEqualObjects(response.configurationTag, @"\"v1\"");
}
- (void)testETagIsTrimmed {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"  \"v1\"  "};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqualObjects(response.configuration.configurationTag, @"\"v1\"");
}
- (void)testCacheControlMaxAgeIsCaseInsensitiveAndMayBeQuoted {
    for (NSString *cacheControl in @[@"MAX-AGE=3600", @"Max-Age=3600", @"max-age=\"3600\"", @"max-age = 3600",
                                      @"public, max-age=3600", @"no-cache, MAX-AGE=\"3600\", private"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": cacheControl};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        NSTimeInterval lifetime = [response.configuration.expiryDate timeIntervalSinceDate:before];
        XCTAssertGreaterThanOrEqual(lifetime, 3600 * 0.9 - 1, @"Cache-Control: %@", cacheControl);
        XCTAssertLessThanOrEqual(lifetime, 3600 + 1, @"Cache-Control: %@", cacheControl);
    }
}
- (void)testOtherCacheControlDirectivesAreNotMaxAge {
    // s-maxage is for shared caches, and a directive without "=" has no value; neither sets the lifetime.
    for (NSString *cacheControl in @[@"s-maxage=60", @"max-age", @"maxage=60"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": cacheControl};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        NSTimeInterval lifetime = [response.configuration.expiryDate timeIntervalSinceDate:before];
        XCTAssertGreaterThan(lifetime, 20 * 60 * 60, @"Cache-Control: %@ uses the default lifetime", cacheControl);
    }
}
- (void)testResponseThatIsNotHTTPIsAnError {
    // Without HTTP there is no status, ETag or Cache-Control, so the config cannot be validated or given a safe
    // lifetime. It used to take its tag and expiry from the body, skipping the minimum and maximum lifetimes.
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.nonHTTPResponse = YES;
    session.body = [@"{\"configurationTag\":\"v1\",\"expiryDate\":\"2099-01-01T00:00:00.000Z\",\"discardRules\":[{\"matchType\":\"ALL\"}]}"
                    dataUsingEncoding:NSUTF8StringEncoding];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil(response.configuration);
}
- (void)test304WithoutAPositiveMaxAgeLeavesTheLifetimeToTheHandler {
    // A 304 without a positive max-age says nothing about the lifetime, so it carries no expiry: the handler keeps
    // the confirmed config's own lifetime instead of the default.
    for (id cacheControl in @[[NSNull null], @"no-cache", @"max-age=0", @"private"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 304;
        session.headers = [cacheControl isKindOfClass:[NSString class]] ? @{@"Cache-Control": cacheControl} : @{};
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified, @"Cache-Control: %@", cacheControl);
        XCTAssertNil(response.expiryDate, @"Cache-Control: %@", cacheControl);
    }
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"Cache-Control": @"max-age=3600"};
    XCTAssertNotNil([self responseForSession:session tag:@"\"v1\""].expiryDate, @"a positive max-age still sets the expiry");
}
- (void)testExpiryDateForALifetimeKeepsTheLimits {
    BSGTestRemoteConfigConfiguration *configuration = [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BSGRemoteConfigService *service = [BSGRemoteConfigService serviceWithSession:(NSURLSession *)[BSGRemoteConfigSessionMock new]
                                                                   configuration:configuration
                                                                        notifier:[BugsnagNotifier new]
                                                                          device:[BugsnagDevice new]
                                                                             app:[BugsnagApp new]];
    XCTAssertEqualWithAccuracy([[service expiryDateForLifetime:Hour shortened:NO] timeIntervalSinceNow], Hour, 1);
    XCTAssertEqualWithAccuracy([[service expiryDateForLifetime:60 shortened:NO] timeIntervalSinceNow], 15 * Minute, 1,
                               @"raised to the minimum lifetime");
    XCTAssertEqualWithAccuracy([[service expiryDateForLifetime:30 * 24 * Hour shortened:NO] timeIntervalSinceNow],
                               BSGRemoteConfigMaximumLifetime, 1, @"capped at the maximum lifetime");
    NSTimeInterval defaultLifetime = [[service expiryDateForLifetime:0 shortened:YES] timeIntervalSinceNow];
    XCTAssertGreaterThanOrEqual(defaultLifetime, 26 * Hour * 0.9 - 1, @"no lifetime uses the default, shortened");
    XCTAssertLessThanOrEqual(defaultLifetime, 26 * Hour + 1);
}
@end
