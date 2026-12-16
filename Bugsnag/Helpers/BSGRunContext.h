//
//  BSGRunContext.h
//  Bugsnag
//
//  Copyright © 2022 Bugsnag Inc. All rights reserved.
//

#include <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <uuid/uuid.h>

#include "BSGDefines.h"

//
// The struct version should be incremented prior to a release if changes have
// been made to BSGRunContext.
//
// During development this is not strictly necessary since last run's data will
// not be loaded if the struct's size has changed.
//
#define BSGRUNCONTEXT_VERSION 5

struct BSGRunContext {
    long structVersion;
    bool isDebuggerAttached;
    bool isLaunching;
    bool isForeground;
    bool isActive;
    bool isTerminating;
    long thermalState;
    uint64_t bootTime;
    uuid_t machoUUID;
    uuid_string_t sessionId;
    double sessionStartTime;
    unsigned long handledCount;
    unsigned long unhandledCount;
#if BSG_HAVE_BATTERY
    float batteryLevel;
    long batteryState;
#endif
#if TARGET_OS_IOS
    long lastKnownOrientation;
#endif
#if BSG_HAVE_OOM_DETECTION
    dispatch_source_memorypressure_flags_t memoryPressure;
#endif
    double timestamp __attribute__((aligned(8)));
    unsigned long long hostMemoryFree;
    unsigned long long memoryAvailable;
    unsigned long long memoryFootprint;
    unsigned long long memoryLimit;
    char bundleVersion[32]; // Won't actually get this long but just to be sure.
};

/// Information about the current run of the app / process.
///
/// This structure is mapped to a file so that changes will be persisted by the OS.
///
/// Guaranteed to be non-null once BSGRunContextInit() is called.
extern struct BSGRunContext *_Nonnull bsg_runContext;

/// Information about the last run of the app / process, if it could be loaded.
extern const struct BSGRunContext *_Nullable bsg_lastRunContext;

#pragma mark -

#ifdef FOUNDATION_EXTERN
void BSGRunContextInit(NSString *_Nonnull path);
#endif

#if BSG_TEST_HOOKS
/// Unit tests only: how many times the observers, memory pressure source and timer were added (once per process).
unsigned BSGRunContextObserverRegistrationCount(void);
#endif

#pragma mark -

size_t bsg_getHostMemory(void);

void BSGRunContextUpdateMemory(void);

void BSGRunContextUpdateTimestamp(void);

#pragma mark -

#ifdef FOUNDATION_EXTERN
static inline bool BSGRunContextWasCriticalThermalState(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
    return bsg_lastRunContext && bsg_lastRunContext->thermalState == NSProcessInfoThermalStateCritical;
#pragma clang diagnostic pop
}
#endif

#if !TARGET_OS_WATCH
bool BSGRunContextWasKilled(void);
#endif

static inline bool BSGRunContextWasLaunching(void) {
    return bsg_lastRunContext && bsg_lastRunContext->isLaunching;
}

#if BSG_HAVE_OOM_DETECTION
static inline bool BSGRunContextWasMemoryWarning(void) {
    return bsg_lastRunContext && bsg_lastRunContext->memoryPressure > DISPATCH_MEMORYPRESSURE_NORMAL;
}

/// Off in the simulator, which has no per app memory limit, unless BUGSNAG_SIMULATOR_OOM_DETECTION
/// is set because something gives the app one there.
static inline bool BSGOutOfMemoryDetectionIsEnabled(void) {
#if TARGET_OS_SIMULATOR
    return getenv("BUGSNAG_SIMULATOR_OOM_DETECTION") != NULL;
#else
    return true;
#endif
}
#endif

static inline bool BSGRunContextWasTerminating(void) {
    return bsg_lastRunContext && bsg_lastRunContext->isTerminating;
}
