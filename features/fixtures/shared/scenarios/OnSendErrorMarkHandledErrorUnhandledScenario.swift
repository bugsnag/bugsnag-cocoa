import Foundation

/**
 * Notifies a handled error and marks it as unhandled in an OnSendError callback.
 */
class OnSendErrorMarkHandledErrorUnhandledScenario: Scenario {

    override func configure() {
        super.configure()
        config.autoTrackSessions = false
        config.addOnSendError { event in
            event.unhandled = true
            return true
        }
    }

    override func run() {
        // Start a session so that the event carries session.events counts.
        Bugsnag.startSession()
        Bugsnag.notifyError(NSError(domain: "OnSendErrorMarkHandledErrorUnhandledScenario", code: 100))
    }
}
