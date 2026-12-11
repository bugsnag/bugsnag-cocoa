//
//  BSGRemoteConfiguration.m
//  Bugsnag
//
//  Created by Robert Bartoszewski on 11/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import "BSGRemoteConfiguration.h"
#import "BSG_RFC3339DateTool.h"

static NSString const *ConfigurationTagKey = @"configurationTag";
static NSString const *ExpiryDateKey = @"expiryDate";
static NSString const *FetchedAtKey = @"fetchedAt";
static NSString const *DiscardRulesKey = @"discardRules";
static NSString const *MatchTypeKey = @"matchType";

@implementation BSGRemoteConfigurationDiscardRule

+ (instancetype)ruleFromJson:(NSDictionary *)json {
    NSString *matchType = json[MatchTypeKey];
    if (![matchType isKindOfClass:[NSString class]]) {
        return nil;
    }
    return [[self alloc] initWithMatchType:matchType json:json];
}

- (instancetype)initWithMatchType:(NSString *)matchType json:(NSDictionary *)json {
    if ((self = [super init])) {
        _matchType = matchType;
        _json = json;
    }
    return self;
}

@end

@implementation BSGRemoteConfiguration

+ (instancetype)configFromJson:(NSDictionary *)json {
    NSString *configurationTag = json[ConfigurationTagKey];
    NSDate *expiryDate = [BSG_RFC3339DateTool dateFromString:json[ExpiryDateKey]];
    BSGRemoteConfiguration *config = [self configFromJson:json
                                                     eTag:configurationTag
                                               expiryDate:expiryDate];
    id fetchedAt = json[FetchedAtKey];
    if ([fetchedAt isKindOfClass:[NSString class]]) {
        config.fetchedAt = [BSG_RFC3339DateTool dateFromString:fetchedAt];
    }
    return config;
}

+ (instancetype)configFromJson:(NSDictionary *)json
                          eTag:(NSString *)eTag
                    expiryDate:(NSDate *)expiryDate {
    if (![eTag isKindOfClass:[NSString class]] ||
        ![expiryDate isKindOfClass:[NSDate class]]) {
        return nil;
    }
    NSMutableArray *discardRules = [NSMutableArray array];
    // The JSON comes from the config service or the cache file, so check every type before using it. Iterating a
    // value that is not an array (null, a string, a number) throws, and nothing up the stack catches it: a bad
    // response would crash the app, and a bad cache file would crash it on every launch.
    id discardRulesJson = [json isKindOfClass:[NSDictionary class]] ? json[DiscardRulesKey] : nil;
    if (![discardRulesJson isKindOfClass:[NSArray class]]) {
        discardRulesJson = nil;
    }
    for (NSDictionary *ruleJson in (NSArray *)discardRulesJson) {
        if (![ruleJson isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        BSGRemoteConfigurationDiscardRule *rule = [BSGRemoteConfigurationDiscardRule ruleFromJson:ruleJson];
        if (rule) {
            [discardRules addObject:rule];
        }
    }
    return [[self alloc] initWithConfigurationTag:eTag
                                       expiryDate:expiryDate
                                     discardRules:discardRules];
}

- (instancetype)initWithConfigurationTag:(NSString *)configurationTag
                              expiryDate:(NSDate *)expiryDate
                            discardRules:(NSArray<BSGRemoteConfigurationDiscardRule *> *)discardRules {
    if ((self = [super init])) {
        _configurationTag = configurationTag;
        _expiryDate = expiryDate;
        _discardRules = discardRules;
    }
    return self;
}

- (NSDictionary *)toJson {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (self.configurationTag) {
        result[ConfigurationTagKey] = self.configurationTag;
    }
    NSString *expiryDateJson = [BSG_RFC3339DateTool stringFromDate:self.expiryDate];
    if (expiryDateJson) {
        result[ExpiryDateKey] = expiryDateJson;
    }
    NSString *fetchedAtJson = self.fetchedAt ? [BSG_RFC3339DateTool stringFromDate:self.fetchedAt] : nil;
    if (fetchedAtJson) {
        result[FetchedAtKey] = fetchedAtJson;
    }
    NSMutableArray *discardRulesJson = [NSMutableArray array];
    for (BSGRemoteConfigurationDiscardRule *rule in self.discardRules) {
        NSDictionary *ruleJson = [rule json];
        if (ruleJson) {
            [discardRulesJson addObject:ruleJson];
        }
    }
    result[DiscardRulesKey] = discardRulesJson;
    
    return result;
}

@end
