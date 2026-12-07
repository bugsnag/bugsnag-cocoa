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
@property (nonatomic, strong) BSGRemoteConfigServiceResponse *response;
/// Returned in order before falling back to `response`.
@property (nonatomic, strong) NSMutableArray<BSGRemoteConfigServiceResponse *> *queuedResponses;
/// The ETag each request sent, or NSNull when it sent none.
@property (nonatomic, strong) NSMutableArray *requestedETags;
@end
@implementation BSGRecordingRemoteConfigService
- (void)loadRemoteConfigWithETag:(NSString *)etag completion:(BSGRemoteConfigServiceCompletion)completion {
    self.requestCount++;
    if (!self.requestedETags) { self.requestedETags = [NSMutableArray array]; }
    [self.requestedETags addObject:etag ?: [NSNull null]];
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
/// Every fetch state write fails, as on a full or read-only disk.
@property (nonatomic) BOOL shouldFailFetchStateSave;
/// Only writes that record an outcome fail; the write made before a request succeeds.
@property (nonatomic) BOOL shouldFailFetchStateSaveAfterAttempt;
@property (nonatomic) BOOL attemptWasPersistedBeforeRequest;
@end
@implementation BSGInMemoryRemoteConfigStore
// Like reading the file: each load is a new object, so changing it does not change the stored copy.
- (BSGRemoteConfiguration *)loadConfiguration {
    return self.configuration ? [BSGRemoteConfiguration configFromJson:[self.configuration toJson]] : nil;
}
- (BSGRemoteConfiguration *)saveConfiguration:(BSGRemoteConfiguration *)configuration {
    if (self.shouldFailSave) {
        return nil;
    }
    self.configuration = configuration;
    return configuration;
}
- (void)clear { self.configuration = nil; }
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
@property (nonatomic) BOOL isLoadingRemoteConfig;
@property (nonatomic, strong) dispatch_queue_t completionQueue;
@end

/// Runs `beforeCompletion` with the request's number before the response is delivered, to change state
/// while a request is in flight.
@interface BSGHookedRemoteConfigService : BSGRecordingRemoteConfigService
@property (nonatomic, copy) void (^beforeCompletion)(NSUInteger requestNumber);
@end
@implementation BSGHookedRemoteConfigService
- (void)loadRemoteConfigWithETag:(NSString *)etag completion:(BSGRemoteConfigServiceCompletion)completion {
    if (self.beforeCompletion) { self.beforeCompletion(self.requestCount + 1); }
    [super loadRemoteConfigWithETag:etag completion:completion];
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


- (void)testConfigExpiringNowIsTreatedAsExpired {
    // The rules apply only while the expiry is in the future: one that expires now no longer applies, and a new
    // config is fetched.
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
}
- (void)testFailedSaveOfANewConfigRemovesTheOutdatedCopySoARelaunchDoesNotApplyIt {
    // v1 drops every event and has expired. The server replaces it with v2, which has no rules, but saving v2
    // fails. The outdated v1 file is removed, so a relaunch fetches the current config.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24.5 * Hour expiringIn:-30 * Minute];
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
- (void)testFailedSaveAndFailedRemovalNeverApplyTheOutdatedCopyAgain {
    // The real store with a read-only directory, where saving a file and removing one both fail. v1 has expired (a
    // config is only fetched once it has), and the fetch brings v2: v2 applies for the rest of the run, but the
    // outdated v1 file stays. It has expired, so a relaunch never applies its rules and fetches again.
    XCTSkipIf(geteuid() == 0, @"File permissions do not stop root from writing or removing files");
    BugsnagConfiguration *storeConfiguration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    storeConfiguration.appVersion = @"1.0";
    storeConfiguration.bundleVersion = BSGTestBundleVersion;
    BSGRemoteConfigStore *store = [BSGRemoteConfigStore storeWithLocations:[BSGFileLocations current]
                                                             configuration:storeConfiguration];
    [store clear];
    [store clearFetchState];
    XCTAssertNotNil([store saveConfiguration:[self configFetchedAgo:24.5 * Hour expiringIn:-30 * Minute]]);

    NSString *directory = [BSGFileLocations current].remoteConfigurations;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    XCTAssertTrue([fileManager setAttributes:@{NSFilePosixPermissions: @0555} ofItemAtPath:directory error:nil]);
    [self addTeardownBlock:^{
        [fileManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:directory error:nil];
        [store clear];
        [store clearFetchState];
    }];

    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(current.configurationTag, @"v2", @"v2 applies for the rest of the run");
    XCTAssertEqual(current.discardRules.count, 0);
    XCTAssertEqualObjects([store loadConfiguration].configurationTag, @"v1", @"the outdated file could not be removed");
    XCTAssertEqual([store loadFetchState].fetchFailureCount, 0, @"the fetch itself succeeded");

    // Relaunch: the expired v1 is never applied, and the current config is fetched again.
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil([[self enabledHandlerWithService:service store:store] currentConfiguration]);
    XCTAssertEqual(service.requestCount, 2);
}
#pragma mark - Expiry

- (void)testConfigCloseToItsExpiryIsNotRefreshed {
    // There is no refresh before expiry: a config with seconds left keeps applying and is not fetched again.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:24 * Hour - 30 expiringIn:30];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(service.requestCount, 0);
}
- (void)testExpiredRulesDoNotApplyDuringTheCooldownAfterAFailedFetch {
    // The expired config dropped every event. Its fetch fails: during the cooldown its rules do not apply (every
    // error is sent) and no further request is made.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:25 * Hour expiringIn:-Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    BSGEventDiscardRulesetSource *source =
        [BSGEventDiscardRulesetSource sourceWithRemoteConfigHandler:handler
                                                 discardRuleFactory:[BSGEventDiscardRuleFactory new]];

    for (int error = 0; error < 3; error++) {
        XCTAssertEqual([source currentRuleset].rules.count, 0);
        XCTAssertNil([handler currentConfiguration]);
    }
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertGreaterThan(store.fetchState.nextAllowedFetchAt.timeIntervalSinceNow, 7 * Minute);
}
- (void)testRulesOfAnExpiredConfigDoNotApplyWhileItsReplacementIsFetched {
    // The fetch after expiry is in flight (delayed by the jitter): errors meanwhile are sent without rules.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedAgo:25 * Hour expiringIn:-Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGRemoteConfigHandler *handler = [self jitteredHandlerWithService:service store:store firstFetchJitter:0.3];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 0);
    [self waitFor:0.6];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v2");
}

#pragma mark - Device clock corrections

/// A config fetched while the device clock was `ahead` ahead (24 h lifetime), after the clock was corrected.
- (BSGRemoteConfiguration *)configFetchedWithClockAheadBy:(NSTimeInterval)ahead {
    return [self configFetchedAgo:-ahead expiringIn:ahead + 24 * Hour];
}
- (void)testConfigFetchedWhileTheClockWasAheadIsFetchedAgainNotAppliedForAYear {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self configFetchedWithClockAheadBy:365 * 24 * Hour];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self successResponseWithTag:@"v2"];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

    // Its age is unknown, so it is treated as expired: its rules do not apply and a new config is fetched.
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqualObjects(current.configurationTag, @"v2");
    XCTAssertEqual(current.discardRules.count, 0);
    XCTAssertEqualWithAccuracy(current.fetchedAt.timeIntervalSinceNow, 0, 60);
    XCTAssertTrue([handler hasValidConfig]);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);
}
- (void)testSmallClockCorrectionsAndAFullLifetimeDoNotInvalidateAConfig {
    // A fetch time a little in the future (an NTP correction) is normal, and so is an expiry 30 days away: there is
    // no maximum lifetime, so a long max-age is kept as the server sent it.
    for (BSGRemoteConfiguration *config in @[[self configFetchedAgo:-2 * Minute expiringIn:24 * Hour],
                                             [self configFetchedAgo:0 expiringIn:30 * 24 * Hour]]) {
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        store.configuration = config;
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
        XCTAssertEqual([handler currentConfiguration].discardRules.count, 1);
        XCTAssertTrue([handler hasValidConfig]);
        XCTAssertEqual(service.requestCount, 0);
    }
}
- (void)testConfigFetchedWhileTheClockWasAheadIsNotAppliedWhenItsFetchFails {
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

- (void)testNoInternetErrorIsNotAFailureAndNeedsNoWait {
    // The device looks online, but roaming or mobile data is off for the app: the request never reached the
    // service, so no failure is counted, no cooldown or wait starts, and the backoff state is unchanged.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:2 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.networkUnavailable = YES;
    service.response = response;
    [[self enabledHandlerWithService:service store:store] currentConfiguration];

    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 2);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertLessThanOrEqual(store.fetchState.nextAllowedFetchAt.timeIntervalSinceNow, 0, @"no wait starts");
}
- (void)testNextErrorAfterANoInternetErrorFetchesAgain {
    // Once the internet is back, the next error fetches straight away, in this run or after a relaunch.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.networkUnavailable = YES;
    service.response = response;
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertEqual(service.requestCount, 1);

    service.response = [self successResponseWithTag:@"v1"];
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"v1");
    XCTAssertEqual(service.requestCount, 2);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 0);

    BSGInMemoryRemoteConfigStore *relaunchStore = [BSGInMemoryRemoteConfigStore new];
    BSGRecordingRemoteConfigService *firstService = [BSGRecordingRemoteConfigService new];
    firstService.response = response;
    [[self enabledHandlerWithService:firstService store:relaunchStore] currentConfiguration];
    BSGRecordingRemoteConfigService *secondService = [BSGRecordingRemoteConfigService new];
    [[self enabledHandlerWithService:secondService store:relaunchStore] currentConfiguration];
    XCTAssertEqual(secondService.requestCount, 1);
    XCTAssertEqual(relaunchStore.fetchState.fetchFailureCount, 0);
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
- (void)testShortLifetimePaddingDefaultsToSixtySecondsAndIsCopied {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    XCTAssertEqual(configuration.remoteConfigShortLifetimePadding, 60);
    configuration.remoteConfigShortLifetimePadding = 7;
    XCTAssertEqual(((BugsnagConfiguration *)[configuration copy]).remoteConfigShortLifetimePadding, 7);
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
    return [self failureWithoutResponseWithCode:NSURLErrorNetworkConnectionLost];
}
- (BSGRemoteConfigServiceResponse *)failureWithoutResponseWithCode:(NSInteger)code {
    BSGRemoteConfigServiceResponse *response = BSGResponseWithType(BSGRemoteConfigServiceResponseTypeError);
    response.error = [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil];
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
- (void)testNetworkLostDuringRequestIsAFailureAndStartsTheCooldown {
    // The request is sent while online; the phone then loses Wi-Fi before the answer arrives.
    for (NSNumber *code in @[@(NSURLErrorNetworkConnectionLost), @(NSURLErrorTimedOut)]) {
        BSGHookedRemoteConfigService *service = [BSGHookedRemoteConfigService new];
        service.response = [self failureWithoutResponseWithCode:code.integerValue];
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
        __block BOOL offline = NO;
        handler.isDeviceOffline = ^{ return offline; };
        // Sent while online; Wi-Fi is lost before the answer arrives.
        service.beforeCompletion = ^(NSUInteger requestNumber) { offline = YES; };

        NSDate *beforeRequest = [NSDate date];
        XCTAssertNil([handler currentConfiguration]);
        XCTAssertEqual(service.requestCount, 1, @"%@", code);
        XCTAssertEqual(store.fetchState.fetchFailureCount, 1, @"%@", code);
        XCTAssertFalse(store.fetchState.attemptInProgress, @"%@", code);
        XCTAssertFalse(handler.isLoadingRemoteConfig, @"%@", code);
        [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:[NSDate date]];

        // Back online, errors during the cooldown send no request.
        offline = NO;
        service.response = [self successResponseWithTag:@"v1"];
        XCTAssertNil([handler currentConfiguration]);
        XCTAssertEqual(service.requestCount, 1, @"%@", code);
    }
}
- (void)testFailureWithoutResponseWhileStillOnlineStartsTheCooldownStraightAway {
    for (NSNumber *code in @[@(NSURLErrorNetworkConnectionLost), @(NSURLErrorTimedOut), @(NSURLErrorCannotFindHost),
                             @(NSURLErrorCannotConnectToHost)]) {
        BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
        service.response = [self failureWithoutResponseWithCode:code.integerValue];
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];

        NSDate *beforeRequest = [NSDate date];
        [handler currentConfiguration];
        // Recorded as soon as the request fails: no later re-check of the network.
        XCTAssertEqual(store.fetchState.fetchFailureCount, 1, @"%@", code);
        XCTAssertFalse(store.fetchState.attemptInProgress, @"%@", code);
        XCTAssertFalse(handler.isLoadingRemoteConfig, @"%@", code);
        [self assertCooldownOfStore:store isBetween:7.5 * Minute and:15 * Minute since:beforeRequest until:[NSDate date]];
        [handler currentConfiguration];
        XCTAssertEqual(service.requestCount, 1, @"%@: the cooldown stops another request", code);
    }
}
- (void)testOfflineErrorCodeWhileDeviceIsOfflineStartsNoCooldown {
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    BSGRemoteConfigServiceResponse *response = [self failureWithoutResponseWithCode:NSURLErrorNotConnectedToInternet];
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
    // The request was never sent, so no wait: no request is sent while offline, and the first error back online fetches.
    XCTAssertNil(store.fetchState.nextAllowedFetchAt);
    XCTAssertFalse(store.fetchState.attemptInProgress);
    XCTAssertFalse(handler.isLoadingRemoteConfig);
}
- (void)testFlakyNetworkDropsDuringRequestsBackOff {
    // A flaky network repeats "request sent, network drops, back online, error". The first drop starts the
    // cooldown, so the following cycles send nothing.
    BSGRecordingRemoteConfigService *service = [BSGRecordingRemoteConfigService new];
    service.response = [self failureWithoutResponseWithCode:NSURLErrorNetworkConnectionLost];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self enabledHandlerWithService:service store:store];
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };

    for (int cycle = 0; cycle < 5; cycle++) {
        offline = NO;
        [handler currentConfiguration];
        offline = YES;
        [handler currentConfiguration];
    }
    XCTAssertEqual(service.requestCount, 1);
    XCTAssertEqual(store.fetchState.fetchFailureCount, 1);
    XCTAssertFalse(store.fetchState.attemptInProgress);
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
- (void)testFetchTimeIsSaved {
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{} eTag:@"v1" expiryDate:[NSDate dateWithTimeIntervalSinceNow:Hour]];
    config.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:-Hour];
    XCTAssertNotNil([self.store saveConfiguration:config]);
    XCTAssertEqualWithAccuracy([self.store loadConfiguration].fetchedAt.timeIntervalSinceNow, -Hour, 1);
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
@property (nonatomic) NSUInteger requestCount;
/// Called with the request's number before it is answered, to change the answer per request.
@property (nonatomic, copy) void (^onRequest)(NSUInteger requestNumber, BSGRemoteConfigSessionMock *session);
@end
@implementation BSGRemoteConfigSessionMock
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
                            completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    self.lastRequest = request;
    self.requestCount++;
    if (self.onRequest) { self.onRequest(self.requestCount, self); }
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
    [service loadRemoteConfigWithETag:tag completion:^(BSGRemoteConfigServiceResponse *response) {
        result = response;
    }];
    return result;
}
- (void)testRequestUsesTimeoutAndSendsAnETagOnlyWhenOneIsCached {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(session.lastRequest.timeoutInterval, 30);
    XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"nothing cached, no ETag");
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess);

    for (NSString *blank in @[@"", @"  ", @"\"v1\"\r\nX-Injected: 1", @"\"v\t1\""]) {
        [self responseForSession:session tag:blank];
        XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"]);
    }
    [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1\"");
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
- (void)testServiceUnavailableIsAFailureWhateverItsRetryAfter {
    for (NSString *retryAfter in @[@"120", @"3600", @"Wed, 21 Oct 2026 07:28:00 GMT"]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 503;
        session.headers = @{@"Retry-After": retryAfter};
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", retryAfter);
        XCTAssertFalse(response.networkUnavailable, @"%@", retryAfter);
    }
}
- (void)testOfflineErrorsAreReportedAsNetworkUnavailable {
    for (NSNumber *code in @[@(NSURLErrorNotConnectedToInternet), @(NSURLErrorInternationalRoamingOff), @(NSURLErrorDataNotAllowed)]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.error = [NSError errorWithDomain:NSURLErrorDomain code:code.integerValue userInfo:nil];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", code);
        XCTAssertTrue(response.networkUnavailable, @"%@", code);
    }
}
- (void)testTimeoutAndServerUnreachableAreFailures {
    for (NSNumber *code in @[@(NSURLErrorTimedOut), @(NSURLErrorCannotConnectToHost), @(NSURLErrorNetworkConnectionLost)]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.error = [NSError errorWithDomain:NSURLErrorDomain code:code.integerValue userInfo:nil];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", code);
        // The request was sent, so even a connection lost because the device went offline is a failure.
        XCTAssertFalse(response.networkUnavailable, @"%@", code);
    }
}
- (void)testClientErrorIsReportedAsFailure {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 404;
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertFalse(response.networkUnavailable);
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
    [service loadRemoteConfigWithETag:tag completion:^(BSGRemoteConfigServiceResponse *response) {
        result = response;
    }];
    return result;
}
- (void)testMissingOrInvalidMaxAgeIsAFailure {
    // Every 200 must say how long its config lasts. 0 is valid; anything that is not a non-negative number is not.
    NSArray *cacheControls = @[[NSNull null], @"", @"no-cache", @"no-store", @"public", @"max-age=", @"max-age=-5",
                               @"max-age=abc", @"max-age=10s", @"max-age=1e999", @"s-maxage=60", @"max-age",
                               @"maxage=60"];
    for (id cacheControl in cacheControls) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = [cacheControl isKindOfClass:[NSString class]]
            ? @{@"ETag": @"\"v1\"", @"Cache-Control": cacheControl} : @{@"ETag": @"\"v1\""};
        session.body = [@"{\"discardRules\":[{\"matchType\":\"ALL\"}]}" dataUsingEncoding:NSUTF8StringEncoding];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"Cache-Control: %@", cacheControl);
        XCTAssertNil(response.configuration, @"Cache-Control: %@", cacheControl);
        XCTAssertFalse(response.networkUnavailable, @"Cache-Control: %@", cacheControl);
    }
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
- (void)testEmptySuccessBodyWithoutETagIsInvalid {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"Cache-Control": @"max-age=60"};
    XCTAssertEqual([self responseForSession:session tag:nil].type, BSGRemoteConfigServiceResponseTypeError);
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
    // config that replaces the cached rules. It is a failure like any other lost connection.
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v2\"", @"Cache-Control": @"max-age=604800"};
    session.errorAfterHeaders = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertNil(response.configuration);
    XCTAssertFalse(response.networkUnavailable);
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
- (void)testETagIsTrimmed {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 200;
    session.headers = @{@"ETag": @"  \"v1\"  ", @"Cache-Control": @"max-age=3600"};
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
        NSDate *after = [NSDate date];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess, @"Cache-Control: %@", cacheControl);
        // Exactly max-age: no shortening and no padding above 60 seconds.
        XCTAssertGreaterThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:before], 3600, @"%@", cacheControl);
        XCTAssertLessThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:after], 3600, @"%@", cacheControl);
    }
}
- (void)testMaxAgeParsing {
    XCTAssertEqual([BSGRemoteConfigService maxAgeFromCacheControl:@"max-age=0"], 0);
    XCTAssertEqual([BSGRemoteConfigService maxAgeFromCacheControl:@"max-age=0.5"], 0.5);
    XCTAssertEqual([BSGRemoteConfigService maxAgeFromCacheControl:@" max-age = \"86400\" "], 86400);
    XCTAssertEqual([BSGRemoteConfigService maxAgeFromCacheControl:@"no-cache, max-age=60"], 60);
    // The first max-age wins.
    XCTAssertEqual([BSGRemoteConfigService maxAgeFromCacheControl:@"max-age=60, max-age=120"], 60);
    for (NSString *invalid in @[@"", @"no-cache", @"max-age=", @"max-age=-1", @"max-age=abc", @"max-age=10s",
                                @"max-age=1e999", @"max-age=nan", @"s-maxage=60", @"max-age"]) {
        XCTAssertLessThan([BSGRemoteConfigService maxAgeFromCacheControl:invalid], 0, @"%@", invalid);
    }
    XCTAssertLessThan([BSGRemoteConfigService maxAgeFromCacheControl:nil], 0);
}
- (BSGRemoteConfigService *)serviceWithShortLifetimePadding:(NSTimeInterval)padding {
    BSGTestRemoteConfigConfiguration *configuration =
        [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.remoteConfigShortLifetimePadding = padding;
    return [BSGRemoteConfigService serviceWithSession:[NSURLSession sharedSession] configuration:configuration
                                             notifier:[BugsnagNotifier new] device:[BugsnagDevice new] app:[BugsnagApp new]];
}
- (void)testLifetimeForMaxAge {
    BSGRemoteConfigService *service = [self serviceWithShortLifetimePadding:60];
    // max-age 0: a random 60 to 120 seconds.
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:0], 60);
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:0.5], 90);
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:1], 120);
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:-1], 60, @"fractions are clamped");
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:2], 120, @"fractions are clamped");
    // Above 0 and up to 60 seconds: 60 seconds are added, whatever the random fraction.
    XCTAssertEqual([service lifetimeForMaxAge:0.5 randomFraction:1], 60.5);
    XCTAssertEqual([service lifetimeForMaxAge:1 randomFraction:0], 61);
    XCTAssertEqual([service lifetimeForMaxAge:30 randomFraction:0.5], 90);
    XCTAssertEqual([service lifetimeForMaxAge:60 randomFraction:1], 120);
    // Longer: exactly max-age, with no upper limit and no shortening.
    XCTAssertEqual([service lifetimeForMaxAge:61 randomFraction:1], 61);
    XCTAssertEqual([service lifetimeForMaxAge:3600 randomFraction:1], 3600);
    XCTAssertEqual([service lifetimeForMaxAge:30 * 24 * 60 * 60 randomFraction:1], 30 * 24 * 60 * 60);
}
- (void)testLifetimeForMaxAgeWithoutPaddingKeepsShortMaxAges {
    // What the Maze Runner fixtures use, so their configs can expire within a few seconds.
    BSGRemoteConfigService *service = [self serviceWithShortLifetimePadding:0];
    XCTAssertEqual([service lifetimeForMaxAge:0 randomFraction:1], 0);
    XCTAssertEqual([service lifetimeForMaxAge:4 randomFraction:1], 4);
    XCTAssertEqual([service lifetimeForMaxAge:3600 randomFraction:1], 3600);
}
- (void)testMaxAgeZeroIsASuccessThatLastsSixtyToOneHundredAndTwentySeconds {
    NSMutableSet *lifetimes = [NSMutableSet set];
    for (int i = 0; i < 20; i++) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=0"};
        session.body = [@"{\"discardRules\":[{\"matchType\":\"ALL\"}]}" dataUsingEncoding:NSUTF8StringEncoding];
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        NSDate *after = [NSDate date];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess);
        XCTAssertEqual(response.configuration.discardRules.count, 1, @"the config is used");
        XCTAssertGreaterThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:before], 60);
        XCTAssertLessThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:after], 120);
        [lifetimes addObject:@((NSInteger)[response.configuration.expiryDate timeIntervalSinceDate:before])];
    }
    // Devices that fetch at the same moment do not all expire at the same moment.
    XCTAssertGreaterThan(lifetimes.count, 1);
}
- (void)testShortAndLongMaxAgesFromTheServer {
    NSDictionary<NSString *, NSNumber *> *lifetimes = @{@"max-age=30": @90, @"max-age=60": @120, @"max-age=61": @61,
                                                        @"max-age=2592000": @2592000};
    for (NSString *cacheControl in lifetimes) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 200;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": cacheControl};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        NSDate *after = [NSDate date];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeSuccess, @"%@", cacheControl);
        XCTAssertGreaterThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:before],
                                    lifetimes[cacheControl].doubleValue, @"%@", cacheControl);
        XCTAssertLessThanOrEqual([response.configuration.expiryDate timeIntervalSinceDate:after],
                                 lifetimes[cacheControl].doubleValue, @"%@", cacheControl);
    }
}
- (void)testNotModifiedWhenNoETagWasSentHasNothingToKeep {
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
    XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError);
    XCTAssertTrue(response.notModifiedWithoutCachedConfig);
    XCTAssertNil(response.configuration);
    XCTAssertFalse(response.networkUnavailable);
}
- (void)testNotModifiedConfirmingTheSentETagKeepsTheCachedConfig {
    for (NSString *etag in @[@"\"v1\"", @"W/\"v1\"", @" \"v1\" "]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 304;
        session.headers = @{@"ETag": etag, @"Cache-Control": @"max-age=3600"};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified, @"%@", etag);
        XCTAssertEqualObjects(response.configurationTag, @"\"v1\"", @"%@", etag);
        XCTAssertNil(response.configuration);
        XCTAssertEqualWithAccuracy([response.expiryDate timeIntervalSinceDate:before], 3600, 2, @"%@", etag);
    }
}
- (void)testNotModifiedLifetimeFollowsTheMaxAgeRules {
    NSDictionary<NSString *, NSArray<NSNumber *> *> *expected = @{
        @"max-age=0": @[@60, @120], @"max-age=30": @[@90, @90], @"max-age=60": @[@120, @120], @"max-age=61": @[@61, @61],
    };
    for (NSString *cacheControl in expected) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 304;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": cacheControl};
        NSDate *before = [NSDate date];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
        NSDate *after = [NSDate date];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeNotModified, @"%@", cacheControl);
        XCTAssertGreaterThanOrEqual([response.expiryDate timeIntervalSinceDate:before], expected[cacheControl][0].doubleValue - 0.01, @"%@", cacheControl);
        XCTAssertLessThanOrEqual([response.expiryDate timeIntervalSinceDate:after], expected[cacheControl][1].doubleValue + 0.01, @"%@", cacheControl);
    }
}
- (void)testNotModifiedThatDoesNotConfirmTheSentETagIsAFailure {
    NSArray<NSDictionary *> *headers = @[
        @{@"ETag": @"\"v2\"", @"Cache-Control": @"max-age=3600"},   // another version
        @{@"Cache-Control": @"max-age=3600"},                       // no ETag
        @{@"ETag": @"", @"Cache-Control": @"max-age=3600"},         // blank ETag
        @{@"ETag": @"\"v1\""},                                      // no max-age
        @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=abc"},    // invalid max-age
        @{@"ETag": @"\"v1\"", @"Cache-Control": @"no-cache"},
    ];
    for (NSDictionary *header in headers) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 304;
        session.headers = header;
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:@"\"v1\""];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", header);
        XCTAssertFalse(response.notModifiedWithoutCachedConfig, @"%@", header);
        XCTAssertNil(response.expiryDate, @"%@", header);
    }
}
- (void)testStatusesOtherThanOKAreFailures {
    for (NSNumber *status in @[@201, @204, @206, @301, @304, @400, @401, @403, @404, @429, @500, @502, @503, @504]) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = status.integerValue;
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
        session.body = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
        BSGRemoteConfigServiceResponse *response = [self responseForSession:session tag:nil];
        XCTAssertEqual(response.type, BSGRemoteConfigServiceResponseTypeError, @"%@", status);
        XCTAssertNil(response.configuration, @"%@", status);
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

#pragma mark - End to end (real service and handler, mocked network)

/// Counts the requests a real service sends through the mocked session.
- (BSGRemoteConfigHandler *)endToEndHandlerWithSession:(BSGRemoteConfigSessionMock *)session
                                                 store:(BSGRemoteConfigStore *)store {
    BSGTestRemoteConfigConfiguration *configuration =
        [[BSGTestRemoteConfigConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.testConfigurationURL = [NSURL URLWithString:@"https://example.com/config"];
    configuration.appVersion = @"1.0";
    configuration.bundleVersion = BSGTestBundleVersion;
    configuration.remoteConfigFirstFetchJitter = 0;
    BSGRemoteConfigService *service = [BSGRemoteConfigService serviceWithSession:(NSURLSession *)session
                                                                   configuration:configuration
                                                                        notifier:[BugsnagNotifier new]
                                                                          device:[BugsnagDevice new]
                                                                             app:[BugsnagApp new]];
    BSGRemoteConfigHandler *handler = [BSGRemoteConfigHandler handlerWithService:service store:store configuration:configuration];
    handler.isDeviceOffline = ^{ return NO; };
    handler.completionQueue = nil;
    return handler;
}
- (void)waitFor:(NSTimeInterval)seconds {
    XCTestExpectation *expectation = [self expectationWithDescription:@"wait"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [expectation fulfill]; });
    [self waitForExpectations:@[expectation] timeout:seconds + 5];
}

- (BSGRemoteConfiguration *)allRulesConfigWithTag:(NSString *)tag expiringIn:(NSTimeInterval)seconds {
    BSGRemoteConfiguration *config = [BSGRemoteConfiguration configFromJson:@{@"discardRules": @[@{@"matchType": @"ALL"}]}
                                                                       eTag:tag
                                                                 expiryDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
    config.fetchedAt = [NSDate dateWithTimeIntervalSinceNow:MIN(0, seconds) - 60];
    return config;
}
- (BSGEventDiscardProcessor *)processorForHandler:(BSGRemoteConfigHandler *)handler {
    BSGEventDiscardProcessor *processor = [BSGEventDiscardProcessor new];
    processor.source = [BSGEventDiscardRulesetSource sourceWithRemoteConfigHandler:handler
                                                                discardRuleFactory:[BSGEventDiscardRuleFactory new]];
    return processor;
}

- (void)testNotModifiedAfterExpiryKeepsTheCachedConfig {
    // v1 drops every event. It expires; the request says "I have v1" and the service answers 304 for v1.
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self allRulesConfigWithTag:@"\"v1\"" expiringIn:0.5];
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];
    // Holds the answer, as a real network would, to check what applies while the request is in flight.
    dispatch_queue_t queue = dispatch_queue_create("com.bugsnag.test.remote-config-304", DISPATCH_QUEUE_SERIAL);
    handler.completionQueue = queue;
    dispatch_suspend(queue);
    BSGEventDiscardProcessor *processor = [self processorForHandler:handler];
    NSDictionary *event = @{@"exceptions": @[@{@"errorClass": @"E", @"message": @"m"}]};

    XCTAssertTrue([processor shouldDiscardEvent:event], @"v1 applies while valid");
    XCTAssertEqual(session.requestCount, 0);

    [self waitFor:0.8];
    // Expired: v1's rules stop, and this error fetches with v1's ETag.
    XCTAssertFalse([processor shouldDiscardEvent:event], @"no old rules while the request is in flight");
    XCTAssertEqual(session.requestCount, 1);
    XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1\"");
    XCTAssertEqual(store.configuration.expiryDate.timeIntervalSince1970, 0,
                   @"the kept file can never look valid again, even with the clock set back");
    XCTAssertFalse([processor shouldDiscardEvent:event]);

    // The 304 confirms v1: its rules apply again for the 304's max-age, with no failure and no cooldown.
    NSDate *beforeAnswer = [NSDate date];
    dispatch_resume(queue);
    dispatch_sync(queue, ^{});
    XCTAssertTrue([processor shouldDiscardEvent:event]);
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(current.configurationTag, @"\"v1\"");
    XCTAssertEqual(current.discardRules.count, 1u);
    XCTAssertEqualWithAccuracy([current.expiryDate timeIntervalSinceDate:beforeAnswer], 3600, 2);
    XCTAssertEqualWithAccuracy([store.configuration.expiryDate timeIntervalSinceDate:beforeAnswer], 3600, 2, @"saved");
    BSGRemoteConfigFetchState *state = [store fetchState];
    XCTAssertEqual(state.fetchFailureCount, 0);
    XCTAssertNil(state.nextAllowedFetchAt);
    XCTAssertFalse(state.attemptInProgress);
    XCTAssertEqual(session.requestCount, 1);
}

- (void)testNotModifiedResetsThePreviousFailures {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    store.configuration = [self allRulesConfigWithTag:@"\"v1\"" expiringIn:-60];
    [store setFetchStateWithAppVersion:@"1.0" failureCount:3 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=0"};
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];

    NSDate *before = [NSDate date];
    BSGRemoteConfiguration *current = [handler currentConfiguration];
    XCTAssertEqualObjects(current.configurationTag, @"\"v1\"");
    NSTimeInterval lifetime = [current.expiryDate timeIntervalSinceDate:before];
    XCTAssertGreaterThanOrEqual(lifetime, 60 - 1, @"max-age=0 lasts 60 to 120 seconds");
    XCTAssertLessThanOrEqual(lifetime, 120 + 1);
    XCTAssertEqual([store fetchState].fetchFailureCount, 0);
    XCTAssertNil([store fetchState].nextAllowedFetchAt);
}

- (void)testNotModifiedThatDoesNotConfirmTheCachedConfigStartsTheCooldown {
    NSArray<NSDictionary *> *headers = @[
        @{@"ETag": @"\"v2\"", @"Cache-Control": @"max-age=3600"},
        @{@"Cache-Control": @"max-age=3600"},
        @{@"ETag": @"\"v1\""},
        @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=abc"},
    ];
    NSDictionary *event = @{@"exceptions": @[@{@"errorClass": @"E", @"message": @"m"}]};
    for (NSDictionary *header in headers) {
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        store.configuration = [self allRulesConfigWithTag:@"\"v1\"" expiringIn:-60];
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        session.statusCode = 304;
        session.headers = header;
        BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];
        BSGEventDiscardProcessor *processor = [self processorForHandler:handler];

        NSDate *beforeRequest = [NSDate date];
        XCTAssertFalse([processor shouldDiscardEvent:event], @"%@", header);
        XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1\"", @"%@", header);
        BSGRemoteConfigFetchState *state = [store fetchState];
        XCTAssertEqual(state.fetchFailureCount, 1, @"%@", header);
        NSTimeInterval wait = [state.nextAllowedFetchAt timeIntervalSinceDate:beforeRequest];
        XCTAssertGreaterThanOrEqual(wait, 7.5 * 60 - 1, @"%@", header);
        XCTAssertLessThanOrEqual(wait, 15 * 60 + 1, @"%@", header);

        // During the cooldown: no request, and v1's rules never come back.
        for (int i = 0; i < 20; i++) {
            XCTAssertFalse([processor shouldDiscardEvent:event], @"%@", header);
            XCTAssertNil([handler currentConfiguration], @"%@", header);
        }
        XCTAssertEqual(session.requestCount, 1, @"%@", header);
        XCTAssertEqual(store.configuration.expiryDate.timeIntervalSince1970, 0, @"%@", header);

        // A relaunch after the cooldown still asks about v1, and never applies it without a confirming 304.
        [store setFetchStateWithAppVersion:@"1.0" failureCount:1 nextAllowedFetchAt:[NSDate dateWithTimeIntervalSinceNow:-1] attemptInProgress:NO];
        session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
        BSGRemoteConfigHandler *relaunched = [self endToEndHandlerWithSession:session store:store];
        XCTAssertEqualObjects([relaunched currentConfiguration].configurationTag, @"\"v1\"", @"%@", header);
        XCTAssertEqualObjects([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"], @"\"v1\"", @"%@", header);
        XCTAssertEqual(session.requestCount, 2, @"%@", header);
    }
}

- (void)testNotModifiedWithNothingCachedRetriesOnceThenStartsTheCooldown {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];

    NSDate *beforeRequest = [NSDate date];
    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"]);
    // Errors while the retry waits send nothing.
    [handler currentConfiguration];
    [self waitFor:0.5];
    XCTAssertEqual(session.requestCount, 2, @"exactly one retry");
    XCTAssertNil([session.lastRequest valueForHTTPHeaderField:@"If-None-Match"]);
    BSGRemoteConfigFetchState *state = [store fetchState];
    XCTAssertEqual(state.fetchFailureCount, 1);
    XCTAssertFalse(state.attemptInProgress);
    NSTimeInterval wait = [state.nextAllowedFetchAt timeIntervalSinceDate:beforeRequest];
    XCTAssertGreaterThanOrEqual(wait, 7.5 * 60 - 1);
    XCTAssertLessThanOrEqual(wait, 15 * 60 + 2);

    for (int i = 0; i < 20; i++) {
        XCTAssertNil([handler currentConfiguration]);
    }
    [self waitFor:0.3];
    XCTAssertEqual(session.requestCount, 2, @"no more requests during the cooldown");
}

- (void)testNotModifiedWithNothingCachedThenAFullConfigOnTheRetry {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.onRequest = ^(NSUInteger requestNumber, BSGRemoteConfigSessionMock *mock) {
        mock.statusCode = requestNumber == 1 ? 304 : 200;
        mock.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    };
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];

    XCTAssertNil([handler currentConfiguration]);
    [self waitFor:0.5];
    XCTAssertEqual(session.requestCount, 2);
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"\"v1\"");
    XCTAssertEqual([store fetchState].fetchFailureCount, 0);
    XCTAssertNil([store fetchState].nextAllowedFetchAt);
}

- (void)testRetryAfterNotModifiedIsSkippedWhileOffline {
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.statusCode = 304;
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];
    __block BOOL offline = NO;
    handler.isDeviceOffline = ^{ return offline; };
    session.onRequest = ^(NSUInteger requestNumber, BSGRemoteConfigSessionMock *mock) { offline = YES; };

    XCTAssertNil([handler currentConfiguration]);
    [self waitFor:0.5];
    // Offline when the retry is due: nothing is sent and nothing is counted; the next error once online fetches.
    XCTAssertEqual(session.requestCount, 1);
    XCTAssertEqual([store fetchState].fetchFailureCount, 0);
    XCTAssertFalse([store fetchState].attemptInProgress, @"a relaunch must not count the skipped retry as a failure");
    offline = NO;
    session.onRequest = nil;
    session.statusCode = 200;
    session.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=3600"};
    XCTAssertEqualObjects([handler currentConfiguration].configurationTag, @"\"v1\"");
}

- (void)testNoFailureIsRetriedStraightAway {
    // Each failure starts the cooldown, so 20 errors in a row send exactly one request. (A 304 with nothing cached
    // is retried once; see testNotModifiedWithNothingCachedRetriesOnceThenStartsTheCooldown.)
    NSArray<void (^)(BSGRemoteConfigSessionMock *)> *failures = @[
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 400; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 429; m.headers = @{@"Retry-After": @"1"}; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 500; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 503; m.headers = @{@"Retry-After": @"0"}; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 200; m.headers = @{@"Cache-Control": @"max-age=60"}; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 200; m.headers = @{@"ETag": @"\"v1\""}; },
        ^(BSGRemoteConfigSessionMock *m) { m.statusCode = 200; m.headers = @{@"ETag": @"\"v1\"", @"Cache-Control": @"max-age=60"};
                                            m.body = [@"[1]" dataUsingEncoding:NSUTF8StringEncoding]; },
        ^(BSGRemoteConfigSessionMock *m) { m.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]; },
        ^(BSGRemoteConfigSessionMock *m) { m.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil]; },
        ^(BSGRemoteConfigSessionMock *m) { m.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotFindHost userInfo:nil]; },
    ];
    for (NSUInteger i = 0; i < failures.count; i++) {
        BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
        failures[i](session);
        BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
        BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];

        XCTAssertNil([handler currentConfiguration], @"failure %lu", (unsigned long)i);
        XCTAssertNotNil(session.lastRequest, @"failure %lu", (unsigned long)i);
        session.lastRequest = nil;
        for (int error = 0; error < 20; error++) {
            XCTAssertNil([handler currentConfiguration], @"failure %lu", (unsigned long)i);
        }
        XCTAssertNil(session.lastRequest, @"failure %lu: no second request", (unsigned long)i);
        XCTAssertEqual([store fetchState].fetchFailureCount, 1, @"failure %lu", (unsigned long)i);
        XCTAssertGreaterThan([store fetchState].nextAllowedFetchAt.timeIntervalSinceNow, 7 * 60, @"failure %lu", (unsigned long)i);
    }
}

- (void)testNoInternetIsNeverRetriedWithoutANewError {
    // Not a failure, but nothing retries it by itself: only the next error sends a request.
    BSGRemoteConfigSessionMock *session = [BSGRemoteConfigSessionMock new];
    session.error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
    BSGInMemoryRemoteConfigStore *store = [BSGInMemoryRemoteConfigStore new];
    BSGRemoteConfigHandler *handler = [self endToEndHandlerWithSession:session store:store];

    XCTAssertNil([handler currentConfiguration]);
    XCTAssertNotNil(session.lastRequest);
    session.lastRequest = nil;
    [self waitFor:1.0];
    XCTAssertNil(session.lastRequest, @"no request without a new error");
    XCTAssertEqual([store fetchState].fetchFailureCount, 0);
    XCTAssertNil([store fetchState].nextAllowedFetchAt);
}
@end
