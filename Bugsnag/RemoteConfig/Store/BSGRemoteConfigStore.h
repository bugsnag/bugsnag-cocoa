//
//  BSGRemoteConfigStore.h
//  Bugsnag
//
//  Created by Robert Bartoszewski on 11/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import <Bugsnag/BugsnagConfiguration.h>
#import "Model/BSGRemoteConfiguration.h"
#import "BSGFileLocations.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * Durable retry state for remote config fetches, scoped to the app version and build that wrote it, and to its
 * API key, configuration URL and release stage (see -[BSGRemoteConfigStore configurationSourceIdentifier]).
 */
@interface BSGRemoteConfigFetchState: NSObject

@property (nullable, nonatomic, copy) NSString *appVersion;
@property (nullable, nonatomic, copy) NSString *bundleVersion;
/// The configurationSourceIdentifier of the configuration that wrote this state.
@property (nullable, nonatomic, copy) NSString *sourceIdentifier;
@property (nonatomic) NSUInteger fetchFailureCount;
@property (nullable, nonatomic, strong) NSDate *nextAllowedFetchAt;
/// Set before a request is sent and cleared once its outcome is recorded.
@property (nonatomic) BOOL attemptInProgress;

+ (nullable instancetype)stateFromJson:(nullable NSDictionary *)json;
- (NSDictionary *)toJson;

@end

@interface BSGRemoteConfigStore: NSObject

+ (instancetype)storeWithLocations:(BSGFileLocations *)fileLocations
                     configuration:(BugsnagConfiguration *)configuration;

- (nullable BSGRemoteConfiguration *)saveConfiguration:(nullable BSGRemoteConfiguration *)configuration;
- (nullable BSGRemoteConfiguration *)loadConfiguration;
/// Identifies what the cache and retry state belong to: the API key, configuration URL, app version, build, release
/// stage and payload version. It is the first 16 hex digits of a SHA-256, so it never contains the API key.
- (NSString *)configurationSourceIdentifier;
- (void)clear;

- (nullable BSGRemoteConfigFetchState *)loadFetchState;
- (BOOL)saveFetchState:(nullable BSGRemoteConfigFetchState *)fetchState;
- (void)clearFetchState;

@end

NS_ASSUME_NONNULL_END
