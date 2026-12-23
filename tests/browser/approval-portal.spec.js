/**
 * Approval portal browser tests (ADR-008 / ADR-010).
 *
 * They drive the real endpoint against a disposable database: see Start-TestEndpoint.ps1.
 * Requests are created by the real dispatcher, so the pages show what a live install shows.
 * The made-up credentials for the run are read from files in SECRETS_DIR.
 */

import { test, expect } from '@playwright/test';
import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import sql from 'mssql';

const SECRETS_DIR = process.env.SECRETS_DIR;
const readSecret = (name) => fs.readFileSync(path.join(SECRETS_DIR, name), 'utf8').trim();
const HMAC_KEY = JSON.parse(readSecret('notify.secrets.json')).hmac.signingKey;
const APPROVER = 'browser-tester';
const APPROVER_PASSWORD = readSecret('approver-password.txt');

// Must match aDBAMagicLink.psm1: base64url("approvalId.expiresUnix.nonce.hmac")
const base64Url = (buf) => buf.toString('base64').replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');

function mintToken(approvalId, ttlSeconds = 3600, key = HMAC_KEY) {
  const expires = Math.floor(Date.now() / 1000) + ttlSeconds;
  const payload = `${approvalId}.${expires}.${base64Url(crypto.randomBytes(16))}`;
  const hmac = base64Url(crypto.createHmac('sha256', key).update(payload).digest());
  return base64Url(Buffer.from(`${payload}.${hmac}`, 'utf8'));
}

let pool;

test.beforeAll(async () => {
  pool = await sql.connect({
    server: 'localhost',
    port: Number(process.env.TEST_SQL_PORT || 14333),
    database: process.env.TEST_DB_NAME || 'aDBA_BrowserTest',
    user: 'sa',
    password: readSecret('sa-password.txt'),
    options: { trustServerCertificate: true, encrypt: true },
  });
  // One maintenance window, always about twelve hours away, so it is never open during a run.
  await pool.request().query(`
    UPDATE adba.maintenance_window
    SET start_time = CONVERT(TIME(0), DATEADD(HOUR, 12, SYSDATETIME())),
        end_time   = CONVERT(TIME(0), DATEADD(HOUR, 13, SYSDATETIME()));`);
});

test.afterAll(async () => { await pool?.close(); });

/** Raises a request through the real dispatcher and returns its approval id. */
async function raise(actionCode, triggerRef) {
  const result = await pool.request()
    .input('action', actionCode)
    .input('trigger', triggerRef)
    .query(`
      DECLARE @o NVARCHAR(16), @audit BIGINT, @id BIGINT, @server VARCHAR(32) = @@SERVERNAME;
      EXEC adba.usp_remediation_dispatch @action_code = @action, @sql_instance = @server, @trigger_ref = @trigger,
           @context = N'{"database_name":"SalesDemo"}', @outcome = @o OUTPUT, @audit_id = @audit OUTPUT, @approval_id = @id OUTPUT;
      SELECT id = @id;`);
  const id = result.recordsets.at(-1)[0].id;
  expect(id, 'the dispatcher should have asked for approval').toBeTruthy();
  return id;
}

/** Does what the sender does: mints a link and stores only the token's hash. */
async function emailedToken(approvalId) {
  const token = mintToken(approvalId);
  await pool.request()
    .input('hash', sql.VarBinary(32), crypto.createHash('sha256').update(token, 'utf8').digest())
    .input('id', approvalId)
    .query('UPDATE adba.approval SET token_hash = @hash, expires_utc = DATEADD(HOUR, 1, SYSUTCDATETIME()) WHERE approval_id = @id');
  return token;
}

async function approval(id) {
  const result = await pool.request().input('id', id)
    .query('SELECT status, approver FROM adba.approval WHERE approval_id = @id');
  return result.recordset[0];
}

async function signIn(page, password = APPROVER_PASSWORD, name = APPROVER) {
  await page.goto('/signin');
  await page.getByLabel('Name').fill(name);
  await page.getByLabel('Password').fill(password);
  await page.getByRole('button', { name: 'Sign in' }).click();
}

const card = (page, id) => page.locator('.finding').filter({ has: page.locator(`input[name=approval_id][value="${id}"]`) });

test.describe('without signing in', () => {
  test('GET /healthz returns 200', async ({ request }) => {
    const res = await request.get('/healthz');
    expect(res.status()).toBe(200);
    expect((await res.text()).toLowerCase()).toContain('healthy');
  });

  test('an unknown page returns 404 without a stack trace', async ({ request }) => {
    const res = await request.get('/nonexistent');
    expect(res.status()).toBe(404);
    const body = await res.text();
    expect(body).not.toMatch(/at\s+\w+\.\w+\(/);
    expect(body).not.toContain('Exception');
  });

  test('every page carries the security headers', async ({ request }) => {
    const headers = (await request.get('/signin')).headers();
    expect(headers['content-security-policy']).toContain("default-src 'none'");
    expect(headers['content-security-policy']).toContain("frame-ancestors 'none'");
    expect(headers['x-content-type-options']).toBe('nosniff');
    expect(headers['referrer-policy']).toBe('no-referrer');
    expect(headers['cache-control']).toBe('no-store');
  });

  test('the approvals page goes to sign-in and shows nothing', async ({ page }) => {
    await raise('grow_file', 'T-signed-out');
    await page.goto('/approvals');
    await expect(page).toHaveURL(/\/signin$/);
    await expect(page.locator('body')).not.toContainText('T-signed-out');
  });

  test('a decision cannot be posted', async ({ request }) => {
    const id = await raise('grow_file', 'T-no-session');
    const res = await request.post('/approvals/decide', {
      form: { approval_id: String(id), decision: 'approve', confirm: '1', nonce: 'x' },
      maxRedirects: 0,
    });
    expect(res.status()).toBe(303);
    expect((await approval(id)).status).toBe('pending');
  });

  test('an oversized sign-in is refused', async ({ request }) => {
    const res = await request.post('/signin', { form: { name: 'x', password: 'y'.repeat(10_000) } });
    expect(res.status()).toBe(400);
  });

  test('a form sent from another site is refused', async ({ request }) => {
    const res = await request.post('/signin', { form: { name: 'x', password: 'y' }, headers: { 'Sec-Fetch-Site': 'cross-site' } });
    expect(res.status()).toBe(403);
  });
});

test.describe('signing in', () => {
  test('a wrong password and an unknown name get the same answer', async ({ page }) => {
    await signIn(page, 'not-the-password');
    const wrongPassword = await page.getByRole('alert').textContent();
    await signIn(page, 'not-the-password', 'nobody-here');
    expect(await page.getByRole('alert').textContent()).toBe(wrongPassword);
    await page.goto('/approvals');
    await expect(page).toHaveURL(/\/signin$/);
  });

  test('the session cookie is hidden from scripts, and signing out ends the session', async ({ page, context }) => {
    await signIn(page);
    await expect(page).toHaveURL(/\/approvals$/);
    await expect(page.getByText(`Signed in as ${APPROVER}`)).toBeVisible();
    const cookies = await context.cookies();
    const session = cookies.find((c) => c.name === 'aDBA_session');
    expect(session.httpOnly).toBe(true);
    expect(session.sameSite).toBe('Lax');

    await page.getByRole('button', { name: 'Sign out' }).click();
    await expect(page).toHaveURL(/\/signin$/);
    // The old id must be dead on the server, not only cleared in the browser.
    await context.addCookies([session]);
    await page.goto('/approvals');
    await expect(page).toHaveURL(/\/signin$/);
  });

  test('five wrong passwords lock that name, but nobody else', async ({ page }) => {
    for (let i = 0; i < 5; i++) await signIn(page, 'wrong-password', 'locked-out');
    await signIn(page, 'wrong-password', 'locked-out');
    await expect(page.getByRole('alert')).toContainText('Too many failed attempts');
    await signIn(page);
    await expect(page).toHaveURL(/\/approvals$/);
  });
});

test.describe('the approvals page', () => {
  test('a fix that needs a window says so, and waits after approval', async ({ page }) => {
    const id = await raise('index_rebuild', 'T-window');
    await signIn(page);
    await expect(card(page, id)).toContainText('If approved, it waits for the next maintenance window');
    await card(page, id).getByRole('button', { name: 'Approve' }).click();
    expect((await approval(id)).status).toBe('pending');
    await expect(page.locator('.whatnow')).toContainText('It waits for the next maintenance window');

    await page.getByRole('button', { name: 'Confirm Approve' }).click();
    await expect(page.getByRole('heading', { name: 'Approved' })).toBeVisible();
    expect(await approval(id)).toEqual({ status: 'consumed', approver: `approver:${APPROVER}` });

    await pool.request().query('EXEC adba.usp_remediation_worker');
    const queued = await pool.request().input('id', String(id)).query(`
      SELECT exec_status FROM dbo.sqlwatch_meta_action_queue
      WHERE action_exec_type = 'ADBA_REMEDIATE' AND JSON_VALUE(action_exec, '$.approval_id') = @id`);
    expect(queued.recordset).toEqual([{ exec_status: null }]);

    await page.getByRole('link', { name: 'Back to approvals' }).click();
    await expect(page.getByRole('listitem').filter({ hasText: 'T-window' }).last()).toContainText('window opens');
  });

  test('a fix that needs no window says it runs next', async ({ page }) => {
    const id = await raise('grow_file', 'T-no-window');
    await signIn(page);
    await expect(card(page, id)).toContainText('If approved, it runs the next time the remediation job runs');
  });

  test('deny records who decided', async ({ page }) => {
    const id = await raise('grow_file', 'T-deny');
    await signIn(page);
    await card(page, id).getByRole('button', { name: 'Deny' }).click();
    await page.getByRole('button', { name: 'Confirm Deny' }).click();
    await expect(page.getByRole('heading', { name: 'Denied' })).toBeVisible();
    expect(await approval(id)).toEqual({ status: 'rejected', approver: `approver:${APPROVER}` });
  });

  test("one person's form does not work in another session", async ({ page, browser }) => {
    const id = await raise('grow_file', 'T-nonce');
    await signIn(page);
    const nonce = await card(page, id).locator('input[name=nonce]').first().inputValue();
    const other = await browser.newContext();
    try {
      const otherPage = await other.newPage();
      await signIn(otherPage);
      const res = await other.request.post('/approvals/decide', {
        form: { approval_id: String(id), decision: 'approve', confirm: '1', nonce },
      });
      expect(res.status()).toBe(403);
    } finally {
      await other.close();
    }
    expect((await approval(id)).status).toBe('pending');
  });
});

test.describe('emailed links', () => {
  test('forged, expired and wrong-key links get one generic answer', async ({ request }) => {
    const bodies = [];
    for (const token of ['notavalidtoken', mintToken(1, -60), mintToken(1, 3600, 'another-key')]) {
      const res = await request.get(`/decide?d=approve&t=${token}`);
      expect(res.status()).toBe(403);
      const body = await res.text();
      expect(body).toContain('invalid or has expired');
      expect(body).not.toContain(token);
      bodies.push(body);
    }
    expect(new Set(bodies).size).toBe(1);
  });

  test('opening a link decides nothing; the button does, once', async ({ page, request }) => {
    const id = await raise('grow_file', 'T-link');
    const token = await emailedToken(id);
    const url = `/decide?d=deny&t=${token}`;

    // What a mail scanner does.
    expect((await request.get(url)).status()).toBe(200);
    expect((await approval(id)).status).toBe('pending');

    await page.goto(url);
    expect(await page.content()).not.toContain(token);
    await page.getByRole('button', { name: 'Confirm Deny' }).click();
    await expect(page.getByRole('heading', { name: 'Denied' })).toBeVisible();
    expect(await approval(id)).toEqual({ status: 'rejected', approver: 'magic-link' });

    expect((await request.get(url)).status()).toBe(409);
    expect((await request.post(url)).status()).toBe(409);
  });

  test('a newer message replaces the link in the older one', async ({ request }) => {
    const id = await raise('grow_file', 'T-replaced');
    const [older, newer] = [await emailedToken(id), await emailedToken(id)];
    expect((await request.get(`/decide?d=approve&t=${older}`)).status()).toBe(403);
    expect((await request.post(`/decide?d=approve&t=${older}`)).status()).toBe(403);
    expect((await request.get(`/decide?d=approve&t=${newer}`)).status()).toBe(200);
    expect((await approval(id)).status).toBe('pending');
  });

  test('acknowledging leaves the request open for a decision', async ({ page }) => {
    const id = await raise('grow_file', 'T-ack');
    await page.goto(`/decide?d=ack&t=${await emailedToken(id)}`);
    await page.getByRole('button', { name: 'Confirm Acknowledge' }).click();
    await expect(page.getByRole('heading', { name: 'Acknowledged' })).toBeVisible();
    expect((await approval(id)).status).toBe('pending');
  });
});
