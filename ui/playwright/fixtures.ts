// The suite's `test`: Playwright's own, whose page records what it loaded so a failed test's report
// says why the page never showed what the test waited for. A shard runs on a cloud runner that is gone
// by the time anyone reads its red, and CI records no trace, so the evidence has to be in the log:
// playwright/diagnostics-reporter.ts prints it at the end of the run, inside the tail a shard publishes.
import { existsSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { test as base, type Locator, type Page, type Request, type TestInfo } from '@playwright/test';
import { DIAGNOSTICS_ATTACHMENT, INFRA_ATTACHMENT, infraReason, isNetworkChanged, retryReason, type PageFaults } from './faults.ts';

export { expect } from '@playwright/test';

/** How long the report waits on a page that may itself be stalled. */
const READ_MS = 2000;
/** How much of the page's text the report carries. */
const TEXT_CHARS = 1500;
/** How much of the page's aria snapshot the report carries: every control, its label and its state. */
const ARIA_CHARS = 6000;

interface PageRecord extends PageFaults {
  started: number;
  events: string[];
  pending: Map<Request, number>;
  /** The test is still running: a close or crash now happened under it, not in teardown. */
  running: boolean;
  /** Drops the listener on the browser, which outlives the page and every other test's listener. */
  unwatch: () => void;
}

export const test = base.extend<{ retryGate: void }>({
  // every test, a page or not: a retry runs only after the machine failed the attempt before it
  retryGate: [
    // eslint-disable-next-line no-empty-pattern -- Playwright reads a fixture's dependencies from its destructuring
    async ({}, use, testInfo) => {
      admitRetry(testInfo);
      await use();
    },
    { auto: true }
  ],
  page: async ({ page }, use, testInfo) => {
    const record = watch(page);
    await use(page);
    record.running = false;
    record.unwatch();
    if (testInfo.status === testInfo.expectedStatus) return;
    const reason = retryReason(record);
    if (reason !== undefined) markRetryable(testInfo, reason);
    const infra = infraReason(record);
    // read by playwright/infra-reporter.ts, which calls a run whose every red carries one an infra fault
    if (infra !== undefined) await testInfo.attach(INFRA_ATTACHMENT, { body: infra, contentType: 'text/plain' });
    // printed whole by playwright/diagnostics-reporter.ts; the list reporter cuts it at 300 characters
    await testInfo.attach(DIAGNOSTICS_ATTACHMENT, { body: await report(page, record), contentType: 'text/plain' });
  }
});

/**
 * The config allows one retry, and it is spent only on an attempt the machine failed: a page crash, a
 * closed context, a browser gone (ISS-74270), or requests Chromium aborted on a host network change
 * (ISS-81796). A retry whose first attempt failed any other way fails at once, so an assertion that
 * fails is never retried into a pass.
 */
function admitRetry(testInfo: TestInfo): void {
  if (testInfo.retry === 0) return;
  const marker = retryMarker(testInfo);
  if (!existsSync(marker)) {
    throw new Error(
      'not retried: the previous attempt failed on its own, not on a page or browser that closed under it or a host network change; its error above is the failure'
    );
  }
  rmSync(marker);
}

function markRetryable(testInfo: TestInfo, reason: string): void {
  const marker = retryMarker(testInfo);
  mkdirSync(join(marker, '..'), { recursive: true });
  writeFileSync(marker, testInfo.titlePath.join(' > ') + ': ' + reason + '\n');
}

/** Under the project's output directory, which every attempt of a test shares and each run clears. */
function retryMarker(testInfo: TestInfo): string {
  return join(testInfo.project.outputDir, '.retryable', testInfo.testId);
}

function watch(page: Page): PageRecord {
  const browser = page.context().browser();
  const record: PageRecord = {
    started: Date.now(),
    events: [],
    pending: new Map(),
    running: true,
    closedUnder: false,
    networkChanged: false,
    unwatch: () => {}
  };
  const note = (line: string): void => {
    record.events.push(elapsed(record.started, Date.now()) + ' ' + line);
  };
  const closed = (what: string) => (): void => {
    if (!record.running) return;
    record.closedUnder = true;
    note(what);
  };
  page.on('crash', closed('page crashed'));
  page.on('close', closed('page closed'));
  page.context().on('close', closed('context closed'));
  const disconnected = closed('browser disconnected');
  browser?.on('disconnected', disconnected);
  record.unwatch = () => browser?.off('disconnected', disconnected);
  page.on('request', (r) => record.pending.set(r, Date.now()));
  page.on('requestfinished', (r) => record.pending.delete(r));
  page.on('requestfailed', (r) => {
    record.pending.delete(r);
    if (record.running && isNetworkChanged(r.failure()?.errorText)) record.networkChanged = true;
    note('request failed: ' + r.method() + ' ' + short(r.url()) + ' (' + (r.failure()?.errorText ?? 'no reason') + ')');
  });
  page.on('response', (r) => {
    if (r.status() >= 400) note('response ' + String(r.status()) + ': ' + r.request().method() + ' ' + short(r.url()));
  });
  page.on('framenavigated', (f) => {
    if (f === page.mainFrame()) note('navigated: ' + short(f.url()));
  });
  page.on('pageerror', (e) => note('page error: ' + e.message));
  page.on('console', (m) => {
    if (m.type() === 'error' || m.type() === 'warning') note('console ' + m.type() + ': ' + m.text());
  });
  return record;
}

async function report(page: Page, record: PageRecord): Promise<string> {
  const now = Date.now();
  const pending = [...record.pending].map(
    ([r, at]) => '  ' + r.method() + ' ' + short(r.url()) + ', open ' + elapsed(at, now) + ' (since ' + elapsed(record.started, at) + ')'
  );
  const text = await read(page, (body) => body.innerText({ timeout: READ_MS }));
  // which controls the page holds, their labels and whether each is checked or disabled (ISS-333881)
  const aria = await read(page, (body) => body.ariaSnapshot({ timeout: READ_MS }));
  return [
    'url: ' + (page.isClosed() ? 'closed' : short(page.url())),
    // the clock time lines the page's events up against what changed on the machine that ran it
    'page opened: ' + new Date(record.started).toISOString(),
    'events (seconds since the page opened):',
    ...(record.events.length === 0 ? ['  none'] : record.events.map((e) => '  ' + e)),
    'requests still open:',
    ...(pending.length === 0 ? ['  none'] : pending),
    'page text:',
    clip(text.trim(), TEXT_CHARS),
    'aria snapshot:',
    clip(aria.trimEnd(), ARIA_CHARS)
  ].join('\n');
}

async function read(page: Page, from: (body: Locator) => Promise<string>): Promise<string> {
  if (page.isClosed()) return 'the page is closed';
  return from(page.locator('body')).catch(
    (e: unknown) => 'the page could not be read: ' + (e instanceof Error ? (e.message.split('\n')[0] ?? '') : String(e))
  );
}

function clip(text: string, chars: number): string {
  return text.length <= chars ? text : text.slice(0, chars) + '\n[cut at ' + String(chars) + ' of ' + String(text.length) + ' characters]';
}

function elapsed(from: number, to: number): string {
  return ((to - from) / 1000).toFixed(1) + 's';
}

/** A URL on the suite's own server, without its origin. */
function short(url: string): string {
  try {
    const u = new URL(url);
    return u.hostname === '127.0.0.1' || u.hostname === 'localhost' ? u.pathname + u.search : url;
  } catch {
    return url;
  }
}
