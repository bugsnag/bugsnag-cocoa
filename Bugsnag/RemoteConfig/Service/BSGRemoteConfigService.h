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
    /// A 304 that confirms the config whose ETag the request sent is still current. Only returned when the 304
    /// carries that same ETag and a valid max-age; `expiryDate` is when the confirmed config now expires.
    BSGRemoteConfigServiceResponseTypeNotModified,
    BSGRemoteConfigServiceResponseTypeError,
};

@interface BSGRemoteConfigServiceResponse: NSObject

@property (nonatomic) BSGRemoteConfigServiceResponseType type;
@property (nonatomic, nullable) BSGRemoteConfiguration *configuration;
@property (nonatomic, nullable) NSError *error;
/// For a NotModified response: the ETag it confirmed and when that config now expires.
@property (nonatomic, nullable, copy) NSString *configurationTag;
@property (nonatomic, nullable) NSDate *expiryDate;
/// The request sent no ETag (nothing was cached) and still got a 304, so there is no config to keep.
@property (nonatomic) BOOL notModifiedWithoutCachedConfig;
/// The system did not send the request because the device had no usable connection ("no internet", or roaming or
/// mobile data turned off for the app). Not a failure. Any other error, including a connection lost or a timeout
/// after the request was sent, is a failure.
@property (nonatomic) BOOL networkUnavailable;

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
 * Requests the config. When `etag` is given (the ETag of the expired config still cached on the device) it is sent
 * as If-None-Match, so the service can answer 304 to say that config is still current:
 * - 200 with an ETag and a valid max-age: Success, a new config.
 * - 304 with the same ETag and a valid max-age: NotModified, keep the cached config until the new expiry.
 * - 304 with another or no ETag, or without a valid max-age: Error.
 * - 304 when no ETag was sent: Error with notModifiedWithoutCachedConfig set.
 */
- (void)loadRemoteConfigWithETag:(nullable NSString *)etag
                      completion:(BSGRemoteConfigServiceCompletion)completion;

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
