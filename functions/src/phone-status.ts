import { FieldValue, Timestamp, getFirestore } from 'firebase-admin/firestore';
import { sendPhonePing } from './apns.js';
import { onDocumentCreated, onDocumentWritten } from 'firebase-functions/v2/firestore';
import { onSchedule } from 'firebase-functions/v2/scheduler';

// These are our operational deadlines, NOT guarantees made by Apple.
export const PING_DEADLINE_MS = 120_000;
export const PING_COOLDOWN_MS = 30 * 60_000;
export function pingOverdue(deadline: number, now: number, completed: boolean): boolean {
  return !completed && deadline <= now;
}
export function pingAllowed(lastRequested: number, now: number): boolean {
  return now - lastRequested >= PING_COOLDOWN_MS;
}

export const dispatchPhonePing = onDocumentCreated(
  'administrators/{administratorId}/phonePings/{pingId}', async event => {
    if (!event.data) return;
    const db = getFirestore(), ref = event.data.ref;
    const admin = db.doc(`administrators/${event.params.administratorId}`);
    const claimed = await db.runTransaction(async tx => {
      const [request, owner] = await Promise.all([tx.get(ref), tx.get(admin)]);
      const ping = request.data();
      if (!ping || ping.dispatchState) return null; // duplicate trigger, never double-send
      if (owner.data()?.patientUid !== ping.patientUid) {
        tx.update(ref, { dispatchState: 'unlinked' }); return null;
      }
      const statusRef = admin.collection('phoneStatus').doc(ping.patientUid);
      const status = await tx.get(statusRef);
      const last = status.data()?.lastPingRequestedAt?.toMillis?.() ?? 0;
      if (!status.exists || status.data()?.deviceId !== ping.deviceId) {
        tx.update(ref, { dispatchState: 'device_changed' }); return null;
      }
      if (!pingAllowed(last, Date.now())) {
        tx.update(ref, { dispatchState: 'rate_limited' }); return null;
      }
      const deadline = Timestamp.fromMillis(Date.now() + PING_DEADLINE_MS);
      tx.update(statusRef, { lastPingRequestedAt: FieldValue.serverTimestamp() });
      tx.update(ref, { dispatchState: 'sending', deadlineAt: deadline });
      return ping;
    });
    if (!claimed) return;
    try {
      // A foreground Firestore receipt remains a foreground receipt, never an
      // APNs wake claim. It may race this send; both are safely idempotent.
      const device = await db.doc(`patients/${claimed.patientUid}/pushDevices/${claimed.deviceId}`).get();
      const token = device.data()?.token;
      if (typeof token !== 'string' || !token) throw new Error('No registered APNs token for this phone.');
      if (process.env.FUNCTIONS_EMULATOR === 'true') throw new Error('APNs dispatch is unavailable in the Firebase emulator; foreground Firestore receipt is tested separately.');
      const messageId = await sendPhonePing(token, String(device.data()?.environment ?? 'production'),
        { kind: 'medinag-phone-ping', pingId: event.params.pingId,
          administratorId: event.params.administratorId, deviceId: claimed.deviceId }, Date.now() + PING_DEADLINE_MS);
      await ref.update({ dispatchState: 'provider_accepted', providerMessageId: messageId,
        dispatchedAt: FieldValue.serverTimestamp() });
    } catch (error) {
      const code = error && typeof error === 'object' && 'code' in error ? String(error.code) : '';
      // Do not leak a provider registration token through a raw error string.
      const detail = code ? `Push dispatch failed or could not be confirmed (${code}). Check APNs credentials and phone registration.`
        : 'Push dispatch unavailable. A real APNs phone token and configured provider credentials are required.';
      await ref.update({ dispatchState: 'failed', dispatchError: detail,
        dispatchedAt: FieldValue.serverTimestamp() });
    }
  });

export const monitorPhonePings = onSchedule({ schedule: 'every 1 minutes', timeZone: 'UTC' }, async () => {
  const db = getFirestore(), now = Date.now();
  const statuses = await db.collectionGroup('phoneStatus').get();
  for (const status of statuses.docs) {
    const data = status.data(), admin = status.ref.parent.parent;
    if (!admin || data.schedulerMode !== 'single') continue;
    if ((await admin.get()).data()?.patientUid !== status.id) continue;
    const last = data.lastPingRequestedAt?.toMillis?.() ?? 0;
    if (!pingAllowed(last, now)) continue;
    // Deterministic half-hour key: overlapping cron invocations create once.
    const ref = admin.collection('phonePings').doc(`automatic-${data.deviceId}-${Math.floor(now / PING_COOLDOWN_MS)}`);
    try {
      await ref.create({ patientUid: status.id, deviceId: data.deviceId,
        requestedAt: FieldValue.serverTimestamp(), reason: 'automatic' });
    } catch (error) { if ((error as { code?: number }).code !== 6) throw error; }
  }
  const pings = await db.collectionGroup('phonePings').where('deadlineAt', '<=', Timestamp.now()).get();
  for (const ping of pings.docs) {
    const data = ping.data();
    if (data.completedAt || data.deadlineMissedAt) continue;
    const admin = ping.ref.parent.parent;
    if (!admin || (await admin.get()).data()?.patientUid !== data.patientUid) continue;
    // Recheck under a transaction so an ACK arriving during the scan wins.
    await db.runTransaction(async tx => {
      const current = (await tx.get(ping.ref)).data();
      if (!current || current.completedAt || current.deadlineMissedAt) return;
      // One outstanding incident, no SMS for every quiet/half-hour observation.
      const incident = admin.collection('systemIncidents').doc(`phone-ping-${data.patientUid}`);
      const old = await tx.get(incident);
      tx.update(ping.ref, { deadlineMissedAt: FieldValue.serverTimestamp() });
      if (old.exists && old.data()?.status === 'open') return;
      tx.set(incident, {
        administratorUid: admin.id, patientUid: data.patientUid, deviceId: data.deviceId,
        code: 'phone_ping_unacknowledged', message: 'The phone did not complete a status check within two minutes. Its next alert is unverified; push acceptance is not a wake or delivery guarantee.',
        severity: 'critical', source: 'backend', status: 'open',
        firstOccurredAt: FieldValue.serverTimestamp(), lastOccurredAt: FieldValue.serverTimestamp(),
        occurrenceCount: 1, alertSequence: Number(old.data()?.alertSequence ?? 0) + 1,
        smsState: 'queued', smsAttempts: 0, context: { pingId: ping.id }, updatedAt: FieldValue.serverTimestamp()
      });
    });
  }
});

export const reconcilePhoneStatus = onDocumentWritten(
  'administrators/{administratorId}/phoneStatus/{patientId}', async event => {
    const state = event.data?.after.data();
    const previous = event.data?.before.data();
    if (state?.lastSeenAt?.isEqual?.(previous?.lastSeenAt)) return; // server dispatch is not a fresh phone report
    if (!state || state.schedulerMode !== 'single' || state.pendingCount !== 1
      || !state.authorized || !state.soundEnabled || state.lastFailure
      || !(state.nextAlertAt instanceof Timestamp) || state.nextAlertAt.toMillis() <= Date.now()) return;
    const admin = getFirestore().doc(`administrators/${event.params.administratorId}`);
    if ((await admin.get()).data()?.patientUid !== event.params.patientId) return;
    const incidents = await admin.collection('systemIncidents').where('patientUid', '==', event.params.patientId).get();
    const db = getFirestore(), batch = db.batch();
    for (const incident of incidents.docs) {
      if (incident.data().status !== 'open' || !['schedule_coverage_low',
        'phone_ping_unacknowledged', 'local-notifications_protection_failed'].includes(incident.data().code)) continue;
      // Opening the app must not hide broken background-push credentials or
      // resolve/reopen the same warning every half hour. Require a real APNs
      // execution report to recover a missed background-check incident.
      if (incident.data().code === 'phone_ping_unacknowledged' && state.source !== 'apns') continue;
      batch.update(incident.ref, { status: 'resolved', resolvedAt: FieldValue.serverTimestamp(),
        resolution: 'Phone reported one future OS-registered alert; this is not delivery evidence.', updatedAt: FieldValue.serverTimestamp() });
    }
    await batch.commit();
  });
