/** Shared by the app's browser tests: the made-up credentials of the run, the database and signing in. */

import { expect } from '@playwright/test';
import fs from 'fs';
import path from 'path';
import sql from 'mssql';

export const readSecret = (name) => fs.readFileSync(path.join(process.env.SECRETS_DIR, name), 'utf8').trim();
export const APPROVER_PASSWORD = readSecret('approver-password.txt');

export function connect() {
  return sql.connect({
    server: 'localhost',
    port: Number(process.env.TEST_SQL_PORT || 14333),
    database: process.env.TEST_DB_NAME || 'aDBA_BrowserTest',
    user: 'sa',
    password: readSecret('sa-password.txt'),
    options: { trustServerCertificate: true, encrypt: true },
  });
}

export async function signIn(page, password = APPROVER_PASSWORD, name = 'browser-tester') {
  await page.goto('/signin');
  await page.getByLabel('Name').fill(name);
  await page.getByLabel('Password').fill(password);
  await page.getByRole('button', { name: 'Sign in' }).click();
}

/** Raises a request through the real dispatcher and returns its approval id. */
export async function raise(pool, actionCode, triggerRef) {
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
