/**
 * The aDBA app in a browser: health, change requests, activity and settings, for an admin and for
 * an approver. Drives the real app against a disposable database (Start-TestEndpoint.ps1).
 */

import { test, expect } from '@playwright/test';
import { connect, raise, signIn } from './helpers.js';

const ADMIN = 'browser-tester';
let pool;
const query = async (text) => (await pool.request().query(text)).recordset;

test.beforeAll(async () => {
  pool = await connect();
  // Findings for the health page, and an accepted risk left from an earlier run would hide one.
  await query(`UPDATE adba.risk_acceptance SET revoked_utc = SYSUTCDATETIME(), revoked_by = N'test' WHERE revoked_utc IS NULL;
    EXEC dbo.usp_sqlwatch_internal_process_checks;`);
});
test.afterAll(async () => { await pool?.close(); });

test.describe('health', () => {
  test('shows the score, what is wrong and how each database is protected', async ({ page }) => {
    await signIn(page);
    await expect(page.getByRole('heading', { name: 'Health score' })).toBeVisible();
    await expect(page.getByRole('heading', { name: /^Needs attention/ })).toBeVisible();
    await expect(page.getByRole('heading', { name: /^Databases/ })).toBeVisible();
    await expect(page.locator('script')).toHaveCount(0);
  });

  test('a risk can be accepted with a reason, and taken back', async ({ page }) => {
    await signIn(page);
    await page.getByRole('link', { name: 'Accept this risk' }).first().click();
    const finding = (await page.getByRole('heading', { level: 1 }).textContent()).replace('Accept this risk: ', '');
    await page.getByLabel('Why is this acceptable?').fill('A <b>test</b> server');
    await page.getByLabel('For how long?').selectOption('30');
    await page.getByRole('button', { name: 'Accept the risk' }).click();
    await expect(page.getByRole('status')).toContainText('The risk is accepted');
    await expect(page.locator('body')).not.toContainText(`${finding}\nAccept this risk`);
    const [row] = await query('SELECT TOP (1) reason, accepted_by, days = DATEDIFF(DAY, SYSUTCDATETIME(), expires_utc) FROM adba.risk_acceptance ORDER BY acceptance_id DESC');
    expect(row).toEqual({ reason: 'A <b>test</b> server', accepted_by: `approver:${ADMIN}`, days: 30 });

    await page.goto('/settings');
    const line = page.getByRole('row').filter({ hasText: 'A <b>test</b> server' });
    await expect(line).toContainText(finding);
    await line.getByRole('button', { name: 'Stop accepting' }).click();
    await expect(page.getByRole('status')).toContainText('counts again');
  });
});

test.describe('changes', () => {
  test('a person asks for a change, and sees it wait for a decision', async ({ page }) => {
    const table = `table_${Date.now()}`;
    await signIn(page);
    await page.goto('/changes');
    await page.getByRole('link', { name: 'Request a change' }).click();
    await page.getByRole('article').filter({ hasText: 'Update statistics' }).getByRole('link', { name: 'Choose' }).click();
    await page.getByLabel('Database').selectOption('aDBA_BrowserTest');
    await page.getByLabel('Schema').fill('adba');
    await page.getByLabel('Table').fill(table);
    await page.getByLabel('Why is it needed?').fill('Slow since the <import>');
    await page.getByRole('button', { name: 'Send the request' }).click();
    await expect(page.getByRole('status')).toContainText('Your request is made');
    await expect(page.locator('body')).toContainText(`Asked for by ${ADMIN}: Slow since the <import>`);
    await expect(page.getByRole('button', { name: 'Approve' })).toBeVisible();
  });

  test('a refused request says why and keeps what was typed', async ({ page }) => {
    await signIn(page);
    // The second time the same change is already open. (Kept to one database, so runs can repeat.)
    for (let i = 0; i < 2; i++) {
      await page.goto('/changes/new?action=index_rebuild');
      await page.getByLabel('Database').selectOption('aDBA_BrowserTest');
      await page.getByLabel('Schema').fill('adba');
      await page.getByLabel('Table').fill('approval');
      await page.getByRole('textbox', { name: 'Index' }).fill('IX_adba_approval_incident');
      await page.getByLabel('Why is it needed?').fill('Testing');
      await page.getByRole('button', { name: 'Send the request' }).click();
    }
    await expect(page.getByRole('alert')).toContainText('already open');
    await expect(page.getByLabel('Table')).toHaveValue('approval');
    await expect(page.getByLabel('Why is it needed?')).toHaveValue('Testing');
  });

  test('a note given with a denial is kept with the change', async ({ page }) => {
    const id = await raise(pool, 'grow_file', `T-note-${Date.now()}`);
    await signIn(page);
    await page.goto('/changes');
    await page.locator('.finding').filter({ has: page.locator(`input[name=approval_id][value="${id}"]`) }).getByRole('button', { name: 'Deny' }).click();
    await page.locator('[name=note]').fill('The disk is being replaced');
    await page.getByRole('button', { name: 'Confirm Deny' }).click();
    const [row] = await query(`SELECT change_id FROM adba.change_request WHERE approval_id = ${id}`);
    await page.goto(`/changes/view?id=${row.change_id}`);
    await expect(page.locator('.lede')).toContainText('Denied');
    await expect(page.locator('body')).toContainText('The disk is being replaced');
  });

  test('several requests are decided together, each on its own record', async ({ page }) => {
    const tag = `T-many-${Date.now()}`;
    const ids = [await raise(pool, 'grow_file', `${tag}-a`), await raise(pool, 'grow_file', `${tag}-b`), await raise(pool, 'grow_file', `${tag}-c`)];
    await signIn(page, undefined, 'browser-approver');
    await page.goto('/changes');
    await page.getByRole('button', { name: 'Deny selected' }).click();
    await expect(page.getByRole('heading', { name: 'Nothing selected' })).toBeVisible();

    await page.goto('/changes');
    for (const id of ids.slice(0, 2)) await page.locator(`input[name="pick:${id}"]`).check();
    await page.getByRole('button', { name: 'Deny selected' }).click();
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Confirm: Deny 2 requests');
    await expect(page.locator('.whatnow')).toHaveCount(2);
    const status = async () => (await query(`SELECT status FROM adba.approval WHERE approval_id IN (${ids}) ORDER BY approval_id`)).map((r) => r.status);
    expect(await status()).toEqual(['pending', 'pending', 'pending']);
    await page.getByLabel('Reason (optional)').fill('Not this month');
    await page.getByRole('button', { name: 'Confirm Deny' }).click();
    await expect(page.locator('body')).toContainText('2 of 2 requests denied.');
    expect(await status()).toEqual(['rejected', 'rejected', 'pending']);
    const rows = await query(`SELECT closed_by, closed_note FROM adba.change_request WHERE approval_id IN (${ids.slice(0, 2)})`);
    expect(rows).toEqual([0, 1].map(() => ({ closed_by: 'approver:browser-approver', closed_note: 'Not this month' })));
  });

  test('ending a session is never offered in bulk', async ({ page }) => {
    await raise(pool, 'grow_file', `T-bulk-${Date.now()}`);
    await raise(pool, 'grow_file', `T-bulk2-${Date.now()}`);
    await query(`UPDATE adba.action_catalog SET tier = N'APPROVAL', enabled = 1 WHERE action_code = N'kill_blocker'`);
    const id = await raise(pool, 'kill_blocker', `T-kill-${Date.now()}`);
    await signIn(page);
    await page.goto('/changes');
    const card = page.locator('.finding').filter({ has: page.locator(`input[name=approval_id][value="${id}"]`) });
    await expect(card).toHaveCount(1);
    await expect(card.getByRole('checkbox')).toHaveCount(0);
  });

  test('a request can ask not to wait for the maintenance window', async ({ page }) => {
    const table = `now_${Date.now()}`;
    await signIn(page);
    await page.goto('/changes/new?action=update_statistics');
    await expect(page.getByRole('radio', { name: 'In the next maintenance window' })).toBeChecked();
    await page.getByLabel('Database').selectOption('aDBA_BrowserTest');
    await page.getByLabel('Schema').fill('adba');
    await page.getByLabel('Table').fill(table);
    await page.getByRole('radio', { name: /^As soon as it is approved/ }).check();
    await page.getByLabel('Why is it needed?').fill('Slow now');
    await page.getByRole('button', { name: 'Send the request' }).click();
    await expect(page.locator('body')).toContainText('It does not wait for a maintenance window');
    const [row] = await query(`SELECT TOP (1) run_now = JSON_VALUE(params, '$.run_now') FROM adba.change_request WHERE JSON_VALUE(params, '$.object_name') = N'${table}'`);
    expect(row.run_now).toBe('true');
  });

  test('a change that does not exist is a plain "not found"', async ({ page }) => {
    await signIn(page);
    for (const id of ['999999999', 'x', '1%20OR%201=1']) {
      expect((await page.goto(`/changes/view?id=${id}`)).status()).toBe(404);
    }
  });
});

test.describe('settings', () => {
  test('what aDBA may do, a limit and a window are saved and recorded with the name', async ({ page }) => {
    await query(`EXEC adba.usp_set_remediation_mode @mode = N'approval', @actor = N'test'`);
    await signIn(page);
    await page.goto('/settings');
    await page.getByRole('radio', { name: /^Fix automatically/ }).check();
    await page.locator('form').filter({ has: page.getByRole('radio') }).getByRole('button', { name: 'Save', exact: true }).click();
    await expect(page.getByRole('status')).toContainText('Saved');
    await expect(page.getByRole('radio', { name: /^Fix automatically/ })).toBeChecked();

    const limits = page.locator('form').filter({ has: page.getByRole('button', { name: 'Save the limits and times' }) });
    const first = limits.locator('input[type=number]').first();
    const before = Number(await first.inputValue());
    await first.fill(String(before + 1));
    await page.getByRole('button', { name: 'Save the limits and times' }).click();
    await expect(limits.locator('input[type=number]').first()).toHaveValue(String(before + 1));
    await limits.locator('input[type=number]').first().fill(String(before));
    await page.getByRole('button', { name: 'Save the limits and times' }).click();

    const name = `Test window ${Date.now()}`;
    await page.getByText('Add a window').click();
    const form = page.locator('form').filter({ has: page.getByRole('button', { name: 'Add the window' }) });
    await form.getByLabel('Name').fill(name);
    await form.getByLabel('Kind').selectOption('blackout');
    await form.getByLabel('Sun').uncheck();
    await form.getByLabel('Starts').fill('22:00');
    await form.getByLabel('Ends').fill('23:30');
    await form.getByRole('button', { name: 'Add the window' }).click();
    await expect(page.getByText(`${name}: blackout, Mon, Tue, Wed, Thu, Fri, Sat, 22:00 to 23:30`)).toBeVisible();

    await page.goto('/activity?kind=setting&days=1');
    const row = page.getByRole('row').filter({ hasText: 'What aDBA may do by itself' }).first();
    await expect(row).toContainText('from Ask first to Fix automatically');
    await expect(row).toContainText(ADMIN);
  });

  test('only what the person changed is saved', async ({ page }) => {
    await signIn(page);
    await page.goto('/settings');
    // Somebody else switches a fix off while this page is open.
    await query(`EXEC adba.usp_set_action @action_code = N'cycle_errorlog', @setting = N'off', @actor = N'someone-else'`);
    await page.getByLabel('Update statistics').selectOption('off');
    await page.getByRole('button', { name: 'Save the fixes' }).click();
    await expect(page.getByRole('status')).toContainText('Saved');
    const rows = await query(`SELECT action_code FROM adba.action_catalog WHERE enabled = 0 AND action_code IN (N'cycle_errorlog', N'update_statistics')`);
    expect(rows).toHaveLength(2);
    await query(`EXEC adba.usp_set_remediation_mode @mode = N'auto_within_windows', @actor = N'test'`);
  });

  test('a quiet period starts and ends', async ({ page }) => {
    await signIn(page);
    await page.goto('/settings');
    await page.getByLabel('What is it for?').fill('Patching');
    await page.getByRole('button', { name: 'Start' }).click();
    await expect(page.locator('body')).toContainText('Alerts are held back now');
    await page.getByRole('button', { name: 'End it now' }).click();
    await expect(page.locator('body')).not.toContainText('Alerts are held back now');
  });
});

test.describe('someone who may only approve', () => {
  test('sees settings but no way to change them, on the page or by posting', async ({ page }) => {
    await signIn(page, undefined, 'browser-approver');
    await expect(page.getByRole('link', { name: 'Accept this risk' })).toHaveCount(0);
    await page.goto('/settings');
    await expect(page.locator('body')).toContainText('You can look, but not change');
    await expect(page.locator('form:not([action="/signout"])')).toHaveCount(0);
    expect((await page.goto('/risk?check=-103')).status()).toBe(403);

    for (const [url, form] of [
      ['/settings/save', { group: 'mode', 'was:mode': 'approval', 'new:mode': 'detect_only' }],
      ['/settings/window', { name: 'x', window_type: 'maintenance', day1: '1', start_time: '01:00', end_time: '02:00' }],
      ['/settings/quiet', { do: 'start', minutes: '60', reason: 'x' }],
      ['/risk/accept', { check: '-103', reason: 'x', days: '30' }],
      ['/risk/revoke', { id: '1' }],
    ]) {
      await page.goto('/changes/new?action=run_checkdb');
      const nonce = await page.locator('input[name=nonce]').first().inputValue();
      const res = await page.request.post(url, { form: { ...form, nonce }, maxRedirects: 0 });
      expect(res.status(), url).toBe(403);
      expect(await res.text(), url).toContain('admin role');
    }
    expect(await query(`SELECT config_value FROM adba.config WHERE config_key = N'remediation_mode'`)).not.toEqual([{ config_value: 'detect_only' }]);
  });
});

test('every form needs its nonce, and each works once', async ({ page }) => {
  await signIn(page);
  await page.goto('/settings');
  const nonce = await page.locator('form:not([action="/signout"]) input[name=nonce]').first().inputValue();
  const form = { group: 'mode', 'was:mode': 'x', 'new:mode': 'x' };
  expect((await page.request.post('/settings/save', { form, maxRedirects: 0 })).status()).toBe(403);
  expect((await page.request.post('/settings/save', { form: { ...form, nonce }, maxRedirects: 0 })).status()).toBe(303);
  const again = await page.request.post('/settings/save', { form: { ...form, nonce }, maxRedirects: 0 });
  expect(again.status()).toBe(403);
  expect(await again.text()).toContain('Form expired');
});

for (const colorScheme of ['light', 'dark']) {
  test(`no page scrolls sideways on a phone (${colorScheme})`, async ({ browser }) => {
    const context = await browser.newContext({ viewport: { width: 375, height: 800 }, colorScheme });
    try {
      const page = await context.newPage();
      await signIn(page);
      for (const url of ['/', '/changes', '/changes/new', '/changes/new?action=grow_file', '/activity', '/settings']) {
        await page.goto(url);
        const [content, screen] = await page.evaluate(() => [document.documentElement.scrollWidth, document.documentElement.clientWidth]);
        expect(content, url).toBeLessThanOrEqual(screen);
      }
    } finally {
      await context.close();
    }
  });
}
