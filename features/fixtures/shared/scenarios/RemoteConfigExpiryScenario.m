//
//  RemoteConfigExpiryScenario.m
//  iOSTestApp
//
//  Created by Robert Bartoszewski on 26/09/2025.
//  Copyright © 2025 Bugsnag. All rights reserved.
//

#import "Scenario.h"
@interface RemoteConfigExpiryError : NSError
@end
@implementation RemoteConfigExpiryError
@end

@interface RemoteConfigExpiryScenario : Scenario
@end

@implementation RemoteConfigExpiryScenario

- (void)configure {
    [super configure];
    NSURL *configURL = [self.fixtureConfig.mazeRunnerURL URLByAppendingPathComponent:@"error-config"];
    self.config.endpoints.configuration = configURL.absoluteString;
    NSString *mode = self.args.count > 0 ? self.args[0] : nil;
    if ([mode isEqualToString:@"production-timing"]) {
        // Scenario.configure zeroes the fetch jitter and short lifetime padding so timings are deterministic.
        // This mode restores the SDK's defaults to check the error-first flow as customers' apps run it.
        BugsnagConfiguration *defaults = [[BugsnagConfiguration alloc] initWithApiKey:self.fixtureConfig.apiKey];
        for (NSString *key in @[@"remoteConfigFirstFetchJitter", @"remoteConfigShortLifetimePadding"]) {
            [self.config setValue:[defaults valueForKey:key] forKey:key];
        }
    } else if (mode.length > 0) {
        // Any other scenario mode overrides the app version to simulate an app upgrade.
        self.config.appVersion = mode;
    }
}

- (void)run {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSString *message1 = @"Err 0";
        [Bugsnag notifyError:[RemoteConfigExpiryError errorWithDomain:@"com.example"
                                                                 code:401
                                                             userInfo:@{NSLocalizedDescriptionKey: message1}]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *message2 = @"Err 1";
            [Bugsnag notifyError:[RemoteConfigExpiryError errorWithDomain:@"com.example"
                                                                     code:401
                                                                 userInfo:@{NSLocalizedDescriptionKey: message2}]];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                NSString *message3 = @"Err 2";
                [Bugsnag notifyError:[RemoteConfigExpiryError errorWithDomain:@"com.example"
                                                                         code:401
                                                                     userInfo:@{NSLocalizedDescriptionKey: message3}]];
            });
        });
    });
}

@end
