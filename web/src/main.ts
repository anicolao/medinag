import '@fontsource-variable/inter';
import './styles.css';
import { createApplicationServices } from './application-services';
import { mountSchedulesPage } from './schedules-page';
import { mountSettingsPage } from './settings-page';
import { mountSignInPage } from './sign-in-page';
import { mountTodayPage } from './today-page';
import { mountPhoneStatusPage } from './phone-status-page';

const root = document.querySelector<HTMLElement>('#app');
if (!root) {
  throw new Error('MediNag application root is missing.');
}

document.documentElement.dataset.appStarted = 'true';
const services = createApplicationServices(stage => {
  document.documentElement.dataset.initializationStage = stage;
  const progress = document.querySelector<HTMLElement>('[data-testid="initialization-progress"]');
  if (progress) progress.textContent = stage === 'authenticating'
    ? 'Checking your sign-in…' : 'Opening your workspace…';
}).then(application => {
  document.documentElement.dataset.appServicesReady = 'true';
  return application;
});
let unmountPage: (() => void) | undefined;
let routeVersion = 0;

const markReady = (version: number): void => {
  if (version === routeVersion) {
    document.documentElement.dataset.appReady = 'true';
  }
};

const renderRoute = async (): Promise<void> => {
  routeVersion += 1;
  const version = routeVersion;
  delete document.documentElement.dataset.appReady;
  unmountPage?.();
  unmountPage = undefined;

  const application = await services;
  root.classList.add('is-dashboard');
  if (application.account.kind !== 'google') {
    unmountPage = mountSignInPage(
      root,
      application.account,
      () => markReady(version)
    );
    return;
  }
  if (
    !application.administrator
    || !application.schedules
    || !application.today
    || !application.health
  ) {
    throw new Error('Authenticated application services are incomplete.');
  }

  if (window.location.hash === '#/phone' && application.phoneStatus) {
    unmountPage = mountPhoneStatusPage(root, application.phoneStatus, application.administrator,
      application.account, () => markReady(version));
    return;
  }
  if (window.location.hash === '#/settings') {
    unmountPage = mountSettingsPage(
      root,
      application.administrator,
      application.account,
      () => markReady(version)
    );
    return;
  }
  if (window.location.hash === '#/today') {
    unmountPage = mountTodayPage(
      root,
      application.today,
      application.health,
      application.administrator,
      application.account,
      () => markReady(version)
    );
    return;
  }
  unmountPage = mountSchedulesPage(
    root,
    application.schedules,
    application.administrator,
    application.account,
    () => markReady(version)
  );
};

const reportInitializationFailure = (error: unknown): void => {
  console.error('Dashboard initialization failed.', error);
  delete document.documentElement.dataset.appReady;
  const message = document.createElement('p');
  message.setAttribute('role', 'alert');
  message.textContent = 'The dashboard could not load. Please reload to try again.';
  root.replaceChildren(message);
};

window.addEventListener('hashchange', () => {
  void renderRoute().catch(reportInitializationFailure);
});

void renderRoute().catch(reportInitializationFailure);
