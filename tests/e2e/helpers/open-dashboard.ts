import { expect, type Page, type TestInfo } from '@playwright/test';

/** Each real initialization phase has its own two-second condition budget. */
export async function openDashboard(page: Page, path: string, info?: TestInfo): Promise<void> {
  await page.goto(path, { waitUntil: 'domcontentloaded' });
  await expectDashboardReady(page, info);
}

/** Also used after the real sign-in reload; never accept the old document's readiness. */
export async function expectDashboardReady(page: Page, info?: TestInfo): Promise<void> {
  const html = page.locator('html');
  await expect(html).toHaveAttribute('data-app-started', 'true');
  if (info && await page.getByTestId('initialization-progress').isVisible()) {
    await info.attach('actual-dashboard-initialization', {
      body: await page.screenshot(), contentType: 'image/png'
    });
  }
  await expect(html).toHaveAttribute('data-initialization-stage', 'opening-workspace');
  await expect(html).toHaveAttribute('data-app-services-ready', 'true');
  await expect(html).toHaveAttribute('data-app-ready', 'true');
}
