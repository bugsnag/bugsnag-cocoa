//
//  BSGEventDiscardRuleset.h
//  Bugsnag
//
//  Created by Robert Bartoszewski on 22/09/2025.
//  Copyright © 2025 Bugsnag Inc. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "BSGEventDiscardRule.h"

@interface BSGEventDiscardRuleset : NSObject

/// The remote config handler's configurationGeneration when these rules were built.
@property (nonatomic) NSUInteger configurationGeneration;
@property (nonatomic, strong) NSArray<id<BSGEventDiscardRule>> *rules;

@end
