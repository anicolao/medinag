# One-notification phone status and server pings

## Contract

The updated local-notification phone targets keep **at most one pending local
notification in iOS**. There may be zero when no future occurrence exists, while
permission is unanswered/denied, after the request fires, or following an error.
Zero is not described as protection. The app removes obsolete requests and reads
back the OS inventory before adding a replacement, then verifies its identifier,
deadline and urgency. Old 60-request installations migrate to this policy.

The sole request is the earliest upcoming initial dose or an explicitly chosen,
still-future anchored snooze. A missed old dose cannot consume it with catch-up
repeats. Completing a dose prepares the next initial dose. Snooze remains anchored
to the original dose time using the administrator's snooze setting. A new due dose
retires the old one. The administrator's repeat setting is retained for older
clients, but this build does **not** promise ignored-alert repeats.

Presenting an ignored local notification does not run the app. Another execution
opportunity is necessary to replace it. A silent push, background refresh request,
or local notification registration is **not a guarantee** that execution, visual
presentation, sound, or an on-time patient response will occur. Closely spaced
doses can therefore be missed if the sole notification fires and the app does not
run before the next dose. This explicit limitation follows from the approved
one-pending-notification choice; it must not be hidden behind a green status.

## Check flow

1. The phone registers its real APNs token with iOS. Its device token
   is stored under `patients/{patient}/pushDevices/{device}`. Only that patient
   and the backend can read it, not the administrator dashboard.
2. The administrator's **Phone status** page creates a `phonePings` request. A
   scheduled backend function also requests a check every half hour. The backend
   transaction enforces a 30-minute per-phone dispatch cooldown, including manual
   requests. This is deliberately conservative; it is not a guaranteed wake rate.
3. Firebase Functions sends a background-only message directly to APNs over HTTP/2 with priority 5,
   `content-available`, a two-minute expiry, and one collapse identifier. No remote
   medication alert is sent; medication presentation remains local.
4. If iOS invokes the real remote-notification delegate, the phone persists the
   receipt, reconciles the cached schedule before any network request, checks the
   actual signed-in patient's current server subscription/settings/events, and
   reconciles the sole local request again. The callback has a 25-second runtime
   deadline and completes once; cancelled network continuations cannot import a
   schedule after sign-out. Offline receipts remain in an atomic local outbox.
5. An already-running app may receive the same request via its production
   Firestore listener. This is explicitly recorded as `firestore_foreground`, not
   an APNs wake. Emulator tests exercise this real path, never manufacture a push
   callback, and never call it background-delivery proof.
6. The phone writes actual OS pending inventory, next request time, upcoming dose,
   authorization/sound/Critical Alerts settings, build and time zone to
   `administrators/{administrator}/phoneStatus/{patient}`. Server last-seen time
   and device observation time are separate. Ping receipt and reconciliation
   completion have their own server timestamps and original device receipt time.

## What Lori sees

Open the dashboard and choose **Phone status** (`#/phone`). The page shows the
last phone acknowledgment, next OS-registered alert, next scheduled dose, count
(zero/one, or an explicit invariant failure), permissions and recent checks.
**Check phone now** requests a check; it does not assert success. Provider
acceptance, failure/rate limiting, actual receipt source, reconciliation result,
and missed deadlines remain separate. More than 35 minutes without a report is
labelled stale when the page renders; timestamps always describe a past
observation. A reported alert time in the past is not next-dose protection.

The check deadline is our two-minute operational monitoring target, plus up to
one minute for the scheduled monitor to detect it, **not an Apple SLA**. A missed
completion creates one administrator incident and uses the existing SMS pipeline.
An unacknowledged request means the backend cannot verify the phone; it does not
prove the phone never woke (it may have no network). A new valid APNs execution
report can resolve the background-check incident, but the historical deadline
miss is retained. Merely opening the app does not clear that incident or hide
missing provider credentials.
Repeated misses while the incident remains open do not each send another SMS.

Updated phones are exempt from the old 48-hour queued-coverage check. A valid
single future registration resolves that obsolete warning. Real local
registration failures still use the existing durable incident/SMS path. Ordinary
inactive/quiet state alone is not a failure; an explicitly requested check that
misses its acknowledgment deadline is an operational monitoring failure.

## Deployment and credential gates

Push capability has been enabled through the App Store Connect API for team
`ZHQLA4T47N`, main bundle `org.boardgamescafe.medinag` (not its Watch extension).
The targets now declare `remote-notification` background mode and APNs signing
entitlements. Distribution export must retain `aps-environment=production`.

The backend must also have a real APNs provider key. An App Store Connect upload
key is **not** that credential. Apple documents creation in its Developer portal;
fastlane's Developer Portal client also supports CLI creation using an Apple ID
and 2FA session (not the upload API key). Keep the downloaded key outside Git.
For interactive creation/configuration from a private terminal (the Apple ID must
belong to MediNag's team):

```sh
MEDINAG_APPLE_ID=elpis@spnss.com npm run apns:configure
```

The launcher pins fastlane 2.242.0 and Ruby 3.4: the old nixpkgs fastlane client
fails before login because Apple's authentication service-key endpoint changed.
It safely parses a root `.env` (rather than sourcing shell code), uses only the
Apple ID/password settings, never prints the password, and restricts a password
file to mode 0600. Keep `.env` untracked; quote dotenv values containing `#`.
Password may be supplied as `FASTLANE_PASSWORD` in `.env` or entered privately
in the terminal. 2FA is entered into the interactive terminal. The lane reuses its named
key, stores the one-time download privately under `~/.config/medinag/apns`, and
never revokes existing keys. Key creation requires working Apple ID/2FA access.
The live CLI flow completed successfully on 2026-12-03 using the account holder's
password and fresh two-factor code; no existing credentials were revoked.

No Firebase Console upload or Firebase Messaging SDK is needed: the sender uses
the provider key stored in Secret Manager directly. Configure it via:

```sh
node scripts/configure-apns-credentials.mjs --key-id APPLE_APNS_KEY_ID --private-key /private/path/AuthKey_ID.p8
```

This stores `MEDINAG_APNS_CREDENTIALS` in project medinag and grants only that
secret to the deployed sender's service account. No keys are revoked. The sender
validates team ZHQLA4T47N, signs a short-lived ES256 provider JWT, sends to the
main app topic, and distinguishes development/device and production/TestFlight
tokens. Its JWT cache lasts 45 minutes; redeploy the sender after key rotation.
Until a real key is configured and a physical phone replies, provider failures
must remain visible and background pings must not be called verified.

Deployment verification on 2026-12-03: `MEDINAG_APNS_CREDENTIALS` version 1 is
ENABLED, the ping sender is ACTIVE after redeployment, its runtime project is
configured, and its service account has the secret-accessor binding. This verifies
credential configuration, not an APNs send, app wake, sound, or dose delivery.
TestFlight 0.1.0 (33) was uploaded, processed as VALID and assigned to Alex Phone
Trial on 2026-12-03. Physical background-ping acceptance is still outstanding.
Dashboard CI passes. Native CI exposed an enrollment race: committing the follow
relationship did not mean asynchronous Firestore triggers had prepared events.
Enrollment now awaits the real authenticated `prepareFollowedSchedule` callable
and its materialization commit before starting the medication-event listener.
Existing triggers still repair schedules and propagate later changes.
Materialization now reads the administrator, events, doses, and known patient
in parallel inside a Firestore transaction. Authorization is checked against
that transaction's relationship snapshot; a concurrent response causes a retry
rather than being overwritten by an old pending snapshot. Incident/SMS side
effects run only after commit, never inside a retryable transaction callback.

The connected runner preflights the actual callable's unauthenticated and
unlinked-account rejections before timed stories. It creates no patient profile,
relationship, schedule or medication event. This warms emulator SDK infrastructure
(like the existing missing-document Firestore read); it is not evidence of a
cold Cloud Functions start meeting a two-second production latency target.
CI gives Firebase CLI backend discovery up to sixty seconds for cold emulator
module loading. This is infrastructure startup, not a user-story condition;
application actions and assertions remain capped at two seconds. The dashboard
likewise exposes actual module/authentication/workspace/snapshot milestones
instead of showing a hardcoded person's "online" welcome while SDK work runs.
Native teardown reopens the real app for all variants so its durable outbox can
resume. The foreground-check runner terminates any leftover process before
launching and requires a real active observation newer than that launch boundary;
an old "ready" report cannot satisfy it. Foreground listener readiness requires
a server-confirmed query snapshot, not an empty cache callback, and activation
replays pending real requests. A durable ping receipt is acknowledged after the
cached OS repair but before slower server refresh/readback; only the subsequent
verified inventory permits a successful reconciliation outcome. Context and
event reads run concurrently without skipping membership checks.

Audit evidence is awaited through a real Firestore snapshot with the
unchanged two-second deadline, not assumed committed with the medication write.
Independent profile/discovery reads now run concurrently at sign-in. Native
diagnostics verify and capture the actual visible preparation state before
awaiting its result, as required by E2E_GUIDE section 6; they do not retry a
timed-out result assertion. The UI-entered early-completion dose is fourteen
minutes ahead (still within the real fifteen-minute window), leaving room for
cold XCTest service startup without changing the clock or assertion deadlines.

Live verification on 2026-12-03 (UTC; build 33, before the enrollment fix):
the 18:47:15.201 ping reached the real APNs handler at 18:47:22.936 and completed
verified reconciliation at 18:47:23.522. A second request at 19:17:21.999 was
accepted by APNs at 19:17:27.898 but had no acknowledgment by its 19:19:27.364
deadline. The monitor recorded the miss and opened an incident at 19:20:17.005;
the SMS provider accepted the alert at 19:20:20.754 (not proof of SMS handset
delivery). These are real observations, not injected callbacks. Phone lock state
and the cause of the second missing receipt cannot be determined from these
server records. The second ping subsequently recorded an APNs receipt on the
phone at 19:38:57.998692, reached the server at 19:38:59.287, and completed
verified reconciliation at 19:38:59.901. Thus its device-recorded receipt was
about 21m36s after request creation, not merely a late server-write timestamp.
The missed-deadline history is retained. A missed ping is not proof the pending
medication alert failed.
Build 34 subsequently processed successfully and was assigned to Alex Phone
Trial. See the PR release notes for the latest uploaded build and CI result.

Critical Alerts approval is a separate gate. The ordinary TestFlight target can
be suppressed by Focus/silent mode. The critical target must not be distributed
as verified until Apple's entitlement and the patient's permission are present.

## Validation and acceptance

- Core unit checks: exactly one request with many future doses, original deadline,
  no ignored-dose replay, reserved in-flight capacity, completed-dose retirement,
  anchored snooze, expired snooze, and restart reconstruction.
- Real Firestore rule tests: administrator cannot forge status or acknowledgment;
  unrelated patient cannot read/write; token remains private; client cannot forge
  provider acceptance or bypass backend cooldown; receipt timestamps are genuine
  server timestamps.
- Backend integration tests against Firestore emulator: actual transactions,
  failed dispatch is not acknowledgment, duplicate trigger is idempotent,
  deadline creates one incident, recovery resolves it without rewriting history,
  and cooldown is enforced. These use labelled unit/integration fixtures, not
  fictional notification-delivery E2E evidence.
- Connected phone diagnostic: visible dashboard publishes real settings and
  several medication times; native app signs in/follows, grants system permission,
  completes early; OS inventory and Firestore report exactly one next request;
  dashboard requests a check and receives a genuine foreground Firestore reply
  after native OS readback. Screenshots are diagnostic review evidence, not
  approved deterministic visual baselines or evidence of background APNs delivery.
- Physical acceptance still required: install signed build, open/sign in once,
  verify `#/phone`, background/lock the phone, request a check after the cooldown,
  and require `receiptSource=apns` plus reconciliation completion. Check the
  observed registration time against the expected patient-local dose. Then
  separately observe the actual alert at that time. Repeat with no connectivity,
  disabled Background App Refresh, force-quit, Focus, and delayed acknowledgment;
  unknown/missed checks must never appear as delivery success.

## Platform references

- [Apple: background pushes are best effort and provide limited runtime](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)
- [Apple: local notification scheduling and handling](https://developer.apple.com/library/archive/documentation/NetworkingInternet/Conceptual/RemoteNotificationsPG/SchedulingandHandlingLocalNotifications.html)
- [Apple: token-authenticated APNs connections](https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns)
- [fastlane: Developer Portal authentication keys](https://github.com/fastlane/fastlane/blob/master/spaceship/docs/DeveloperPortal.md#authentication-keys)
- [Apple: creating a service private key](https://developer.apple.com/help/account/keys/create-a-private-key/)
- [Firebase Management API reference](https://firebase.google.com/docs/reference/firebase-management/rest)
