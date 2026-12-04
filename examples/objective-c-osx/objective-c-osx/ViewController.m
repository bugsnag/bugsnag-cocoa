//
//  ViewController.m
//  objective-c-osx
//
//  Created by Simon Maynard on 7/24/15.
//  Copyright (c) 2015 Bugsnag. All rights reserved.
//

#import "ViewController.h"
#import <Bugsnag/Bugsnag.h>
#import <mach/mach.h>

@implementation ViewController

- (IBAction)rethrownExceptionClick:(id)sender {
    @try {
        @throw [NSException exceptionWithName:@"rethrownException" reason:@"reason" userInfo:nil];
    }
    @catch (NSException *exception) {
        @throw exception;
    }
}

- (IBAction)caughtExceptionNotifyClick:(id)sender {
    @try {
        @throw [NSException exceptionWithName:@"caughtExceptionNotify" reason:@"reason" userInfo:nil];
    }
    @catch (NSException *exception) {
        [Bugsnag notify:exception];
    }
}

- (IBAction)uncaughtExceptionClick:(id)sender {
    @throw [NSException exceptionWithName:@"uncaughtException" reason:@"reason" userInfo:nil];
}

- (IBAction)fatalAppHang:(id)sender {
    [NSThread sleepForTimeInterval:3];
    _exit(1);
}

// Creates a Mach port protected by a guard value, then destroys it with the
// wrong guard value. The kernel raises EXC_GUARD (GUARD_TYPE_MACH_PORT,
// kGUARD_EXC_DESTROY)
// and terminates the app. Reopen the app to send the report; it should appear
// as "EXC_GUARD" with the message
// "GUARD_TYPE_MACH_PORT violation: kGUARD_EXC_DESTROY".
//
// macOS 14.1+ only delivers this exception to the app when Developer Mode is
// enabled; otherwise the app is killed without notice and no event is sent.
- (IBAction)guardExceptionClick:(id)sender {
    mach_port_options_t options = {0};
    options.flags = MPO_CONTEXT_AS_GUARD | MPO_STRICT;
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_construct(mach_task_self(), &options, (mach_port_context_t)0x1234, &port);
    if (kr != KERN_SUCCESS) {
        NSLog(@"mach_port_construct failed: %s", mach_error_string(kr));
        return;
    }
    // Destroying the port with the wrong guard value violates the guard.
    mach_port_destruct(mach_task_self(), port, 0, (mach_port_context_t)0x9999);
}

@end
