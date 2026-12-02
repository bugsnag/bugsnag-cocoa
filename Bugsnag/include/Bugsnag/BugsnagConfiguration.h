//
//  BugsnagConfiguration.h
//
//  Created by Conrad Irwin on 2014-10-01.
//
//  Copyright (c) 2014 Bugsnag, Inc. All rights reserved.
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
//

#import <Foundation/Foundation.h>

#import <Bugsnag/BSG_KSCrashReportWriter.h>
#import <Bugsnag/BugsnagBreadcrumb.h>
#import <Bugsnag/BugsnagDefines.h>
#import <Bugsnag/BugsnagEvent.h>
#import <Bugsnag/BugsnagFeatureFlagStore.h>
#import <Bugsnag/BugsnagMetadata.h>
#import <Bugsnag/BugsnagMetadataStore.h>
#import <Bugsnag/BugsnagPlugin.h>

@class BugsnagUser;
@class BugsnagEndpointConfiguration;
@class BugsnagErrorTypes;

NS_ASSUME_NONNULL_BEGIN

/**
 * Controls whether Bugsnag should capture and serialize the state of all threads at the time
 * of an error.
 */
typedef NS_ENUM(NSInteger, BSGThreadSendPolicy) {

    /**
     * Threads should be captured for all events.
     */
    BSGThreadSendPolicyAlways = 0,

    /**
     * Threads should be captured for unhandled events only.
     */
    BSGThreadSendPolicyUnhandledOnly = 1,

    /**
     * Threads should never be captured.
     */
    BSGThreadSendPolicyNever = 2
};

/**
 * Types of telemetry that may be sent to Bugsnag for product improvement purposes.
 */
typedef NS_OPTIONS(NSUInteger, BSGTelemetryOptions) {

    /**
     * Errors within the Bugsnag SDK.
     */
    BSGTelemetryInternalErrors = (1UL << 0),

    /**
     * Information about how Bugsnag has been configured.
     */
    BSGTelemetryUsage = (1UL << 1),

    /**
     * All types of telemetry are enabled by default.
     */
    BSGTelemetryAll = (BSGTelemetryInternalErrors | BSGTelemetryUsage)
};

/**
 * Setting `BugsnagConfiguration.appHangThresholdMillis` to this value disables the reporting of
 * app hangs that ended before the app was terminated.
 */
BUGSNAG_EXTERN const NSUInteger BugsnagAppHangThresholdFatalOnly API_UNAVAILABLE(watchos);

typedef void (^BugsnagAppHangCallback)(BugsnagEvent *_Nonnull event);

/**
 *  A configuration block for modifying an error report
 *
 *  @param event the error report to be modified
 */
typedef BOOL (^BugsnagOnErrorBlock)(BugsnagEvent *_Nonnull event);

/**
 *  A handler for modifying data before sending it to Bugsnag.
 *
 * onSendErrorBlocks will be invoked on a dedicated
 * background queue, which will be different from the queue where the block was originally added.
 *
 *  @param event The event report.
 *
 *  @return YES if the event should be sent
 */
typedef BOOL (^BugsnagOnSendErrorBlock)(BugsnagEvent *_Nonnull event);

/**
 * An opaque object that identifies and allows the removal of a BugsnagOnSendErrorBlock.
 */
typedef id<NSObject> BugsnagOnSendErrorRef;

/**
 *  A configuration block for modifying a captured breadcrumb
 *
 *  @param breadcrumb The breadcrumb
 */
typedef BOOL (^BugsnagOnBreadcrumbBlock)(BugsnagBreadcrumb *_Nonnull breadcrumb);

/**
 * An opaque object that identifies and allows the removal of a BugsnagOnBreadcrumbBlock.
 */
typedef id<NSObject> BugsnagOnBreadcrumbRef;

/**
 * A configuration block for modifying a session. Intended for internal usage only.
 *
 * @param session The session about to be delivered
 */
typedef BOOL (^BugsnagOnSessionBlock)(BugsnagSession *_Nonnull session);

/**
 * An opaque object that identifies and allows the removal of a BugsnagOnSessionBlock.
 */
typedef id<NSObject> BugsnagOnSessionRef;

// =============================================================================
// MARK: - BugsnagConfiguration
// =============================================================================

/**
 * Contains user-provided configuration, including API key and endpoints.
 */
BUGSNAG_EXTERN
@interface BugsnagConfiguration : NSObject <BugsnagFeatureFlagStore, BugsnagMetadataStore>

/**
 * Create a new configuration from the main bundle's infoDictionary, using keys nested under
 * the "bugsnag" key.
 *
 * @return a BugsnagConfiguration containing the options set in the plist file
 */
+ (instancetype)loadConfig;

/**
 * Initializes a new configuration object with the provided API key.
 */
- (instancetype)initWithApiKey:(nullable NSString *)apiKey NS_DESIGNATED_INITIALIZER NS_SWIFT_NAME(init(_:));

/**
 * Required declaration to suppress a superclass designated-initializer error
 */
- (instancetype)init NS_UNAVAILABLE NS_SWIFT_UNAVAILABLE("Use initWithApiKey:");

// -----------------------------------------------------------------------------
// MARK: - Properties
// -----------------------------------------------------------------------------

/**
 *  The API key of a Bugsnag project
 */
@property (copy, nonatomic) NSString *apiKey;

/**
 *  The release stage of the application, such as production, development, beta
 *  et cetera
 */
@property (copy, nullable, nonatomic) NSString *releaseStage;

/**
 *  Release stages which are allowed to notify Bugsnag
 */
@property (copy, nullable, nonatomic) NSSet<NSString *> *enabledReleaseStages;

/**
 * Sets which values should be removed from any Metadata objects before
 * sending them to Bugsnag. Use this if you want to ensure you don't send
 * sensitive data such as passwords, and credit card numbers to our
 * servers. Any keys which contain a match will be filtered.
 *
 * By default, redactedKeys is set to ["password"]. Both string literals and regex
 * values can be supplied to this property.
 */
@property (copy, nullable, nonatomic) NSSet<id> *redactedKeys;

/**
 * A set of strings and / or NSRegularExpression objects that determine which errors should
 * be discarded based on their `errorClass`.
 *
 * Comparisons are case sensitive.
 *
 * OnError / OnSendError blocks will not be called for discarded errors.
 *
 * Some examples of errorClass are: Objective-C exception names like "NSRangeException",
 * signal names like "SIGABRT", mach exception names like "EXC_BREAKPOINT", and Swift
 * error names like "Fatal error".
 */
@property (copy, nullable, nonatomic) NSSet<id> *discardClasses;

/**
 *  A general summary of what was occuring in the application
 */
@property (copy, nullable, atomic) NSString *context;

/**
 *  The version of the application
 */
@property (copy, nullable, nonatomic) NSString *appVersion;

/**
 *  The URL session used to send requests to Bugsnag.
 */
@property (readwrite, strong, nonnull, nonatomic) NSURLSession *session;

/**
 * Controls whether Bugsnag should capture and serialize the state of all threads at the time
 * of an error.
 *
 * By default sendThreads is set to BSGThreadSendPolicyAlways. This can be set to
 * BSGThreadSendPolicyNever to disable or BSGThreadSendPolicyUnhandledOnly
 * to only do so for unhandled errors.
 */
@property (nonatomic) BSGThreadSendPolicy sendThreads API_UNAVAILABLE(watchos);

/**
 *  Optional handler invoked when an error or crash occurs
 */
@property (nullable, nonatomic) void (* onCrashHandler)(const BSG_KSCrashReportWriter *);

/**
 *  YES if uncaught exceptions and other crashes should be reported automatically
 */
@property (nonatomic) BOOL autoDetectErrors;

/**
 * The minimum number of milliseconds of main thread unresponsiveness that will trigger the
 * detection and reporting of an app hang.
 *
 * Set to `BugsnagAppHangThresholdFatalOnly` to disable reporting of app hangs that did not
 * end with the app being force quit by the user or terminated by the system watchdog.
 *
 * By default this is `BugsnagAppHangThresholdFatalOnly`, and can be set to a minimum of 250
 * milliseconds.
 */
@property (nonatomic) NSUInteger appHangThresholdMillis API_UNAVAILABLE(watchos);

/**
 * Whether Bugsnag should report app hangs that occur while the app is in the background.
 *
 * By default this is false.
 */
@property (nonatomic) BOOL reportBackgroundAppHangs API_UNAVAILABLE(watchos);

/**
 * An optional callback invoked when an app hang is detected, before the event is persisted.
 *
 * This can be used to attach time-sensitive in-memory diagnostics that may no longer be available
 * when OnSendError callbacks run after the hang ends or on the next app launch.
 *
 * The callback is invoked synchronously on Bugsnag's app hang detector thread while the main
 * thread is unresponsive. It must return quickly. Do not perform I/O, dispatch synchronously to
 * the main thread, or wait for a lock or actor that may depend on the main thread. Delaying the
 * callback also delays persistence of the app hang event. Mutate the event only during the
 * callback, and do not retain it for asynchronous mutation.
 *
 * The callback may be invoked for a hang that later recovers. When appHangThresholdMillis is set to
 * BugsnagAppHangThresholdFatalOnly, the provisional event is deleted on recovery, so modifications
 * made by this callback are delivered only if the app is terminated while hung.
 *
 * If the app is terminated while hung, the modified event remains on disk. Bugsnag loads it on the
 * next launch, marks it as unhandled, and delivers it without invoking this callback again.
 */
@property (copy, nullable, nonatomic) BugsnagAppHangCallback appHangCallback API_UNAVAILABLE(watchos);

/**
 * Determines whether app sessions should be tracked automatically. By default this value is true.
 * If this value is updated after +[Bugsnag start] is called, only subsequent automatic sessions
 * will be captured.
 *
 * Note: automatic session tracking is not available in App Extensions.
 */
@property (nonatomic) BOOL autoTrackSessions;

/**
 * The amount of time (in milliseconds) after starting Bugsnag that should be considered part of
 * the app's launch.
 *
 * Events that occur during app launch will have the `BugsnagAppWithState.isLaunching` property
 * set to true.
 *
 * By default this value is 5000 milliseconds.
 *
 * Setting this to `0` will cause Bugsnag to consider the app to be launching until
 * `+[Bugsnag markLaunchCompleted]` or `-[BugsnagClient markLaunchCompleted]` has been called.
 */
@property (nonatomic) NSUInteger launchDurationMillis;

/**
 * Determines whether launch crashes should be sent synchronously during `+[Bugsnag start]`.
 *
 * If true and the previous run terminated due to a crash during app launch, `+[Bugsnag start]`
 * will block the calling thread for up to 2 seconds while the crash report is sent.
 *
 * By default this value is true.
 */
@property (nonatomic) BOOL sendLaunchCrashesSynchronously;

/**
 * Whether Bugsnag should try to send crashing errors prior to app termination.
 *
 * Delivery will only be attempted for uncaught Objective-C exceptions and Mach
 * exceptions, and while in progress will block the crashing thread for up to 3
 * seconds.
 *
 * Delivery will be unreliable due to the necessary short timeout and potential
 * memory corruption that caused the crashing error in the first place.
 *
 * If it fails prior to termination, delivery will be reattempted at next launch
 * (the default behavior). 
 *
 * Use of this feature is discouraged because it:
 * - may cause the app to hang while delivery occurs and impact the hang rate
 *   reported in Xcode Organizer
 * - will result in duplicate crashes in your dashboard for crashes that were
 *   fully sent but without receiving an HTTP response within the timeout
 * - may prevent other crash reporters from detecting the crash.
 *
 * By default this value is false.
 */
@property (nonatomic) BOOL attemptDeliveryOnCrash;

/**
 * The types of breadcrumbs which will be captured. By default, this is all types.
 */
@property (nonatomic) BSGEnabledBreadcrumbType enabledBreadcrumbTypes;

/**
 * The app's bundleVersion, set from the CFBundleVersion.  Equivalent to `versionCode` on Android.
 */
@property (copy, nullable, nonatomic) NSString *bundleVersion;

@property (copy, nullable, nonatomic) NSString *appType;

/**
 * Sets the maximum number of events which will be stored. Once the threshold is reached,
 * the oldest events will be deleted.
 *
 * By default, 32 events are persisted.
 */
@property (nonatomic) NSUInteger maxPersistedEvents;

/**
 * Sets the maximum number of sessions which will be stored. Once the threshold is reached,
 * the oldest sessions will be deleted.
 *
 * By default, 128 sessions are persisted.
 */
@property (nonatomic) NSUInteger maxPersistedSessions;

/**
 * Sets the maximum number of breadcrumbs which will be stored. Once the threshold is reached,
 * the oldest breadcrumbs will be deleted.
 *
 * By default, 100 breadcrumbs are stored: this can be amended up to a maximum of 500.
 */
@property (nonatomic) NSUInteger maxBreadcrumbs;

/**
 * The maximum length of breadcrumb messages and metadata string values.
 * 
 * Values longer than this will be truncated prior to sending, after running any OnSendError blocks.
 *
 * The default value is 10000.
 */
@property (nonatomic) NSUInteger maxStringValueLength;

/**
 * Whether User information should be persisted to disk between application runs.
 * Defaults to True.
 */
@property (nonatomic) BOOL persistUser;

/**
 * Whether Bugsnag-managed diagnostic files should be included in iCloud and
 * encrypted Finder/iTunes backups.
 *
 * Defaults to False.
 */
@property (nonatomic) BOOL fileBackupSupport;

/**
 * A class defining the types of error that are reported. By default,
 * all properties are true.
 */
@property (strong, nonatomic) BugsnagErrorTypes *enabledErrorTypes;

/**
 * Set the endpoints to send data to. By default we'll send error reports to
 * https://notify.bugsnag.com, and sessions to https://sessions.bugsnag.com, but you can
 * override this if you are using Bugsnag Enterprise to point to your own Bugsnag endpoint.
 *
 * Please note that it is recommended that you set both endpoints. If the notify endpoint is
 * missing, an assertion will be thrown. If the session endpoint is missing, a warning will be
 * logged and sessions will not be sent automatically.
 */
@property (copy, nonatomic) BugsnagEndpointConfiguration *endpoints;

/**
 * Together with `remoteConfigUpdateTolerance`, sets how long a fetched remote config is used when the config
 * service's response does not say: the lifetime is `remoteConfigUpdateInterval + remoteConfigUpdateTolerance`
 * (26 hours by default). A response with a positive `Cache-Control: max-age` uses that instead; a missing,
 * zero or invalid `max-age` uses this lifetime.
 *
 * Remote config is not refreshed on a timer. It is fetched when Bugsnag sends an error and no valid config is
 * cached. If an error is sent near the end of a config's lifetime, the config is refreshed in the background
 * while its rules keep applying; otherwise it expires, and the next error is sent without rules while a new
 * config is fetched.
 *
 * Whatever the lifetime, it is limited to between 15 minutes and 7 days, then shortened on each device by up to
 * 10% so that devices do not all refresh at once (so a config is kept for at least 13.5 minutes).
 *
 * Defaults to 24 hours.
 */
@property (nonatomic) NSTimeInterval remoteConfigUpdateInterval;

/**
 * Added to `remoteConfigUpdateInterval` to give the lifetime of a fetched remote config when the config
 * service's response has no positive `Cache-Control: max-age`.
 *
 * Defaults to 2 hours.
 */
@property (nonatomic) NSTimeInterval remoteConfigUpdateTolerance;

// =============================================================================
// MARK: - User
// =============================================================================

/**
 * The current user
 */
@property(readonly, retain, nonnull, nonatomic) BugsnagUser *user;

/**
 *  Set user metadata
 *
 *  @param userId ID of the user
 *  @param name   Name of the user
 *  @param email  Email address of the user
 *
 *  If user ID is nil, a Bugsnag-generated Device ID is used for the `user.id` property of events and sessions.
 */
- (void)setUser:(NSString *_Nullable)userId
      withEmail:(NSString *_Nullable)email
        andName:(NSString *_Nullable)name;

// =============================================================================
// MARK: - onSession
// =============================================================================

/**
 *  Add a callback to be invoked before a session is sent to Bugsnag.
 *
 *  @param block A block which can modify the session
 *
 *  @returns An opaque reference to the callback which can be passed to `removeOnSession:`
 */
- (BugsnagOnSessionRef)addOnSessionBlock:(BugsnagOnSessionBlock)block
    NS_SWIFT_NAME(addOnSession(block:));

/**
 * Remove a callback that would be invoked before a session is sent to Bugsnag.
 *
 * @param callback The opaque reference of the callback, returned by `addOnSessionBlock:`
 */
- (void)removeOnSession:(BugsnagOnSessionRef)callback
    NS_SWIFT_NAME(removeOnSession(_:));

/**
 * Deprecated
 */
- (void)removeOnSessionBlock:(BugsnagOnSessionBlock)block
    BUGSNAG_DEPRECATED_WITH_REPLACEMENT("removeOnSession:")
    NS_SWIFT_NAME(removeOnSession(block:));

// =============================================================================
// MARK: - onSend
// =============================================================================

/**
 *  Add a callback to be invoked before a report is sent to Bugsnag, to
 *  change the report contents as needed
 *
 *  @param block A block which returns YES if the report should be sent
 *
 *  @returns An opaque reference to the callback which can be passed to `removeOnSendError:`
 */
- (BugsnagOnSendErrorRef)addOnSendErrorBlock:(BugsnagOnSendErrorBlock)block
    NS_SWIFT_NAME(addOnSendError(block:));

/**
 * Remove the callback that would be invoked before an event is sent.
 *
 * @param callback The opaque reference of the callback, returned by `addOnSendErrorBlock:`
 */
- (void)removeOnSendError:(BugsnagOnSendErrorRef)callback
    NS_SWIFT_NAME(removeOnSendError(_:));

/**
 * Deprecated
 */
- (void)removeOnSendErrorBlock:(BugsnagOnSendErrorBlock)block
    BUGSNAG_DEPRECATED_WITH_REPLACEMENT("removeOnSendError:")
    NS_SWIFT_NAME(removeOnSendError(block:));

// =============================================================================
// MARK: - onBreadcrumb
// =============================================================================

/**
 *  Add a callback to be invoked when a breadcrumb is captured by Bugsnag, to
 *  change the breadcrumb contents as needed
 *
 *  @param block A block which returns YES if the breadcrumb should be captured
 *
 *  @returns An opaque reference to the callback which can be passed to `removeOnBreadcrumb:`
 */
- (BugsnagOnBreadcrumbRef)addOnBreadcrumbBlock:(BugsnagOnBreadcrumbBlock)block
    NS_SWIFT_NAME(addOnBreadcrumb(block:));

/**
 * Remove the callback that would be invoked when a breadcrumb is captured.
 *
 * @param callback The opaque reference of the callback, returned by `addOnBreadcrumbBlock:`
 */
- (void)removeOnBreadcrumb:(BugsnagOnBreadcrumbRef)callback
    NS_SWIFT_NAME(removeOnBreadcrumb(_:));

/**
 * Deprecated
 */
- (void)removeOnBreadcrumbBlock:(BugsnagOnBreadcrumbBlock)block
    BUGSNAG_DEPRECATED_WITH_REPLACEMENT("removeOnBreadcrumb:")
    NS_SWIFT_NAME(removeOnBreadcrumb(block:));

// =============================================================================
// MARK: - Telemetry
// =============================================================================

/**
 * The types of telemetry that may be sent to Bugsnag for product improvement purposes.
 *
 * By default all types of telemetry are enabled.
 */
@property (nonatomic) BSGTelemetryOptions telemetry;

// =============================================================================
// MARK: - Plugins
// =============================================================================

/**
 * Internal interface for adding custom behavior :nodoc:
 */
- (void)addPlugin:(id<BugsnagPlugin> _Nonnull)plugin;

@end

NS_ASSUME_NONNULL_END
