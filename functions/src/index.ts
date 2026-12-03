import { initializeApp } from 'firebase-admin/app';
import {
  FieldValue,
  Timestamp,
  getFirestore,
  type DocumentData,
  type DocumentReference
} from 'firebase-admin/firestore';
import { logger } from 'firebase-functions';
import { defineSecret } from 'firebase-functions/params';
import { onDocumentWritten } from 'firebase-functions/v2/firestore';
import { onSchedule } from 'firebase-functions/v2/scheduler';
import { HttpsError, onCall } from 'firebase-functions/v2/https';
import {
  escalateMedicationEvent,
  escalationIncidentId,
  isMedicationEventOverdue,
  isMedicationEventSuperseded
} from './escalation.js';
import { ALERT_OCCURRENCE_HORIZON_DAYS, buildOccurrences, type DoseDefinition } from './materialization.js';

initializeApp();
export { dispatchPhonePing, monitorPhonePings, reconcilePhoneStatus } from './phone-status.js';

const database = getFirestore();
const horizonDays = ALERT_OCCURRENCE_HORIZON_DAYS;
const twilioAccountSid = defineSecret('TWILIO_ACCOUNT_SID');
const twilioApiKeySid = defineSecret('TWILIO_API_KEY_SID');
const twilioApiKeySecret = defineSecret('TWILIO_API_KEY_SECRET');
const twilioFromNumber = defineSecret('TWILIO_FROM_NUMBER');

interface IncidentInput {
  code: string;
  message: string;
  severity: 'warning' | 'critical';
  source: 'backend' | 'ios';
  patientUid?: string;
  deviceId?: string;
  context?: Record<string, string | number | boolean | null>;
}

function incidentReference(
  administratorId: string,
  incidentId: string
): DocumentReference {
  return database.doc(
    `administrators/${administratorId}/systemIncidents/${incidentId}`
  );
}

async function recordIncident(
  administratorId: string,
  incidentId: string,
  input: IncidentInput
): Promise<void> {
  const reference = incidentReference(administratorId, incidentId);
  const existing = await reference.get();
  const existingData = existing.data();
  const lastAlert = existingData?.smsLastAttemptAt instanceof Timestamp
    ? existingData.smsLastAttemptAt.toMillis()
    : 0;
  const severityIncreased = existingData?.severity === 'warning'
    && input.severity === 'critical';
  const cooldownElapsed = lastAlert > 0
    && Date.now() - lastAlert >= 24 * 60 * 60 * 1000;
  const shouldAlert = !existing.exists
    || existingData?.status === 'resolved'
    || severityIncreased
    || cooldownElapsed;
  const sequence = Number(existingData?.alertSequence ?? 0)
    + (shouldAlert ? 1 : 0);
  await reference.set({
    ...input,
    administratorUid: administratorId,
    status: 'open',
    firstOccurredAt: existingData?.firstOccurredAt ?? FieldValue.serverTimestamp(),
    lastOccurredAt: FieldValue.serverTimestamp(),
    occurrenceCount: FieldValue.increment(1),
    alertSequence: sequence,
    smsState: shouldAlert ? 'queued' : existingData?.smsState ?? 'queued',
    smsAttempts: Number(existingData?.smsAttempts ?? 0),
    updatedAt: FieldValue.serverTimestamp()
  }, { merge: true });
}

function isAlreadyExistsError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  const code = 'code' in error ? String(error.code) : '';
  return code === '6' || code === 'already-exists';
}

async function ensureUnansweredDoseIncident(
  administratorId: string,
  incidentId: string,
  input: IncidentInput
): Promise<void> {
  const reference = incidentReference(administratorId, incidentId);
  try {
    await reference.create({
      ...input,
      administratorUid: administratorId,
      status: 'open',
      firstOccurredAt: FieldValue.serverTimestamp(),
      lastOccurredAt: FieldValue.serverTimestamp(),
      occurrenceCount: 1,
      alertSequence: 1,
      smsState: 'queued',
      smsAttempts: 0,
      updatedAt: FieldValue.serverTimestamp()
    });
  } catch (error) {
    if (!isAlreadyExistsError(error)) throw error;
    const existing = await reference.get();
    if (!existing.exists) throw error;
  }
}

function doseFromDocument(id: string, data: DocumentData): DoseDefinition | null {
  if (
    typeof data.medicationName !== 'string'
    || typeof data.scheduledTime !== 'string'
    || !Array.isArray(data.daysOfWeek)
    || typeof data.active !== 'boolean'
  ) return null;
  return {
    id,
    medicationName: data.medicationName,
    scheduledTime: data.scheduledTime,
    daysOfWeek: data.daysOfWeek.map(Number),
    active: data.active
  };
}

async function reconcileAdministrator(
  administratorId: string,
  now = new Date(),
  requiredPatientUid?: string
): Promise<void> {
  const administratorReference = database.doc(`administrators/${administratorId}`);
  const eventsReference = administratorReference.collection('medicationEvents');
  const invalidDoses = await database.runTransaction(async transaction => {
    // Independent reads share one transaction/snapshot rather than seven serial
    // SDK round trips in enrollment. A concurrent medication response forces a
    // retry, so an older pending snapshot cannot overwrite its completed state.
    const [administratorSnapshot, dosesSnapshot, eventsSnapshot, requiredPatient] = await Promise.all([
      transaction.get(administratorReference),
      transaction.get(administratorReference.collection('doses')),
      transaction.get(eventsReference),
      requiredPatientUid ? transaction.get(database.doc(`patients/${requiredPatientUid}`)) : Promise.resolve(null)
    ]);
    const administrator = administratorSnapshot.data() ?? {};
    const patientUid = typeof administrator.patientUid === 'string' ? administrator.patientUid : null;
    const published = administrator.published === true;
    if (requiredPatientUid && (!published || patientUid !== requiredPatientUid
      || requiredPatient?.data()?.followingAdministratorUid !== administratorId)) {
      throw new HttpsError('permission-denied', 'This schedule is not shared with this account.');
    }
    if (!administratorSnapshot.exists) return [];
    const patient = requiredPatient ?? (patientUid ? await transaction.get(database.doc(`patients/${patientUid}`)) : null);
    const zone = patient?.data()?.timeZone;
    const patientTimeZone = typeof zone === 'string' && zone.length > 0 ? zone : null;
    const invalid: { id: string; patientUid: string }[] = [];
    const desired = new Map<string, ReturnType<typeof buildOccurrences>[number]>();
    if (published && patientUid && patientTimeZone) {
      for (const document of dosesSnapshot.docs) {
        const dose = doseFromDocument(document.id, document.data());
        if (!dose) { invalid.push({ id: document.id, patientUid }); continue; }
        for (const occurrence of buildOccurrences(dose, patientTimeZone, now, horizonDays)) {
          desired.set(occurrence.id, occurrence);
        }
      }
    }
    for (const document of eventsSnapshot.docs) {
      const data = document.data();
      const scheduled = data.scheduledTime instanceof Timestamp ? data.scheduledTime.toDate() : null;
      if (data.status !== 'completed' && scheduled && scheduled > now && !desired.has(document.id)) {
        transaction.delete(document.ref);
      }
    }
    const existingById = new Map(eventsSnapshot.docs.map(document => [document.id, document.data()]));
    for (const occurrence of desired.values()) {
      const existing = existingById.get(occurrence.id);
      if (existing?.status === 'completed') continue;
      transaction.set(eventsReference.doc(occurrence.id), {
        scheduleId: occurrence.scheduleId,
        medicationName: occurrence.medicationName,
        occurrenceDate: occurrence.occurrenceDate,
        scheduledLocalTime: occurrence.scheduledLocalTime,
        timeZone: occurrence.timeZone,
        scheduledTime: Timestamp.fromDate(occurrence.scheduledTime),
        status: existing?.status === 'snoozed' ? 'snoozed' : 'pending',
        snoozeCount: Number(existing?.snoozeCount ?? 0),
        lastSnoozedAt: existing?.lastSnoozedAt ?? null,
        completedAt: null,
        escalatedAt: existing?.escalatedAt ?? null,
        escalationIncidentId: existing?.escalationIncidentId ?? null,
        createdAt: existing?.createdAt ?? FieldValue.serverTimestamp(),
        updatedAt: FieldValue.serverTimestamp()
      });
    }
    return invalid;
  });
  // Do not emit incidents/SMS inside a retryable transaction callback.
  for (const dose of invalidDoses) {
    await recordIncident(administratorId, `invalid-dose-${dose.id}`, {
      code: 'invalid_dose', message: `Dose ${dose.id} could not be materialized.`,
      severity: 'critical', source: 'backend', patientUid: dose.patientUid,
      context: { doseId: dose.id }
    });
  }
}

async function reconcileWithIncident(administratorId: string, requiredPatientUid?: string): Promise<void> {
  try {
    const configuredNow = process.env.MEDINAG_E2E_LOGICAL_NOW;
    if (configuredNow && process.env.FUNCTIONS_EMULATOR !== 'true') {
      throw new Error('MEDINAG_E2E_LOGICAL_NOW is only valid in the Firebase emulator.');
    }
    const now = configuredNow ? new Date(configuredNow) : new Date();
    if (Number.isNaN(now.getTime())) {
      throw new Error('MEDINAG_E2E_LOGICAL_NOW must be an ISO-8601 timestamp.');
    }
    await reconcileAdministrator(administratorId, now, requiredPatientUid);
  } catch (error) {
    // A rejected caller is not an administrator's system failure.
    if (error instanceof HttpsError) throw error;
    logger.error('Medication occurrence reconciliation failed.', {
      administratorId,
      error
    });
    await recordIncident(administratorId, 'materialization-failure', {
      code: 'materialization_failed',
      message: 'Upcoming medication reminders could not be prepared.',
      severity: 'critical',
      source: 'backend'
    });
    throw error;
  }
}

// Enrollment must not mistake a committed follow relationship for a prepared
// schedule. Firestore triggers remain the repair/update path, but their delivery
// is asynchronous; this authenticated request acknowledges the actual batch.
export const prepareFollowedSchedule = onCall(async request => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'Sign in first.');
  const patient = await database.doc(`patients/${request.auth.uid}`).get();
  const administratorId = patient.data()?.followingAdministratorUid;
  if (typeof administratorId !== 'string') {
    throw new HttpsError('failed-precondition', 'Choose a schedule first.');
  }
  await reconcileWithIncident(administratorId, request.auth.uid);
  return { prepared: true };
});

export const reconcileDoseWrite = onDocumentWritten(
  'administrators/{administratorId}/doses/{doseId}',
  async (event) => reconcileWithIncident(event.params.administratorId)
);

export const reconcileAdministratorWrite = onDocumentWritten(
  'administrators/{administratorId}',
  async (event) => reconcileWithIncident(event.params.administratorId)
);

export const reconcilePatientWrite = onDocumentWritten(
  'patients/{patientId}',
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    const administratorIds = new Set([
      before?.followingAdministratorUid,
      after?.followingAdministratorUid
    ].filter((value): value is string => typeof value === 'string'));
    await Promise.all([...administratorIds].map(id => reconcileWithIncident(id)));
  }
);

export const extendOccurrenceHorizons = onSchedule(
  { schedule: 'every day 00:15', timeZone: 'UTC' },
  async () => {
    const administrators = await database.collection('administrators')
      .where('published', '==', true)
      .get();
    await Promise.all(
      administrators.docs.map(({ id }) => reconcileWithIncident(id))
    );
  }
);

export const checkUnconfirmedEvents = onSchedule(
  { schedule: 'every 1 minutes', timeZone: 'UTC' },
  async () => {
    const now = new Date();
    const administrators = await database.collection('administrators')
      .where('published', '==', true)
      .get();

    await Promise.all(administrators.docs.map(async (administratorDocument) => {
      const administrator = administratorDocument.data();
      const patientUid = typeof administrator.patientUid === 'string'
        ? administrator.patientUid
        : null;
      if (!patientUid) return;
      const deadlineMinutes = Number(administrator.escalationDeadlineMinutes);
      if (!Number.isInteger(deadlineMinutes) || deadlineMinutes < 1) {
        await recordIncident(administratorDocument.id, 'invalid-escalation-deadline', {
          code: 'invalid_escalation_deadline',
          message: 'The unanswered-dose escalation deadline is invalid.',
          severity: 'critical',
          source: 'backend',
          patientUid
        });
        return;
      }
      const cutoff = Timestamp.fromMillis(
        now.getTime() - deadlineMinutes * 60_000
      );
      const candidates = await administratorDocument.ref
        .collection('medicationEvents')
        .where('scheduledTime', '<=', cutoff)
        .get();
      // Completed doses still form a boundary. Simultaneous medications share
      // a dose window; only a strictly later scheduled time supersedes it.
      const latestDue = await administratorDocument.ref.collection('medicationEvents')
        .where('scheduledTime', '<=', Timestamp.fromDate(now))
        .orderBy('scheduledTime', 'desc').limit(1).get();
      const latestTime = latestDue.docs[0]?.data().scheduledTime;

      await Promise.all(candidates.docs.map(async (eventDocument) => {
        const event = eventDocument.data();
        if (!['pending', 'snoozed'].includes(String(event.status))) return;
        if (event.escalatedAt instanceof Timestamp) return;
        if (!(event.scheduledTime instanceof Timestamp)) return;
        if (isMedicationEventSuperseded(event.scheduledTime.toDate(),
          latestTime instanceof Timestamp ? latestTime.toDate() : undefined, now)) return;
        if (!isMedicationEventOverdue(
          event.scheduledTime.toDate(),
          deadlineMinutes,
          now
        )) return;

        const incidentId = escalationIncidentId(eventDocument.id);
        const patientName = typeof administrator.patientDisplayName === 'string'
          && administrator.patientDisplayName.length > 0
          ? administrator.patientDisplayName
          : 'The patient';
        const medicationName = typeof event.medicationName === 'string'
          ? event.medicationName
          : 'a scheduled medication';
        const localTime = typeof event.scheduledLocalTime === 'string'
          ? event.scheduledLocalTime
          : event.scheduledTime.toDate().toISOString();

        await escalateMedicationEvent({
          ensureAdministratorIncident: () => ensureUnansweredDoseIncident(
            administratorDocument.id,
            incidentId,
            {
              code: 'medication_response_overdue',
              message: `${patientName} has not confirmed ${medicationName} scheduled for ${localTime}.`,
              severity: 'critical',
              source: 'backend',
              patientUid,
              context: {
                eventId: eventDocument.id,
                medicationName,
                scheduledTime: event.scheduledTime.toDate().toISOString(),
                scheduledLocalTime: localTime,
                timeZone: typeof event.timeZone === 'string' ? event.timeZone : null,
                escalationDeadlineMinutes: deadlineMinutes
              }
            }
          ),
          markMedicationEventEscalated: async () => {
            await database.runTransaction(async (transaction) => {
              const latest = await transaction.get(eventDocument.ref);
              const latestData = latest.data();
              if (!latest.exists || !latestData) return;
              if (!['pending', 'snoozed'].includes(String(latestData.status))) return;
              if (latestData.escalatedAt instanceof Timestamp) return;
              transaction.update(eventDocument.ref, {
                escalatedAt: FieldValue.serverTimestamp(),
                escalationIncidentId: incidentId,
                updatedAt: FieldValue.serverTimestamp()
              });
            });
          }
        });
      }));
    }));
  }
);

export const monitorDeviceCoverage = onSchedule(
  { schedule: 'every 6 hours', timeZone: 'UTC' },
  async () => {
    const threshold = Timestamp.fromMillis(Date.now() + 48 * 60 * 60 * 1000);
    const coverage = await database.collectionGroup('deviceCoverage')
      .where('scheduledThrough', '<', threshold)
      .get();
    await Promise.all(coverage.docs.map(async (document) => {
      const administrator = document.ref.parent.parent;
      if (!administrator) return;
      const data = document.data();
      const phone = await administrator.collection('phoneStatus').doc(document.id).get();
      if (phone.data()?.schedulerMode === 'single') return; // no obsolete 48-hour queue requirement
      await recordIncident(administrator.id, `coverage-${document.id}`, {
        code: 'schedule_coverage_low',
        message: 'The patient phone has less than 48 hours of confirmed reminders.',
        severity: 'critical',
        source: 'backend',
        patientUid: typeof data.patientUid === 'string' ? data.patientUid : undefined,
        deviceId: document.id,
        context: {
          scheduledThrough: data.scheduledThrough instanceof Timestamp
            ? data.scheduledThrough.toDate().toISOString()
            : null
        }
      });
    }));
  }
);

export const reconcileCoverageIncident = onDocumentWritten(
  'administrators/{administratorId}/deviceCoverage/{patientId}',
  async (event) => {
    const coverage = event.data?.after.data();
    if (!coverage) return;
    const administratorId = event.params.administratorId;
    const patientId = event.params.patientId;
    const ready = coverage.reconciliationStatus === 'ready'
      && coverage.expectedPendingCount === coverage.actualPendingCount;
    if (!ready) {
      await recordIncident(administratorId, `coverage-${patientId}`, {
        code: 'notification_reconciliation_failed',
        message: 'The patient phone does not have all expected reminders registered.',
        severity: 'critical',
        source: 'backend',
        patientUid: patientId,
        deviceId: typeof coverage.deviceId === 'string'
          ? coverage.deviceId
          : undefined,
        context: {
          expectedPendingCount: Number(coverage.expectedPendingCount ?? 0),
          actualPendingCount: Number(coverage.actualPendingCount ?? 0)
        }
      });
      return;
    }
    const incidents = await database.collection(
      `administrators/${administratorId}/systemIncidents`
    ).where('patientUid', '==', patientId).get();
    const batch = database.batch();
    for (const incident of incidents.docs) {
      if (incident.data().status !== 'open') continue;
      if (![
        'notification_reconciliation_failed',
        'notification_authorization_denied',
        'schedule_coverage_low',
        'device_coverage_write_failed',
        'background_refresh_failed',
        'background_refresh_expired'
      ].includes(String(incident.data().code))) continue;
      batch.update(incident.ref, {
        status: 'resolved',
        resolvedAt: FieldValue.serverTimestamp(),
        resolution: 'Device coverage recovered and pending reminders match.',
        updatedAt: FieldValue.serverTimestamp()
      });
    }
    await batch.commit();
  }
);

async function sendTwilioSms(to: string, body: string): Promise<{
  messageId: string;
  providerState: string;
}> {
  const accountSid = process.env.TWILIO_ACCOUNT_SID ?? twilioAccountSid.value();
  const apiKeySid = process.env.TWILIO_API_KEY_SID
    ?? process.env.TWILIO_ACCOUNT_SID
    ?? twilioApiKeySid.value();
  const apiKeySecret = process.env.TWILIO_API_KEY_SECRET
    ?? process.env.TWILIO_AUTH_TOKEN
    ?? twilioApiKeySecret.value();
  const from = process.env.TWILIO_FROM_NUMBER ?? twilioFromNumber.value();
  const baseUrl = process.env.MEDINAG_TWILIO_BASE_URL ?? 'https://api.twilio.com';
  const response = await fetch(
    `${baseUrl}/2010-04-01/Accounts/${encodeURIComponent(accountSid)}/Messages.json`,
    {
      method: 'POST',
      headers: {
        authorization: `Basic ${Buffer.from(`${apiKeySid}:${apiKeySecret}`).toString('base64')}`,
        'content-type': 'application/x-www-form-urlencoded'
      },
      body: new URLSearchParams({ To: to, From: from, Body: body })
    }
  );
  const result = await response.json() as { sid?: string; status?: string; message?: string };
  if (!response.ok || !result.sid) {
    throw new Error(result.message ?? `Twilio rejected the message with ${response.status}.`);
  }
  return { messageId: result.sid, providerState: result.status ?? 'accepted' };
}

export const alertAdministrator = onDocumentWritten(
  {
    document: 'administrators/{administratorId}/systemIncidents/{incidentId}',
    secrets: [
      twilioAccountSid,
      twilioApiKeySid,
      twilioApiKeySecret,
      twilioFromNumber
    ]
  },
  async (event) => {
    const incident = event.data?.after.data();
    if (!incident || incident.status !== 'open' || incident.smsState !== 'queued') return;
    const reference = event.data?.after.ref;
    if (!reference) return;
    const claimed = await database.runTransaction(async (transaction) => {
      const snapshot = await transaction.get(reference);
      if (snapshot.data()?.smsState !== 'queued') return false;
      transaction.update(reference, {
        smsState: 'sending',
        smsAttempts: FieldValue.increment(1),
        smsLastAttemptAt: FieldValue.serverTimestamp(),
        updatedAt: FieldValue.serverTimestamp()
      });
      return true;
    });
    if (!claimed) return;

    const administrator = await database.doc(
      `administrators/${event.params.administratorId}`
    ).get();
    const smsNumber = administrator.data()?.smsNumber;
    if (typeof smsNumber !== 'string' || smsNumber.length === 0) {
      await reference.update({
        smsState: 'missing_destination',
        smsError: 'The administrator has no configured SMS number.',
        updatedAt: FieldValue.serverTimestamp()
      });
      return;
    }

    try {
      const result = await sendTwilioSms(
        smsNumber,
        `MediNag alert: ${String(incident.message)}`
      );
      await reference.update({
        smsState: 'accepted',
        smsProviderState: result.providerState,
        smsProviderMessageId: result.messageId,
        smsAcceptedAt: FieldValue.serverTimestamp(),
        smsError: FieldValue.delete(),
        updatedAt: FieldValue.serverTimestamp()
      });
    } catch (error) {
      logger.error('Administrator SMS delivery failed.', { error });
      await reference.update({
        smsState: 'failed',
        smsError: error instanceof Error ? error.message : 'Unknown SMS error',
        updatedAt: FieldValue.serverTimestamp()
      });
    }
  }
);
