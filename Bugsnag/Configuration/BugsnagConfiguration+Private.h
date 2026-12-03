//
//  BugsnagConfiguration+Private.h
//  Bugsnag
//
//  Created by Nick Dowell on 26/11/2020.
//  Copyright © 2020 Bugsnag Inc. All rights reserved.
//

#import "BSGDefines.h"
#import "BugsnagEndpointConfiguration.h"
#import "BugsnagInternals.h"

@class BugsnagNotifier;

NS_ASSUME_NONNULL_BEGIN

@interface BugsnagEndpointConfiguration ()

/// NO while `configuration` still has its default value (the hosted service); YES once the app has set it, to any
/// value including the hosted URL. When events go to the app's own servers (an On-Premise or proxied setup), remote
/// config is only fetched when the app set it, so its API key, app and device details are not sent to the hosted
/// service by default (see -[BugsnagConfiguration configurationURL]).
@property (nonatomic) BOOL configurationIsExplicit;

/// Whether events go to a Bugsnag-hosted notify host (Bugsnag or Hub). Only the host is compared, ignoring case,
/// scheme, path and a trailing slash, so a hosted app that spells the default URL differently is not treated as
/// On-Premise. Unlike `isCustom`, the sessions endpoint is ignored: an app can blank it to stop sending sessions.
@property (readonly, nonatomic) BOOL notifiesHostedService;

@end


@interface BugsnagConfiguration ()

#pragma mark Initializers

- (instancetype)initWithDictionaryRepresentation:(NSDictionary<NSString *, id> *)JSONObject NS_DESIGNATED_INITIALIZER;

#pragma mark Properties

@property (readonly, nonatomic) NSDictionary<NSString *, id> *dictionaryRepresentation;

@property (nonatomic) BSGMemoryFeatureFlagStore *featureFlagStore;

@property (copy, nonatomic) BugsnagMetadata *metadata;

@property (readonly, nullable, nonatomic) NSURL *notifyURL;

@property (nonatomic) NSMutableSet *plugins;

@property (readonly, nonatomic) BOOL shouldSendReports;

@property (readonly, nonnull, nonatomic) NSURLSession *sessionOrDefault;

@property (readonly, nullable, nonatomic) NSURL *sessionURL;

@property (readonly, nullable, nonatomic) NSURL *configurationURL;

@property (readwrite, retain, nonnull, nonatomic) BugsnagUser *user;

/// Upper bound of the random delay before a device's first remote config fetch, so a fleet whose first
/// errors arrive together does not fetch config in the same second. Defaults to 10 seconds; 0 disables it.
@property (nonatomic) NSTimeInterval remoteConfigFirstFetchJitter;

/// The shortest time a fetched remote config is used before it is fetched again, whatever max-age the
/// server sends. A successful fetch starts no cooldown, so without this floor a very short max-age would
/// make every error request the config again. Defaults to 15 minutes; tests that need a short-lived
/// config set it to 0.
@property (nonatomic) NSTimeInterval remoteConfigMinimumLifetime;

#pragma mark Methods

+ (BOOL)isValidApiKey:(NSString *)apiKey;

+ (instancetype)bsg_loadConfigWithBundle:(NSBundle *)bundle;

- (BOOL)shouldDiscardErrorClass:(NSString *)errorClass;

- (BOOL)shouldRecordBreadcrumbType:(BSGBreadcrumbType)breadcrumbType;

/// Throws an NSInvalidArgumentException if the API key is empty or missing.
/// Logs a warning message if the API key is not in the expected format.
- (void)validate;

@end

@interface BugsnagConfiguration (/* not objc_direct */) <NSCopying>
@end

NS_ASSUME_NONNULL_END
