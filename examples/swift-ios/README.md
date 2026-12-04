# Example Swift iOS integration with Bugsnag

This application was made to demonstrate various features of the Bugsnag Cocoa notifier when used in an iOS application written in Swift and Objective-C.

When running the application you will see a number of elements that will exercise different features provided by Bugsnag.  These are broadly divided into the following sections:

- Crashes: Events which terminate the app are sent to Bugsnag automatically. Reopen the app after a crash to send reports.
- Handled errors and exceptions: Events which can be handled gracefully can also be reported to Bugsnag.
- Metadata, breadcrumbs, and callbacks: Adding diagnostic data and modifying how the event shows on the Bugsnag dashboard.
- Sessions: Demonstrates the methods of manually determining when sessions are created and expire.

Specific implementation details can be found in the `ViewController.swift` file.

### Running the app

1. Run `pod install`
2. Open the generated workspace in XCode
3. Add your API key to the `bugsnag` dictionary of `Info.plist` 
4. Run the app! There are several examples of different kinds of errors which can be thrown.

#### EXC_GUARD example

The **EXC_GUARD (Mach port guard)** example creates a Mach port protected by a guard value and then destroys it with the wrong guard value. The kernel raises an `EXC_GUARD` exception and terminates the app. Reopen the app to send the report. It should appear on the dashboard with:

- Error class: `EXC_GUARD`
- Message: `GUARD_TYPE_MACH_PORT violation: kGUARD_EXC_DESTROY`
- Metadata: `error.mach.guard` with `type_name` `GUARD_TYPE_MACH_PORT` and `flavor_name` `kGUARD_EXC_DESTROY`

Bugsnag can only report this crash when the operating system delivers the exception to the app:

| Where the app runs | Reported? |
|---|---|
| iOS / iPadOS 17.0 or earlier | Yes |
| iPhone / iPad on iOS 17.1+ with Developer Mode on (always the case when the app was installed from Xcode) | Yes |
| iOS 17.1+ / macOS 14.1+ with Developer Mode off (for example TestFlight or App Store installs) | No: the app is killed without notice |
| macOS app or iOS simulator | Yes when the Mac has Developer Mode on |
| tvOS, watchOS or visionOS | No: Bugsnag does not capture Mach exceptions on these platforms |

As with the other crash examples, run the app without the Xcode debugger attached: stop it in Xcode, then launch it from the device or Dock. Bugsnag does not install its crash handlers while a debugger is attached.

#### Configuration examples

A set of configuration examples have been included underneath the minimum setup.  To use, simply comment out the AppDelegate's: `Bugsnag.start` and uncomment the subsequent configuration lines.

Each line has a brief explanation of what the option does, and for full information please read the documentation at https://docs.bugsnag.com/platforms/ios/configuration-options/.
