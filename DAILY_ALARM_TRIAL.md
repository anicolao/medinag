# Daily iPhone alarm trial

**Question:** With the phone locked and in its usual Silent/Focus state, does it
ring audibly at every registered local time, including tomorrow without reopening
MediNag? Use a separate trusted reminder during the trial.

1. Install the Daily build from TestFlight. Tap **Load and arm daily alarms**,
   allow alarms, and compare the displayed times with your dashboard. If setup
   is not verified or any time is missing, don't count the trial as started.
2. Lock the phone. Leave the Watch/Mac as you normally use them. Tap the
   system **Stop** when you notice an alarm. For each slot, note the first time
   you actually heard the **iPhone** (or “not heard”), and where you saw it.
   Don't reopen or re-arm between doses. Continue across at least one midnight.
3. **Share trial log** after the observation period. Compare the verified slot
   list and each day's expected local times with the Stop timestamps and your
   observations. Record late/missing sound separately from late/missing Stop.
   Missing Stop means unknown response, not proof you ignored an audible alarm.
   A Stop is not a medication-taken record. A system state observation is not
   acoustic evidence; there may be none while the app is suspended.

The app imports active daily times from the signed-in patient's published
schedule on explicit request only. Non-daily schedules are rejected instead of
silently becoming daily medication reminders. Each distinct time gets one native
AlarmKit weekly recurrence on all seven weekdays, with standard sound and no
countdown, repeat nags, Watch app, push-dependent scheduling or midnight refill.
Registration is verified against AlarmKit before retiring older MediNag alarms
and notifications. No alarms in Apple's Clock app are touched.

Trial observations stay in a shareable local log. The dashboard does **not**
receive medication completions or background check-ins from this build. Dashboard
changes do not change registered times until you load again. **End trial** removes
the MediNag alarms; share the log before uninstalling. SMS remains disabled.
