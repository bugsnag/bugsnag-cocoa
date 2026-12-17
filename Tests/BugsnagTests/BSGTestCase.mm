//
//  BSGTestCase.m
//  Bugsnag
//
//  Created by Karl Stenerud on 10.11.23.
//  Copyright © 2023 Bugsnag Inc. All rights reserved.
//

#import "BSGTestCase.h"
#import "BSG_KSCrashState.h"
#import "Swizzle.h"
#import <stdatomic.h>

using namespace bugsnag;

@interface BSGWatchKitBundle: NSProxy

@property(nonatomic,readwrite) NSBundle *bundle;
@property(nonatomic,readwrite) NSDictionary *dict;

- (instancetype) initWithBundle:(NSBundle *)bundle;

@end

@implementation BSGWatchKitBundle

- (instancetype) initWithBundle:(NSBundle *)bundle {
    // Force the main bundle's dictionary to have an NSExtension section on WatchOS.
    // This is necessary because the unit tests run in an extension environment but
    // don't set this field that is normally present in a real environment, which
    // confuses our extension detection code in
    // Bugsnag/KSCrash/Source/KSCrash/Recording/BSG_KSSystemInfo.m
    NSMutableDictionary *dict = [NSBundle.mainBundle.infoDictionary mutableCopy];
    if (dict[@"NSExtension"] == nil) {
        dict[@"NSExtension"] = @{
            @"NSExtensionAttributes": @{
                @"WKAppBundleIdentifier": @"com.bugsnag.swift-watchos.watchkitapp",
            },
            @"NSExtensionPointIdentifier": @"com.apple.watchkit",
        };
    }
    _dict = dict;
    _bundle = bundle;

    return self;
}

- (void)forwardInvocation:(NSInvocation *)invocation
{
    if (self.bundle) {
        [invocation setTarget:self.bundle];
        [invocation invoke];
    }
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
    if ([self.bundle methodSignatureForSelector:sel]) {
        return [self.bundle methodSignatureForSelector:sel];
    } else {
        return [super methodSignatureForSelector:sel];
    }
}

- (NSDictionary<NSString *, id> *)infoDictionary {
    return self.dict;
}

@end


/// Code such as +[BSG_KSSystemInfo systemInfo] updates the crash state, which is NULL until a client starts. Gives
/// tests that run before any client (e.g. reordered, or after an XCTest relaunch) a state so they do not crash.
static void BSGEnsureCrashStateExists(void) {
    if (bsg_kscrashstate_currentState()) {
        return;
    }
    static BSG_KSCrash_State state;
    static char *path;
    if (!path) {
        path = strdup([NSTemporaryDirectory() stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"BSGTestCase-crash-state-%d.json", getpid()]].fileSystemRepresentation);
    }
    bsg_kscrashstate_init(path, &state);
}

@implementation BSGTestCase

- (void)setUp {
    if ([super respondsToSelector:@selector(setUp)]) {
        [super setUp];
    }
    BSGEnsureCrashStateExists();

#if TARGET_OS_WATCH
    static _Atomic(bool) hasSwizzled = false;
    bool expectedValue = false;
    if (atomic_compare_exchange_strong(&hasSwizzled, &expectedValue, true)) {
        BSGWatchKitBundle *bundleProxy = [[BSGWatchKitBundle alloc] initWithBundle:NSBundle.mainBundle];
        ObjCSwizzle::setClassMethodImplementation(NSBundle.class, @selector(mainBundle), ^NSBundle *{
            return (NSBundle *)bundleProxy;
        });
    }

#endif
}

- (void)setEnvironmentVariable:(NSString *)name value:(nullable NSString *)value {
    const char *original = getenv(name.UTF8String);
    NSString *originalValue = original ? @(original) : nil;
    // Teardown blocks run last-added first, so several calls for one variable end with its value before the first.
    [self addTeardownBlock:^{
        if (originalValue) {
            setenv(name.UTF8String, originalValue.UTF8String, 1);
        } else {
            unsetenv(name.UTF8String);
        }
    }];
    if (value) {
        setenv(name.UTF8String, value.UTF8String, 1);
    } else {
        unsetenv(name.UTF8String);
    }
}

@end
