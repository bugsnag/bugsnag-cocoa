Feature: Remote config error-first cache behavior

  Background:
    Given I clear all persistent data

  Scenario: Fresh remote config does not require another request
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=604800                        |
     | header   | ETag          | "fresh-config"                        |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass       | exceptions.0.message |
        | RemoteConfigExpiryError       | Err 0                |
        | RemoteConfigExpiryError       | Err 1                |
        | RemoteConfigExpiryError       | Err 2                |
    Then the error is valid for the error reporting API
    And the event "severity" equals "warning"
    And the event "unhandled" is false
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And the event "severity" equals "warning"
    And the event "unhandled" is false
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And the event "severity" equals "warning"
    And the event "unhandled" is false
    And I discard the oldest error

  Scenario: Expired config refreshes after a successful fetch
    When I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=4                               |
     | header   | ETag          | "short-lived-config"                    |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I wait to receive 3 errors
    # A successful fetch does not start a cooldown, so each expiry allows a refresh
    And I wait to receive between 2 and 3 error config requests
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error

  Scenario: Cooldown prevents a retry after a failed config request
    When I prepare an error config with:
     | type     | name   | value |
     | property | status | 500   |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=604800                          |
     | header   | ETag          | "should-not-be-fetched"                 |
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error

  Scenario: Cooldown after a failed config request persists across a relaunch
    When I prepare an error config with:
     | type     | name   | value |
     | property | status | 503   |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I wait to receive 3 errors
    And I discard all errors
    And I discard the oldest error config request
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=604800                          |
     | header   | ETag          | "should-not-be-fetched"                 |
    And I kill and relaunch the app
    And I run "RemoteConfigExpiryScenario"
    # Errors are still delivered without discard rules while the persisted cooldown is active
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    Then I should receive no error config requests

  Scenario: App upgrade during an active cooldown fetches fresh config
    When I prepare an error config with:
     | type     | name   | value |
     | property | status | 503   |
    And I set the app to "1.0" mode
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I wait to receive 3 errors
    And I discard all errors
    And I discard the oldest error config request
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=604800                          |
     | header   | ETag          | "v2-config"                             |
    And I kill and relaunch the app
    And I set the app to "2.0" mode
    And I run "RemoteConfigExpiryScenario"
    # The 1.0 cooldown does not apply to 2.0, so the first error triggers a fetch
    And I wait for 1 error config to be requested
    And I wait to receive 1 error
    And the error payload field "events.0.exceptions.0.message" equals "Err 0"
    And the error payload field "events.0.app.version" equals "2.0"
    And I discard the oldest error
    Then I should receive no errors

  Scenario: Expired no-rules config is replaced by an ALL rule
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=4                             |
     | header   | ETag          | "no-rules"                            |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=100                            |
     | header   | ETag          | "all-rules"                            |
    And I wait to receive 2 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
    Then the error is valid for the error reporting API
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And I discard the oldest error
    Then I should receive no errors

  Scenario: Expired ALL config is replaced by no rules
    When I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=4                               |
     | header   | ETag          | "all-rules"                             |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=100                           |
     | header   | ETag          | "no-rules"                            |
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |

  Scenario: Expired no-rules config is refreshed by a 304 response
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=4                             |
     | header   | ETag          | "no-rules"                            |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "no-rules" |
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error
    Then the error is valid for the error reporting API
    And the event "unhandled" is false
    And I discard the oldest error

  # A mismatched 304 confirms a different version than the cached one. These scenarios use an expired config:
  # each config's expiry is shortened by a random amount, so this fixture's error timings cannot reliably land
  # in the refresh window of a config that is still valid. The cases where an unexpired config's rules are kept
  # are covered by the unit tests in BSGRemoteConfigLoadProtectionTests.

  Scenario: Expired config answered by a 304 for another version is replaced by the retry's config
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=4                             |
     | header   | ETag          | "v1"                                  |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "v2"        |
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=100                             |
     | header   | ETag          | "v2"                                    |
    # The revalidation gets the mismatched 304 and retries once without a tag; the retry's ALL rule then
    # discards the last error
    And I wait to receive 2 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
    And I discard all errors
    Then I should receive no errors
    And I wait to receive 3 error config requests
    And the error config request "If-None-Match" header is not present
    And I discard the oldest error config request
    And the error config request "If-None-Match" header equals '"v1"'
    And I discard the oldest error config request
    And the error config request "If-None-Match" header is not present

  Scenario: Expired config answered by a 304 for another version keeps delivering errors when the retry fails
    When I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=4                               |
     | header   | ETag          | "v1"                                    |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "v2"        |
    And I prepare an error config with:
     | type     | name   | value |
     | property | status | 500   |
    # The expired ALL rule no longer applies, the retry fails, and its backoff stops any further request
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    And I wait to receive 3 error config requests
    And I discard the oldest error config request
    And the error config request "If-None-Match" header equals '"v1"'
    And I discard the oldest error config request
    And the error config request "If-None-Match" header is not present

  Scenario: A 304 to the tagless retry does not restore the config the server said is out of date
    When I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=4                               |
     | header   | ETag          | "v1"                                    |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "v2"        |
    And I prepare an error config with:
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "v1"        |
    # The retry sent no tag, so its 304 naming v1 confirms nothing: the ALL rule is not restored and every
    # error is delivered
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    And I wait to receive 3 error config requests
    And I discard the oldest error config request
    And I discard the oldest error config request
    And the error config request "If-None-Match" header is not present

  # The other scenarios zero the first-fetch jitter and the minimum lifetime so their timings are deterministic.
  # This one runs with the SDK's defaults (up to 10 seconds of jitter, at least 15 minutes of lifetime).
  Scenario: With production timing the first error fetches once and a short max-age is kept for the minimum lifetime
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=4                             |
     | header   | ETag          | "production-timing"                   |
    And I set the app to "production-timing" mode
    And I run "RemoteConfigExpiryScenario"
    # The first fetch waits up to 10 seconds; errors are delivered meanwhile and start no second request
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    And I wait to receive 1 error config request
    And the error config request "If-None-Match" header is not present
    And I discard all errors
    And I discard the oldest error config request
    # Give the app a moment to save the config before it is killed, so the relaunch below is not stopped by the
    # cooldown that an attempt interrupted mid-request would start
    And I wait for 1 second
    # max-age=4 has long passed, but the minimum lifetime keeps the cached config, so a relaunch fetches nothing
    And I kill and relaunch the app
    And I set the app to "production-timing" mode
    And I run "RemoteConfigExpiryScenario"
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    Then I should receive no error config requests
