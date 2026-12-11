//
//  BSGRemoteConfigStore.m
//  Bugsnag
//
//  Created by Robert Bartoszewski on 11/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import "BSGRemoteConfigStore.h"
#import "BSGJSONSerialization.h"
#import "BugsnagLogger.h"
#import "BSGUtils.h"
#import "BugsnagEndpointConfiguration.h"
#import "../Service/BSGRemoteConfigService.h"

#import <CommonCrypto/CommonDigest.h>

@interface BSGRemoteConfigStore ()
@property (nonatomic, strong) BSGFileLocations *fileLocations;
// Not named "configuration": a subclass (such as a test store) may declare that for the cached config.
@property (nonatomic, strong) BugsnagConfiguration *notifierConfiguration;
@end

// The first 16 hex digits of the SHA-256 of the given values, encoded as a JSON array so that different values
// can never produce the same input (joining "1.0-2" and "3" with "-" would equal joining "1.0" and "2-3").
static NSString *BSGConfigurationSourceComponent(NSArray<NSString *> *values) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:values options:0 error:nil] ?: [NSData data];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString * const BSGFetchStateAppVersionKey = @"appVersion";
static NSString * const BSGFetchStateBundleVersionKey = @"bundleVersion";
static NSString * const BSGFetchStateSourceIdentifierKey = @"sourceIdentifier";
static NSString * const BSGFetchStateFailureCountKey = @"fetchFailureCount";
static NSString * const BSGFetchStateNextAllowedFetchAtKey = @"nextAllowedFetchAt";
static NSString * const BSGFetchStateAttemptInProgressKey = @"attemptInProgress";

@implementation BSGRemoteConfigFetchState

+ (instancetype)stateFromJson:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    BSGRemoteConfigFetchState *state = [self new];
    id appVersion = json[BSGFetchStateAppVersionKey];
    if ([appVersion isKindOfClass:[NSString class]]) {
        state.appVersion = appVersion;
    }
    id bundleVersion = json[BSGFetchStateBundleVersionKey];
    if ([bundleVersion isKindOfClass:[NSString class]]) {
        state.bundleVersion = bundleVersion;
    }
    id sourceIdentifier = json[BSGFetchStateSourceIdentifierKey];
    if ([sourceIdentifier isKindOfClass:[NSString class]]) {
        state.sourceIdentifier = sourceIdentifier;
    }
    id failureCount = json[BSGFetchStateFailureCountKey];
    if ([failureCount isKindOfClass:[NSNumber class]] && [failureCount integerValue] > 0) {
        state.fetchFailureCount = [failureCount unsignedIntegerValue];
    }
    id nextAllowedFetchAt = json[BSGFetchStateNextAllowedFetchAtKey];
    if ([nextAllowedFetchAt isKindOfClass:[NSNumber class]]) {
        state.nextAllowedFetchAt = [NSDate dateWithTimeIntervalSince1970:[nextAllowedFetchAt doubleValue]];
    }
    id attemptInProgress = json[BSGFetchStateAttemptInProgressKey];
    if ([attemptInProgress isKindOfClass:[NSNumber class]]) {
        state.attemptInProgress = [attemptInProgress boolValue];
    }
    return state;
}

- (NSDictionary *)toJson {
    NSMutableDictionary *json = [NSMutableDictionary dictionary];
    json[BSGFetchStateAppVersionKey] = self.appVersion;
    json[BSGFetchStateBundleVersionKey] = self.bundleVersion;
    json[BSGFetchStateSourceIdentifierKey] = self.sourceIdentifier;
    json[BSGFetchStateFailureCountKey] = @(self.fetchFailureCount);
    if (self.nextAllowedFetchAt) {
        json[BSGFetchStateNextAllowedFetchAtKey] = @([self.nextAllowedFetchAt timeIntervalSince1970]);
    }
    json[BSGFetchStateAttemptInProgressKey] = @(self.attemptInProgress);
    return json;
}

@end

@implementation BSGRemoteConfigStore

+ (instancetype)storeWithLocations:(BSGFileLocations *)fileLocations
                     configuration:(BugsnagConfiguration *)configuration {
    return [[self alloc] initWithLocations:fileLocations
                             configuration:configuration];
}

- (instancetype)initWithLocations:(BSGFileLocations *)fileLocations
                    configuration:(BugsnagConfiguration *)configuration {
    self = [super init];
    if (self) {
        _fileLocations = fileLocations;
        _notifierConfiguration = configuration;
    }
    return self;
}

- (BSGRemoteConfiguration *)saveConfiguration:(BSGRemoteConfiguration *)configuration {
    NSDictionary *configurationJson = [configuration toJson];
    if (!configurationJson) {
        return nil;
    }
    NSString *path = [self configurationFilePath];
    __block BOOL saved = NO;
    // Serialised with other Bugsnag file operations (see saveFetchState:).
    dispatch_sync(BSGGetFileSystemQueue(), ^{
        NSError *error = nil;
        saved = BSGJSONWriteToFileAtomically(configurationJson, path, &error);
        if (!saved) {
            bsg_log_debug(@"%s: %@", __FUNCTION__, error);
        }
    });
    return saved ? configuration : nil;
}

// Covers what the config request is scoped by: the API key and configuration URL (the project and service), the
// app version, build and release stage the request sends, any of which the service's rules can differ for, and
// the payload version, so an SDK that asks for a new config format never reuses one cached in the old format.
// The OS version and architecture are also sent but not included, so an OS update does not refetch every
// device's config. The API key itself never appears in a file name.
- (NSString *)configurationSourceIdentifier {
    BugsnagConfiguration *configuration = self.notifierConfiguration;
    return BSGConfigurationSourceComponent(@[
        configuration.apiKey ?: @"",
        configuration.endpoints.configuration ?: @"",
        configuration.appVersion ?: @"",
        configuration.bundleVersion ?: @"",
        configuration.releaseStage ?: @"",
        BSGRemoteConfigPayloadVersion,
    ]);
}

- (BSGRemoteConfiguration *)loadConfiguration {
    NSError *error = nil;
    NSData *configurationData = [NSData dataWithContentsOfFile:[self configurationFilePath] options:0 error:&error];
    if (error) {
        return nil;
    }
    NSDictionary *configurationJson = BSGJSONDictionaryFromData(configurationData, 0, &error);
    return [BSGRemoteConfiguration configFromJson:configurationJson];
}

- (void)clear {
    NSString *remoteConfigPath = [self.fileLocations remoteConfigurations];
    // Serialised with other Bugsnag file operations (see saveFetchState:).
    dispatch_sync(BSGGetFileSystemQueue(), ^{
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSError *error = nil;
        NSArray<NSString *> *files = [fileManager contentsOfDirectoryAtPath:remoteConfigPath error:&error];
        if (error) {
            bsg_log_debug(@"%s: %@", __FUNCTION__, error);
            return;
        }
        for (NSString *file in files) {
            NSString *filePath = [remoteConfigPath stringByAppendingPathComponent:file];
            NSError *removeError = nil;
            [fileManager removeItemAtPath:filePath error:&removeError];
            if (removeError) {
                bsg_log_debug(@"%s: %@", __FUNCTION__, removeError);
            }
        }
    });
}

- (BSGRemoteConfigFetchState *)loadFetchState {
    NSString *path = self.fileLocations.remoteConfigFetchState;
    if (!path) {
        return nil;
    }
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    if (!data) {
        return nil;
    }
    return [BSGRemoteConfigFetchState stateFromJson:BSGJSONDictionaryFromData(data, 0, &error)];
}

// The fetch state file lives in the Bugsnag root directory, so writes are serialised on the shared
// filesystem queue. This stops a fetch result (handled on the handler's completion queue) from creating files
// while the root directory is being removed, as when tests delete all persistent data. Must not be called on
// that queue.
- (BOOL)saveFetchState:(BSGRemoteConfigFetchState *)fetchState {
    NSString *path = self.fileLocations.remoteConfigFetchState;
    if (!path || !fetchState) {
        return NO;
    }
    NSDictionary *json = [fetchState toJson];
    __block BOOL saved = NO;
    dispatch_sync(BSGGetFileSystemQueue(), ^{
        NSError *error = nil;
        saved = BSGJSONWriteToFileAtomically(json, path, &error);
        if (!saved) {
            bsg_log_debug(@"%s: %@", __FUNCTION__, error);
        }
    });
    return saved;
}

- (void)clearFetchState {
    NSString *path = self.fileLocations.remoteConfigFetchState;
    if (!path) {
        return;
    }
    dispatch_sync(BSGGetFileSystemQueue(), ^{
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return;
        }
        NSError *error = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&error]) {
            bsg_log_debug(@"%s: %@", __FUNCTION__, error);
        }
    });
}

#pragma mark - Helpers

// A version string used in a file name, with path separators replaced.
static NSString *BSGFileNameComponent(NSString *_Nullable value) {
    return [value ?: @"" stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
}

// The config is cached per configurationSourceIdentifier (API key, configuration URL, app version, build and release
// stage), so an app never applies rules fetched for another project, service, build or stage. The readable app
// version and build prefix is only for people inspecting the directory; the identifier is what keeps names apart.
// A file left under another name (an older SDK's, or another source's) is never read, and is removed with the rest
// of the directory when no cached config is found at launch.
- (NSString *)configurationFilePath {
    NSString *fileName = [NSString stringWithFormat:@"core-%@", BSGFileNameComponent(self.notifierConfiguration.appVersion)];
    if (self.notifierConfiguration.bundleVersion.length > 0) {
        fileName = [fileName stringByAppendingFormat:@"-%@", BSGFileNameComponent(self.notifierConfiguration.bundleVersion)];
    }
    fileName = [fileName stringByAppendingFormat:@"-%@", [self configurationSourceIdentifier]];
    return [[self.fileLocations remoteConfigurations] stringByAppendingPathComponent:fileName];
}

@end
