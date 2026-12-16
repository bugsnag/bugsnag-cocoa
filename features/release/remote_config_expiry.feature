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

  Scenario: A 304 for the cached config after expiry keeps its rules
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
     | type     | name          | value       |
     | property | status        | 304         |
     | header   | Cache-Control | max-age=100 |
     | header   | ETag          | "all-rules" |
    # Err 0 is sent before the ALL rule arrives. Err 1 comes after the rule expired, so it is sent without rules
    # and its request asks about "all-rules". The 304 confirms it, so the rule applies again and drops Err 2.
    And I wait to receive 2 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
    And I wait to receive 2 error config requests
    And the error config request "If-None-Match" header is not present
    And I discard the oldest error config request
    And the error config request "If-None-Match" header equals '"all-rules"'
    And I discard the oldest error
    And I discard the oldest error
    Then I should receive no errors

  Scenario: A 304 for another version after expiry is a failure and starts the cooldown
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
     | type     | name          | value         |
     | property | status        | 304           |
     | header   | Cache-Control | max-age=100   |
     | header   | ETag          | "other-rules" |
    # The 304 confirms a version the device does not have, so the expired rule stays off and the cooldown stops
    # Err 2 from fetching again
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    And I wait to receive 2 error config requests
    And the error config request "If-None-Match" header is not present
    And I discard the oldest error config request
    And the error config request "If-None-Match" header equals '"all-rules"'

  Scenario: A 200 without max-age is a failure and its rules are not used
    When I prepare an error config with:
     | type     | name   | value                                   |
     | property | body   | @features/support/config/rules_all.json |
     | property | status | 200                                     |
     | header   | ETag   | "no-max-age"                            |
    And I run "RemoteConfigExpiryScenario"
    And I wait for 1 error config to be requested
    And I make the test fixture wait for 1 second
    And I prepare an error config with:
     | type     | name          | value                                   |
     | property | body          | @features/support/config/rules_all.json |
     | property | status        | 200                                     |
     | header   | Cache-Control | max-age=604800                          |
     | header   | ETag          | "should-not-be-fetched"                 |
    # The ALL rule is ignored, so every error is delivered, and the cooldown stops another request
    And I wait to receive 3 errors
    And the received errors match:
        | exceptions.0.errorClass | exceptions.0.message |
        | RemoteConfigExpiryError | Err 0                |
        | RemoteConfigExpiryError | Err 1                |
        | RemoteConfigExpiryError | Err 2                |
    And I wait to receive 1 error config request
    And I discard the oldest error config request
    Then I should receive no error config requests

  # The other scenarios zero the fetch jitter and the short lifetime padding so their timings are deterministic.
  # This one runs with the SDK's defaults (up to 10 seconds of jitter, and 60 seconds added to a max-age of up to
  # 60 seconds).
  Scenario: With production timing the first error fetches once and a short max-age is lengthened by 60 seconds
    When I prepare an error config with:
     | type     | name          | value                                 |
     | property | body          | @features/support/config/no_rules.json |
     | property | status        | 200                                   |
     | header   | Cache-Control | max-age=30                            |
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
    # The config lasts 30 + 60 seconds, so a relaunch soon after fetches nothing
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
