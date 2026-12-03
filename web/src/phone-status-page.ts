import type { AdministratorAccount } from './account-types';
import type { AdministratorRepository } from './administrator-repository';
import type { AdministratorProfile } from './administrator-types';
import { bindSignOut, dashboardSidebar, escapeHtml } from './dashboard-markup';
import type { PhoneSnapshot, PhoneStatusRepository } from './phone-status-repository';

function instant(value: unknown, zone?: string): string {
  if (!value || typeof value !== 'object' || !('toDate' in value)) return 'Not reported';
  const date = (value as { toDate(): Date }).toDate();
  try { return new Intl.DateTimeFormat('en-CA', { dateStyle: 'medium', timeStyle: 'long', timeZone: zone }).format(date); }
  catch { return date.toISOString(); }
}
export function mountPhoneStatusPage(root: HTMLElement, repository: PhoneStatusRepository,
  administrator: AdministratorRepository, account: AdministratorAccount, ready: () => void): () => void {
  let profile: AdministratorProfile | undefined;
  let snapshot: PhoneSnapshot = { phones: [], pings: [] };
  let notice = '', requesting = false;
  const render = (): void => {
    const phone = snapshot.phones.find(phone => phone.id === profile?.patientUid);
    const data = phone?.data;
    const stale = data && (!data.lastSeenAt?.toMillis || Date.now() - data.lastSeenAt.toMillis() > 35 * 60_000);
    const alertPassed = data?.nextAlertAt?.toMillis && data.nextAlertAt.toMillis() <= Date.now();
    const text = (value: unknown): string => escapeHtml(String(value ?? 'Not reported'));
    const item = (label: string, value: string): string => `<div><dt>${label}</dt><dd>${value}</dd></div>`;
    root.innerHTML = `<div class="dashboard-shell">${dashboardSidebar(account, 'phone')}
      <main class="schedule-main settings-main phone-status-main">
        <header class="schedule-header"><div><p class="eyebrow">Phone status</p><h1>${text(profile?.patientDisplayName || 'Patient')}’s phone</h1>
          <p>Evidence from the phone, not a promise of sound or delivery.</p></div></header>
        <p class="page-notice" role="status">${escapeHtml(notice)}</p>
        <section class="settings-card"><h2>Last verified state</h2>
          ${data ? `<dl class="phone-status-grid">
            ${item('Last server acknowledgment', instant(data.lastSeenAt, data.timeZone))}
            ${item('Observed on the phone', instant(data.observedAt, data.timeZone))}
            ${item('Next registered alert', `<span data-testid="phone-next-alert">${instant(data.nextAlertAt, data.timeZone)}</span>`)}
            ${item('Next scheduled dose', instant(data.nextDoseAt, data.timeZone))}
            ${item('Pending notifications', `<span data-testid="phone-pending-count">${text(data.pendingCount)}</span> / 1 allowed`)}
            ${item('Notification permission / sound', `${data.authorized ? 'Allowed' : 'Not allowed'} / ${data.soundEnabled ? 'Enabled' : 'Disabled'}`)}
            ${item('Critical Alerts', data.criticalEnabled ? 'Enabled' : 'Not enabled — Focus and silent mode can suppress alerts')}
            ${item('Phone time zone', text(data.timeZone))}
            ${item('Build / reporting path', `${text(data.build)} / ${text(data.source)}`)}
            ${item('Foreground check listener', `<span data-testid="phone-foreground-ready">${data.foregroundListenerReady ? 'Ready in this observation' : 'Not active in this observation'}</span>`)}
          </dl>
          ${data.lastFailure || data.pushError ? `<p role="alert">${text(data.lastFailure || data.pushError)}</p>` : ''}
          ${stale ? '<p role="alert">Phone status is stale (more than 35 minutes old). Current registration is unknown.</p>' : ''}
          ${alertPassed ? '<p role="alert">The reported alert time has passed. Request a fresh check; this observation does not protect the next dose.</p>' : ''}
          ${data.pendingCount !== 1 || !data.nextAlertAt ? '<p role="alert">No single future alert was verified in this observation. Check the schedule and phone.</p>' : ''}
          <button class="primary-button" data-action="ping-phone" ${requesting ? 'disabled' : ''}>${requesting ? 'Requesting…' : 'Check phone now'}</button>`
          : `<p>${profile?.patientUid ? 'No status from this phone yet. Install the updated app, sign in, and open it once.' : 'No patient is linked to this schedule yet.'}</p>`}
          <p>All times above are the last observation, not a live guarantee. The app allows at most one pending notification. An ignored notification does not wake the app to schedule another.</p>
        </section>
        <section class="settings-card"><h2>Recent phone checks</h2>
          <p>Background dispatch attempts are limited to twice per hour, including manual checks. A running app can answer through Firestore. The two-minute acknowledgment deadline is our monitoring target, not an Apple delivery guarantee. “Provider accepted” does not mean the phone woke. Foreground Firestore receipts do not prove background delivery.</p>
          <ol class="phone-ping-list">${snapshot.pings.filter(p => p.data.patientUid === profile?.patientUid).map(({ data: ping }) => `<li>
            <strong>${instant(ping.requestedAt, data?.timeZone)}</strong>
            <p>Dispatch: ${text(ping.dispatchState || 'pending')}${ping.dispatchError ? ` — ${text(ping.dispatchError)}` : ''}</p>
            <p>Phone receipt: ${instant(ping.receivedAt, data?.timeZone)}${ping.receiptSource ? ` (${text(ping.receiptSource)})` : ''}</p>
            <p>Reconciliation: ${text(ping.outcome || 'not acknowledged')} · ${instant(ping.completedAt, data?.timeZone)}</p>
            ${ping.deadlineMissedAt ? '<p role="alert">Acknowledgment deadline missed (retained even if a late reply arrives).</p>' : ''}
          </li>`).join('') || '<li>No checks requested yet.</li>'}</ol>
        </section>
      </main></div>`;
    bindSignOut(root, account);
    root.querySelector('[data-action="ping-phone"]')?.addEventListener('click', async () => {
      if (!phone || requesting) return;
      requesting = true; notice = ''; render();
      try { await repository.ping(phone.id, String(phone.data.deviceId)); notice = 'Phone check requested. Watch the receipt below; it is not yet confirmed.'; }
      catch (error) { notice = error instanceof Error ? error.message : String(error); }
      requesting = false; render();
    });
    ready();
  };
  const error = (error: Error): void => { notice = error.message; render(); };
  const stops = [administrator.subscribe(value => { profile = value; render(); }, error),
    repository.subscribe(value => { snapshot = value; render(); }, error)];
  render();
  return () => stops.forEach(stop => stop());
}
