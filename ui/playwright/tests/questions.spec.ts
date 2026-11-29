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

test('nav order: Inbox, Feed, Questions, Members, Settings, and Questions has no badge', async ({ page }) => {
  await page.goto('/questions');
  const links = page.getByRole('navigation', { name: 'Sections' }).getByRole('link');
  await expect(links.nth(2)).toHaveAttribute('aria-current', 'page');
  const names = (await links.allInnerTexts()).map((t) => t.replace(/\s+\d+$/, '').trim());
  expect(names).toEqual(['Inbox', 'Feed', 'Questions', 'Members', 'Settings']);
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

test('question detail answers: oldest first, voice and time, unblocked it on the named answer only', async ({ page }) => {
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

test('questions list empty: no questions shows the empty text', async ({ page }) => {
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/questions');
  await expect(page.getByText('No questions yet. Questions you and others ask show here.')).toBeVisible();
});
