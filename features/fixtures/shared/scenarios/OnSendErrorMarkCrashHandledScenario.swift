import Foundation

/**
 * Crashes, then on relaunch marks the crash as handled in an OnSendError callback, which is the only callback that
 * runs for events from an earlier launch.
 */
class OnSendErrorMarkCrashHandledScenario: Scenario {

    override func configure() {
        super.configure()
        config.autoTrackSessions = false
        config.addOnSendError { event in
            event.unhandled = false
            return true
        }
    }

    override func run() {
        // Start a session so that the crash report carries session.events counts.
        Bugsnag.startSession()
        NSException(name: .rangeException, reason: "OnSendErrorMarkCrashHandledScenario").raise()
    }
}
