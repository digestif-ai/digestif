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

test('ideas list empty: no ideas shows the empty text', async ({ page }) => {
  await page.route('**/api/v0/ideas?*', (route) => route.fulfill({ json: [] }));
  await page.goto('/ideas');
  await expect(page.getByText('No ideas yet. Ideas you and others adopt from sources show here.')).toBeVisible();
});
