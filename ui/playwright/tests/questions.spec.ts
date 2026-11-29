import { expect, test } from '../fixtures.ts';

// The questions list (DIG-800): the Questions entry in the shell, and the list of every question the
// member can read, 25 to a page with More. The pages and the faults are played by the page's own routes.
test.beforeEach(async ({ request }) => {
  test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the mock node plays the questions these tests read');
  await request.post('/api/v0/_reset', { headers: { 'Digestif-Local': '1' } });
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
      ? route.fulfill({ status: 500, json: { errors: [{ code: 'internal', message: 'The node failed.' }] } })
      : route.fulfill({ json: Array.from({ length: 26 }, (_, i) => row(i)) })
  );
  await page.goto('/questions');
  await page.getByRole('button', { name: 'More questions' }).click();
  await expect(page.getByRole('alert')).toContainText('The node failed.');
  await expect(page.getByTestId('question-row')).toHaveCount(25);
});

test('questions list empty: no questions shows the empty text', async ({ page }) => {
  await page.route('**/api/v0/questions?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/questions');
  await expect(page.getByText('No questions yet. Questions you and others ask show here.')).toBeVisible();
});
