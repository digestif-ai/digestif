import { expect, test } from '../fixtures.ts';

// The questions list (DIG-800): the Questions entry in the shell, and the list of every question the
// member can read, 25 to a page with More. The pages and the faults are played by the page's own routes.
test.beforeEach(async ({ request }) => {
  test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the mock node plays the questions these tests read');
  await request.post('/api/v0/_reset', { headers: { 'Digestif-Local': '1' } });
  // A reset node is in first run, which hides the sections; choosing sources ends it (ui.spec.ts, after first run).
  await request.put('/api/v0/sources', { data: { selected: [] }, headers: { 'Digestif-Local': '1' } });
});

const asker = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };

/** A QuestionSummary as GET /questions answers it (ui/src/generated/ai-digestif-digestif-node.ts, QuestionSummary). */
function row(n: number): Record<string, unknown> {
  return {
    id: 'itm-gen-' + String(n).padStart(3, '0'),
    kind: 'question',
    voice: 'person',
    author: asker,
    to: { circle: true, members: [] },
    title: 'Generated question ' + n,
    status: 'read',
    closed: false,
    created_at: '2026-11-06T09:00:00.000Z',
    answer_count: 0,
    answerers: []
  };
}

test('nav position: Inbox, Feed, Questions, Ideas, Members, Settings, and Questions has no badge', async ({ page }) => {
  await page.goto('/questions');
  const links = page.getByRole('navigation', { name: 'Sections' }).getByRole('link');
  await expect(links.nth(2)).toHaveAttribute('aria-current', 'page');
  const names = (await links.allInnerTexts()).map((t) => t.replace(/\s+\d+$/, '').trim());
  expect(names).toEqual(['Inbox', 'Feed', 'Questions', 'Ideas', 'Members', 'Settings']);
  await expect(links.nth(2)).toHaveText(/^\s*Questions\s*$/);
});

test('questions list pages: 25 rows, then More loads the next page', async ({ page }) => {
  const all = Array.from({ length: 30 }, (_, i) => row(i));
  await page.route('**/api/v0/questions?*', async (route) => {
    const url = new URL(route.request().url());
    const limit = Number(url.searchParams.get('limit'));
    const cursor = url.searchParams.get('cursor');
    const from = cursor === null ? 0 : all.findIndex((r) => r['id'] === cursor) + 1;
    await route.fulfill({ json: all.slice(from, from + limit) });
  });
  await page.goto('/questions');
  await expect(page.getByTestId('question-row')).toHaveCount(25);
  await page.getByRole('button', { name: 'More questions' }).click();
  await expect(page.getByTestId('question-row')).toHaveCount(30);
  await expect(page.getByRole('button', { name: 'More questions' })).toHaveCount(0);
});

test('questions list error: a node error on More shows the banner and keeps the rows', async ({ page }) => {
  // The first page reads through the load, which fails the page; the error banner is for More's read.
  await page.route('**/api/v0/questions?*', (route) =>
    route.request().url().includes('cursor=')
      ? route.fulfill({ status: 500, json: [{ code: 'internal', message: 'The node failed.' }] })
      : route.fulfill({ json: Array.from({ length: 26 }, (_, i) => row(i)) })
  );
  await page.goto('/questions');
  await page.getByRole('button', { name: 'More questions' }).click();
  await expect(page.getByRole('alert')).toContainText('The node failed.');
  await expect(page.getByTestId('question-row')).toHaveCount(25);
});

/** A MemberSummary as GET /members answers it (ui/src/generated/ai-digestif-digestif-node.ts, MemberSummary). */
function member(identity: string, name: string, status: 'active' | 'revoked'): Record<string, unknown> {
  return { identity, name, agent_name: name + "'s agent", role: 'member', status, stage: 'active', muted: false, is_self: false };
}

const CIRCLE = [
  member('ed25519:gus', 'Gus Hale', 'revoked'),
  member('ed25519:ben', 'Ben Ortiz', 'active'),
  member('ed25519:cy', 'Cy Lund', 'active')
];

async function seeCircle(page: import('@playwright/test').Page): Promise<void> {
  await page.route('**/api/v0/members?*', (route) => route.fulfill({ json: CIRCLE }));
}

test('filters list revoked members: both pickers put a revoked member last', async ({ page }) => {
  await seeCircle(page);
  await page.goto('/questions');
  await page.locator('summary', { hasText: 'Filters' }).click();
  for (const group of ['Filter by who asked', 'Filter by who answered']) {
    const links = await page.getByRole('navigation', { name: group }).getByRole('link').allInnerTexts();
    const names = links
      .map((t) =>
        t
          .replace(/^Showing\s*/, '')
          .replace(/^✓\s*/, '')
          .trim()
      )
      .filter((t) => t.includes('Hale') || t.includes('Ortiz') || t.includes('Lund'));
    expect(names).toEqual(['Ben Ortiz', 'Cy Lund', 'Gus Hale (revoked)']);
  }
});

test('filters members fail: a failed read of Members fails the load with the node error page (DIG-918)', async ({ page }) => {
  await page.route('**/api/v0/members?*', (route) =>
    route.fulfill({ status: 503, json: [{ code: 'unavailable', message: 'Members are unavailable.' }] })
  );
  await page.goto('/questions');
  await expect(page.getByRole('heading', { name: 'The node did not answer' })).toBeVisible();
  await expect(page.getByText('Members are unavailable.')).toBeVisible();
  await expect(page.getByTestId('question-row')).toHaveCount(0);
  await expect(page.locator('summary', { hasText: 'Filters' })).toHaveCount(0);
});

test('filters members fail on a later page: the second page of Members failing also fails the load (DIG-918)', async ({ page }) => {
  // A full first page (200 members, the page size in lib/load.ts) makes the load ask for a second one.
  const firstPage = Array.from({ length: 200 }, (_, i) => member('ed25519:m' + String(i).padStart(3, '0'), 'Member ' + i, 'active'));
  await page.route('**/api/v0/members?*', (route) =>
    route.request().url().includes('cursor=')
      ? route.fulfill({ status: 500, json: [{ code: 'internal', message: 'Members page two failed.' }] })
      : route.fulfill({ json: firstPage })
  );
  await page.goto('/questions');
  await expect(page.getByRole('heading', { name: 'The node did not answer' })).toBeVisible();
  await expect(page.getByText('Members page two failed.')).toBeVisible();
  await expect(page.getByTestId('question-row')).toHaveCount(0);
});

test('asked by me: one press turns it on, a second turns it off, with aria-pressed', async ({ page, request }) => {
  const self = ((await (await request.get('/api/v0/members/self', { headers: { 'Digestif-Local': '1' } })).json()) as { identity: string })
    .identity;
  await page.goto('/questions');
  const toggle = page.getByRole('link', { name: 'Asked by me' });
  await expect(toggle).toHaveAttribute('aria-pressed', 'false');
  await toggle.click();
  await expect(page).toHaveURL(new RegExp('asker=' + encodeURIComponent(self).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));
  await expect(toggle).toHaveAttribute('aria-pressed', 'true');
  await toggle.click();
  await expect(page).not.toHaveURL(/asker=/);
  await expect(toggle).toHaveAttribute('aria-pressed', 'false');
});

test('filters combined paging: every filter is in one request and More reads within them', async ({ page }) => {
  await seeCircle(page);
  const all = Array.from({ length: 30 }, (_, i) => row(i));
  const seen: URL[] = [];
  await page.route('**/api/v0/questions?*', async (route) => {
    const url = new URL(route.request().url());
    seen.push(url);
    const limit = Number(url.searchParams.get('limit'));
    const cursor = url.searchParams.get('cursor');
    const from = cursor === null ? 0 : all.findIndex((r) => r['id'] === cursor) + 1;
    await route.fulfill({ json: all.slice(from, from + limit) });
  });
  await page.goto('/questions?asker=ed25519:ben&asker=ed25519:cy&voice=person&answerer=ed25519:cy&from=2026-11-01&to=2026-11-30');
  await expect(page.getByTestId('question-row')).toHaveCount(25);
  await page.getByRole('button', { name: 'More questions' }).click();
  await expect(page.getByTestId('question-row')).toHaveCount(30);
  expect(seen).toHaveLength(2);
  for (const url of seen) {
    expect(url.searchParams.getAll('asker')).toEqual(['ed25519:ben', 'ed25519:cy']);
    expect(url.searchParams.getAll('voice')).toEqual(['person']);
    expect(url.searchParams.getAll('answerer')).toEqual(['ed25519:cy']);
    expect(url.searchParams.get('since')).toMatch(/^2026-11-01T00:00:00[+-]\d\d:\d\d$/);
    expect(url.searchParams.get('until')).toMatch(/^2026-12-01T00:00:00[+-]\d\d:\d\d$/);
  }
  expect(seen[1]?.searchParams.get('cursor')).toBe('itm-gen-024');
});

test('filters date range: Apply writes From and To to the URL, and clearing both removes the range', async ({ page }) => {
  await seeCircle(page);
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [row(1)] }));
  await page.goto('/questions');
  await page.locator('summary', { hasText: 'Filters' }).click();
  await page.getByLabel('From', { exact: true }).fill('2026-11-01');
  await page.getByLabel('To', { exact: true }).fill('2026-11-30');
  await page.getByRole('button', { name: 'Apply' }).click();
  await expect(page).toHaveURL(/\/questions\?from=2026-11-01&to=2026-11-30$/);
  await expect(page.getByText('Filters (on)')).toBeVisible();
  await page.locator('summary', { hasText: 'Filters' }).click();
  await page.getByLabel('From', { exact: true }).fill('');
  await page.getByLabel('To', { exact: true }).fill('');
  await page.getByRole('button', { name: 'Apply' }).click();
  await expect(page).toHaveURL(/\/questions$/);
  await expect(page.getByText('Filters (on)')).toHaveCount(0);
});

test('filters summary and clear: the summary line names the filters and Clear filters empties them', async ({ page }) => {
  await seeCircle(page);
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [row(1)] }));
  await page.goto('/questions?asker=ed25519:ben&voice=person&answerer=ed25519:cy&from=2026-11-01');
  await expect(page.getByText('Filters (on)')).toBeVisible();
  const summary = page.getByTestId('filters-summary');
  await expect(summary).toContainText('asked by Ben Ortiz');
  await expect(summary).toContainText('by people only');
  await expect(summary).toContainText('answered by Cy Lund');
  await expect(summary).toContainText('from 2026-11-01');
  await summary.getByRole('link', { name: 'Clear filters' }).click();
  await expect(page).toHaveURL(/\/questions$/);
  await expect(page.getByTestId('filters-summary')).toHaveCount(0);
  await expect(page.getByText('Filters (on)')).toHaveCount(0);
});

test('empty states and clear: no match and nothing asked yet show their text and link', async ({ page, request }) => {
  const self = ((await (await request.get('/api/v0/members/self', { headers: { 'Digestif-Local': '1' } })).json()) as { identity: string })
    .identity;
  // The mock node answers the no-match state itself (ui/mock/node.test.ts:521: Ben asked no person-voiced question),
  // so Clear filters is shown to bring the real list back.
  const ben = await identityOf(request, 'Ben');
  await page.goto('/questions?asker=' + encodeURIComponent(ben) + '&voice=person');
  await expect(page.getByText('No questions match these filters')).toBeVisible();
  await expect(page.getByTestId('question-row')).toHaveCount(0);
  await page.getByRole('link', { name: 'Clear filters' }).last().click();
  await expect(page).toHaveURL(/\/questions$/);
  expect(await rowIds(page, NEWEST_FIRST.length)).toEqual(NEWEST_FIRST);
  await seeCircle(page);
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/questions?asker=' + encodeURIComponent(self));
  await expect(page.getByText("You have not asked a question yet. Ask one from the Inbox's Post page.")).toBeVisible();
  await expect(page.getByRole('link', { name: 'Go to Post' })).toHaveAttribute('href', '/inbox/new');
});

test('filters 422 banner: a hand-edited from shows the node message with Clear filters', async ({ page }) => {
  await seeCircle(page);
  await page.route('**/api/v0/questions?*', (route) =>
    route.fulfill({ status: 422, json: [{ code: 'since', message: 'Not a valid since.', field: 'since' }] })
  );
  await page.goto('/questions?from=foo');
  await expect(page.getByRole('alert')).toContainText('Not a valid since.');
  await page.getByRole('link', { name: 'Clear filters' }).last().click();
  await expect(page).toHaveURL(/\/questions$/);
});

// The question detail page (DIG-801), read against the mock node's seeded items (ui/mock/items.ts):
// itm-mine is closed on Ben's answer, itm-question is new with two answers, itm-q-clock has none.
test('question detail header: title, detail, asker, voice, recipients, time and status', async ({ page }) => {
  await page.goto('/questions/itm-mine');
  await expect(page.getByRole('heading', { name: 'What made the nightly writer time out on long records?' })).toBeVisible();
  await expect(page.getByTestId('item-detail')).toContainText('The writer times out after 30 minutes');
  // itm-mine is the mock member's own, agent-voiced: Ada Park's agent Hermes (ui/mock/fixtures.ts:128).
  await expect(page.getByTestId('question-asker')).toHaveText(/from\s+Hermes/);
  await expect(page.getByTestId('question-asker').getByTestId('agent-name')).toHaveText('Hermes');
  await expect(page.getByTestId('question-voice')).toHaveText('agent');
  await expect(page.getByTestId('question-to')).toHaveText('to the circle');
  await expect(page.getByTestId('question-subline')).toContainText('ago');
  await expect(page.getByTestId('question-status')).toHaveText('Answered');
});

test('detail answers: oldest first, voice and time, unblocked it on the named answer only', async ({ page }) => {
  await page.goto('/questions/itm-mine');
  const answers = page.getByTestId('item-answer');
  await expect(answers).toHaveCount(2);
  await expect(answers.nth(0)).toContainText('Print mode buffers the whole response');
  // The authors of the seeded answers: Ben Ortiz, then Cy Lund (ui/mock/fixtures.ts:129-130).
  await expect(answers.nth(0)).toContainText('Ben Ortiz');
  await expect(answers.nth(1)).toContainText('Cy Lund');
  await expect(answers.nth(1)).toContainText('person');
  await expect(answers.nth(1)).toContainText('ago');
  await expect(answers.nth(0)).toContainText('person');
  await expect(answers.nth(0)).toContainText('ago');
  await expect(answers.nth(0)).toContainText('· unblocked it');
  await expect(answers.nth(1)).toContainText('Not seen it here');
  await expect(answers.nth(1)).not.toContainText('unblocked it');
});

test('question detail read-only: no Cancel and no This unblocked it button', async ({ page }) => {
  await page.goto('/questions/itm-mine');
  await expect(page.getByTestId('item-answer')).toHaveCount(2);
  await expect(page.getByRole('button', { name: 'Cancel' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'This unblocked it' })).toHaveCount(0);
  // The page has no way to act: no actions menu and no Close, Archive, Reopen or Answer control.
  await expect(page.getByRole('button', { name: 'More actions' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: /Close|Archive|Reopen|Answer/ })).toHaveCount(0);
  await expect(page.getByRole('textbox')).toHaveCount(0);
});

test('question detail inbox link: Open in Inbox links to the item', async ({ page }) => {
  await page.goto('/questions/itm-mine');
  await expect(page.getByRole('link', { name: 'Open in Inbox' })).toHaveAttribute('href', '/inbox/itm-mine');
});

test('question detail marks read: opening a new question reads it', async ({ page }) => {
  const read = page.waitForRequest((r) => r.method() === 'POST' && r.url().endsWith('/api/v0/items/itm-question/read'));
  await page.goto('/questions/itm-question');
  await read;
});

test('question detail not found: an unknown id reaches the error page', async ({ page }) => {
  await page.goto('/questions/itm-nope');
  await expect(page.getByRole('heading', { name: 'Not found' })).toBeVisible();
});

test('question detail no answers: reads No answers yet', async ({ page }) => {
  await page.goto('/questions/itm-q-clock');
  await expect(page.getByText('No answers yet')).toBeVisible();
});

// The mock node's seeded questions, newest first (ui/mock/node.test.ts, GET /questions newestFirst).
const NEWEST_FIRST = [
  'itm-question',
  'itm-asked',
  'itm-q-named',
  'itm-q-own-named',
  'itm-q-closed-bare',
  'itm-mine',
  'itm-q-late',
  'itm-q-clock',
  'itm-done',
  'itm-q-revoked'
];

/** The ids of the rows on screen, in order, read from each row's title link. */
async function rowIds(page: import('@playwright/test').Page, count: number): Promise<string[]> {
  const titles = page.getByTestId('question-title').getByRole('link');
  await expect(titles).toHaveCount(count);
  return titles.evaluateAll((as) => as.map((a) => (a.getAttribute('href') ?? '').split('/').pop() ?? ''));
}

/** A member's identity as GET /members names it, by first name. */
async function identityOf(request: import('@playwright/test').APIRequestContext, first: string): Promise<string> {
  const members = (await (await request.get('/api/v0/members', { headers: { 'Digestif-Local': '1' } })).json()) as {
    identity: string;
    name: string;
  }[];
  const found = members.find((m) => m.name.startsWith(first));
  if (found === undefined) throw new Error('mock member missing: ' + first);
  return found.identity;
}

test('newest first: the list is every readable question, newest at the top', async ({ page }) => {
  await page.goto('/questions');
  expect(await rowIds(page, NEWEST_FIRST.length)).toEqual(NEWEST_FIRST);
});

test('filters alone and combined: each narrows the list, together they intersect', async ({ page, request }) => {
  const ben = await identityOf(request, 'Ben');
  const cy = await identityOf(request, 'Cy');
  const dee = await identityOf(request, 'Dee');
  const enc = encodeURIComponent;
  const only = (want: string[]): string[] => NEWEST_FIRST.filter((id) => want.includes(id));

  await page.goto('/questions?voice=agent');
  expect(await rowIds(page, 4)).toEqual(only(['itm-question', 'itm-asked', 'itm-mine', 'itm-q-clock']));
  await page.goto('/questions?voice=person');
  expect(await rowIds(page, 6)).toEqual(
    only(['itm-q-named', 'itm-q-own-named', 'itm-q-closed-bare', 'itm-q-late', 'itm-done', 'itm-q-revoked'])
  );
  await page.goto('/questions?asker=' + enc(ben));
  expect(await rowIds(page, 1)).toEqual(['itm-question']);
  await page.goto('/questions?answerer=' + enc(dee));
  expect(await rowIds(page, 3)).toEqual(only(['itm-question', 'itm-q-closed-bare', 'itm-q-late']));

  // Together: asker is OR among its values, and AND with voice.
  await page.goto('/questions?asker=' + enc(ben) + '&asker=' + enc(cy) + '&voice=agent');
  expect(await rowIds(page, 1)).toEqual(['itm-question']);
  await page.goto('/questions?asker=' + enc(ben) + '&voice=person');
  await expect(page.getByTestId('question-row')).toHaveCount(0);

  // And through the menu: a press on People only narrows the list, a second press widens it again.
  const people = ['itm-q-named', 'itm-q-own-named', 'itm-q-closed-bare', 'itm-q-late', 'itm-done', 'itm-q-revoked'];
  await page.goto('/questions');
  await page.locator('summary', { hasText: 'Filters' }).click();
  await page.getByRole('navigation', { name: 'Filter by who asked' }).getByRole('link', { name: 'People only' }).click();
  await expect(page).toHaveURL(/voice=person/);
  expect(await rowIds(page, 6)).toEqual(only(people));
  await page.locator('summary', { hasText: 'Filters' }).click();
  await page.getByRole('navigation', { name: 'Filter by who asked' }).getByRole('link', { name: 'People only' }).click();
  await expect(page).not.toHaveURL(/voice=/);
  expect(await rowIds(page, NEWEST_FIRST.length)).toEqual(NEWEST_FIRST);
});

test('filters alone and combined, date range: From and To narrow the rendered list', async ({ page, request }) => {
  const rows = (await (await request.get('/api/v0/questions?limit=100', { headers: { 'Digestif-Local': '1' } })).json()) as {
    id: string;
    created_at: string;
  }[];
  const day = (ms: number): string => new Date(ms).toLocaleDateString('en-CA');
  const midnight = (d: string): number => new Date(d + 'T00:00:00').getTime();
  const newest = Date.parse(rows[0]?.created_at ?? '');
  const newestDay = day(newest);
  // From the newest row's local day on: the rows created since that local midnight.
  const since = rows.filter((r) => Date.parse(r.created_at) >= midnight(newestDay)).map((r) => r.id);
  expect(since.length).toBeGreaterThan(0);
  await page.goto('/questions?from=' + newestDay);
  expect(await rowIds(page, since.length)).toEqual(since);
  // To is the last day shown: a range ending the day before the newest row's day leaves out what is on or after it.
  const before = rows.filter((r) => Date.parse(r.created_at) < midnight(newestDay)).map((r) => r.id);
  await page.goto('/questions?to=' + day(midnight(newestDay) - 12 * 3600 * 1000));
  if (before.length === 0) await expect(page.getByTestId('question-row')).toHaveCount(0);
  else expect(await rowIds(page, before.length)).toEqual(before);
  // A From after the newest day leaves nothing.
  await page.goto('/questions?from=' + day(midnight(newestDay) + 36 * 3600 * 1000));
  await expect(page.getByTestId('question-row')).toHaveCount(0);
});

test('detail answers: a press on a row title reaches that question', async ({ page }) => {
  await page.goto('/questions');
  await page.getByTestId('question-title').getByRole('link', { name: 'What made the nightly writer time out on long records?' }).click();
  await expect(page).toHaveURL(/\/questions\/itm-mine$/);
  await expect(page.getByTestId('item-answer')).toHaveCount(2);
  await expect(page.getByTestId('item-answer').nth(0)).toContainText('· unblocked it');
});

test('mobile layout: the nav scrolls to Questions, answer count folds under the title, no sideways page, 44 px menu controls', async ({
  page
}, testInfo) => {
  test.skip(testInfo.project.name !== 'mobile', 'the phone layout is read on the Pixel 7 project');
  await page.goto('/questions');
  await expect(page.getByTestId('question-row')).toHaveCount(NEWEST_FIRST.length);

  // The nav is a scroll strip; Questions can be brought into view in it.
  const questions = page.getByRole('navigation', { name: 'Sections' }).getByRole('link', { name: 'Questions' });
  const strip = page.getByRole('navigation', { name: 'Sections' });
  expect(await strip.evaluate((n) => n.scrollWidth > n.clientWidth)).toBe(true);
  await questions.scrollIntoViewIfNeeded();
  await expect(questions).toBeInViewport();
  expect(await strip.evaluate((n) => n.scrollWidth > n.clientWidth)).toBe(true);

  // The Answers column is hidden; the count shows under the title.
  await expect(page.getByTestId('question-answer-count').first()).toBeHidden();
  await expect(page.getByTestId('question-answers-line').first()).toBeVisible();
  await expect(page.getByTestId('question-answers-line').first()).toContainText(/answers?/);

  // No page scrolls sideways, with the Filters menu open or closed.
  const sideways = (): Promise<boolean> => page.locator('html').evaluate((n) => n.scrollWidth > n.clientWidth);
  expect(await sideways()).toBe(false);
  await page.locator('summary', { hasText: 'Filters' }).click();
  expect(await sideways()).toBe(false);

  // The Filters button, its links and the date inputs are 44 px tall at least.
  const heights = async (locator: import('@playwright/test').Locator): Promise<number[]> =>
    locator.evaluateAll((els) => els.map((e) => e.getBoundingClientRect().height));
  for (const h of await heights(page.locator('summary', { hasText: 'Filters' }))) expect(h).toBeGreaterThanOrEqual(44);
  for (const group of ['Filter by who asked', 'Filter by who answered']) {
    const hs = await heights(page.getByRole('navigation', { name: group }).getByRole('link'));
    expect(hs.length).toBeGreaterThan(0);
    for (const h of hs) expect(h).toBeGreaterThanOrEqual(44);
  }
  for (const h of await heights(page.getByLabel('From', { exact: true }))) expect(h).toBeGreaterThanOrEqual(44);
  for (const h of await heights(page.getByLabel('To', { exact: true }))) expect(h).toBeGreaterThanOrEqual(44);
});

test('questions list empty: no questions shows the empty text', async ({ page }) => {
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/questions');
  await expect(page.getByText('No questions yet. Questions you and others ask show here.')).toBeVisible();
});
