// Backend integration tests, not notification-delivery E2E. Deliberate fixture
// records exercise the real Firestore transactions; no APNs success is faked.
import { test } from 'node:test';
import assert from 'node:assert/strict';
if (!process.env.FIRESTORE_EMULATOR_HOST) throw new Error('Firestore emulator required; never run fixture writes against a cloud project.');
process.env.GCLOUD_PROJECT = 'demo-medinag';
process.env.FUNCTIONS_EMULATOR = 'true';
const { dispatchPhonePing, monitorPhonePings, reconcilePhoneStatus } = await import('../functions/lib/index.js');
const { getFirestore, Timestamp } = await import('../functions/node_modules/firebase-admin/lib/firestore/index.js');
const db = getFirestore();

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
