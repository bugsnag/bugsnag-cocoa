//
//  BSGEventUploadOperationTests.m
//  Bugsnag
//
//  Copyright © 2026 Bugsnag Inc. All rights reserved.
//

#import "BSGTestCase.h"

#import <Bugsnag/Bugsnag.h>

#import "BSGEventUploadKSCrashReportOperation.h"
#import "BSGEventUploadObjectOperation.h"
#import "BSGJSONSerialization.h"
#import "BugsnagEvent+Private.h"
#import "BugsnagInternals.h"
#import "BugsnagTestConstants.h"
#import "URLSessionMock.h"

@interface BSGEventUploadOperationTests : BSGTestCase <BSGEventUploadOperationDelegate>

@property (nonatomic) BugsnagConfiguration *configuration;
@property (nonatomic) BugsnagNotifier *notifier;
@property (nonatomic) NSDictionary *sentPayload;
@property (nonatomic) NSDictionary *storedPayload;
/// When NO, the operation goes on to make a request through `configuration.session`.
@property (nonatomic) BOOL discardBeforeSending;

@end

@implementation BSGEventUploadOperationTests

- (void)setUp {
    [super setUp];
    self.configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    self.notifier = [[BugsnagNotifier alloc] init];
    self.sentPayload = nil;
    self.storedPayload = nil;
    self.discardBeforeSending = YES;
}

#pragma mark - BSGEventUploadOperationDelegate

- (NSString *)storeEventPayload:(NSDictionary *)eventPayload {
    // Called when delivery fails and the event is kept for a retry.
    self.storedPayload = eventPayload;
    return @"";
}

- (BOOL)shouldDiscardEvent:(NSDictionary *)eventPayload {
    // Capture the payload that would be sent, and by default stop before any network request is made.
    self.sentPayload = eventPayload;
    return self.discardBeforeSending;
}

- (BOOL)isRemoteConfigEnabled {
    return NO;
}

#pragma mark - Helpers

- (BugsnagEvent *)eventWithUnhandled:(BOOL)unhandled handledCount:(NSUInteger)handled unhandledCount:(NSUInteger)unhandledCount {
    return [self eventWithUnhandled:unhandled overridden:NO handledCount:handled unhandledCount:unhandledCount];
}

/// `overridden` means an onCrashHandler or OnError callback already flipped `unhandled`, so the event was created with
/// the opposite value and the session counts already reflect `unhandled`.
- (BugsnagEvent *)eventWithUnhandled:(BOOL)unhandled overridden:(BOOL)overridden handledCount:(NSUInteger)handled unhandledCount:(NSUInteger)unhandledCount {
    BOOL createdAsUnhandled = overridden ? !unhandled : unhandled;
    NSMutableDictionary *severityReason = [@{@"type": createdAsUnhandled ? @"unhandledException" : @"handledException"} mutableCopy];
    if (overridden) {
        severityReason[@"unhandledOverridden"] = @YES;
    }
    return [[BugsnagEvent alloc] initWithJson:@{
        @"unhandled": @(unhandled),
        @"severity": unhandled ? @"error" : @"warning",
        @"severityReason": severityReason,
        @"exceptions": @[@{
            @"errorClass": @"Out Of Memory",
            @"message": @"The app was likely terminated by the operating system while in the foreground",
            @"type": @"cocoa",
            @"stacktrace": @[],
        }],
        @"session": @{
            @"id": @"123",
            @"startedAt": @"2026-11-16T12:00:00Z",
            @"events": @{@"handled": @(handled), @"unhandled": @(unhandledCount)},
        },
    }];
}

- (void)sendEvent:(BugsnagEvent *)event {
    BSGEventUploadObjectOperation *operation = [[BSGEventUploadObjectOperation alloc] initWithEvent:event delegate:self];
    [operation start];
    XCTAssertNotNil(self.sentPayload);
}

- (NSDictionary *)sentSessionEvents {
    return self.sentPayload[@"session"][@"events"];
}

#pragma mark - Tests

- (void)testOnSendErrorMarkingEventHandledUpdatesOverrideAndSessionCounts {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:YES handledCount:2 unhandledCount:1]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @3);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testOnSendErrorMarkingEventUnhandledUpdatesOverrideAndSessionCounts {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = YES;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:NO handledCount:1 unhandledCount:0]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @YES);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @0);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @1);
}

- (void)testOnSendErrorChangingAndRestoringUnhandledLeavesEventUnchanged {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = YES;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:YES handledCount:0 unhandledCount:1]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @YES);
    XCTAssertNil(self.sentPayload[@"severityReason"][@"unhandledOverridden"]);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @0);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @1);
}

- (void)testOnSendErrorMarkingEventHandledDoesNotUnderflowSessionCounts {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:YES handledCount:0 unhandledCount:0]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @0);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testOnSendErrorMovesOnlyThisEventsCountInBusySession {
    // The session already counts other events; only this event moves from unhandled to handled.
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:YES handledCount:3 unhandledCount:2]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @4);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @1);
}

- (void)testOnSendErrorMarkingEventHandledWithoutSessionUpdatesOverride {
    // Events sent while no session is running (autoTrackSessions off, or paused) have no session counts to move.
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    BugsnagEvent *event = [self eventWithUnhandled:YES handledCount:0 unhandledCount:1];
    event.session = nil;
    [self sendEvent:event];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertNil(self.sentPayload[@"session"]);
}

- (void)testOnSendErrorRestoringOriginalValueClearsOverride {
    // A crash that onCrashHandler marked handled, which OnSendError then marks unhandled again.
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = YES;
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:NO overridden:YES handledCount:1 unhandledCount:0]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @YES);
    XCTAssertNil(self.sentPayload[@"severityReason"][@"unhandledOverridden"]);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @0);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @1);
}

- (void)testOnSendErrorNotChangingOverriddenEventKeepsOverride {
    [self.configuration addOnSendErrorBlock:^BOOL(__unused BugsnagEvent *event) {
        return YES;
    }];

    [self sendEvent:[self eventWithUnhandled:NO overridden:YES handledCount:1 unhandledCount:0]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testOnSendErrorChangeIsKeptWhenCallbackThrows {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        @throw [NSException exceptionWithName:NSInternalInconsistencyException reason:@"Thrown by test" userInfo:nil];
    }];

    [self sendEvent:[self eventWithUnhandled:YES handledCount:0 unhandledCount:1]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testOnSendErrorReturningNoSendsNothing {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return NO;
    }];

    BugsnagEvent *event = [self eventWithUnhandled:YES handledCount:0 unhandledCount:1];
    [[[BSGEventUploadObjectOperation alloc] initWithEvent:event delegate:self] start];

    XCTAssertNil(self.sentPayload);
}

- (void)testRetriedEventIsStoredUnchangedAndMovesCountOnce {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    // First attempt: delivery fails with a retryable status, so the event is stored for a retry.
    URLSessionMock *URLSession = [[URLSessionMock alloc] init];
    NSURL *url = [NSURL URLWithString:@"https://notify.example.com"];
    [URLSession mockData:[NSData data]
                response:[[NSHTTPURLResponse alloc] initWithURL:url statusCode:500 HTTPVersion:@"1.1" headerFields:nil]
                   error:nil];
    self.configuration.session = (id)URLSession;
    self.discardBeforeSending = NO;

    BSGEventUploadObjectOperation *operation = [[BSGEventUploadObjectOperation alloc]
                                                initWithEvent:[self eventWithUnhandled:YES handledCount:0 unhandledCount:1]
                                                delegate:self];
    [self expectationForPredicate:[NSPredicate predicateWithFormat:@"isFinished == YES"] evaluatedWithObject:operation handler:nil];
    [operation start];
    [self waitForExpectationsWithTimeout:5 handler:nil];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);

    // The stored copy is the event as it was before OnSendError ran.
    XCTAssertNotNil(self.storedPayload);
    XCTAssertEqualObjects(self.storedPayload[@"unhandled"], @YES);
    XCTAssertNil(self.storedPayload[@"severityReason"][@"unhandledOverridden"]);
    XCTAssertEqualObjects(self.storedPayload[@"session"][@"events"][@"handled"], @0);
    XCTAssertEqualObjects(self.storedPayload[@"session"][@"events"][@"unhandled"], @1);

    // Retry: OnSendError runs again on the stored copy, and the count moves only once.
    self.discardBeforeSending = YES;
    self.sentPayload = nil;
    [self sendEvent:[[BugsnagEvent alloc] initWithJson:self.storedPayload]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

#pragma mark - Crash reports

/// Writes a copy of the KSCrashReport1 fixture with a session, as an `onCrashHandler` that set `unhandled` to
/// `crashHandlerUnhandled` would leave it (pass nil for a crash handler that didn't change it).
- (NSString *)crashReportFileWithCrashHandlerUnhandled:(nullable NSNumber *)crashHandlerUnhandled {
    NSString *fixture = [[NSBundle bundleForClass:[self class]] pathForResource:@"KSCrashReport1" ofType:@"json" inDirectory:@"Data"];
    NSMutableDictionary *report = [BSGJSONDictionaryFromFile(fixture, 0, nil) mutableCopy];
    NSMutableDictionary *user = [report[@"user_atcrash"] mutableCopy];
    // Session fields written by BSGSessionWriteCrashReport; unhandledCount already includes this crash.
    user[@"id"] = @"124";
    user[@"startedAt"] = @"2026-11-16T12:00:00Z";
    user[@"handledCount"] = @0;
    user[@"unhandledCount"] = @1;
    if (crashHandlerUnhandled) {
        user[@"unhandled"] = crashHandlerUnhandled;
    }
    report[@"user_atcrash"] = user;

    NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    XCTAssertTrue(BSGJSONWriteToFileAtomically(report, file, nil));
    [self addTeardownBlock:^{
        [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    }];
    return file;
}

- (void)sendCrashReport:(NSString *)file {
    BSGEventUploadKSCrashReportOperation *operation = [[BSGEventUploadKSCrashReportOperation alloc] initWithFile:file delegate:self];
    [operation start];
    XCTAssertNotNil(self.sentPayload);
}

- (void)testCrashMarkedHandledInOnSendErrorUpdatesOverrideAndSessionCounts {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = NO;
        return YES;
    }];

    [self sendCrashReport:[self crashReportFileWithCrashHandlerUnhandled:nil]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testCrashMarkedHandledInOnCrashHandlerIsUnchangedByOnSendError {
    [self.configuration addOnSendErrorBlock:^BOOL(__unused BugsnagEvent *event) {
        return YES;
    }];

    [self sendCrashReport:[self crashReportFileWithCrashHandlerUnhandled:@NO]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @NO);
    XCTAssertEqualObjects(self.sentPayload[@"severityReason"][@"unhandledOverridden"], @YES);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @1);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @0);
}

- (void)testCrashMarkedHandledInOnCrashHandlerThenUnhandledInOnSendErrorClearsOverride {
    [self.configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) {
        event.unhandled = YES;
        return YES;
    }];

    [self sendCrashReport:[self crashReportFileWithCrashHandlerUnhandled:@NO]];

    XCTAssertEqualObjects(self.sentPayload[@"unhandled"], @YES);
    XCTAssertNil(self.sentPayload[@"severityReason"][@"unhandledOverridden"]);
    XCTAssertEqualObjects(self.sentSessionEvents[@"handled"], @0);
    XCTAssertEqualObjects(self.sentSessionEvents[@"unhandled"], @1);
}

@end
