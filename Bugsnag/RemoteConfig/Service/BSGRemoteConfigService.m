//
//  BSGRemoteConfigService.m
//  Bugsnag
//
//  Created by Robert Bartoszewski on 11/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import <stdlib.h>
#import "BugsnagConfiguration+Private.h"
#import "BSGRemoteConfigService.h"
#import "BugsnagApiClient.h"
#import "BSG_RFC3339DateTool.h"
#import "BSGJSONSerialization.h"
#import "BugsnagLogger.h"

static NSString *VersionQueryParam = @"version";
static NSString *BundleVersionQueryParam = @"bundleVersion";
static NSString *OSVersionQueryParam = @"osVersion";
static NSString *ReleaseStageQueryParam = @"releaseStage";
static NSString *BinaryArchQueryParam = @"binaryArch";
static NSString *AppIdQueryParam = @"appId";
static NSString *PayloadVersionParam = @"payloadVersion";

static NSString *ContentTypeHeader = @"Content-Type";
static NSString *ETagHeader = @"ETag";
static NSString *IfNoneMatchHeader = @"If-None-Match";
static NSString *CacheControlHeader = @"Cache-Control";
static NSString *CacheControlMaxAgeDirective = @"max-age";
// Identifies the device in the config service's logs.
static NSString *DeviceIdHeader = @"Bugsnag-Device-Id";

static const NSInteger HTTPStatusCodeOK = 200;
static const NSInteger HTTPStatusCodeNotModified = 304;

static const NSTimeInterval RequestTimeoutInterval = 30;

NSTimeInterval const BSGRemoteConfigShortMaxAge = 60;

NSString * const BSGRemoteConfigPayloadVersion = @"1";

static NSString *_Nullable BSGHeaderValue(NSDictionary<id, id> *headers, NSString *name) {
    for (id key in headers) {
        if ([key isKindOfClass:[NSString class]] &&
            [((NSString *)key) caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = headers[key];
            return [value isKindOfClass:[NSString class]] ? value : nil;
        }
    }
    return nil;
}

// Whether two ETags name the same version. The weak prefix ("W/") is ignored, as If-None-Match does (RFC 9110
// section 13.1.2), so a 304 that marks the ETag weak still confirms the config.
static BOOL BSGETagsMatch(NSString *_Nullable first, NSString *_Nullable second) {
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *a = [first stringByTrimmingCharactersInSet:whitespace];
    NSString *b = [second stringByTrimmingCharactersInSet:whitespace];
    if ([a hasPrefix:@"W/"]) { a = [a substringFromIndex:2]; }
    if ([b hasPrefix:@"W/"]) { b = [b substringFromIndex:2]; }
    return a.length > 0 && [a isEqualToString:b];
}

// The device has no usable connection, so the request never reached the config service.
static BOOL BSGIsNetworkUnavailableError(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) {
        return NO;
    }
    switch (error.code) {
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorInternationalRoamingOff:
        case NSURLErrorDataNotAllowed:
            return YES;
        default:
            return NO;
    }
}

@implementation BSGRemoteConfigServiceResponse

+ (instancetype)responseWithConfig:(BSGRemoteConfiguration *)config {
    return [[self alloc] initWithType:BSGRemoteConfigServiceResponseTypeSuccess config:config error:nil];
}

+ (instancetype)responseWithError:(NSError *)error {
    return [[self alloc] initWithType:BSGRemoteConfigServiceResponseTypeError config:nil error:error];
}

- (instancetype)initWithType:(BSGRemoteConfigServiceResponseType)type
                      config:(BSGRemoteConfiguration *)config
                       error:(NSError *)error {
    self = [super init];
    if (self) {
        _type = type;
        _configuration = config;
        _error = error;
    }
    return self;
}

@end

@interface BSGRemoteConfigService ()

@property (nonatomic, strong) BugsnagConfiguration *configuration;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) BugsnagNotifier *notifier;
@property (nonatomic, strong) BugsnagDevice *device;
@property (nonatomic, strong) BugsnagApp *app;

@end

@implementation BSGRemoteConfigService

+ (instancetype)serviceWithSession:(NSURLSession *)session
                     configuration:(BugsnagConfiguration *)configuration
                          notifier:(BugsnagNotifier *)notifier
                            device:(BugsnagDevice *)device
                               app:(BugsnagApp *)app {
    return [[self alloc] initWithSession:session
                           configuration:configuration
                                notifier:notifier
                                  device:device
                                     app:app];
}

- (instancetype)initWithSession:(NSURLSession *)session
                  configuration:(BugsnagConfiguration *)configuration
                       notifier:(BugsnagNotifier *)notifier
                         device:(BugsnagDevice *)device
                            app:(BugsnagApp *)app {
    self = [super init];
    if (self) {
        _session = session;
        _configuration = configuration;
        _notifier = notifier;
        _device = device;
        _app = app;
    }
    return self;
}

- (void)loadRemoteConfigWithETag:(NSString *)etag completion:(BSGRemoteConfigServiceCompletion)completion {
    NSURL *configUrl = self.configuration.configurationURL;
    if (!configUrl) {
        completion([BSGRemoteConfigServiceResponse responseWithError:[self noUrlError]]);
        return;
    }
    NSString *sentETag = [etag stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // The ETag is read back from the cache file and sent as a header, so never send one with control characters
    // (a line break would start another header).
    if (sentETag.length == 0 ||
        [sentETag rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        sentETag = nil;
    }
    NSURLRequest *request = [self requestWithUrl:configUrl etag:sentETag];
    if (!request) {
        completion([BSGRemoteConfigServiceResponse responseWithError:[self requestBuildingError]]);
        return;
    }
    [self downloadRemoteConfigWithRequest:request
                                 sentETag:sentETag
                               completion:completion];
}

#pragma mark - Helpers

- (void)downloadRemoteConfigWithRequest:(NSURLRequest *)request
                               sentETag:(NSString *)sentETag
                             completion:(BSGRemoteConfigServiceCompletion)completion {
    __weak typeof(self) weakSelf = self;
    [[self.session dataTaskWithRequest:request
                     completionHandler:^(NSData * _Nullable data,
                                         NSURLResponse * _Nullable response,
                                         NSError * _Nullable error) {
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            completion([BSGRemoteConfigServiceResponse responseWithError:error]);
            return;
        }
        if (error) {
            // The request did not complete. The error can come with an HTTP response when the connection failed
            // after the headers arrived (lost, timed out or cancelled mid-body): the body is then missing or cut
            // short, so the response must not be used as a config. It is a failure unless the request was never
            // sent because the device had no connection.
            BSGRemoteConfigServiceResponse *errorResponse = [BSGRemoteConfigServiceResponse responseWithError:error];
            errorResponse.networkUnavailable = BSGIsNetworkUnavailableError(error);
            completion(errorResponse);
            return;
        }

        if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
            // Only an HTTP response has a status, an ETag and Cache-Control. Anything else (only possible with a
            // configuration URL that is not http or https) cannot be validated or given a safe lifetime.
            completion([BSGRemoteConfigServiceResponse responseWithError:[strongSelf configNotValidError]]);
            return;
        }
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        if (httpResponse.statusCode == HTTPStatusCodeNotModified) {
            completion([strongSelf notModifiedResponseFor:httpResponse sentETag:sentETag]);
            return;
        }
        // Only a 200 carries a new config; every other status is a failure. A Retry-After header is ignored:
        // every failure waits for the retry backoff.
        if (httpResponse.statusCode != HTTPStatusCodeOK) {
            completion([BSGRemoteConfigServiceResponse responseWithError:
                        [strongSelf unexpectedResponseErrorWithStatusCode:httpResponse.statusCode]]);
            return;
        }
        // An empty or blank ETag names no version, so it counts as missing.
        NSString *etag = [BSGHeaderValue(httpResponse.allHeaderFields, ETagHeader)
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (etag.length == 0) {
            // Every 200 must carry an ETag. Without one the config is invalid, so the fetch fails and backs off.
            bsg_log_debug(@"Remote config response has no ETag; ignoring it");
            completion([BSGRemoteConfigServiceResponse responseWithError:[strongSelf configNotValidError]]);
            return;
        }
        NSTimeInterval maxAge = [BSGRemoteConfigService maxAgeFromCacheControl:
                                 BSGHeaderValue(httpResponse.allHeaderFields, CacheControlHeader)];
        if (maxAge < 0) {
            // Every 200 must say how long its config lasts. A missing or invalid max-age is a server mistake, so
            // the config is not used and the fetch backs off. (max-age=0 is valid; see -lifetimeForMaxAge:.)
            bsg_log_debug(@"Remote config response has no valid Cache-Control max-age; ignoring it");
            completion([BSGRemoteConfigServiceResponse responseWithError:[strongSelf configNotValidError]]);
            return;
        }
        double randomFraction = (double)arc4random() / (double)UINT32_MAX;
        NSDate *expiryDate = [NSDate dateWithTimeIntervalSinceNow:[strongSelf lifetimeForMaxAge:maxAge
                                                                                 randomFraction:randomFraction]];
        if ([data length] == 0) {
            BSGRemoteConfiguration *emptyConfig = [BSGRemoteConfiguration configFromJson:@{}
                                                                                    eTag:etag
                                                                              expiryDate:expiryDate];
            completion([BSGRemoteConfigServiceResponse responseWithConfig:emptyConfig]);
            return;
        }

        NSData *content = data ?: [NSData data];
        NSError *jsonError = nil;
        NSDictionary *configJson = BSGJSONDictionaryFromData(content, 0, &jsonError);
        if (!configJson) {
            completion([BSGRemoteConfigServiceResponse responseWithError:jsonError]);
            return;
        }
        
        // The tag and expiry come from the response headers, never from the body.
        BSGRemoteConfiguration *remoteConfig = [BSGRemoteConfiguration configFromJson:configJson
                                                                                 eTag:etag
                                                                           expiryDate:expiryDate];
        
        if (remoteConfig) {
            completion([BSGRemoteConfigServiceResponse responseWithConfig:remoteConfig]);
        } else {
            completion([BSGRemoteConfigServiceResponse responseWithError:[strongSelf configNotValidError]]);
        }
    }] resume];
}

// A 304 only keeps the cached config when it confirms the exact version the request asked about and says how long
// it now lasts. Anything else confirms nothing, so it is a failure.
- (BSGRemoteConfigServiceResponse *)notModifiedResponseFor:(NSHTTPURLResponse *)httpResponse sentETag:(NSString *)sentETag {
    NSError *error = [self unexpectedResponseErrorWithStatusCode:httpResponse.statusCode];
    if (!sentETag) {
        bsg_log_debug(@"Remote config response is 304 but no config is cached");
        BSGRemoteConfigServiceResponse *response = [BSGRemoteConfigServiceResponse responseWithError:error];
        response.notModifiedWithoutCachedConfig = YES;
        return response;
    }
    NSString *etag = BSGHeaderValue(httpResponse.allHeaderFields, ETagHeader);
    if (!BSGETagsMatch(etag, sentETag)) {
        bsg_log_debug(@"Remote config response is 304 without the cached config's ETag; ignoring it");
        return [BSGRemoteConfigServiceResponse responseWithError:error];
    }
    NSTimeInterval maxAge = [BSGRemoteConfigService maxAgeFromCacheControl:
                             BSGHeaderValue(httpResponse.allHeaderFields, CacheControlHeader)];
    if (maxAge < 0) {
        bsg_log_debug(@"Remote config response is 304 without a valid Cache-Control max-age; ignoring it");
        return [BSGRemoteConfigServiceResponse responseWithError:error];
    }
    double randomFraction = (double)arc4random() / (double)UINT32_MAX;
    BSGRemoteConfigServiceResponse *response = [BSGRemoteConfigServiceResponse new];
    response.type = BSGRemoteConfigServiceResponseTypeNotModified;
    response.configurationTag = sentETag;
    response.expiryDate = [NSDate dateWithTimeIntervalSinceNow:[self lifetimeForMaxAge:maxAge randomFraction:randomFraction]];
    return response;
}

- (NSError *)noUrlError {
    return [NSError errorWithDomain:@"BSGRemoteConfigServiceDomain" code:0 userInfo:@{}];
}

- (NSError *)requestBuildingError {
    return [NSError errorWithDomain:@"BSGRemoteConfigServiceDomain" code:1 userInfo:@{}];
}

- (NSError *)configNotValidError {
    return [NSError errorWithDomain:@"BSGRemoteConfigServiceDomain" code:2 userInfo:@{}];
}

- (NSError *)unexpectedResponseErrorWithStatusCode:(NSInteger)statusCode {
    return [NSError errorWithDomain:@"BSGRemoteConfigServiceDomain"
                               code:statusCode
                           userInfo:@{NSLocalizedDescriptionKey: @"Unexpected Remote Config response"}];
}

- (NSTimeInterval)lifetimeForMaxAge:(NSTimeInterval)maxAge randomFraction:(double)randomFraction {
    // Lengthens a very short lifetime: a successful fetch starts no cooldown, so without this every error after
    // a config with max-age=0 (or a few seconds) expired would fetch it again.
    NSTimeInterval padding = MAX(0, self.configuration.remoteConfigShortLifetimePadding);
    if (maxAge <= 0) {
        // A random extra wait, so devices that fetched together do not all fetch again at the same moment.
        double fraction = MIN(1.0, MAX(0.0, randomFraction));
        return padding + padding * fraction;
    }
    if (maxAge <= BSGRemoteConfigShortMaxAge) {
        return maxAge + padding;
    }
    return maxAge;
}

+ (NSTimeInterval)maxAgeFromCacheControl:(NSString *)cacheControl {
    if (cacheControl.length == 0) {
        return -1;
    }
    NSArray *directives = [cacheControl componentsSeparatedByString:@","];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceCharacterSet];

    for (NSString *directive in directives) {
        // Directive names are case-insensitive, and a value may be quoted (RFC 9111 section 5.2), so
        // "MAX-AGE=3600" and max-age="3600" mean the same as max-age=3600.
        NSRange equals = [directive rangeOfString:@"="];
        if (equals.location == NSNotFound) {
            continue;
        }
        NSString *name = [[directive substringToIndex:equals.location] stringByTrimmingCharactersInSet:whitespace];
        if ([name caseInsensitiveCompare:CacheControlMaxAgeDirective] != NSOrderedSame) {
            continue;
        }
        NSString *maxAgeValue = [[directive substringFromIndex:NSMaxRange(equals)] stringByTrimmingCharactersInSet:whitespace];
        if (maxAgeValue.length >= 2 && [maxAgeValue hasPrefix:@"\""] && [maxAgeValue hasSuffix:@"\""]) {
            maxAgeValue = [maxAgeValue substringWithRange:NSMakeRange(1, maxAgeValue.length - 2)];
        }
        // The whole value must be a number: "abc", "" or "10s" are invalid rather than 0, which is a valid max-age.
        NSScanner *scanner = [NSScanner scannerWithString:maxAgeValue];
        double maxAge = 0;
        if (![scanner scanDouble:&maxAge] || !scanner.isAtEnd) {
            return -1;
        }
        // A negative value, or one too large to be a number (e.g. 1e999), is invalid.
        return isfinite(maxAge) && maxAge >= 0 ? maxAge : -1;
    }

    return -1;
}

- (NSURLRequest *)requestWithUrl:(NSURL *)url etag:(NSString *)etag {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    if (etag) {
        headers[IfNoneMatchHeader] = etag;
    }
    headers[ContentTypeHeader] = @"application/json";
    headers[BugsnagHTTPHeaderNameApiKey] = self.configuration.apiKey;
    headers[BugsnagHTTPHeaderNameNotifierName] = self.notifier.name;
    headers[BugsnagHTTPHeaderNameNotifierVersion] = self.notifier.version;
    if (self.device.id.length > 0) {
        headers[DeviceIdHeader] = self.device.id;
    }
    
    NSURLComponents *urlComponents = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSURLQueryItem *versionQueryItem = [NSURLQueryItem queryItemWithName:VersionQueryParam
                                                                   value:self.app.version];
    NSURLQueryItem *bundleVersionQueryItem = [NSURLQueryItem queryItemWithName:BundleVersionQueryParam
                                                                         value:self.app.bundleVersion];
    NSURLQueryItem *osVersionQueryItem = [NSURLQueryItem queryItemWithName:OSVersionQueryParam
                                                                     value:self.device.osVersion];
    NSURLQueryItem *releaseStageQueryItem = [NSURLQueryItem queryItemWithName:ReleaseStageQueryParam
                                                                        value:self.app.releaseStage];
    NSURLQueryItem *binaryArchQueryItem = [NSURLQueryItem queryItemWithName:BinaryArchQueryParam
                                                                      value:self.app.binaryArch];
    NSURLQueryItem *appIdQueryItem = [NSURLQueryItem queryItemWithName:AppIdQueryParam
                                                                 value:self.app.id];
    NSURLQueryItem *payloadVersionQueryItem = [NSURLQueryItem queryItemWithName:PayloadVersionParam
                                                                          value:BSGRemoteConfigPayloadVersion];
    
    
    urlComponents.queryItems = @[versionQueryItem,
                                 bundleVersionQueryItem,
                                 osVersionQueryItem,
                                 releaseStageQueryItem,
                                 binaryArchQueryItem,
                                 appIdQueryItem,
                                 payloadVersionQueryItem];
    NSURL *finalUrl = urlComponents.URL;
    
    if (!finalUrl) {
        return nil;
    }
    
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:finalUrl];
    request.allHTTPHeaderFields = headers;
    request.HTTPMethod = @"GET";
    request.cachePolicy = NSURLRequestReloadIgnoringCacheData;
    request.timeoutInterval = RequestTimeoutInterval;
    // The request goes through the shared session, which BugsnagNetworkRequestPlugin traces; without this a failed
    // fetch would appear as an HTTPError (and every fetch as a breadcrumb) in the app's own project.
    [NSURLProtocol setProperty:@YES forKey:BSGInternalRequestPropertyKey inRequest:request];

    return request;
}

@end
