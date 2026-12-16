#import "BSGTestCase.h"

#import "BSGFileLocations.h"
#import "BSGRunContext.h"
#import "BSG_KSCrashState.h"
#import "BSG_KSSystemInfo.h"
#import "Bugsnag.h"
#import "BugsnagClient+Private.h"
#import "BugsnagConfiguration.h"
#import "BugsnagEvent+Private.h"
#import "BugsnagHandledState.h"
#import "BugsnagSystemState.h"
#import "BugsnagTestConstants.h"

#if BSG_HAVE_OOM_DETECTION
@interface BugsnagClient (BSGOutOfMemoryTests)
- (void)computeDidCrashLastLaunch;
@end

static NSString * const BSGSimulatorOOMDetectionVariable = @"BUGSNAG_SIMULATOR_OOM_DETECTION";

/// The previous run seen by -computeDidCrashLastLaunch in the tests below.
static struct BSGRunContext fakeLastRunContext;
#endif

@interface BSGOutOfMemoryTests : BSGTestCase
@end

@implementation BSGOutOfMemoryTests

- (BugsnagClient *)newClient {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
//    config.autoDetectErrors = NO;
    config.releaseStage = @"MagicalTestingTime";

    BugsnagClient *client = [[BugsnagClient alloc] initWithConfiguration:config];
    [client start];
    return client;
}

/**
 * Test that the generated OOM report values exist and are correct (where that can be tested)
 */
- (void)testOOMFieldsSetCorrectly {
    BugsnagClient *client = [self newClient];
    BugsnagSystemState *systemState = [client systemState];

    client.codeBundleId = @"codeBundleIdHere";
    // The update happens on a bg thread, so let it run.
    [NSThread sleepForTimeInterval:0.01f];

    NSDictionary *state = systemState.currentLaunchState;
    XCTAssertNotNil([state objectForKey:@"app"]);
    XCTAssertNotNil([state objectForKey:@"device"]);
    
    NSDictionary *app = [state objectForKey:@"app"];
    XCTAssertNotNil([app objectForKey:@"bundleVersion"]);
    XCTAssertNotNil([app objectForKey:@"id"]);
    XCTAssertNotNil([app objectForKey:@"version"]);
    XCTAssertNotNil([app objectForKey:@"name"]);
    XCTAssertEqualObjects([app valueForKey:@"codeBundleId"], @"codeBundleIdHere");
    XCTAssertEqualObjects([app valueForKey:@"releaseStage"], @"MagicalTestingTime");
    
    NSDictionary *device = [state objectForKey:@"device"];
    XCTAssertNotNil([device objectForKey:@"osName"]);
    XCTAssertNotNil([device objectForKey:@"osBuild"]);
    XCTAssertNotNil([device objectForKey:@"osVersion"]);
    XCTAssertNotNil([device objectForKey:@"id"]);
    XCTAssertNotNil([device objectForKey:@"model"]);
    XCTAssertNotNil([device objectForKey:@"simulator"]);
    XCTAssertNotNil([device objectForKey:@"wordSize"]);
    XCTAssertEqualObjects([device valueForKey:@"locale"], [[NSLocale currentLocale] localeIdentifier]);
}

-(void)testBadJSONData {
    NSString *stateFilePath = [BSGFileLocations current].systemState;
    NSError* error;
    [@"{1=\"a\"" writeToFile:stateFilePath atomically:YES encoding:NSUTF8StringEncoding error:&error];
    XCTAssertNil(error);

    // Should not crash
    [self newClient];
}

- (void)testLastLaunchTerminatedUnexpectedly {
    if (!bsg_runContext) {
        BSGRunContextInit(BSGFileLocations.current.runContext);
    }
    const struct BSGRunContext *oldContext = bsg_lastRunContext;
    struct BSGRunContext lastRunContext = *bsg_runContext;
    bsg_lastRunContext = &lastRunContext;

    // Debugger active
    
    lastRunContext.isDebuggerAttached = true;
    lastRunContext.isTerminating = true;
    lastRunContext.isForeground = true;
    lastRunContext.isActive = true;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = true;
    lastRunContext.isTerminating = true;
    lastRunContext.isForeground = false;
    lastRunContext.isActive = false;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = true;
    lastRunContext.isTerminating = false;
    lastRunContext.isForeground = true;
    lastRunContext.isActive = true;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = true;
    lastRunContext.isTerminating = false;
    lastRunContext.isForeground = false;
    lastRunContext.isActive = false;
    XCTAssertFalse(BSGRunContextWasKilled());

    // Debugger inactive

    lastRunContext.isDebuggerAttached = false;
    lastRunContext.isTerminating = true;
    lastRunContext.isForeground = true;
    lastRunContext.isActive = true;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = false;
    lastRunContext.isTerminating = true;
    lastRunContext.isForeground = false;
    lastRunContext.isActive = false;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = false;
    lastRunContext.isTerminating = false;
    lastRunContext.isForeground = true;
    lastRunContext.isActive = false;
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.isDebuggerAttached = false;
    lastRunContext.isTerminating = false;
    lastRunContext.isForeground = true;
    lastRunContext.isActive = true;
    XCTAssertTrue(BSGRunContextWasKilled());
    
    uuid_generate(lastRunContext.machoUUID);
    XCTAssertFalse(BSGRunContextWasKilled());
    uuid_copy(lastRunContext.machoUUID, bsg_runContext->machoUUID);
    
    strncpy(lastRunContext.bundleVersion, "999.99", sizeof(lastRunContext.bundleVersion));
    XCTAssertFalse(BSGRunContextWasKilled());

    lastRunContext.bootTime = 0;
    XCTAssertFalse(BSGRunContextWasKilled());
    lastRunContext.bootTime = bsg_runContext->bootTime;

    lastRunContext.isDebuggerAttached = false;
    lastRunContext.isTerminating = false;
    lastRunContext.isForeground = false;
    lastRunContext.isActive = false;
    XCTAssertFalse(BSGRunContextWasKilled());
    
    bsg_lastRunContext = oldContext;
}

#if BSG_HAVE_OOM_DETECTION

#pragma mark - Last launch classification (-computeDidCrashLastLaunch)

/// Starts a client, then runs -computeDidCrashLastLaunch again against a previous run that was killed while active in
/// the foreground, after `lastRun` (if given) has changed it. `config` (if given) changes the configuration first.
- (BugsnagClient *)clientAfterLastRun:(nullable void (^)(struct BSGRunContext *lastRun))lastRun
                               config:(nullable void (^)(BugsnagConfiguration *config))config {
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    if (config) {
        config(configuration);
    }
    BugsnagClient *client = [[BugsnagClient alloc] initWithConfiguration:configuration];
    // -start runs the same check against this test process's real last run, and sends any event it makes. Keep
    // simulator detection off until the fake last run is in place, so no real Out Of Memory event is made or sent.
    const char *detection = getenv(BSGSimulatorOOMDetectionVariable.UTF8String);
    NSString *detectionValue = detection ? @(detection) : nil;
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:nil];
    [client start];
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:detectionValue];

    // Nothing else may explain the termination: no crash or app hang from the last launch. The files are deleted as
    // the SDK itself does once it has read them. Test order does not matter: bsg_kscrashstate_Tests resets the crash
    // state in its -tearDown.
    XCTAssertFalse(bsg_kscrashstate_currentState()->crashedLastLaunch,
                   @"The crash state says the last launch crashed, so -computeDidCrashLastLaunch cannot reach the OOM check");
    unlink(BSGFileLocations.current.flagHandledCrash.fileSystemRepresentation);
    [NSFileManager.defaultManager removeItemAtPath:BSGFileLocations.current.appHangEvent error:nil];

    // A copy of this run matches its boot time, bundle version and executable UUID, as after a kill.
    fakeLastRunContext = *bsg_runContext;
    fakeLastRunContext.isDebuggerAttached = false;
    fakeLastRunContext.isLaunching = false;
    fakeLastRunContext.isForeground = true;
    fakeLastRunContext.isActive = true;
    fakeLastRunContext.isTerminating = false;
    fakeLastRunContext.thermalState = NSProcessInfoThermalStateNominal;
    if (lastRun) {
        lastRun(&fakeLastRunContext);
    }
    const struct BSGRunContext *originalLastRunContext = bsg_lastRunContext;
    bsg_lastRunContext = &fakeLastRunContext;
    [self addTeardownBlock:^{
        bsg_lastRunContext = originalLastRunContext;
    }];

    client.eventFromLastLaunch = nil;
    client.systemState.consecutiveLaunchCrashes = 0;
    [client computeDidCrashLastLaunch];
    return client;
}

- (void)assertOutOfMemoryEventFromLastLaunch:(BugsnagClient *)client {
    XCTAssertTrue(client.lastRunInfo.crashed);
    BugsnagEvent *event = client.eventFromLastLaunch;
    XCTAssertNotNil(event);
    XCTAssertEqualObjects(event.errors.firstObject.errorClass, @"Out Of Memory");
    XCTAssertTrue(event.unhandled);
    XCTAssertEqual(event.handledState.severityReasonType, LikelyOutOfMemory);
}

- (void)assertNothingFromLastLaunch:(BugsnagClient *)client {
    XCTAssertFalse(client.lastRunInfo.crashed);
    XCTAssertFalse(client.lastRunInfo.crashedDuringLaunch);
    XCTAssertNil(client.eventFromLastLaunch);
}

- (void)testKilledLastRunWithoutSimulatorVariable {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:nil];
    BugsnagClient *client = [self clientAfterLastRun:nil config:nil];
#if TARGET_OS_SIMULATOR
    // Off in the simulator unless the variable is set: same as before the variable existed.
    [self assertNothingFromLastLaunch:client];
#else
    [self assertOutOfMemoryEventFromLastLaunch:client];
#endif
}

- (void)testKilledLastRunWithSimulatorVariableIsOutOfMemory {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:nil config:nil];
    [self assertOutOfMemoryEventFromLastLaunch:client];
    XCTAssertFalse(client.lastRunInfo.crashedDuringLaunch);
    XCTAssertEqual(client.lastRunInfo.consecutiveLaunchCrashes, 0);
}

- (void)testOutOfMemoryWithOOMsDisabledCreatesNoEvent {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:nil config:^(BugsnagConfiguration *config) {
        config.enabledErrorTypes.ooms = NO;
    }];
    // Still counted as a crash, but not reported.
    XCTAssertTrue(client.lastRunInfo.crashed);
    XCTAssertNil(client.eventFromLastLaunch);
}

- (void)testCleanExitIsNotOutOfMemory {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:^(struct BSGRunContext *lastRun) {
        lastRun->isTerminating = true;
    } config:nil];
    [self assertNothingFromLastLaunch:client];
}

- (void)testKillWithDebuggerAttachedIsNotOutOfMemory {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:^(struct BSGRunContext *lastRun) {
        lastRun->isDebuggerAttached = true;
    } config:nil];
    [self assertNothingFromLastLaunch:client];
}

- (void)testKillInCriticalThermalStateIsThermalKillNotOutOfMemory {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:^(struct BSGRunContext *lastRun) {
        lastRun->thermalState = NSProcessInfoThermalStateCritical;
    } config:nil];
    XCTAssertTrue(client.lastRunInfo.crashed);
    XCTAssertEqualObjects(client.eventFromLastLaunch.errors.firstObject.errorClass, @"Thermal Kill");
    XCTAssertEqual(client.eventFromLastLaunch.handledState.severityReasonType, ThermalKill);
}

- (void)testOutOfMemoryDuringLaunchIsLaunchCrash {
    [self setEnvironmentVariable:BSGSimulatorOOMDetectionVariable value:@"1"];
    BugsnagClient *client = [self clientAfterLastRun:^(struct BSGRunContext *lastRun) {
        lastRun->isLaunching = true;
    } config:nil];
    [self assertOutOfMemoryEventFromLastLaunch:client];
    XCTAssertTrue(client.lastRunInfo.crashedDuringLaunch);
    XCTAssertEqual(client.lastRunInfo.consecutiveLaunchCrashes, 1);
}

#endif

@end
