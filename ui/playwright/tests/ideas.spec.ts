import { expect, test } from '../fixtures.ts';

// The Ideas entry and the idea list (DIG-815): the entry in the shell, and every idea members have adopted,
// 25 to a page with More. The pages are played by the page's own routes, against the mock node's seeded ideas.
test.beforeEach(async ({ request }) => {
  test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the mock node plays the ideas these tests read');
  await request.post('/api/v0/_reset', { headers: { 'Digestif-Local': '1' } });
  // A reset node is in first run, which hides the sections; choosing sources ends it (ui.spec.ts, after first run).
  await request.put('/api/v0/sources', { data: { selected: [] }, headers: { 'Digestif-Local': '1' } });
});

const author = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };

/** An IdeaRow as GET /ideas answers it (ui/src/generated/ai-digestif-digestif-node.ts, IdeaRow). */
function row(n: number, over: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: 'IDEAGEN' + String(n).padStart(3, '0'),
    title: 'Generated idea ' + n,
    author,
    about: 'sha256:' + n.toString(16).padStart(64, '0'),
    appeared_at: '2026-11-06T09:00:00.000Z',
    adoptions: 1,
    you_adopted: false,
    source_retracted: false,
    cursor: 'cur-' + String(n).padStart(3, '0'),
    ...over
  };
}

test('nav order with ideas: Inbox, Feed, Questions, Ideas, Members, Settings, and Ideas has no badge', async ({ page }) => {
  await page.goto('/ideas');
  const links = page.getByRole('navigation', { name: 'Sections' }).getByRole('link');
  await expect(links.nth(3)).toHaveAttribute('aria-current', 'page');
  const names = (await links.allInnerTexts()).map((t) => t.replace(/\s+\d+$/, '').trim());
  expect(names).toEqual(['Inbox', 'Feed', 'Questions', 'Ideas', 'Members', 'Settings']);
  await expect(links.nth(3)).toHaveText(/^\s*Ideas\s*$/);
});

test('ideas row is one link: the whole row opens the idea', async ({ page }) => {
  await page.route('**/api/v0/ideas?*', (route) => route.fulfill({ json: [row(1, { you_adopted: true })] }));
  await page.goto('/ideas');
  const item = page.getByTestId('idea-row');
  await expect(item).toHaveCount(1);
  await expect(item.getByRole('link')).toHaveCount(1);
  await expect(item.getByRole('link')).toHaveAttribute('href', '/ideas/IDEAGEN001');
  await expect(item.getByRole('link')).toContainText('Generated idea 1');
  await expect(item.getByRole('link')).toContainText('Ben Ortiz');
  await expect(item.getByRole('link')).toContainText('1 adopted');
  await expect(item.getByRole('link')).toContainText('You adopted');
});

test('ideas color only for retracted: the pill is neutral and only the retracted badge is a status', async ({ page }) => {
  await page.route('**/api/v0/ideas?*', (route) =>
    route.fulfill({ json: [row(1, { you_adopted: true }), row(2, { source_retracted: true })] })
  );
  await page.goto('/ideas');
  const rows = page.getByTestId('idea-row');
  await expect(rows).toHaveCount(2);
  // Only the retracted row carries a StatusBadge, and it is the neutral one a retracted message has.
  await expect(page.locator('[data-tone]')).toHaveCount(1);
  await expect(rows.nth(1).locator('[data-tone="neutral"]')).toHaveText('Retracted');
  await expect(rows.nth(0).locator('[data-tone]')).toHaveCount(0);
  // The count pill and You adopted use the stone palette, never an accent or a status color.
  await expect(page.getByTestId('idea-count').first()).toHaveClass(/bg-stone-100/);
  await expect(page.getByTestId('idea-you-adopted')).toHaveClass(/dg-muted/);
});

test('ideas list pages: 25 rows, then More loads the next page', async ({ page }) => {
  const all = Array.from({ length: 30 }, (_, i) => row(i));
  await page.route('**/api/v0/ideas?*', async (route) => {
    const url = new URL(route.request().url());
    const limit = Number(url.searchParams.get('limit'));
    const cursor = url.searchParams.get('cursor');
    const from = cursor === null ? 0 : all.findIndex((r) => r['cursor'] === cursor) + 1;
    await route.fulfill({ json: all.slice(from, from + limit) });
  });
  await page.goto('/ideas');
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
  await page.getByRole('button', { name: 'More ideas' }).click();
  await expect(page.getByTestId('idea-row')).toHaveCount(30);
  await expect(page.getByRole('button', { name: 'More ideas' })).toHaveCount(0);
});

// The sort and filters of the idea list (DIG-816), against the mock node's seeded ideas (ui/mock/ideas.ts, seedIdeas): 30 ideas,
// the viewer Ada Park, and one idea by Gus Vane, who is no member.
type Page = import('@playwright/test').Page;

/**
 * Opens the Filters menu, presses [name] in the group [group] ("Sort ideas", "Filter by author", "Filter by adopter"), and
 * returns once the navigation it started has finished: the address is the link's and the menu has closed. The address
 * changes only after the next page's load answers, so a reload, a back or a second pick made before then acts on the
 * page the press left.
 */
async function pick(page: Page, group: string, name: string): Promise<void> {
  const menu = page.locator('details', { has: page.locator('summary', { hasText: 'Filters' }) });
  await menu.locator('summary').click();
  const link = page.getByRole('navigation', { name: group }).getByRole('link', { name: new RegExp('^(Showing )?' + name + '$') });
  const target = new URL((await link.getAttribute('href')) ?? '', page.url()).href;
  await link.click();
  await expect(page).toHaveURL(target);
  await expect(menu).not.toHaveAttribute('open');
}

test('ideas filters change list and address', async ({ page }) => {
  await page.goto('/ideas');
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
  await pick(page, 'Sort ideas', 'Most adopted');
  await expect(page).toHaveURL(/\/ideas\?sort=most_adopted$/);
  await expect(page.getByTestId('idea-count').first()).toHaveText(/^[4-9] adopted$/);
  await pick(page, 'Filter by author', 'Gus Vane');
  await expect(page).toHaveURL(/sort=most_adopted&author=/);
  await expect(page.getByTestId('idea-row')).toHaveCount(1);
  await expect(page.getByTestId('idea-meta')).toContainText('Gus Vane');
  await pick(page, 'Filter by author', 'Anyone');
  await pick(page, 'Filter by adopter', 'Me');
  await expect(page).toHaveURL(/sort=most_adopted&adopter=/);
  const adopted = page.getByTestId('idea-you-adopted');
  await expect(adopted).not.toHaveCount(0);
  await expect(adopted).toHaveCount(await page.getByTestId('idea-row').count());
});

test('ideas filters survive reload', async ({ page }) => {
  await page.goto('/ideas');
  await pick(page, 'Sort ideas', 'Most adopted');
  await pick(page, 'Filter by author', 'Gus Vane');
  const address = page.url();
  await page.reload();
  expect(page.url()).toBe(address);
  await expect(page.getByTestId('idea-row')).toHaveCount(1);
  await expect(page.getByText('Filters (on)')).toBeVisible();
});

test('ideas filters back and forward', async ({ page }) => {
  await page.goto('/ideas');
  await pick(page, 'Sort ideas', 'Most adopted');
  await pick(page, 'Filter by author', 'Gus Vane');
  await page.goBack();
  await expect(page).toHaveURL(/\/ideas\?sort=most_adopted$/);
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
  await page.goBack();
  await expect(page).toHaveURL(/\/ideas$/);
  await expect(page.getByText('Filters (on)')).toHaveCount(0);
  await page.goForward();
  await page.goForward();
  await expect(page).toHaveURL(/sort=most_adopted&author=/);
  await expect(page.getByTestId('idea-row')).toHaveCount(1);
});

test('ideas filters on label: Filters reads (on) only while something is set', async ({ page }) => {
  await page.goto('/ideas');
  await expect(page.locator('summary', { hasText: 'Filters' })).toHaveText('Filters');
  await pick(page, 'Filter by adopter', 'Me');
  await expect(page.locator('summary', { hasText: 'Filters' })).toHaveText('Filters (on)');
});

test('ideas filter choices: Anyone, Me, every member, then an author who is no member', async ({ page }) => {
  await page.goto('/ideas');
  // Gus Vane's idea is the 29th newest, past the first page; by most adopted it is on the first page, so he is a loaded author.
  await pick(page, 'Sort ideas', 'Most adopted');
  await page.locator('summary', { hasText: 'Filters' }).click();
  for (const group of ['Filter by author', 'Filter by adopter']) {
    const names = (await page.getByRole('navigation', { name: group }).getByRole('link').allInnerTexts()).map((t) =>
      t.replace(/^✓?\s*(Showing\s+)?/, '').trim()
    );
    // Me is not repeated by the viewer's own member row, and the departed author comes after every member.
    expect(names).toEqual(['Anyone', 'Me', 'Ben Ortiz', 'Cy Lund', 'Dee Rao', 'Fay Kim', 'Gus Vane']);
  }
});

test('ideas filters empty and clear: no match shows the text and Clear filters returns to the default list', async ({ page }) => {
  await page.goto('/ideas');
  // Gus's only adopter is Ben, so Gus's ideas adopted by Me match nothing. By most adopted his row is loaded, so he is a choice.
  await pick(page, 'Sort ideas', 'Most adopted');
  await pick(page, 'Filter by author', 'Gus Vane');
  await pick(page, 'Filter by adopter', 'Me');
  await expect(page.getByText('No ideas match these filters')).toBeVisible();
  await page.getByRole('link', { name: 'Clear filters' }).click();
  await expect(page).toHaveURL(/\/ideas$/);
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
});

// The idea page (DIG-817), one column. The node's answer is played by GET /ideas/:key as the mock node's ideaDetail builds it
// (ui/mock/ideas.ts) and as the node's Idea_list.get writes it (node/web/api.ml): the generated client does not carry the shape yet.
const IDEA_KEY = 'IDEADETAIL0000001';

/** An idea as GET /ideas/:key answers it for a third reader: one adopter who filed it on their tracker, a related idea. */
function detail(over: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: IDEA_KEY,
    title: 'Pin the toolchain in CI',
    author,
    about: 'sha256:' + 'a'.repeat(64),
    appeared_at: '2026-11-06T09:00:00.000Z',
    you_adopted: false,
    source_retracted: false,
    quote: 'Pin the toolchain in CI',
    source: { before: 'We agreed on it: ', quote: 'Pin the toolchain in CI', after: '. Nobody objected.' },
    adoptions: [
      {
        member: { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Rex' },
        how: 'as_work',
        at: '2026-11-06T10:00:00.000Z',
        credit_item_id: 'itm-credit-1'
      }
    ],
    related: ['IDEARELATED00000001'],
    ...over
  };
}

/** Answers the idea [body] under its key, and the related idea's title for the page's second read. */
async function playIdea(page: Page, body: Record<string, unknown>): Promise<void> {
  await page.route('**/api/v0/ideas/*', (route) => {
    const key = decodeURIComponent(new URL(route.request().url()).pathname.split('/').pop() ?? '');
    return key === body['key']
      ? route.fulfill({ json: body })
      : route.fulfill({ json: detail({ key, title: 'A related idea', related: [] }) });
  });
}

test('idea page as author', async ({ page }) => {
  await playIdea(
    page,
    detail({
      adoptions: [
        {
          member: { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Rex' },
          how: 'as_work',
          link: 'https://tracker.example.test/issues/7',
          at: '2026-11-06T10:00:00.000Z',
          credit_item_id: 'itm-credit-1'
        }
      ]
    })
  );
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByRole('heading', { name: 'Pin the toolchain in CI' })).toBeVisible();
  await expect(page.getByRole('link', { name: 'Open the note' })).toBeVisible();
  await expect(page.getByTestId('idea-quote')).toHaveText('Pin the toolchain in CI');
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (1)');
  await expect(page.getByTestId('idea-how')).toHaveText('Filed on their tracker');
  await expect(page.getByTestId('idea-link')).toHaveAttribute('href', 'https://tracker.example.test/issues/7');
  await expect(page.getByRole('heading', { name: 'Your agent' })).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'A related idea' })).toHaveAttribute('href', '/ideas/IDEARELATED00000001');
});

test('idea page as adopter', async ({ page }) => {
  const mine = { how: 'as_how_agent_works', at: '2026-11-06T10:30:00.000Z', credit_item_id: 'itm-credit-2' };
  await playIdea(page, detail({ you_adopted: true, your_agent: mine }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (1)');
  await expect(page.getByTestId('idea-quote')).toBeVisible();
  await expect(page.getByTestId('idea-link')).toHaveCount(0);
  await expect(page.getByRole('heading', { name: 'Your agent' })).toBeVisible();
  await expect(page.getByTestId('idea-your-how')).toHaveText('Took it into how their agent works');
  await expect(page.getByRole('link', { name: 'A related idea' })).toBeVisible();
});

test('idea page as third reader', async ({ page }) => {
  await playIdea(page, detail());
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByRole('heading', { name: 'Pin the toolchain in CI' })).toBeVisible();
  await expect(page.getByTestId('idea-quote')).toBeVisible();
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (1)');
  await expect(page.getByTestId('idea-link')).toHaveCount(0);
  await expect(page.getByRole('heading', { name: 'Your agent' })).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'A related idea' })).toBeVisible();
});

test('idea page quote not found', async ({ page }) => {
  await playIdea(page, detail({ quote: undefined, source: undefined }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByRole('heading', { name: 'Pin the toolchain in CI' })).toBeVisible();
  await expect(page.getByTestId('idea-quote')).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'Open the note' })).toBeVisible();
});

test('idea page unsafe tracker link', async ({ page }) => {
  await playIdea(
    page,
    detail({
      adoptions: [
        {
          member: { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Rex' },
          how: 'as_work',
          link: 'javascript:alert(document.domain)',
          at: '2026-11-06T10:00:00.000Z',
          credit_item_id: 'itm-credit-1'
        }
      ]
    })
  );
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByTestId('idea-adoption')).toBeVisible();
  await expect(page.getByTestId('idea-link')).toHaveCount(0);
});

test('idea page open credit', async ({ page }) => {
  await playIdea(page, detail());
  await page.goto('/ideas/' + IDEA_KEY);
  const credit = page.getByRole('link', { name: 'Open the credit' });
  await expect(credit).toHaveAttribute('href', '/inbox/itm-credit-1');
  await credit.click();
  await expect(page).toHaveURL(/\/inbox\/itm-credit-1$/);
});

test('idea page retracted source', async ({ page }) => {
  await playIdea(page, detail({ title: '', quote: undefined, source: undefined, source_retracted: true }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.locator('[data-tone="neutral"]')).toHaveText('Retracted');
  await expect(page.getByTestId('idea-retracted')).toBeVisible();
  await expect(page.getByTestId('idea-quote')).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'Open the note' })).toHaveCount(0);
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (1)');
});

test('idea page not found', async ({ page }) => {
  await page.goto('/ideas/NOSUCHIDEAKEY');
  await expect(page.getByRole('heading', { name: 'Not found' })).toBeVisible();
});

test('idea page no adoption', async ({ page }) => {
  await playIdea(page, detail({ adoptions: [], related: [] }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (0)');
  await expect(page.getByText('No one has adopted this idea yet.')).toBeVisible();
});

// The phone layout (DIG-819), read on the Pixel 7 project.
test('ideas mobile no sideways scroll', async ({ page }, testInfo) => {
  test.skip(testInfo.project.name !== 'mobile', 'the phone layout is read on the Pixel 7 project');
  const sideways = (): Promise<boolean> => page.locator('html').evaluate((n) => n.scrollWidth > n.clientWidth);
  const long = 'A very long idea title that must wrap and never push the page sideways on a phone ' + 'x'.repeat(60);
  await page.route('**/api/v0/ideas?*', (route) =>
    route.fulfill({ json: [row(1, { title: long, you_adopted: true, adoptions: 12 }), row(2, { source_retracted: true })] })
  );
  await page.goto('/ideas');
  await expect(page.getByTestId('idea-row')).toHaveCount(2);
  expect(await sideways()).toBe(false);
  // The row stacks the title, then the author and time, then the count.
  const first = page.getByTestId('idea-row').first();
  const title = await first.getByTestId('idea-title').boundingBox();
  const meta = await first.getByTestId('idea-meta').boundingBox();
  const count = await first.getByTestId('idea-count').boundingBox();
  expect(meta!.y).toBeGreaterThanOrEqual(title!.y + title!.height - 1);
  expect(count!.y).toBeGreaterThanOrEqual(meta!.y + meta!.height - 1);
  // The list card clips an over-wide row, so the page check above cannot see it: the title must wrap inside its row.
  const rowBox = (await first.boundingBox())!;
  expect(title!.x + title!.width).toBeLessThanOrEqual(rowBox.x + rowBox.width + 1);
  expect(await first.getByTestId('idea-title').evaluate((n) => n.scrollWidth <= n.clientWidth)).toBe(true);
  await page.locator('summary', { hasText: 'Filters' }).click();
  expect(await sideways()).toBe(false);

  await playIdea(page, detail({ title: long, quote: long, source: { before: long, quote: long, after: long } }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByTestId('idea-quote')).toBeVisible();
  expect(await sideways()).toBe(false);
  const h1 = (await page.getByRole('heading', { level: 1 }).boundingBox())!;
  expect(h1.x + h1.width).toBeLessThanOrEqual(page.viewportSize()!.width);
});

test('ideas mobile filters in viewport', async ({ page }, testInfo) => {
  test.skip(testInfo.project.name !== 'mobile', 'the phone layout is read on the Pixel 7 project');
  await page.goto('/ideas');
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
  await page.locator('summary', { hasText: 'Filters' }).click();
  const panel = page.getByRole('navigation', { name: 'Sort ideas' }).locator('xpath=..');
  await expect(panel).toBeVisible();
  const box = (await panel.boundingBox())!;
  const view = page.viewportSize()!;
  expect(box.x).toBeGreaterThanOrEqual(0);
  expect(box.x + box.width).toBeLessThanOrEqual(view.width);
  expect(box.y).toBeGreaterThanOrEqual(0);
  expect(box.y + box.height).toBeLessThanOrEqual(view.height);
});

// The four flows the ticket names, by case name, over the cases above.
test('ideas list', async ({ page }) => {
  await page.goto('/ideas');
  await expect(page.getByTestId('idea-row')).toHaveCount(25);
  await expect(page.getByTestId('idea-row').first().getByRole('link')).toHaveAttribute('href', /^\/ideas\/IDEA/);
  await page.getByRole('button', { name: 'More ideas' }).click();
  await expect(page.getByTestId('idea-row')).toHaveCount(30);
});

test('ideas sort and filters', async ({ page }) => {
  await page.goto('/ideas');
  await pick(page, 'Sort ideas', 'Most adopted');
  await expect(page).toHaveURL(/\/ideas\?sort=most_adopted$/);
  await pick(page, 'Filter by author', 'Gus Vane');
  await expect(page.getByTestId('idea-row')).toHaveCount(1);
  await expect(page.getByText('Filters (on)')).toBeVisible();
});

test('ideas empty states', async ({ page }) => {
  await page.goto('/ideas');
  await pick(page, 'Sort ideas', 'Most adopted');
  await pick(page, 'Filter by author', 'Gus Vane');
  await pick(page, 'Filter by adopter', 'Me');
  await expect(page.getByText('No ideas match these filters')).toBeVisible();
  await page.route('**/api/v0/ideas?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/ideas');
  await expect(page.getByText('No ideas yet. Ideas you and others adopt from sources show here.')).toBeVisible();
});

test('idea page by viewer', async ({ page }) => {
  const filed = {
    member: { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Rex' },
    how: 'as_work',
    link: 'https://tracker.example.test/issues/7',
    at: '2026-11-06T10:00:00.000Z',
    credit_item_id: 'itm-credit-1'
  };
  // Author: the node gives the author the tracker link.
  await playIdea(page, detail({ adoptions: [filed] }));
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByTestId('idea-link')).toHaveAttribute('href', 'https://tracker.example.test/issues/7');
  await expect(page.getByRole('heading', { name: 'Your agent' })).toHaveCount(0);
  // Adopter: their own agent record shows, and no tracker link.
  await playIdea(
    page,
    detail({ you_adopted: true, your_agent: { how: 'as_work', at: '2026-11-06T10:30:00.000Z', credit_item_id: 'itm-credit-2' } })
  );
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByRole('heading', { name: 'Your agent' })).toBeVisible();
  await expect(page.getByTestId('idea-link')).toHaveCount(0);
  // Third reader: no agent record and no tracker link.
  await playIdea(page, detail());
  await page.goto('/ideas/' + IDEA_KEY);
  await expect(page.getByRole('heading', { name: 'Your agent' })).toHaveCount(0);
  await expect(page.getByTestId('idea-link')).toHaveCount(0);
  await expect(page.getByTestId('idea-adopted-by')).toHaveText('Adopted by (1)');
});

test('ideas list empty: no ideas shows the empty text', async ({ page }) => {
  await page.route('**/api/v0/ideas?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/ideas');
  await expect(page.getByText('No ideas yet. Ideas you and others adopt from sources show here.')).toBeVisible();
});
