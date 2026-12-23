import { defineConfig } from '@playwright/test';

export default defineConfig({
  testDir: '.',
  timeout: 30_000,
  // One database and one endpoint, which answers one request at a time.
  workers: 1,
  use: {
    baseURL: process.env.APPROVAL_BASE_URL || 'http://localhost:8615',
  },
  reporter: [['html', { open: 'never' }]],
});
