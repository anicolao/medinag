// Backend integration tests, not notification-delivery E2E. Deliberate fixture
// records exercise the real Firestore transactions; no APNs success is faked.
import { test } from 'node:test';
import assert from 'node:assert/strict';
if (!/^(127\.0\.0\.1|localhost):\d+$/.test(process.env.FIRESTORE_EMULATOR_HOST ?? '')) throw new Error('Loopback Firestore emulator required; never run fixture writes against a cloud project.');
process.env.GCLOUD_PROJECT = 'demo-medinag';
process.env.FUNCTIONS_EMULATOR = 'true';
const { dispatchPhonePing, monitorPhonePings, reconcilePhoneStatus, prepareFollowedSchedule, alertAdministrator } = await import('../functions/lib/index.js');
const { getFirestore, Timestamp } = await import('../functions/node_modules/firebase-admin/lib/firestore/index.js');
const db = getFirestore();

test('SMS is log-only: no provider calls, no credentials, durable suppression and duplicate protection', async () => {
  // Explicit backend fixtures, not a patient journey or evidence of SMS delivery.
  const originalFetch = globalThis.fetch;
  let providerCalls = 0;
  globalThis.fetch = async () => { providerCalls += 1; throw new Error('SMS must never call a provider'); };
  try {
    for (const hasNumber of [true, false]) {
      const admin = db.doc(`administrators/sms-disabled-${hasNumber}`);
      await admin.set(hasNumber ? { smsNumber: '+15555550100' } : {});
      const incident = admin.collection('systemIncidents').doc('log-only');
      await incident.set({ status: 'open', smsState: 'queued', smsAttempts: 0,
        alertSequence: 1, message: 'Backend integration alert' });
      const event = { data: { after: await incident.get() },
        params: { administratorId: admin.id, incidentId: incident.id } };
      await Promise.all([alertAdministrator.run(event), alertAdministrator.run(event)]);
      const logged = (await incident.get()).data();
      assert.equal(logged.smsState, 'disabled');
      assert.equal(logged.smsAttempts, 0);
      assert.ok(logged.smsSuppressedAt instanceof Timestamp);
      assert.deepEqual(logged.smsLog, { administratorId: admin.id, incidentId: incident.id,
        alertSequence: 1, body: 'MediNag alert: Backend integration alert', delivery: 'disabled' });
      assert.equal(logged.smsAcceptedAt, undefined);
      assert.equal(logged.smsProviderMessageId, undefined);
      await alertAdministrator.run(event);
      assert.ok((await incident.get()).data().smsSuppressedAt.isEqual(logged.smsSuppressedAt));
      // A stale queued event must not process an incident that has since resolved.
      await incident.set({ status: 'resolved', smsState: 'queued', smsAttempts: 0 });
      await alertAdministrator.run(event);
      assert.equal((await incident.get()).data().smsState, 'queued');
      assert.equal((await incident.get()).data().smsLog, undefined);
    }
    assert.equal(providerCalls, 0);
    assert.deepEqual(alertAdministrator.__endpoint.secretEnvironmentVariables ?? [], []);
  } finally { globalThis.fetch = originalFetch; }
});

test('real transactions: failed dispatch is not a wake; deadlines deduplicate and late recovery retains history', async () => {
  const admin = db.doc('administrators/backend-ping-unit-admin');
  await admin.set({ patientUid: 'backend-ping-patient' });
  const status = admin.collection('phoneStatus').doc('backend-ping-patient');
  await status.set({ patientUid: status.id, deviceId: 'integration-phone', schedulerMode: 'single', lastSeenAt: Timestamp.now() });
  const ping = admin.collection('phonePings').doc('integration-request');
  await ping.set({ patientUid: status.id, deviceId: 'integration-phone', requestedAt: Timestamp.now(), reason: 'manual' });
  const event = { data: await ping.get(), params: { administratorId: admin.id, pingId: ping.id } };
  await dispatchPhonePing.run(event);
  const sent = (await ping.get()).data();
  assert.equal(sent.dispatchState, 'failed');
  assert.equal(sent.receivedAt, undefined);
  await dispatchPhonePing.run(event);
  assert.equal((await ping.get()).data().deadlineAt.toMillis(), sent.deadlineAt.toMillis());
  await ping.update({ deadlineAt: Timestamp.fromMillis(Date.now() - 1) });
  await monitorPhonePings.run({});
  const incident = admin.collection('systemIncidents').doc(`phone-ping-${status.id}`);
  assert.equal((await incident.get()).data().status, 'open');
  const missed = (await ping.get()).data().deadlineMissedAt.toMillis();
  await monitorPhonePings.run({});
  assert.equal((await incident.get()).data().alertSequence, 1);
  assert.equal((await ping.get()).data().deadlineMissedAt.toMillis(), missed);
  const before = await status.get();
  await status.update({ pendingCount: 1, authorized: true, soundEnabled: true,
    lastFailure: '', lastSeenAt: Timestamp.now(), nextAlertAt: Timestamp.fromMillis(Date.now() + 3600_000) });
  await reconcilePhoneStatus.run({ data: { before, after: await status.get() },
    params: { administratorId: admin.id, patientId: status.id } });
  assert.equal((await incident.get()).data().status, 'open', 'A foreground fixture report cannot hide a broken background check');
  const foreground = await status.get();
  // Labelled backend integration fixture, NOT a generated APNs callback or
  // evidence of physical delivery. Exercise only the recovery transaction.
  await status.update({ source: 'apns', lastSeenAt: Timestamp.now() });
  await reconcilePhoneStatus.run({ data: { before: foreground, after: await status.get() },
    params: { administratorId: admin.id, patientId: status.id } });
  assert.equal((await incident.get()).data().status, 'resolved');
  assert.equal((await ping.get()).data().deadlineMissedAt.toMillis(), missed);
  const second = admin.collection('phonePings').doc('cooldown-request');
  await second.set({ patientUid: status.id, deviceId: 'integration-phone', requestedAt: Timestamp.now(), reason: 'manual' });
  await dispatchPhonePing.run({ data: await second.get(), params: { administratorId: admin.id, pingId: second.id } });
  assert.equal((await second.get()).data().dispatchState, 'rate_limited');
});

test('materialization transaction integration: patient-local events, concurrent completion, and rejected claim', async () => {
  // Deliberate component fixtures, NOT E2E setup, a Google authentication test,
  // an OS callback, or evidence of notification delivery. The actual Auth
  // middleware is exercised separately by the connected public-API story.
  const patientUid = 'materialization-integration-patient';
  const admin = db.doc('administrators/materialization-integration-admin');
  await admin.set({ published: true, patientUid, timeZone: 'America/Toronto' });
  await db.doc(`patients/${patientUid}`).set({ followingAdministratorUid: admin.id, timeZone: 'Pacific/Auckland' });
  await admin.collection('doses').doc('integration-dose').set({ medicationName: 'Materialization integration fixture',
    scheduledTime: '08:00', daysOfWeek: [1, 2, 3, 4, 5, 6, 7], active: true });
  const request = { auth: { uid: patientUid }, data: {} };
  assert.deepEqual(await prepareFollowedSchedule.run(request), { prepared: true });
  const events = await admin.collection('medicationEvents').get();
  assert.ok(events.size > 0);
  assert.ok(events.docs.every(event => event.data().timeZone === 'Pacific/Auckland'));
  const event = events.docs[0].ref, completedAt = Timestamp.now();
  await Promise.all([
    prepareFollowedSchedule.run(request),
    event.update({ status: 'completed', completedAt }),
    prepareFollowedSchedule.run(request)
  ]);
  assert.equal((await event.get()).data().status, 'completed');
  assert.ok((await event.get()).data().completedAt.isEqual(completedAt));
  const stranger = 'materialization-integration-stranger';
  await db.doc(`patients/${stranger}`).set({ followingAdministratorUid: admin.id, timeZone: 'UTC' });
  await assert.rejects(prepareFollowedSchedule.run({ auth: { uid: stranger }, data: {} }),
    error => error.code === 'permission-denied');
  assert.equal((await admin.collection('systemIncidents').get()).size, 0,
    'A rejected caller must not fabricate a system incident or trigger SMS.');
});
