//
//  BSGTestCase.h
//  Bugsnag
//
//  Created by Karl Stenerud on 10.11.23.
//  Copyright © 2023 Bugsnag Inc. All rights reserved.
//

#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

@interface BSGTestCase : XCTestCase

/// Sets an environment variable of the test process, or unsets it when `value` is nil, for the rest of this test only:
/// the value it had before this call (or its absence) is restored when the test ends, even if an assertion failed,
/// so a variable set by the scheme or CI is not lost.
- (void)setEnvironmentVariable:(NSString *)name value:(nullable NSString *)value;

@end

NS_ASSUME_NONNULL_END
