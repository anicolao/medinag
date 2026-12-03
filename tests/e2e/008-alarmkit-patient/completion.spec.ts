import { expect, test } from '@playwright/test';
import { readFileSync } from 'node:fs';
import { initializeApp } from 'firebase/app';
import { connectAuthEmulator, getAuth, GoogleAuthProvider, signInWithCredential } from 'firebase/auth';
import { collection, connectFirestoreEmulator, getDocs, getFirestore, onSnapshot } from 'firebase/firestore';
import { openDashboard } from '../helpers/open-dashboard';

test('the early completion and actual alarm evidence return to the administrator', async ({ page }, info) => {
  const scheme = process.env.MEDINAG_PATIENT_SCHEME;
  if (!['MediNagAlarmPatient', 'MediNagAlarmReliability', 'MediNagAlarmPresentation', 'MediNagNotificationPatient'].includes(scheme ?? '')) {
    throw new Error('Explicit supported connected phone scheme required.');
  }
  const notifications = scheme === 'MediNagNotificationPatient';
  const reliability = scheme !== 'MediNagAlarmPatient' && !notifications;
  const file = process.env.MEDINAG_E2E_STATE_FILE;
  if (!file) throw new Error('Connected environment required.');
  await openDashboard(page, '/#/today', info);
  await expect(page.getByTestId('today-event-list')).toContainText('Completed');
  const state = JSON.parse(readFileSync(file, 'utf8'));
  const app = initializeApp(state.firebase, 'alarmkit-evidence-reader');
  const auth = getAuth(app);
  connectAuthEmulator(auth, `http://${state.emulators.authHost}`, { disableWarnings: true });
  await signInWithCredential(auth, GoogleAuthProvider.credential(state.administrator.googleIdToken));
  const db = getFirestore(app);
  const [host, port] = state.emulators.firestoreHost.split(':');
  connectFirestoreEmulator(db, host, Number(port));
  // Completed medication and audit outbox have separate real server commits.
  // Observe the actual audit ACK rather than treating an immediate read after
  // the medication ACK as proof the entire durable outbox has drained.
  const evidence = await new Promise<Record<string, any>[]>((resolve, reject) => {
    let unsubscribe = () => {};
    const deadline = setTimeout(() => { unsubscribe(); reject(new Error('Patient response audit did not reach Firestore within 2000ms.')); }, 2_000);
    unsubscribe = onSnapshot(collection(db, 'administrators', state.administratorId, 'deviceEvents'), snapshot => {
      const values = snapshot.docs.map(doc => doc.data());
      if (!values.some(event => event.kind === 'patient_response_saved')) return;
      clearTimeout(deadline); unsubscribe(); resolve(values);
    }, error => { clearTimeout(deadline); unsubscribe(); reject(error); });
  });
  expect(evidence.some(event => event.kind === 'registration_verified')).toBeTruthy();
  expect(evidence.some(event => event.kind === 'patient_response_saved')).toBeTruthy();
  expect(evidence.some(event => event.kind === 'dose_cancellation_verified')).toBeTruthy();
  expect(evidence.every(event => event.receivedAt && event.observedAt)).toBeTruthy();
  const coverage = (await getDocs(collection(db, 'administrators', state.administratorId, 'deviceCoverage')))
    .docs.map(doc => doc.data());
  expect(coverage).toHaveLength(1);
  expect(coverage[0].actualPendingCount).toBe(notifications || reliability ? 1 : 62);
  expect(coverage[0].reconciliationStatus).toBe('ready');
  expect((await getDocs(collection(db, 'administrators', state.administratorId, 'systemIncidents'))).size).toBe(0);
  const eventDocs = (await getDocs(collection(db, 'administrators', state.administratorId, 'medicationEvents'))).docs;
  const events = eventDocs.map(doc => doc.data());
  const completed = events.filter(event => event.status === 'completed');
  expect(completed).toHaveLength(1);
  expect(completed[0].completedAt.toMillis()).toBeLessThan(completed[0].scheduledTime.toMillis());
  expect(completed[0].scheduledTime.toMillis() - completed[0].completedAt.toMillis()).toBeLessThanOrEqual(900_000);
  // SDK-backed evidence is checked below using the actual event document ID.
  const completedDocs = eventDocs.filter(doc => doc.data().status === 'completed');
  const deadlines = evidence.filter(event => event.kind === 'registration_requested'
    && event.eventId === completedDocs[0].id).map(event => Date.parse(event.detail.split('deadline=')[1]));
  const origin = completed[0].scheduledTime.toMillis();
  expect([...new Set(deadlines)].sort((a, b) => a - b))
    .toEqual(reliability || notifications ? [origin] : Array.from({ length: 31 }, (_, index) => origin + index * 60_000));
  if (notifications) {
    await openDashboard(page, '/#/phone', info);
    const reopenedAfter = Number(process.env.MEDINAG_E2E_REOPENED_AFTER);
    if (!Number.isFinite(reopenedAfter)) throw new Error('Runner must provide the actual app-relaunch boundary.');
    await new Promise<void>((resolve, reject) => {
      let unsubscribe = () => {};
      const deadline = setTimeout(() => { unsubscribe(); reject(new Error('No fresh active phone observation after relaunch within 2000ms.')); }, 2_000);
      unsubscribe = onSnapshot(collection(db, 'administrators', state.administratorId, 'phoneStatus'), snapshot => {
        if (!snapshot.docs.some(doc => doc.data().foregroundListenerReady === true
          && doc.data().observedAt?.toMillis() > reopenedAfter)) return;
        clearTimeout(deadline); unsubscribe(); resolve();
      }, error => { clearTimeout(deadline); unsubscribe(); reject(error); });
    });
    await expect(page.getByTestId('phone-pending-count')).toHaveText('1');
    await expect(page.getByTestId('phone-foreground-ready')).toHaveText('Ready in this observation');
    await info.attach('phone-status-one-actual-request', { body: await page.screenshot(), contentType: 'image/png' });
    await page.getByRole('button', { name: 'Check phone now' }).click();
    // The native app remains foreground after the real early completion story.
    // This exercises actual Firestore -> native -> OS readback -> Firestore,
    // NOT an injected remote notification or proof of APNs background delivery.
    await expect(page.locator('.phone-ping-list')).toContainText('firestore_foreground');
    await expect(page.locator('.phone-ping-list')).toContainText('verified');
    await expect(page.getByTestId('phone-pending-count')).toHaveText('1');
    await page.getByRole('heading', { name: 'Recent phone checks' }).scrollIntoViewIfNeeded();
    await info.attach('phone-status-real-foreground-check', { body: await page.screenshot(), contentType: 'image/png' });
    const checks = evidence.filter(event => event.kind === 'inventory_verified');
    expect(checks.length).toBeGreaterThan(0);
    expect(checks.every(event => event.detail.includes('mode=ordinary-pending-entitlement')
      && event.detail.includes('coverageComplete=true'))).toBeTruthy();
  }
  if (reliability) {
    const actualTimes = new Map(eventDocs.map(doc => [doc.id, doc.data().scheduledTime.toMillis()]));
    for (const registration of evidence.filter(event => event.kind === 'registration_requested')) {
      expect(Date.parse(registration.detail.split('deadline=')[1])).toBe(actualTimes.get(registration.eventId));
    }
    expect(evidence.some(event => event.kind === 'inventory_verified'
      && event.detail.includes('Exactly 1 OS alarm; only next alert'))).toBeTruthy();
    const inventoryChecks = evidence.filter(event => event.kind === 'inventory_verified');
    expect(inventoryChecks.every(event => /^Exactly [01] OS alarm;/.test(event.detail))).toBeTruthy();
    const packaging = scheme === 'MediNagAlarmPresentation' ? 'B-widget' : 'A-no-widget';
    expect(inventoryChecks.length).toBeGreaterThan(0);
    expect(inventoryChecks.every(event => event.detail.includes(`presentation packaging=${packaging}`))).toBeTruthy();
    const beforeRegistration = evidence.filter(event => event.kind === 'single_alarm_inventory_pruned');
    expect(beforeRegistration.length).toBeGreaterThan(0);
    expect(beforeRegistration.every(event => /^[01] OS alarms before registration;/.test(event.detail))).toBeTruthy();
  }
  await openDashboard(page, '/#/today', info);
  await expect(page.getByTestId('today-event-list')).toContainText('Completed');
  await info.attach('actual-returned-completion', { body: await page.screenshot(), contentType: 'image/png' });
});
