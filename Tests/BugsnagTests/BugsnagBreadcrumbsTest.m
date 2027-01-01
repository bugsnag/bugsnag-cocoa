//
//  BugsnagBreadcrumbsTest.m
//  Bugsnag
//
//  Created by Delisa Mason on 9/16/15.
//
//

#import "BSGTestCase.h"

#import <fcntl.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

#import "BSGFileLocations.h"
#import "BSGUtils.h"
#import "BSG_KSJSONCodec.h"
#import "Bugsnag.h"
#import "BugsnagBreadcrumb+Private.h"
#import "BugsnagBreadcrumbs.h"
#import "BugsnagClient+Private.h"
#import "BugsnagTestConstants.h"
#import "BSGDefines.h"
#import "WriterTestsSupport.h"

#import <mach/mach_init.h>
#import <mach/thread_act.h>
#import <pthread.h>

// Defined in BSG_KSCrashReport.c
void bsg_kscrw_i_prepareReportWriter(BSG_KSCrashReportWriter *const writer, BSG_KSJSONEncodeContext *const context);

struct json_buffer {
    size_t length;
    char *buffer;
};

static int json_buffer_append(const char *data, size_t length, struct json_buffer *buffer) {
    memcpy(buffer->buffer + buffer->length, data, length);
    buffer->length += length;
    return BSG_KSJSON_OK;
}

static BugsnagBreadcrumb * WithBlock(void (^ block)(BugsnagBreadcrumb *breadcrumb)) {
    BugsnagBreadcrumb *breadcrumb = [BugsnagBreadcrumb new];
    block(breadcrumb);
    return breadcrumb;
}

static BugsnagBreadcrumb * WithMessage(NSString *message) {
    return WithBlock(^(BugsnagBreadcrumb *breadcrumb) {
        breadcrumb.message = message;
    });
}

@interface BugsnagBreadcrumbsTest : BSGTestCase
@property(nonatomic, strong) BugsnagBreadcrumbs *crumbs;
@end

@interface BugsnagBreadcrumbs (Testing)
- (NSArray<NSDictionary *> *)arrayValue;
@end

// Implemented by BugsnagBreadcrumbs itself (properties of its class extension)
@interface BugsnagBreadcrumbs (PersistentStoreTesting)
/// The persistent store's descriptor.
- (int)fd;
/// The number that names the store's current overflow files.
- (uint32_t)generation;
@end

void awaitBreadcrumbSync(BugsnagBreadcrumbs *crumbs) {
    dispatch_sync(BSGGetFileSystemQueue(), ^{});
}

BSGBreadcrumbType BSGBreadcrumbTypeFromString(NSString *value);

@implementation BugsnagBreadcrumbsTest

- (void)setUp {
    [super setUp];
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BugsnagBreadcrumbs *crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [crumbs removeAllBreadcrumbs];
    [crumbs addBreadcrumb:WithMessage(@"Launch app")];
    [crumbs addBreadcrumb:WithMessage(@"Tap button")];
    [crumbs addBreadcrumb:WithMessage(@"Close tutorial")];
    self.crumbs = crumbs;
}

- (void)tearDown {
    awaitBreadcrumbSync(self.crumbs);
}

- (void)testDefaultCount {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BugsnagBreadcrumbs *crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [crumbs removeAllBreadcrumbs];
    XCTAssertTrue(crumbs.breadcrumbs.count == 0);
}

- (void)testMaxBreadcrumbs {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.maxBreadcrumbs = 3;
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 1")];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 2")];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 3")];
    [self.crumbs addBreadcrumb:WithMessage(@"Clear notifications")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = self.crumbs.breadcrumbs;
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Crumb 2");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Crumb 3");
    XCTAssertEqualObjects(breadcrumbs[2].message, @"Clear notifications");
}

- (void)testBreadcrumbsInvalidKey {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BugsnagOnBreadcrumbBlock crumbBlock = ^(BugsnagBreadcrumb * _Nonnull crumb) {
        return YES;
    };
    [config addOnBreadcrumbBlock:crumbBlock];

    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeState;
        crumb.message = @"message";
        crumb.metadata = @{@123 : @"would raise exception"};
    })];
    awaitBreadcrumbSync(self.crumbs);
}

- (void)testEmptyCapacity {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.maxBreadcrumbs = 0;
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Clear notifications")];
    XCTAssertEqual(self.crumbs.breadcrumbs.count, 0);
}

- (void)testArrayValue {
    awaitBreadcrumbSync(self.crumbs);
    NSArray *value = [self.crumbs arrayValue];
    XCTAssertNotNil(value);
    XCTAssertTrue(value.count == 3);
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyy'-'MM'-'dd'T'HH':'mm':'ss'.'SSSX5";
    for (int i = 0; i < value.count; i++) {
        NSDictionary *item = value[i];
        XCTAssertTrue([item isKindOfClass:[NSDictionary class]]);
        XCTAssertEqualObjects(item[@"type"], @"manual");
        XCTAssertTrue([[formatter dateFromString:item[@"timestamp"]]
                       isKindOfClass:[NSDate class]]);
    }
    XCTAssertEqualObjects(value[0][@"name"], @"Launch app");
    XCTAssertEqualObjects(value[1][@"name"], @"Tap button");
    XCTAssertEqualObjects(value[2][@"name"], @"Close tutorial");
}

- (void)testStateType {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    BugsnagBreadcrumbs *crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [crumbs removeAllBreadcrumbs];
    [crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeState;
        crumb.message = @"Rotated Menu";
        crumb.metadata = @{@"direction" : @"right"};
    })];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *value = [crumbs arrayValue];
    XCTAssertEqualObjects(value[0][@"metaData"][@"direction"], @"right");
    XCTAssertEqualObjects(value[0][@"name"], @"Rotated Menu");
    XCTAssertEqualObjects(value[0][@"type"], @"state");
}

#if !TARGET_OS_WATCH
- (void)testPersistentCrumbManual {
    awaitBreadcrumbSync(self.crumbs);
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqual(breadcrumbs[0].type, BSGBreadcrumbTypeManual);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Launch app");
    XCTAssertNotNil(breadcrumbs[0].timestamp);
    XCTAssertEqual(breadcrumbs[1].type, BSGBreadcrumbTypeManual);
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Tap button");
    XCTAssertNotNil(breadcrumbs[1].timestamp);
    XCTAssertEqual(breadcrumbs[2].type, BSGBreadcrumbTypeManual);
    XCTAssertEqualObjects(breadcrumbs[2].message, @"Close tutorial");
    XCTAssertNotNil(breadcrumbs[2].timestamp);
}

- (void)testPersistentCrumbCustom {
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Initiate sequence";
        crumb.metadata = @{ @"captain": @"Bob"};
        crumb.type = BSGBreadcrumbTypeState;
    })];
    awaitBreadcrumbSync(self.crumbs);
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 4);
    XCTAssertEqual(breadcrumbs[3].type, BSGBreadcrumbTypeState);
    XCTAssertEqualObjects(breadcrumbs[3].message, @"Initiate sequence");
    XCTAssertEqualObjects(breadcrumbs[3].metadata[@"captain"], @"Bob");
    XCTAssertNotNil(breadcrumbs[3].timestamp);
}
#endif

- (void)testDefaultDiscardByType {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeState;
        crumb.message = @"state";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeUser;
        crumb.message = @"user";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeLog;
        crumb.message = @"log";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeError;
        crumb.message = @"error";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeProcess;
        crumb.message = @"process";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeRequest;
        crumb.message = @"request";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeNavigation;
        crumb.message = @"navigation";
    })];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.message = @"manual";
    })];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *value = [self.crumbs arrayValue];
    XCTAssertEqual(8, value.count);
    XCTAssertEqualObjects(value[0][@"type"], @"state");
    XCTAssertEqualObjects(value[1][@"type"], @"user");
    XCTAssertEqualObjects(value[2][@"type"], @"log");
    XCTAssertEqualObjects(value[3][@"type"], @"error");
    XCTAssertEqualObjects(value[4][@"type"], @"process");
    XCTAssertEqualObjects(value[5][@"type"], @"request");
    XCTAssertEqualObjects(value[6][@"type"], @"navigation");
    XCTAssertEqualObjects(value[7][@"type"], @"manual");
}

- (void)testAlwaysAllowManual {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"this is a test")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *value = [self.crumbs arrayValue];
    XCTAssertEqual(1, value.count);
    XCTAssertEqualObjects(value[0][@"type"], @"manual");
    XCTAssertEqualObjects(value[0][@"name"], @"this is a test");
}

/**
 * enabledBreadcrumbTypes filtering only happens on the client.  The BugsnagBreadcrumbs container is
 * private and assumes filtering is already configured.
 */
- (void)testDiscardByTypeDoesNotApply {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    // Don't discard this
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *_Nonnull crumb) {
        crumb.type = BSGBreadcrumbTypeState;
        crumb.message = @"state";
    })];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *value = [self.crumbs arrayValue];
    XCTAssertEqual(1, value.count);
}

- (void)testConvertBreadcrumbTypeFromString {
    XCTAssertEqual(BSGBreadcrumbTypeState, BSGBreadcrumbTypeFromString(@"state"));
    XCTAssertEqual(BSGBreadcrumbTypeUser, BSGBreadcrumbTypeFromString(@"user"));
    XCTAssertEqual(BSGBreadcrumbTypeManual, BSGBreadcrumbTypeFromString(@"manual"));
    XCTAssertEqual(BSGBreadcrumbTypeNavigation, BSGBreadcrumbTypeFromString(@"navigation"));
    XCTAssertEqual(BSGBreadcrumbTypeProcess, BSGBreadcrumbTypeFromString(@"process"));
    XCTAssertEqual(BSGBreadcrumbTypeLog, BSGBreadcrumbTypeFromString(@"log"));
    XCTAssertEqual(BSGBreadcrumbTypeRequest, BSGBreadcrumbTypeFromString(@"request"));
    XCTAssertEqual(BSGBreadcrumbTypeError, BSGBreadcrumbTypeFromString(@"error"));

    XCTAssertEqual(BSGBreadcrumbTypeManual, BSGBreadcrumbTypeFromString(@"random"));
    XCTAssertEqual(BSGBreadcrumbTypeManual, BSGBreadcrumbTypeFromString(@"4"));
}

- (void)testBreadcrumbsBeforeDate {
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 1")];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 2")];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 3")];
    XCTAssertEqual([self.crumbs breadcrumbsBeforeDate:[NSDate date]].count, 3);
    XCTAssertEqual([self.crumbs breadcrumbsBeforeDate:[NSDate distantPast]].count, 0);
}

- (void)testBreadcrumbFromDict {
    XCTAssertNil([BugsnagBreadcrumb breadcrumbFromDict:@{}]);
    XCTAssertNil([BugsnagBreadcrumb breadcrumbFromDict:@{@"metadata": @{}}]);
    XCTAssertNil([BugsnagBreadcrumb breadcrumbFromDict:@{@"timestamp": @""}]);
    BugsnagBreadcrumb *crumb = [BugsnagBreadcrumb breadcrumbFromDict:@{
        @"timestamp": @"0",
        @"metaData": @{},
        @"message":@"cache break",
        @"type":@"process"}];
    XCTAssertNil(crumb);

    crumb = [BugsnagBreadcrumb breadcrumbFromDict:@{
        @"timestamp": @"2020-02-14T16:12:22+001",
        @"metaData": @{},
        @"message":@"",
        @"type":@"process"}];
    XCTAssertNil(crumb);

    crumb = [BugsnagBreadcrumb breadcrumbFromDict:@{
        @"timestamp": @"2020-02-14T16:12:23+001",
        @"metaData": @{},
        @"message":@"cache break",
        @"type":@"process"}];
    XCTAssertNotNil(crumb);
    XCTAssertEqualObjects(@{}, crumb.metadata);
    XCTAssertEqualObjects(@"cache break", crumb.message);
    XCTAssertEqual(BSGBreadcrumbTypeProcess, crumb.type);

    crumb = [BugsnagBreadcrumb breadcrumbFromDict:@{
        @"timestamp": @"2020-02-14T16:14:23+001",
        @"metaData": @{@"foo": @"bar"},
        @"message":@"cache break",
        @"type":@"log"}];
    XCTAssertNotNil(crumb);
    XCTAssertEqualObjects(@"cache break", crumb.message);
    XCTAssertEqualObjects(@{@"foo": @"bar"}, crumb.metadata);
    XCTAssertEqual(BSGBreadcrumbTypeLog, crumb.type);
}

/**
 * Test that breadcrumb operations with no callback block work as expected.  1 of 2
 */
- (void)testCallbackFreeConstructors2 {
    // Prevent sending events
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    [configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *_Nonnull event) {
        return false;
    }];
    BugsnagClient *client = [[BugsnagClient alloc] initWithConfiguration:configuration];
    [client start];

    NSDictionary *md1 = @{ @"x" : @"y"};
    NSDictionary *md2 = @{ @"a" : @"b",
                           @"c" : @42};

    [client leaveBreadcrumbWithMessage:@"manual message" metadata:md1 andType:BSGBreadcrumbTypeManual];
    [client leaveBreadcrumbWithMessage:@"log message" metadata:md2 andType:BSGBreadcrumbTypeLog];
    [client leaveBreadcrumbWithMessage:@"navigation message" metadata:md1 andType:BSGBreadcrumbTypeNavigation];
    [client leaveBreadcrumbWithMessage:@"process message" metadata:md2 andType:BSGBreadcrumbTypeProcess];
    [client leaveBreadcrumbWithMessage:@"request message" metadata:md1 andType:BSGBreadcrumbTypeRequest];
    [client leaveBreadcrumbWithMessage:@"state message" metadata:md2 andType:BSGBreadcrumbTypeState];
    [client leaveBreadcrumbWithMessage:@"user message" metadata:md1 andType:BSGBreadcrumbTypeUser];

    NSDictionary *bc0 = [client.breadcrumbs[0] objectValue];
    NSDictionary *bc1 = [client.breadcrumbs[1] objectValue];
    NSDictionary *bc2 = [client.breadcrumbs[2] objectValue];
    NSDictionary *bc3 = [client.breadcrumbs[3] objectValue];
    NSDictionary *bc4 = [client.breadcrumbs[4] objectValue];
    NSDictionary *bc5 = [client.breadcrumbs[5] objectValue];
    NSDictionary *bc6 = [client.breadcrumbs[6] objectValue];
    NSDictionary *bc7 = [client.breadcrumbs[7] objectValue];

    XCTAssertEqual(client.breadcrumbs.count, 8);

    XCTAssertEqualObjects(bc0[@"type"], @"state");
    XCTAssertEqualObjects(bc0[@"name"], @"Bugsnag loaded");
    XCTAssertEqual([bc0[@"metaData"] count], 0);

    XCTAssertEqual([bc1[@"metaData"] count], 1);
    XCTAssertEqual([bc3[@"metaData"] count], 1);
    XCTAssertEqual([bc5[@"metaData"] count], 1);
    XCTAssertEqual([bc7[@"metaData"] count], 1);

    XCTAssertEqual([bc2[@"metaData"] count], 2);
    XCTAssertEqual([bc4[@"metaData"] count], 2);
    XCTAssertEqual([bc6[@"metaData"] count], 2);
    
    XCTAssertEqualObjects(bc1[@"name"], @"manual message");
    XCTAssertEqualObjects(bc1[@"type"], @"manual");

    XCTAssertEqualObjects(bc2[@"name"], @"log message");
    XCTAssertEqualObjects(bc2[@"type"], @"log");

    XCTAssertEqualObjects(bc3[@"name"], @"navigation message");
    XCTAssertEqualObjects(bc3[@"type"], @"navigation");

    XCTAssertEqualObjects(bc4[@"name"], @"process message");
    XCTAssertEqualObjects(bc4[@"type"], @"process");

    XCTAssertEqualObjects(bc5[@"name"], @"request message");
    XCTAssertEqualObjects(bc5[@"type"], @"request");

    XCTAssertEqualObjects(bc6[@"name"], @"state message");
    XCTAssertEqualObjects(bc6[@"type"], @"state");

    XCTAssertEqualObjects(bc7[@"name"], @"user message");
    XCTAssertEqualObjects(bc7[@"type"], @"user");

    [client leaveBreadcrumbWithMessage:@"Invalid metadata" metadata:@{@"date": [NSDate distantFuture]} andType:BSGBreadcrumbTypeUser];
    XCTAssertEqual(client.breadcrumbs.count, 9, @"Invalid metadata should not prevent a breadcrumb being left");
    XCTAssertEqualObjects(client.breadcrumbs[8].message, @"Invalid metadata");
    XCTAssertEqualObjects(client.breadcrumbs[8].metadata.allKeys, @[@"date"]);
}

/**
 * Test that breadcrumb operations with no callback block work as expected.  2 of 2
 */
- (void)testCallbackFreeConstructors3 {
    // Prevent sending events
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    [configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *_Nonnull event) {
        return false;
    }];
    BugsnagClient *client = [[BugsnagClient alloc] initWithConfiguration:configuration];
    [client start];
    
    [client leaveBreadcrumbWithMessage:@"message1"];
    [client leaveBreadcrumbWithMessage:@"message2" metadata:nil andType:BSGBreadcrumbTypeUser];
    
    NSDictionary *bc1 = [client.breadcrumbs[1] objectValue];
    NSDictionary *bc2 = [client.breadcrumbs[2] objectValue];

    XCTAssertEqualObjects(bc1[@"name"], @"message1");
    XCTAssertEqualObjects(bc2[@"name"], @"message2");
    
    XCTAssertEqual([bc1[@"metaData"] count], 0);
    XCTAssertEqual([bc2[@"metaData"] count], 0);
}

- (void)testCrashReportWriter {
    NSDictionary<NSString *, id> *object = bsg_JSONObject(^(BSG_KSCrashReportWriter *writer) {
        writer->beginObject(writer, "");
        BugsnagBreadcrumbsWriteCrashReport(writer, true);
        writer->endContainer(writer);
    });
    
    XCTAssertEqualObjects(object.allKeys, @[@"breadcrumbs"]);
    NSArray<NSDictionary *> *breadcrumbs = object[@"breadcrumbs"];
    XCTAssertEqual(breadcrumbs.count, 3);
    
    XCTAssertEqualObjects(breadcrumbs[0][@"type"], @"manual");
    XCTAssertEqualObjects(breadcrumbs[0][@"name"], @"Launch app");
    XCTAssertEqualObjects(breadcrumbs[0][@"metaData"], @{});
    
    XCTAssertEqualObjects(breadcrumbs[1][@"type"], @"manual");
    XCTAssertEqualObjects(breadcrumbs[1][@"name"], @"Tap button");
    XCTAssertEqualObjects(breadcrumbs[1][@"metaData"], @{});
    
    XCTAssertEqualObjects(breadcrumbs[2][@"type"], @"manual");
    XCTAssertEqualObjects(breadcrumbs[2][@"name"], @"Close tutorial");
    XCTAssertEqualObjects(breadcrumbs[2][@"metaData"], @{});
}

static void * executeBlock(void *ptr) {
    ((__bridge_transfer dispatch_block_t)ptr)();
    return NULL;
}

- (void)testCrashReportWriterConcurrency {
#if defined(__has_feature) && __has_feature(thread_sanitizer)
    NSLog(@"Skipping test because ThreadSanitizer deadlocks if other threads are suspended");
    return;
#endif
    //
    // The aim of this test is to ensure that BugsnagBreadcrumbsWriteCrashReport will insert only valid JSON
    // into a crash report when other threads are updating the breadcrumbs linked list.
    //
    // So that the test spends less time serialising breadcrumbs and more time updating the linked list, the
    // breadcrumb data is precomputed and not written to disk.
    //
    NSData *breadcrumbData = [NSJSONSerialization dataWithJSONObject:
                              [WithBlock(^(BugsnagBreadcrumb *breadcrumb) {
        breadcrumb.message = @"Lorem ipsum";
    }) objectValue] options:0 error:nil];
    
    __block BOOL isFinished = NO;
    
    enum { threadCount = 6 };
    pthread_t threads[threadCount] = {0};
    thread_t machThreads[threadCount] = {0};
    for (int i = 0; i < threadCount; i++) {
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        thread_t *threadPtr = machThreads + i;
        pthread_create(&threads[i], NULL, executeBlock, (__bridge_retained void *)^{
            *threadPtr = mach_thread_self();
            pthread_setname_np("com.bugsnag.testCrashReportWriterConcurrency.writer");
            dispatch_semaphore_signal(semaphore);
            while (!isFinished) {
                [self.crumbs addBreadcrumbWithData:breadcrumbData writeToDisk:NO];
            }
        });
        // Wait for thread to start executing
        dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    }
    
    const size_t bufferSize = 1024 * 1024;
    struct json_buffer buffer = {0};
    buffer.buffer = malloc(bufferSize);
    
    for (int i = 0; i < 5000; i++) {
        buffer.length = 0;
        
        BSG_KSJSONEncodeContext context;
        BSG_KSCrashReportWriter writer;
        bsg_kscrw_i_prepareReportWriter(&writer, &context);
        bsg_ksjsonbeginEncode(&context, false, (BSG_KSJSONAddDataFunc)json_buffer_append, &buffer);
        writer.beginObject(&writer, "");
        BugsnagBreadcrumbsWriteCrashReport(&writer, true);
        writer.endContainer(&writer);
        
        NSError *error = nil;
        NSData *data = [NSData dataWithBytesNoCopy:buffer.buffer length:buffer.length freeWhenDone:NO];
        if (![NSJSONSerialization JSONObjectWithData:data options:0 error:&error]) {
            [self addAttachment:[XCTAttachment attachmentWithUniformTypeIdentifier:@"public.plain-text"
                                                                              name:@"breadcrumbs.json"
                                                                           payload:data
                                                                          userInfo:nil]];
            XCTFail(@"Breadcrumbs JSON could not be parsed: %@", error);
            break;
        }
    }
    
    free(buffer.buffer);
    isFinished = YES;
    for (int i = 0; i < threadCount; i++) {
        pthread_join(threads[i], NULL);
    }
}

- (void)testPerformance {
    NSInteger maxBreadcrumbs = 100;
    
    BugsnagConfiguration *configuration = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    configuration.maxBreadcrumbs = maxBreadcrumbs;
    [configuration addOnSendErrorBlock:^BOOL(BugsnagEvent *event) { return NO; }];
    BugsnagClient *client = [[BugsnagClient alloc] initWithConfiguration:configuration];
    [client start];
    
    [self measureBlock:^{
        for (int i=0; i<maxBreadcrumbs; i++) {
            [client leaveBreadcrumbWithMessage:[NSString stringWithFormat:@"%s %@", __PRETTY_FUNCTION__, [NSDate date]]
                                      metadata:[[NSBundle mainBundle] infoDictionary]
                                       andType:BSGBreadcrumbTypeLog];
        }
    }];
}

#if TARGET_OS_WATCH

- (void)testShouldNotCacheBreadcrumbsOnWatchOs {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"this is a test")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *cachedBredcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(0, cachedBredcrumbs.count);
}

#else

- (void)testShouldCacheBreadcrumbsIfOOMErrorsAreSupported {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.thermalKills = NO;
    config.enabledErrorTypes.ooms = YES;
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"this is a test")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *cachedBredcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(1, cachedBredcrumbs.count);
}

- (void)testShouldCacheBreadcrumbsIfThermalKillsAreSupported {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = YES;
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"this is a test")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *cachedBredcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(1, cachedBredcrumbs.count);
}

- (BugsnagBreadcrumbs *)persistingBreadcrumbsWithMax:(NSUInteger)maxBreadcrumbs {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = YES;
    config.maxBreadcrumbs = maxBreadcrumbs;
    return [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
}

static NSString * BreadcrumbsDirectory(void) {
    return [BSGFileLocations current].breadcrumbs;
}

static NSString * StorePath(void) {
    return [BreadcrumbsDirectory() stringByAppendingPathComponent:@"breadcrumbs.bin"];
}

/// Leaves the directory as an earlier version of the SDK would: with no breadcrumbs.bin. (Its legacy files are read
/// only then; see -testInitialisedEmptyStoreIsNotReplacedByLeftoverLegacyFiles.)
static BOOL RemoveStoreAsBeforeUpgrade(void) {
    return unlink(StorePath().fileSystemRepresentation) == 0;
}

/// The overflow files in the directory. Call -cachedBreadcrumbs first, which waits for those being written.
static NSArray<NSString *> * OverflowFiles(void) {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:BreadcrumbsDirectory() error:nil];
    return [files filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"pathExtension == 'overflow'"]];
}

static NSString * Padding(NSUInteger length) {
    return [@"" stringByPaddingToLength:length withString:@"x" startingAtIndex:0];
}

/// Writes bytes into breadcrumbs.bin, as a kill or a damaged file might leave them.
static BOOL WriteToStore(const void *bytes, size_t length, off_t offset) {
    int fd = open(StorePath().fileSystemRepresentation, O_WRONLY);
    if (fd == -1) {
        return NO;
    }
    BOOL success = pwrite(fd, bytes, length, offset) == (ssize_t)length;
    close(fd);
    return success;
}

/// The offset of a slot in breadcrumbs.bin: a 4 KB header block, then 4 KB per slot.
static off_t SlotOffset(int slot) {
    return 4096 * (off_t)(slot + 1);
}

- (void)testPersistentBufferWrapsAround {
    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    [self.crumbs removeAllBreadcrumbs];
    for (int i = 0; i < 1000; i++) {
        // Vary the sizes, including breadcrumbs that do not fit in a slot
        NSString *padding = Padding((NSUInteger)(i * 37 % 6000));
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Crumb %d", i];
            crumb.metadata = @{@"padding": padding};
        })];
    }
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Crumb 997");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Crumb 998");
    XCTAssertEqualObjects(breadcrumbs[2].message, @"Crumb 999");
    XCTAssertLessThanOrEqual(OverflowFiles().count, 3);
}

- (void)testPersistentStoreKeepsMaxBreadcrumbsOfAnySize {
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    [self.crumbs removeAllBreadcrumbs];
    NSString *padding = Padding(4000); // With the rest of the JSON, too large for a 4 KB slot
    for (int i = 0; i < 150; i++) {
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Crumb %d", i];
            crumb.metadata = @{@"padding": padding};
        })];
    }
    XCTAssertEqual(self.crumbs.breadcrumbs.count, 100);
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 100);
    for (int i = 0; i < (int)breadcrumbs.count; i++) {
        XCTAssertEqualObjects(breadcrumbs[(NSUInteger)i].message, ([NSString stringWithFormat:@"Crumb %d", 50 + i]));
        XCTAssertEqualObjects(breadcrumbs[(NSUInteger)i].metadata[@"padding"], padding);
    }
    // Overflow files of replaced breadcrumbs are deleted
    XCTAssertEqual(OverflowFiles().count, 100);
}

- (void)testPersistentStoreKeepsLargeBreadcrumbInFull {
    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    [self.crumbs removeAllBreadcrumbs];
    NSString *padding = Padding(1024 * 1024);
    [self.crumbs addBreadcrumb:WithMessage(@"Small")];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Huge";
        crumb.metadata = @{@"padding": padding};
    })];
    [self.crumbs addBreadcrumb:WithMessage(@"After")];
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Small");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Huge");
    XCTAssertEqualObjects(breadcrumbs[1].metadata[@"padding"], padding);
    XCTAssertEqualObjects(breadcrumbs[2].message, @"After");
}

- (void)testOverflowFilesAreRemovedWhenReplacedOrReset {
    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large";
        crumb.metadata = @{@"padding": Padding(10000)};
    })];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 1);
    XCTAssertEqual(OverflowFiles().count, 1);
    for (int i = 0; i < 3; i++) {
        [self.crumbs addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 3);
    XCTAssertEqual(OverflowFiles().count, 0);
    
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large";
        crumb.metadata = @{@"padding": Padding(10000)};
    })];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 3);
    XCTAssertEqual(OverflowFiles().count, 1);
    [self.crumbs removeAllBreadcrumbs];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 0);
    XCTAssertEqual(OverflowFiles().count, 0);
}

- (void)testLargeBreadcrumbsDoNotDelaySmallOnes {
    self.crumbs = [self persistingBreadcrumbsWithMax:5];
    [self.crumbs removeAllBreadcrumbs];
    for (int i = 0; i < 20; i++) {
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Crumb %d", i];
            crumb.metadata = i % 2 ? @{@"padding": Padding(10000)} : @{};
        })];
    }
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 15", @"Crumb 16", @"Crumb 17", @"Crumb 18", @"Crumb 19"]));
    // Only the files of the large breadcrumbs still in the ring (15, 17 and 19) are kept
    XCTAssertEqual(OverflowFiles().count, 3);
}

- (void)testMissingOverflowFileIsSkipped {
    self.crumbs = [self persistingBreadcrumbsWithMax:10];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Before")];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large";
        crumb.metadata = @{@"padding": Padding(10000)};
    })];
    [self.crumbs addBreadcrumb:WithMessage(@"After")];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 3);
    for (NSString *file in OverflowFiles()) {
        [[NSFileManager defaultManager] removeItemAtPath:[BreadcrumbsDirectory() stringByAppendingPathComponent:file] error:nil];
    }
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Before", @"After"]));
}

- (void)testPersistentBufferSurvivesRelaunch {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    [previousLaunch addBreadcrumb:WithMessage(@"Before OOM 1")];
    [previousLaunch addBreadcrumb:WithMessage(@"Before OOM 2")];

    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 2);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Before OOM 1");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Before OOM 2");

    [self.crumbs removeAllBreadcrumbs];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 0);
}

- (void)testPersistentStoreContinuesRingAfterRelaunch {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:3];
    [previousLaunch removeAllBreadcrumbs];
    for (int i = 1; i <= 5; i++) {
        [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    // Breadcrumbs left before -removeAllBreadcrumbs follow the previous launch's ones
    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 6")];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 4", @"Crumb 5", @"Crumb 6"]));
}

- (void)testPersistentBufferKeepsNewestWhenMaxBreadcrumbsDecreases {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    for (int i = 0; i < 10; i++) {
        [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }

    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Crumb 7");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Crumb 8");
    XCTAssertEqualObjects(breadcrumbs[2].message, @"Crumb 9");
    
    // The store is then resized for this launch
    [self.crumbs removeAllBreadcrumbs];
    for (int i = 0; i < 5; i++) {
        [self.crumbs addBreadcrumb:WithMessage([NSString stringWithFormat:@"New %d", i])];
    }
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"New 2", @"New 3", @"New 4"]));
}

- (void)testPersistentStoreReadsAllWhenMaxBreadcrumbsIncreases {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:3];
    [previousLaunch removeAllBreadcrumbs];
    for (int i = 0; i < 5; i++) {
        [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 2", @"Crumb 3", @"Crumb 4"]));
}

- (void)testLegacyBreadcrumbFilesAreImportedAndRemoved {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    XCTAssertTrue(RemoveStoreAsBeforeUpgrade());

    NSString *directory = BreadcrumbsDirectory();
    for (int i = 0; i < 3; i++) {
        BugsnagBreadcrumb *crumb = WithMessage([NSString stringWithFormat:@"Legacy %d", i]);
        NSData *data = [NSJSONSerialization dataWithJSONObject:[crumb objectValue] options:0 error:nil];
        NSString *file = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%d.json", i]];
        XCTAssertTrue([data writeToFile:file atomically:NO]);
    }

    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<BugsnagBreadcrumb *> *breadcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(breadcrumbs.count, 3);
    XCTAssertEqualObjects(breadcrumbs[0].message, @"Legacy 0");
    XCTAssertEqualObjects(breadcrumbs[1].message, @"Legacy 1");
    XCTAssertEqualObjects(breadcrumbs[2].message, @"Legacy 2");

    [self.crumbs removeAllBreadcrumbs];
    awaitBreadcrumbSync(self.crumbs);
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];
    XCTAssertEqualObjects(files, @[@"breadcrumbs.bin"]);
}

- (void)testStoreIsPreferredToLeftoverLegacyFiles {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    [previousLaunch addBreadcrumb:WithMessage(@"From store")];
    // A legacy file the previous launch did not get to delete
    NSData *data = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy") objectValue] options:0 error:nil];
    XCTAssertTrue([data writeToFile:[BreadcrumbsDirectory() stringByAppendingPathComponent:@"0.json"] atomically:NO]);
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, @[@"From store"]);
}

- (void)testInitialisedEmptyStoreIsNotReplacedByLeftoverLegacyFiles {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    // A legacy file from an even earlier launch, which the previous launch was killed before deleting; it added no
    // breadcrumbs of its own
    NSData *data = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy") objectValue] options:0 error:nil];
    XCTAssertTrue([data writeToFile:[BreadcrumbsDirectory() stringByAppendingPathComponent:@"0.json"] atomically:NO]);

    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    XCTAssertEqualObjects([self.crumbs cachedBreadcrumbs], @[]);
}

- (void)testPersistentBufferMatchesMemoryUnderRandomSizes {
    self.crumbs = [self persistingBreadcrumbsWithMax:25];
    [self.crumbs removeAllBreadcrumbs];
    srand48(42);
    for (int i = 0; i < 5000; i++) {
        // Mostly small, some too large for a slot
        NSUInteger length = (NSUInteger)(drand48() * drand48() * 6000);
        NSString *padding = Padding(length);
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Crumb %d", i];
            crumb.metadata = @{@"padding": padding};
        })];
        if (i % 97 == 0) {
            // The persisted breadcrumbs must always be the in-memory breadcrumbs
            NSArray<NSString *> *memory = [self.crumbs.breadcrumbs valueForKey:@"message"];
            NSArray<NSString *> *persisted = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
            XCTAssertEqualObjects(persisted, memory);
        }
    }
}

- (void)testPersistedBreadcrumbsAreRemovedWhenNotPersisting {
    BugsnagBreadcrumbs *firstLaunch = [self persistingBreadcrumbsWithMax:100];
    [firstLaunch removeAllBreadcrumbs];
    [firstLaunch addBreadcrumb:WithMessage(@"First launch")];
    [firstLaunch addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large";
        crumb.metadata = @{@"padding": Padding(10000)};
    })];
    XCTAssertEqual([firstLaunch cachedBreadcrumbs].count, 2);
    firstLaunch = nil;
    
    // A launch with OOM and thermal kill detection disabled
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = NO;
    BugsnagBreadcrumbs *secondLaunch = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [secondLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(secondLaunch);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:StorePath()]);
    XCTAssertEqual(OverflowFiles().count, 0);
    
    // Breadcrumbs from the first launch must not be reported with an OOM of the second launch
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 0);
}

- (void)testCorruptHeaderIsIgnored {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    [previousLaunch addBreadcrumb:WithMessage(@"Crumb 1")];
    const uint32_t garbage[4] = {0xdeadbeef, 0xdeadbeef, 0xdeadbeef, 0xdeadbeef};
    XCTAssertTrue(WriteToStore(garbage, sizeof(garbage), 0));
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 0);
    // The store is reset by the next write
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 2")];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, @[@"Crumb 2"]);
}

- (void)testCorruptHeaderDoesNotFallBackToLegacyFiles {
    self.crumbs = nil;
    @autoreleasepool {
        BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:10];
        [previousLaunch removeAllBreadcrumbs];
        [previousLaunch addBreadcrumb:WithMessage(@"Previous launch")];
        awaitBreadcrumbSync(previousLaunch);
    }
    // No store in this process has the file open now. A legacy file from an even earlier launch:
    NSString *legacyFile = [BreadcrumbsDirectory() stringByAppendingPathComponent:@"0.json"];
    NSData *legacy = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy") objectValue] options:0 error:nil];
    XCTAssertTrue([legacy writeToFile:legacyFile atomically:NO]);
    // The header is damaged, but the file has contents, so a launch with this version of the SDK wrote it
    const uint32_t garbage = 0xdeadbeef;
    XCTAssertTrue(WriteToStore(&garbage, sizeof(garbage), 0));

    // Locked by another process, so read without opening the store
    int fd = open(StorePath().fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0);
    @autoreleasepool {
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([store cachedBreadcrumbs], @[]);
    }
    close(fd);

    // Opened by the store
    @autoreleasepool {
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([store cachedBreadcrumbs], @[]);
    }

    // An empty breadcrumbs.bin is what the first launch after an upgrade opens (the store creates it before reading
    // the previous launch's breadcrumbs), so the legacy files are read
    int emptyFd = open(StorePath().fileSystemRepresentation, O_WRONLY | O_TRUNC);
    XCTAssertNotEqual(emptyFd, -1);
    close(emptyFd);
    @autoreleasepool {
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([[store cachedBreadcrumbs] valueForKey:@"message"], @[@"Legacy"]);
    }
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testIncompleteSlotIsIgnored {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    for (int i = 1; i <= 3; i++) {
        [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    // A kill between writing the record and its number leaves the number 0
    const uint64_t zero = 0;
    XCTAssertTrue(WriteToStore(&zero, sizeof(zero), SlotOffset(1)));
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 1", @"Crumb 3"]));
}

- (void)testInvalidSlotsAreIgnored {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    for (int i = 1; i <= 4; i++) {
        [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    // Slot 0: a number that does not belong in it. Slot 1: a length too large for a slot.
    // Slot 2: JSON that does not parse.
    const uint64_t wrongNumber = 7;
    XCTAssertTrue(WriteToStore(&wrongNumber, sizeof(wrongNumber), SlotOffset(0)));
    const uint32_t tooLong = 5000;
    XCTAssertTrue(WriteToStore(&tooLong, sizeof(tooLong), SlotOffset(1) + 8));
    const char notJSON[] = "{{{{";
    XCTAssertTrue(WriteToStore(notJSON, 4, SlotOffset(2) + 16));
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, @[@"Crumb 4"]);
}

- (void)testNewStoreInSameProcessTakesOver {
    BugsnagBreadcrumbs *first = [self persistingBreadcrumbsWithMax:100];
    [first removeAllBreadcrumbs];
    [first addBreadcrumb:WithMessage(@"First")];
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Second")];
    // The first store keeps breadcrumbs in memory only, and does not delete the file
    [first addBreadcrumb:WithMessage(@"First again")];
    [first removeAllBreadcrumbs];
    awaitBreadcrumbSync(first);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:StorePath()]);
    
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, @[@"Second"]);
}

- (void)testStoreLockedByAnotherClientIsNotUsed {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    [previousLaunch addBreadcrumb:WithMessage(@"Other client")];
    previousLaunch = nil;
    
    // Another process's lock, simulated with another open file description
    int fd = open(StorePath().fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0);
    
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 0);
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"This client")];
    awaitBreadcrumbSync(self.crumbs);
    XCTAssertEqual(self.crumbs.breadcrumbs.count, 1);
    // The other client's file is left alone
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:StorePath()]);
    close(fd);
    
    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[nextLaunch cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, @[@"Other client"]);
}

- (void)testCleanupKeepsAStoreLockedByAnotherProcess {
    @autoreleasepool {
        BugsnagBreadcrumbs *otherProcess = [self persistingBreadcrumbsWithMax:10];
        [otherProcess removeAllBreadcrumbs];
        [otherProcess addBreadcrumb:WithMessage(@"Other process")];
        [otherProcess addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = @"Other process, large";
            crumb.metadata = @{@"padding": Padding(6000)};
        })];
        XCTAssertEqual([otherProcess cachedBreadcrumbs].count, 2); // Also completes the overflow file
        awaitBreadcrumbSync(otherProcess);
    }
    // No store in this process has the file open now

    // Another process's lock, simulated with another open file description
    const int fd = open(StorePath().fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0);
    NSData *storeBefore = [NSData dataWithContentsOfFile:StorePath()];
    NSArray<NSString *> *overflowBefore = OverflowFiles();
    XCTAssertEqual(overflowBefore.count, 1);

    // A store that does not persist never opens the file, so only the cleanup can see that it is in use
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = NO;
    BugsnagBreadcrumbs *notPersisting = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [notPersisting removeAllBreadcrumbs];
    awaitBreadcrumbSync(notPersisting);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:StorePath()], storeBefore);
    XCTAssertEqualObjects(OverflowFiles(), overflowBefore);

    // Once no process holds it, the same cleanup removes it
    close(fd);
    [notPersisting removeAllBreadcrumbs];
    awaitBreadcrumbSync(notPersisting);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:StorePath()]);
    XCTAssertEqual(OverflowFiles().count, 0);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testStoreLockedByAnotherProcessReadsLegacyFilesOnlyIfNotInitialised {
    @autoreleasepool {
        BugsnagBreadcrumbs *otherProcess = [self persistingBreadcrumbsWithMax:10];
        [otherProcess removeAllBreadcrumbs];
        [otherProcess addBreadcrumb:WithMessage(@"Other process")];
        awaitBreadcrumbSync(otherProcess);
    }
    // No store in this process has the file open now
    NSString *legacyFile = [BreadcrumbsDirectory() stringByAppendingPathComponent:@"0.json"];
    NSData *legacy = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy") objectValue] options:0 error:nil];
    XCTAssertTrue([legacy writeToFile:legacyFile atomically:NO]);

    // Another process's lock, simulated with another open file description
    int fd = open(StorePath().fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0);
    @autoreleasepool {
        // Initialised, so the legacy file is older than it; the other process's breadcrumbs are not this launch's
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([store cachedBreadcrumbs], @[]);
    }
    close(fd);

    // An empty breadcrumbs.bin, as another process would have just after creating it: not initialised
    XCTAssertTrue(RemoveStoreAsBeforeUpgrade());
    XCTAssertTrue([[NSData data] writeToFile:StorePath() atomically:NO]);
    fd = open(StorePath().fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0);
    @autoreleasepool {
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([[store cachedBreadcrumbs] valueForKey:@"message"], @[@"Legacy"]);
    }
    close(fd);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testCleanupKeepsAStoreItCannotCheck {
    @autoreleasepool {
        BugsnagBreadcrumbs *earlierStore = [self persistingBreadcrumbsWithMax:10];
        [earlierStore removeAllBreadcrumbs];
        [earlierStore addBreadcrumb:WithMessage(@"Earlier store")];
        awaitBreadcrumbSync(earlierStore);
    }
    // Opening it to take its lock fails (EACCES), although deleting it would not: whether it is in use is unknown
    NSString *storePath = StorePath();
    XCTAssertEqual(chmod(storePath.fileSystemRepresentation, 0), 0);
    [self addTeardownBlock:^{
        chmod(storePath.fileSystemRepresentation, 0600);
    }];
    const int probe = open(storePath.fileSystemRepresentation, O_RDONLY);
    if (probe != -1) {
        close(probe);
        XCTSkip(@"Permissions do not stop this process opening the file (e.g. it runs as root)");
    }
    XCTAssertEqual(errno, EACCES);

    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = NO;
    BugsnagBreadcrumbs *notPersisting = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [notPersisting removeAllBreadcrumbs];
    awaitBreadcrumbSync(notPersisting);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:storePath]);

    // Once it can be checked, the same cleanup removes it
    XCTAssertEqual(chmod(storePath.fileSystemRepresentation, 0600), 0);
    [notPersisting removeAllBreadcrumbs];
    awaitBreadcrumbSync(notPersisting);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:storePath]);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testUnreadableStoreDoesNotFallBackToLegacyFiles {
    @autoreleasepool {
        BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:10];
        [previousLaunch removeAllBreadcrumbs];
        awaitBreadcrumbSync(previousLaunch);
    }
    // No store in this process has the file open now. A legacy file from an even earlier launch:
    NSData *legacy = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy") objectValue] options:0 error:nil];
    XCTAssertTrue([legacy writeToFile:[BreadcrumbsDirectory() stringByAppendingPathComponent:@"0.json"] atomically:NO]);

    // breadcrumbs.bin cannot be opened (EACCES), so whether it was initialised is unknown
    NSString *storePath = StorePath();
    XCTAssertEqual(chmod(storePath.fileSystemRepresentation, 0), 0);
    [self addTeardownBlock:^{
        chmod(storePath.fileSystemRepresentation, 0600);
    }];
    const int probe = open(storePath.fileSystemRepresentation, O_RDONLY);
    if (probe != -1) {
        close(probe);
        XCTSkip(@"Permissions do not stop this process opening the file (e.g. it runs as root)");
    }
    XCTAssertEqual(errno, EACCES);

    @autoreleasepool {
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:10];
        XCTAssertEqualObjects([store cachedBreadcrumbs], @[]);
    }
    XCTAssertEqual(chmod(storePath.fileSystemRepresentation, 0600), 0);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testUnavailableStoreFallsBackToMemory {
    self.crumbs = nil;
    [[NSFileManager defaultManager] removeItemAtPath:StorePath() error:nil];
    // Something that cannot be opened as a file at the store's path
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:StorePath() withIntermediateDirectories:NO
                                                             attributes:nil error:nil]);
    
    BugsnagBreadcrumbs *crumbs = [self persistingBreadcrumbsWithMax:100];
    [crumbs removeAllBreadcrumbs];
    awaitBreadcrumbSync(crumbs);
    [crumbs addBreadcrumb:WithMessage(@"In memory")];
    XCTAssertEqualObjects([crumbs.breadcrumbs valueForKey:@"message"], @[@"In memory"]);
    XCTAssertEqual([crumbs cachedBreadcrumbs].count, 0);
    
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:StorePath() error:nil]);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testLateCleanupDoesNotDeleteANewerStoresFile {
    // Holds the shared file system queue, so that a cleanup queued below runs only after the newer store has opened
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    dispatch_async(BSGGetFileSystemQueue(), ^{
        // Limited, so that the queue is freed even if this test stops before releasing it
        dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    });
    __block BOOL released = NO;
    [self addTeardownBlock:^{
        if (!released) {
            dispatch_semaphore_signal(gate);
        }
    }];

    // A store that does not persist queues the deletion of breadcrumbs.bin, which is not in use elsewhere
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = NO;
    BugsnagBreadcrumbs *notPersisting = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [notPersisting removeAllBreadcrumbs];

    // A newer store opens the file and persists a breadcrumb before that deletion runs
    self.crumbs = [self persistingBreadcrumbsWithMax:10];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Persisted after the cleanup was queued")];

    released = YES;
    dispatch_semaphore_signal(gate);
    awaitBreadcrumbSync(self.crumbs);

    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:StorePath()]);
    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:10];
    XCTAssertEqualObjects([[nextLaunch cachedBreadcrumbs] valueForKey:@"message"],
                          @[@"Persisted after the cleanup was queued"]);
    self.crumbs = nextLaunch;
}

#pragma mark - Write failures and concurrency

/// Runs `block` while the store's descriptor refers to breadcrumbs.bin opened read-only, so that every pwrite() fails
/// (EBADF). The original open file description, which holds the lock, is kept and put back afterwards.
static void WithFailingWrites(BugsnagBreadcrumbs *crumbs, void (^ block)(void)) {
    const int storeFd = crumbs.fd;
    const int saved = dup(storeFd);
    const int readOnly = open(StorePath().fileSystemRepresentation, O_RDONLY);
    if (storeFd == -1 || saved == -1 || readOnly == -1 || dup2(readOnly, storeFd) == -1) {
        [NSException raise:NSInternalInconsistencyException format:@"Could not make writes fail (%d)", errno];
    }
    close(readOnly);
    block();
    dup2(saved, storeFd);
    close(saved);
}

/// The record a breadcrumb write starts with: the slot header with number 0, then the JSON.
static NSData * SlotRecord(NSString *message) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:[WithMessage(message) objectValue] options:0 error:nil];
    struct { uint64_t number; uint32_t length; uint32_t flags; } header = {0, (uint32_t)json.length, 0};
    NSMutableData *record = [NSMutableData dataWithBytes:&header length:sizeof(header)];
    [record appendData:json];
    return record;
}

- (void)testFailedWriteIsNotReadAndRingContinues {
    self.crumbs = [self persistingBreadcrumbsWithMax:3];
    [self.crumbs removeAllBreadcrumbs];
    for (int i = 1; i <= 4; i++) {
        [self.crumbs addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", i])];
    }
    // Crumb 5 would replace Crumb 2 (slot 1), but nothing reaches the file: slot 1 keeps Crumb 2, whole
    WithFailingWrites(self.crumbs, ^{
        [self.crumbs addBreadcrumb:WithMessage(@"Crumb 5")];
    });
    XCTAssertEqualObjects([self.crumbs.breadcrumbs valueForKey:@"message"], (@[@"Crumb 3", @"Crumb 4", @"Crumb 5"]));
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 2", @"Crumb 3", @"Crumb 4"]));

    // Once a later write succeeds, Crumb 2 is out of range: the failed breadcrumb is missing, nothing else
    [self.crumbs addBreadcrumb:WithMessage(@"Crumb 6")];
    messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Crumb 4", @"Crumb 6"]));

    // The same at the next launch
    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:3];
    XCTAssertEqualObjects([[nextLaunch cachedBreadcrumbs] valueForKey:@"message"], (@[@"Crumb 4", @"Crumb 6"]));
}

- (void)testShortRecordWriteNeverLeavesAValidMixedSlot {
    // A short pwrite() writes the start of the buffer, which is the slot's number (0). Whatever part of the record
    // lands, the slot is either left as it was or not read; never the old number with new data.
    NSData *record = SlotRecord(@"Replacement");
    const size_t lengths[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 16, 17, 40, record.length - 1, record.length};
    for (size_t i = 0; i < sizeof(lengths) / sizeof(lengths[0]); i++) {
        BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
        [previousLaunch removeAllBreadcrumbs];
        for (int n = 1; n <= 3; n++) {
            [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", n])];
        }
        if (lengths[i]) {
            XCTAssertTrue(WriteToStore(record.bytes, lengths[i], SlotOffset(1)));
        }

        self.crumbs = [self persistingBreadcrumbsWithMax:100];
        NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
        NSArray<NSString *> *expected = lengths[i] ? @[@"Crumb 1", @"Crumb 3"] : @[@"Crumb 1", @"Crumb 2", @"Crumb 3"];
        XCTAssertEqualObjects(messages, expected, @"after writing %zu of %lu bytes", lengths[i],
                              (unsigned long)record.length);
    }
}

- (void)testShortWriteThatLeavesANonZeroNumberIsNotRead {
    // Above 255, a write of fewer than 8 bytes can leave a non-zero number: 1 byte turns 259 (0x103) into 256. That
    // number is in the same slot, but older than the ring, so the slot is still not read.
    NSData *record = SlotRecord(@"Replacement");
    for (size_t length = 0; length <= 8; length++) {
        BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:3];
        [previousLaunch removeAllBreadcrumbs];
        for (int n = 1; n <= 261; n++) {
            [previousLaunch addBreadcrumb:WithMessage([NSString stringWithFormat:@"Crumb %d", n])];
        }
        // Breadcrumb 262 would replace 259 in slot 0
        if (length) {
            XCTAssertTrue(WriteToStore(record.bytes, length, SlotOffset(0)));
        }

        self.crumbs = [self persistingBreadcrumbsWithMax:3];
        NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
        NSArray<NSString *> *expected = (length ? @[@"Crumb 260", @"Crumb 261"]
                                         : @[@"Crumb 259", @"Crumb 260", @"Crumb 261"]);
        XCTAssertEqualObjects(messages, expected, @"after writing %zu bytes", length);
    }
}

- (void)testFailedOverflowFileIsNotUsed {
    self.crumbs = [self persistingBreadcrumbsWithMax:10];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"Before")];
    // The large breadcrumb is number 2; a directory in the way of its overflow file makes that file fail
    NSString *blocker = [BreadcrumbsDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%08x-2.overflow", self.crumbs.generation]];
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:blocker withIntermediateDirectories:NO
                                                             attributes:nil error:nil]);
    [self addTeardownBlock:^{
        // Also if an assertion below fails, so that later tests do not find it
        [[NSFileManager defaultManager] removeItemAtPath:blocker error:nil];
    }];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large";
        crumb.metadata = @{@"padding": Padding(10000)};
    })];
    [self.crumbs addBreadcrumb:WithMessage(@"After")];

    XCTAssertEqualObjects([self.crumbs.breadcrumbs valueForKey:@"message"], (@[@"Before", @"Large", @"After"]));
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Before", @"After"]));
}

- (void)testConcurrentWritersKeepDiskInMemoryOrder {
    self.crumbs = [self persistingBreadcrumbsWithMax:50];
    [self.crumbs removeAllBreadcrumbs];
    BugsnagBreadcrumbs *crumbs = self.crumbs;
    NSString *padding = Padding(6000);
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t thread) {
        for (int i = 0; i < 40; i++) {
            [crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
                crumb.message = [NSString stringWithFormat:@"Thread %zu crumb %d", thread, i];
                // Some too large for a slot, so overflow files are written meanwhile
                crumb.metadata = i % 7 == 0 ? @{@"padding": padding} : @{};
            })];
        }
    });
    NSArray<NSString *> *memory = [crumbs.breadcrumbs valueForKey:@"message"];
    XCTAssertEqual(memory.count, 50);
    XCTAssertEqualObjects([[crumbs cachedBreadcrumbs] valueForKey:@"message"], memory);

    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:50];
    XCTAssertEqualObjects([[nextLaunch cachedBreadcrumbs] valueForKey:@"message"], memory);
}

- (void)testHandoverDuringConcurrentWritesDoesNotDeadlock {
    const NSUInteger max = 20;
    NSObject *guard = [[NSObject alloc] init];
    __block BugsnagBreadcrumbs *current = [self persistingBreadcrumbsWithMax:max];
    [current removeAllBreadcrumbs];
    BugsnagBreadcrumbs * (^ currentStore)(void) = ^{
        @synchronized (guard) {
            return current;
        }
    };
    // The in-memory breadcrumb list is global, but each instance guards it with its own lock, so two instances must
    // not change it at the same time (as in earlier SDK versions; the SDK uses one instance). The test therefore lets
    // one thread at a time change it; the persistent store's locks and queue are still used concurrently.
    NSObject *memoryListLock = [[NSObject alloc] init];
    NSString *padding = Padding(6000);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_t group = dispatch_group_create();

    // Writers: small and large breadcrumbs, so overflow files are written during the handovers
    for (int thread = 0; thread < 4; thread++) {
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < 300; i++) {
                BugsnagBreadcrumb *breadcrumb = WithBlock(^(BugsnagBreadcrumb *crumb) {
                    crumb.message = [NSString stringWithFormat:@"T%d-%d", thread, i];
                    crumb.metadata = i % 3 == 0 ? @{@"padding": padding} : @{};
                });
                @synchronized (memoryListLock) {
                    [currentStore() addBreadcrumb:breadcrumb];
                }
            }
        });
    }
    // A reader: waits for the overflow queue, then takes the store's lock
    dispatch_group_async(group, queue, ^{
        for (int i = 0; i < 50; i++) {
            (void)[currentStore() cachedBreadcrumbs];
        }
    });
    // Handovers: a new store takes the file over (class lock, overflow queue, old store's lock), sometimes resetting it
    dispatch_group_async(group, queue, ^{
        for (int i = 0; i < 30; i++) {
            BugsnagBreadcrumbs *next = [self persistingBreadcrumbsWithMax:max];
            if (i % 10 == 0) {
                @synchronized (memoryListLock) {
                    [next removeAllBreadcrumbs];
                }
            }
            @synchronized (guard) {
                current = next;
            }
            usleep(1000);
        }
    });

    if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)) != 0) {
        // Threads that are stuck may hold the store's locks, and cannot be stopped. Teardown and later tests would wait
        // for them or run alongside them, so the test process is stopped instead: the test is reported as crashed.
        fprintf(stderr, "testHandoverDuringConcurrentWritesDoesNotDeadlock: writers, reader and handovers did not "
                "finish within 60 seconds (deadlock?)\n");
        abort();
    }

    // The last store holds a consistent ring: at most max breadcrumbs, each thread's in the order it left them
    BugsnagBreadcrumbs *last = currentStore();
    NSArray<BugsnagBreadcrumb *> *persisted = [last cachedBreadcrumbs];
    XCTAssertLessThanOrEqual(persisted.count, max);
    int lastIndex[4] = {-1, -1, -1, -1};
    for (BugsnagBreadcrumb *crumb in persisted) {
        int thread = -1, index = -1;
        XCTAssertEqual(sscanf(crumb.message.UTF8String, "T%d-%d", &thread, &index), 2, @"%@", crumb.message);
        if (thread < 0 || thread > 3) {
            XCTFail(@"Unexpected breadcrumb %@", crumb.message);
            continue;
        }
        XCTAssertGreaterThan(index, lastIndex[thread], @"%@ is out of order", crumb.message);
        lastIndex[thread] = index;
        if (index % 3 == 0) {
            XCTAssertEqualObjects(crumb.metadata[@"padding"], padding, @"%@ is incomplete", crumb.message);
        }
    }
    XCTAssertLessThanOrEqual(OverflowFiles().count, max);
    self.crumbs = last;
}

- (void)testResetWhileOverflowFilesAreBeingWritten {
    self.crumbs = [self persistingBreadcrumbsWithMax:5];
    [self.crumbs removeAllBreadcrumbs];
    for (int i = 0; i < 5; i++) {
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Large %d", i];
            crumb.metadata = @{@"padding": Padding(20000)};
        })];
    }
    // No wait for the overflow queue: the files may still be being written
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"After reset")];
    [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Large after reset";
        crumb.metadata = @{@"padding": Padding(20000)};
    })];

    // Waits for the overflow queue, so every write from before the reset has finished
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"After reset", @"Large after reset"]));
    XCTAssertEqual(OverflowFiles().count, 1, @"%@", OverflowFiles());
    NSString *expectedFile = [NSString stringWithFormat:@"%08x-2.overflow", self.crumbs.generation];
    XCTAssertEqualObjects(OverflowFiles().firstObject.lastPathComponent, expectedFile);

    // The next launch reads only what was written after the reset
    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:5];
    NSArray<BugsnagBreadcrumb *> *recovered = [nextLaunch cachedBreadcrumbs];
    XCTAssertEqualObjects([recovered valueForKey:@"message"], (@[@"After reset", @"Large after reset"]));
    XCTAssertEqualObjects(recovered.lastObject.metadata[@"padding"], Padding(20000));
    self.crumbs = nextLaunch;
}

- (void)testDamagedLegacyFilesAreSkippedAndRemoved {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    XCTAssertTrue(RemoveStoreAsBeforeUpgrade());

    NSString *directory = BreadcrumbsDirectory();
    NSData *valid0 = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy 0") objectValue] options:0 error:nil];
    NSData *valid3 = [NSJSONSerialization dataWithJSONObject:[WithMessage(@"Legacy 3") objectValue] options:0 error:nil];
    NSDictionary<NSString *, NSData *> *files = @{
        @"0.json": valid0,
        @"1.json": [@"{\"timestamp\":" dataUsingEncoding:NSUTF8StringEncoding], // cut short
        @"2.json": [NSData data],                                              // empty
        @"3.json": valid3,
        @"4.json": [@"[1,2,3]" dataUsingEncoding:NSUTF8StringEncoding],        // not a breadcrumb
    };
    for (NSString *name in files) {
        XCTAssertTrue([files[name] writeToFile:[directory stringByAppendingPathComponent:name] atomically:NO]);
    }

    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    NSArray<NSString *> *messages = [[self.crumbs cachedBreadcrumbs] valueForKey:@"message"];
    XCTAssertEqualObjects(messages, (@[@"Legacy 0", @"Legacy 3"]));

    [self.crumbs removeAllBreadcrumbs];
    awaitBreadcrumbSync(self.crumbs);
    XCTAssertEqualObjects([[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil],
                          @[@"breadcrumbs.bin"]);
}

/// A file outside the breadcrumbs directory, removed after the test, for links to point to.
- (NSString *)outsideFileWithData:(NSData *)data {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"bsg-breadcrumb-link-target-%@", [NSUUID UUID].UUIDString]];
    XCTAssertTrue([data writeToFile:path atomically:NO]);
    [self addTeardownBlock:^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }];
    return path;
}

- (void)testOverflowFileIsReadOnlyIfItIsWhatItsSlotSays {
    self.crumbs = [self persistingBreadcrumbsWithMax:10];
    [self.crumbs removeAllBreadcrumbs];
    for (int n = 1; n <= 4; n++) {
        [self.crumbs addBreadcrumb:WithBlock(^(BugsnagBreadcrumb *crumb) {
            crumb.message = [NSString stringWithFormat:@"Large %d", n];
            crumb.metadata = @{@"padding": Padding(6000)};
        })];
    }
    XCTAssertEqual([self.crumbs cachedBreadcrumbs].count, 4); // Also completes the overflow files
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString * (^ overflowPath)(int) = ^(int number) {
        return [BreadcrumbsDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%08x-%d.overflow", self.crumbs.generation, number]];
    };

    // 2: a link, to a file with the right contents
    NSString *target = [self outsideFileWithData:[NSData dataWithContentsOfFile:overflowPath(2)]];
    XCTAssertTrue([fileManager removeItemAtPath:overflowPath(2) error:nil]);
    XCTAssertTrue([fileManager createSymbolicLinkAtPath:overflowPath(2) withDestinationPath:target error:nil]);
    // 3: one byte longer than its slot says
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:overflowPath(3)];
    [handle seekToEndOfFile];
    [handle writeData:[@" " dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
    // 4: not a regular file
    NSString *directoryPath = overflowPath(4);
    XCTAssertTrue([fileManager removeItemAtPath:directoryPath error:nil]);
    XCTAssertTrue([fileManager createDirectoryAtPath:directoryPath withIntermediateDirectories:NO attributes:nil
                                               error:nil]);
    [self addTeardownBlock:^{
        [fileManager removeItemAtPath:directoryPath error:nil];
    }];

    BugsnagBreadcrumbs *nextLaunch = [self persistingBreadcrumbsWithMax:10];
    XCTAssertEqualObjects([[nextLaunch cachedBreadcrumbs] valueForKey:@"message"], @[@"Large 1"]);
    self.crumbs = nextLaunch;
}

- (void)testLegacyFileIsReadOnlyIfRegularAndNotTooLarge {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    XCTAssertTrue(RemoveStoreAsBeforeUpgrade());

    NSString *directory = BreadcrumbsDirectory();
    NSData * (^ json)(BugsnagBreadcrumb *) = ^(BugsnagBreadcrumb *crumb) {
        return [NSJSONSerialization dataWithJSONObject:[crumb objectValue] options:0 error:nil];
    };
    XCTAssertTrue([json(WithMessage(@"Legacy 0")) writeToFile:[directory stringByAppendingPathComponent:@"0.json"]
                                                   atomically:NO]);
    // 1: a link, to a valid breadcrumb outside the directory
    NSString *target = [self outsideFileWithData:json(WithMessage(@"Legacy 1"))];
    XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:[directory stringByAppendingPathComponent:@"1.json"]
                                                      withDestinationPath:target error:nil]);
    // 2: a valid breadcrumb over 16 MB
    NSData *tooLarge = json(WithBlock(^(BugsnagBreadcrumb *crumb) {
        crumb.message = @"Legacy 2";
        crumb.metadata = @{@"padding": Padding(16 * 1024 * 1024)};
    }));
    XCTAssertGreaterThan(tooLarge.length, 16 * 1024 * 1024);
    XCTAssertTrue([tooLarge writeToFile:[directory stringByAppendingPathComponent:@"2.json"] atomically:NO]);
    XCTAssertTrue([json(WithMessage(@"Legacy 3")) writeToFile:[directory stringByAppendingPathComponent:@"3.json"]
                                                   atomically:NO]);

    self.crumbs = [self persistingBreadcrumbsWithMax:100];
    XCTAssertEqualObjects([[self.crumbs cachedBreadcrumbs] valueForKey:@"message"], (@[@"Legacy 0", @"Legacy 3"]));

    // Cleanup removes the link, not the file it points to
    [self.crumbs removeAllBreadcrumbs];
    awaitBreadcrumbSync(self.crumbs);
    XCTAssertEqualObjects([[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil],
                          @[@"breadcrumbs.bin"]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:target]);
}

- (void)testOnlyFilesWithTheSDKsNamesAreReadOrRemoved {
    BugsnagBreadcrumbs *previousLaunch = [self persistingBreadcrumbsWithMax:100];
    [previousLaunch removeAllBreadcrumbs];
    awaitBreadcrumbSync(previousLaunch);
    XCTAssertTrue(RemoveStoreAsBeforeUpgrade());

    NSString *directory = BreadcrumbsDirectory();
    NSData * (^ json)(NSString *) = ^(NSString *message) {
        return [NSJSONSerialization dataWithJSONObject:[WithMessage(message) objectValue] options:0 error:nil];
    };
    NSDictionary<NSString *, NSData *> *sdkFiles = @{
        @"5.json": json(@"Legacy 5"),
        @".dat.nosync43c9.RZFc3z": [NSData data],
        @"5.json.sb-ae4f5909-uk5Fse": [NSData data],
        @"0000abcd-3.overflow": [NSData data], // another generation's
    };
    NSDictionary<NSString *, NSData *> *otherFiles = @{
        @"notes.txt": [NSData data],
        @"x.json": json(@"Not a breadcrumb file"),
        @"12a.json": json(@"Not a breadcrumb file either"),
        @".json": [NSData data],
        @".hidden": [NSData data],
        @".dat.nosync43c9": [NSData data],
        @".dat.nosync43g9.RZFc3z": [NSData data],
        @".dat.nosync43c9.RZFc3z1": [NSData data],
        @"x.json.sb-ae4f5909-uk5Fse": [NSData data],
        @".json.sb-ae4f5909-uk5Fse": [NSData data],
        @"6.json.sb-AE4F5909-uk5Fse": [NSData data], // (Differs from an SDK name by more than case, which
        @"7.json.sb-ae4g5909-uk5Fse": [NSData data], //  a case-insensitive volume would ignore)
        @"5.json.sb-ae4f5909-uk5F": [NSData data],
        @"5.json.sb-ae4f5909-uk5F_e": [NSData data],
        @"abc.overflow": [NSData data],
        @"0000abcg-1.overflow": [NSData data],
        @"0000ABCD-1.overflow": [NSData data],
        @"0000abcd-.overflow": [NSData data],
        @"0000abcd-1x.overflow": [NSData data],
    };
    for (NSDictionary<NSString *, NSData *> *files in @[sdkFiles, otherFiles]) {
        for (NSString *name in files) {
            XCTAssertTrue([files[name] writeToFile:[directory stringByAppendingPathComponent:name] atomically:NO]);
        }
    }
    [self addTeardownBlock:^{
        for (NSString *name in otherFiles) {
            [[NSFileManager defaultManager] removeItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
        }
    }];

    @autoreleasepool {
        // Only "<number>.json" is read as a breadcrumb of an earlier version
        BugsnagBreadcrumbs *store = [self persistingBreadcrumbsWithMax:100];
        XCTAssertEqualObjects([[store cachedBreadcrumbs] valueForKey:@"message"], @[@"Legacy 5"]);

        // Cleanup, by a store that resets breadcrumbs.bin and (below) by one that removes it, leaves other files alone
        [store removeAllBreadcrumbs];
        (void)[store cachedBreadcrumbs]; // Waits for the overflow queue
        awaitBreadcrumbSync(store);
        NSSet<NSString *> *expected = [NSSet setWithArray:[otherFiles.allKeys arrayByAddingObject:@"breadcrumbs.bin"]];
        XCTAssertEqualObjects([NSSet setWithArray:[[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory
                                                                                                     error:nil]],
                              expected);
    }
    // No store in this process has breadcrumbs.bin open now

    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.ooms = NO;
    config.enabledErrorTypes.thermalKills = NO;
    BugsnagBreadcrumbs *notPersisting = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [notPersisting removeAllBreadcrumbs];
    awaitBreadcrumbSync(notPersisting);
    XCTAssertEqualObjects([NSSet setWithArray:[[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory
                                                                                                 error:nil]],
                          [NSSet setWithArray:otherFiles.allKeys]);
    self.crumbs = [self persistingBreadcrumbsWithMax:100];
}

- (void)testShouldNotCacheBreadcrumbsIfOOMsAndThermalKillsAreNotSupported {
    BugsnagConfiguration *config = [[BugsnagConfiguration alloc] initWithApiKey:DUMMY_APIKEY_32CHAR_1];
    config.enabledErrorTypes.thermalKills = NO;
    config.enabledErrorTypes.ooms = NO;
    self.crumbs = [[BugsnagBreadcrumbs alloc] initWithConfiguration:config];
    [self.crumbs removeAllBreadcrumbs];
    [self.crumbs addBreadcrumb:WithMessage(@"this is a test")];
    awaitBreadcrumbSync(self.crumbs);
    NSArray *cachedBredcrumbs = [self.crumbs cachedBreadcrumbs];
    XCTAssertEqual(0, cachedBredcrumbs.count);
}

#endif

@end

#pragma mark -

@implementation BugsnagBreadcrumbs (Testing)

- (NSArray<NSDictionary *> *)arrayValue {
    return [self.breadcrumbs valueForKey:@"objectValue"];
}

@end
