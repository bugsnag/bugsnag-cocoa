//
//  BSGRemoteConfigHandler.h
//  Bugsnag
//
//  Created by Robert Bartoszewski on 12/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import "../Service/BSGRemoteConfigService.h"
#import "../Store/BSGRemoteConfigStore.h"

@interface BSGRemoteConfigHandler : NSObject

+ (instancetype)handlerWithService:(BSGRemoteConfigService *)service
                             store:(BSGRemoteConfigStore *)store
                     configuration:(BugsnagConfiguration *)configuration;

/**
 * The config whose rules apply, or nil. There is no refresh timer: if no valid config is cached, or the cached one
 * is in the last part of its lifetime, this starts a fetch in the background (unless one is in progress, a retry
 * cooldown is active or the device is offline) and returns without waiting for it.
 */
- (BSGRemoteConfiguration *)currentConfiguration;
/// Loads the cached config and retry state in the background. Starts no fetch.
- (void)initialize;
/// Changes every time the current config is replaced or cleared. Rules built from the config can be reused while
/// it is unchanged.
- (NSUInteger)configurationGeneration;
- (BOOL)hasValidConfig;
- (BOOL)isRemoteConfigEnabled;
/**
 * Starts a background refresh if the current config is in the last part of its lifetime. For callers that
 * reuse rules built from a valid config without asking for the config again.
 */
- (void)refreshConfigurationIfDue;

/**
 * Exponential backoff delay ceiling for the given consecutive failure index (k):
 * min(24h, 15min * 4^k)
 */
+ (NSTimeInterval)backoffDelayForFailureIndex:(NSUInteger)failureIndex;

/**
 * Equal Jitter wait for the given failure index: (delay / 2) + (delay / 2) * randomFraction,
 * where randomFraction is in the range [0, 1].
 */
+ (NSTimeInterval)backoffWaitForFailureIndex:(NSUInteger)failureIndex randomFraction:(double)randomFraction;

@end
