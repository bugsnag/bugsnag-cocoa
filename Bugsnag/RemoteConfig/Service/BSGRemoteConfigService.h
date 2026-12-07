//
//  BSGRemoteConfigService.h
//  Bugsnag
//
//  Created by Robert Bartoszewski on 11/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import <Bugsnag/BugsnagConfiguration.h>
#import "../Store/Model/BSGRemoteConfiguration.h"
#import "BugsnagNotifier.h"
#import "BugsnagDevice.h"
#import "BugsnagApp.h"

/// The config format version the request asks for. A cached config fetched with another version is not reused.
FOUNDATION_EXPORT NSString * _Nonnull const BSGRemoteConfigPayloadVersion;

/// The largest max-age (in seconds) that is lengthened: a config whose max-age is above 0 and at most this lasts
/// max-age plus the short lifetime padding (see -lifetimeForMaxAge:randomFraction:).
FOUNDATION_EXPORT NSTimeInterval const BSGRemoteConfigShortMaxAge;

typedef NS_ENUM(NSUInteger, BSGRemoteConfigServiceResponseType) {
    BSGRemoteConfigServiceResponseTypeSuccess,
    BSGRemoteConfigServiceResponseTypeError,
};

@interface BSGRemoteConfigServiceResponse: NSObject

@property (nonatomic) BSGRemoteConfigServiceResponseType type;
@property (nonatomic, nullable) BSGRemoteConfiguration *configuration;
@property (nonatomic, nullable) NSError *error;
/// The request failed because the device had no network connection, not because of the config service.
@property (nonatomic) BOOL networkUnavailable;
/// The request failed before the config service answered (a connection, DNS, socket or timeout error),
/// so the cause may be the device losing its network rather than the service.
@property (nonatomic) BOOL failedWithoutResponse;

@end

typedef void (^BSGRemoteConfigServiceCompletion)(BSGRemoteConfigServiceResponse *_Nonnull response);

NS_ASSUME_NONNULL_BEGIN

@interface BSGRemoteConfigService: NSObject

+ (instancetype)serviceWithSession:(NSURLSession *)session
                     configuration:(BugsnagConfiguration *)configuration
                          notifier:(BugsnagNotifier *)notifier
                            device:(BugsnagDevice *)device
                               app:(BugsnagApp *)app;

/**
 * Requests the full config. The request never sends an ETag (If-None-Match): a config is only fetched when none
 * is valid, so the response is always a full config (200) or a failure. A 304 is treated as a failure.
 */
- (void)loadRemoteConfigWithCompletion:(BSGRemoteConfigServiceCompletion)completion;

/**
 * How long a config lasts for the max-age (in seconds) its 200 response gave, with P the configuration's
 * remoteConfigShortLifetimePadding (60 seconds by default):
 * - max-age 0: P + P * randomFraction (60–120 seconds), where randomFraction is in the range [0, 1].
 * - max-age above 0 and at most BSGRemoteConfigShortMaxAge (60): max-age + P.
 * - a longer max-age: max-age, with no upper limit.
 * A response without a valid max-age is a failure, so it never reaches this.
 */
- (NSTimeInterval)lifetimeForMaxAge:(NSTimeInterval)maxAge randomFraction:(double)randomFraction;

/// The max-age directive of a Cache-Control value, or a negative number when there is none or it is not a
/// non-negative finite number. Names are case-insensitive and the value may be quoted.
+ (NSTimeInterval)maxAgeFromCacheControl:(nullable NSString *)cacheControl;

@end

NS_ASSUME_NONNULL_END
