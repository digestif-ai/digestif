import { defineConfig, devices } from '@playwright/test';

/** The suite drives `vite dev` against the mock node; PORT picks a free port on a shared machine. */
const PORT = Number(process.env['PORT'] ?? '5391');

/**
 * With DIGESTIF_NODE set, vite proxies /api/v0 to that node instead, and DIGESTIF_NODE_LAUNCH is
 * its one-time launch link, spent once to give every test the node's session cookie.
 * `playwright/against-node.sh` starts a `digestif demo` node and sets both.
 */
const AGAINST_NODE = process.env['DIGESTIF_NODE'] !== undefined;

export default defineConfig({
  testDir: 'playwright/tests',
  fullyParallel: false,
  workers: 1,
  // spent only on an attempt the machine failed (playwright/faults.ts); playwright/fixtures.ts fails any other retry
  retries: 1,
  // infra-reporter: a run whose every red is the machine's exits 75 through playwright/run.sh
  // diagnostics-reporter: every failed attempt's page diagnostics, whole, at the end of the log a shard publishes
  reporter: [['list'], ['./playwright/infra-reporter.ts'], ['./playwright/diagnostics-reporter.ts']],
  ...(AGAINST_NODE ? { globalSetup: './playwright/node-session.ts' } : {}),
  use: {
    baseURL: 'http://127.0.0.1:' + String(PORT),
    // A trace is recorded for every test, whether or not it is kept, and slows each one. A CI run publishes nothing
    // from `test-results`, so only a run by hand, where someone can open the trace, records one.
    trace: process.env['CI'] ? 'off' : 'retain-on-failure',
    ...(AGAINST_NODE ? { storageState: 'playwright/.auth/node.json' } : {})
  },
  projects: [
    { name: 'desktop', use: { ...devices['Desktop Chrome'] } },
    { name: 'mobile', use: { ...devices['Pixel 7'] } }
  ],
  webServer: {
    command: 'npx vite dev --host 127.0.0.1 --strictPort --port ' + String(PORT),
    url: 'http://127.0.0.1:' + String(PORT),
    reuseExistingServer: false,
    // vite's own log (requests, dependency re-optimization, full reloads) beside a red in the shard log
    stdout: 'pipe'
  }
});
