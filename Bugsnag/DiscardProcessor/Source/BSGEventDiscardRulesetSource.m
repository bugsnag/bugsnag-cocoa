//
//  BSGEventDiscardRulesetSource.m
//  Bugsnag
//
//  Created by Robert Bartoszewski on 22/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import "BSGEventDiscardRulesetSource.h"

@interface BSGEventDiscardRulesetSource ()

@property (nonatomic, strong) BSGRemoteConfigHandler *remoteConfigHandler;
@property (nonatomic, strong) BSGEventDiscardRuleFactory *discardRuleFactory;

@end


@implementation BSGEventDiscardRulesetSource

+ (instancetype)sourceWithRemoteConfigHandler:(BSGRemoteConfigHandler *)remoteConfigHandler
                           discardRuleFactory:(BSGEventDiscardRuleFactory *)discardRuleFactory {
    return [[self alloc] initWithRemoteConfigHandler:remoteConfigHandler
                                  discardRuleFactory:discardRuleFactory];
}

- (instancetype)initWithRemoteConfigHandler:(BSGRemoteConfigHandler *)remoteConfigHandler
                         discardRuleFactory:(BSGEventDiscardRuleFactory *)discardRuleFactory {
    self = [super init];
    if (self) {
        _remoteConfigHandler = remoteConfigHandler;
        _discardRuleFactory = discardRuleFactory;
    }
    return self;
}

- (BSGEventDiscardRuleset *)currentRuleset {
    BSGEventDiscardRuleset *ruleset = [BSGEventDiscardRuleset new];
    // Read before the rules are built: if the config changes meanwhile, the ruleset carries the older generation
    // and is rebuilt on the next event, rather than carrying the newer one with the older rules.
    ruleset.configurationGeneration = self.remoteConfigHandler.configurationGeneration;
    ruleset.rules = [self discardRules];
    return ruleset;
}

- (BOOL)isRulesetValid:(BSGEventDiscardRuleset *)ruleset {
    if (!ruleset) {
        return NO;
    }
    BOOL isValid = ruleset.configurationGeneration == self.remoteConfigHandler.configurationGeneration &&
        [self.remoteConfigHandler hasValidConfig];
    if (isValid) {
        // A valid ruleset is reused without asking for the config again, so this is where a refresh
        // before expiry has to start. The current rules keep applying until the new config arrives.
        [self.remoteConfigHandler refreshConfigurationIfDue];
    }
    return isValid;
}

- (NSArray<id<BSGEventDiscardRule>> *)discardRules {
    NSMutableArray<id<BSGEventDiscardRule>> *rules = [NSMutableArray array];
    BSGRemoteConfiguration *remoteConfig = self.remoteConfigHandler.currentConfiguration;
    if (remoteConfig) {
        for (BSGRemoteConfigurationDiscardRule *rule in remoteConfig.discardRules) {
            id<BSGEventDiscardRule> discardRule = [self.discardRuleFactory ruleFromRemoteConfig:rule];
            if (discardRule) {
                [rules addObject:discardRule];
            }
        }
    }
    return rules;
}

@end
