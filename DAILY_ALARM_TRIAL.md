# Daily iPhone alarm trial

**Question:** With the phone locked and in its usual Silent/Focus state, does it
ring audibly at every registered local time, including tomorrow without reopening
MediNag? Use a separate trusted reminder during the trial.

1. Install the Daily build from TestFlight. Tap **Load and arm daily alarms**,
   allow alarms, and compare the displayed times with your dashboard. If setup
   is not verified or any time is missing, don't count the trial as started.
2. Lock the phone. Leave the Watch/Mac as you normally use them. For build 39
   try **Yes, I will** on the alarm, then **Stop** on the follow-up. Unlock
   if requested. Try **Yes, I will** inside the app, then explicitly **Yes, I did**
   after the next Stop. On another occurrence try Stop without answering.
   For each slot, note the first time
   you actually heard the **iPhone** (or “not heard”), and where you saw it.
   Don't reopen or re-arm between doses. Continue across at least one midnight.
3. Stop responses sync automatically. Compare the verified slot
   list and each day's expected local times with the Stop timestamps and your
   observations. Record late/missing sound separately from late/missing Stop.
   Missing Stop means unknown response, not proof you ignored an audible alarm.
   A Stop is not a medication-taken record. A system state observation is not
   acoustic evidence; there may be none while the app is suspended.

The app imports active daily times from the signed-in patient's published
schedule on explicit request only. Non-daily schedules are rejected instead of
silently becoming daily medication reminders. Each distinct time gets one native
AlarmKit weekly recurrence on all seven weekdays, with standard sound and no
countdown, Watch app, push-dependent scheduling or midnight refill.
Registration is verified against AlarmKit before retiring older MediNag alarms
and notifications. No alarms in Apple's Clock app are touched.

Build 38+: after installing, tap **Load and arm daily alarms** once to link
response logging to the current patient and administrator. Future Stops are
saved on-device first, then written to `administrators/{admin}/deviceEvents`
as `daily_alarm_stop`. `observedAt` records the device callback time; the
scheduled wall-clock slot and time zone are separate from server `receivedAt`.
Retries keep the same UUID and original timestamp. Offline or suspended phones
may report later, on connectivity or the next execution opportunity. No upload
is required to ring, stop, or recur. Build 37's older logs aren't backfilled.
**Share trial log** is optional for diagnostics. Builds 37–38 did not write
medication completions. Build 39 installs new recurring alarm IDs to pick up
both controls: use Load and arm once after upgrading. Alarm Stop opens the
response screen and schedules one safety alarm on the next repeat boundary.
Either snooze schedules one follow-up on the next snooze boundary measured from
the original due time. Neither may cross the next dose. Confirming cancels the
follow-up and leaves future daily recurrences in place. There is no preloaded
queue or guarantee of repeated re-alerts when nobody interacts.

The server distinguishes `daily_alarm_will`, `daily_alarm_stop`, `daily_app_will`
and `daily_app_did` with original occurrence and timestamps. Only the latter
can set completed on the matching medication event. The transaction records
whether it updated that event. Setup, observed OS state transitions/removals,
app phase, prompt appearance, follow-up verification/cancellation/failure, and
stale actions are diagnostic evidence, not confirmation of sound. Events during
suspension may not be observable. There are no background phone check-ins. Dashboard
changes do not change registered times until you load again. **End trial** removes
the MediNag alarms. SMS remains disabled.
