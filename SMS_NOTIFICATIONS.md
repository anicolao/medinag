# SMS notifications are disabled

SMS delivery is deliberately disabled for every administrator alert, including
missed doses, phone-check failures, and client/backend incidents. The backend
contains no SMS provider send path and the incident handler no longer loads
Twilio credentials. There is no environment switch that turns sending back on.

Incidents are still recorded normally. The `alertAdministrator` function records
`smsState: disabled`, `smsSuppressedAt`, and `smsLog` on the incident under
`administrators/{administrator}/systemIncidents/{incident}`. `smsLog` contains the
message that would have been sent and its administrator/incident identifiers.
It also writes a structured Cloud Logging entry:
“SMS delivery disabled: would send administrator alert.”

No phone number is required to record this intent. No delivery attempt or provider
acceptance is claimed. Duplicate trigger executions do not process the same queued
intent twice. Existing historical SMS acceptance records remain historical; this
change cannot retract messages already accepted by a provider before deployment.

The older SMS-capture walkthroughs describe the previous behavior and are not
evidence of current SMS delivery. The real-Firestore backend integration test
checks log-only behavior with and without a configured number, duplicate/stale
events, no credential bindings, and zero provider requests.
