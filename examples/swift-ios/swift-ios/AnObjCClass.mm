// Copyright (c) 2016 Bugsnag, Inc. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall remain in place
// in this source code.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

#import "AnObjCClass.h"

#import <mach/mach.h>
#import <stdexcept>

@implementation AnObjCClass

- (void)trap {
    __builtin_trap();
}

- (void)corruptSomeMemory {
    /* Some random data */
    void *cache[] = {
        NULL, NULL, NULL
    };

    void *displayStrings[6] = {
        (void *)"This little piggy went to the meerket",
        (void *)"This little piggy stayed at home",
        cache,
        (void *)"This little piggy had roast beef.",
        (void *)"This little piggy had none.",
        (void *)"And this little piggy went 'Wee! Wee! Wee!' all the way home",
    };

    /* A corrupted/under-retained/re-used piece of memory */
    struct {
        void *isa;
    } corruptObj;
    corruptObj.isa = displayStrings;

    /* Message an invalid/corrupt object. This will deadlock crash reporters
     * using Objective-C. */
    [(__bridge id)&corruptObj class];
}

- (void)accessInvalidMemoryAddress {
    *(int *)0xdeadbeef = 0;
}

- (void)throwCxxException {
    throw std::runtime_error("This is a C++ exception");
}

// Creates a Mach port protected by a guard value, then destroys it with the
// wrong guard value. The kernel raises EXC_GUARD (GUARD_TYPE_MACH_PORT,
// kGUARD_EXC_DESTROY) and terminates the app.
//
// Bugsnag can only report this when the OS delivers the exception to the app:
// iOS/iPadOS 17.0 or earlier, or Developer Mode enabled. An iPhone or iPad running
// the app from Xcode always has Developer Mode on; macOS apps and the simulator
// follow the Mac's Developer Mode setting. On iOS 17.1+ with Developer Mode off
// (TestFlight / App Store installs) the app is killed without notice and no
// event is sent. It is never reported on tvOS, watchOS or visionOS, where
// Bugsnag has no Mach exception handler.
- (void)violateMachPortGuard {
    mach_port_options_t options = {0};
    options.flags = MPO_CONTEXT_AS_GUARD | MPO_STRICT;
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_construct(mach_task_self(), &options,
                                           (mach_port_context_t)0x1234, &port);
    if (kr != KERN_SUCCESS) {
        NSLog(@"mach_port_construct failed: %s", mach_error_string(kr));
        return;
    }
    // Destroying the port with the wrong guard value violates the guard.
    mach_port_destruct(mach_task_self(), port, 0, (mach_port_context_t)0x9999);
}

@end
