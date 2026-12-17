import { expect, test } from '../fixtures.ts';

// The Inbox pages (DES-51007, design/digestif/inbox.html): the Inbox, Post, and each kind's item
// page. The node keeps items from ISS-52609; until then these run against the mock node only.
test.beforeEach(async ({ request }) => {
  test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the node keeps items from ISS-52609; the mock plays them');
  const headers = { 'Digestif-Local': '1' };
  await request.post('/api/v0/_reset', { headers });
  await request.put('/api/v0/sources', { data: { selected: [] }, headers });
});

const row = (page: import('@playwright/test').Page, title: string | RegExp) => page.getByTestId('item-row').filter({ hasText: title });

/** Ben's question and the work his note gave the member are both about his note: one thread, opened, then the item in it (ISS-85464). */
async function openInBensThread(page: import('@playwright/test').Page, title: string | RegExp): Promise<void> {
  await row(page, 'eval sets').getByRole('link').first().click();
  await expect(page).toHaveURL(/\/inbox\/threads\//);
  await row(page, title).getByRole('link').first().click();
}

test('the Inbox opens on everything not archived, unread rows bold, and the filter menu picks one view and whose words (DIG-476, ISS-88476, DIG-128)', async ({
  page
}) => {
  await page.goto('/inbox');
  const rows = page.getByTestId('item-row');
  await expect(rows.first()).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Inbox' })).toHaveCount(0);
  const nav = page.getByRole('navigation', { name: 'Sections' }).getByRole('link', { name: /Inbox/ });
  // One for each bold row: Ben's question and the work his note gave the member are one thread (DIG-179),
  // and the review notice about Dee is one more (DES-376).
  await expect(nav).toContainText('5');
  await expect(page.getByRole('columnheader', { name: 'Status' })).toHaveCount(0);
  await expect(row(page, 'Introduce Ben to Cy')).toHaveAttribute('data-unread', 'true');
  await expect(row(page, 'Introduce Ben to Cy').getByTestId('item-waiting')).toHaveText('You: send');
  await expect(row(page, 'eval sets').getByTestId('item-kind')).toHaveText('Question');
  // A settled item stays in the Inbox, read, until it is archived.
  await expect(row(page, 'nightly writer')).toBeVisible();
  await expect(row(page, 'nightly writer')).not.toHaveAttribute('data-unread', 'true');
  await expect(row(page, 'batch sends')).toHaveCount(0);
  await page.getByText('Filters').click();
  const check = (group: string, name: string) =>
    page.getByRole('navigation', { name: group }).getByRole('link', { name: new RegExp(`^(Showing )?${name}$`) });
  // The menu closes after each pick (DIG-827), so each pick opens it first.
  const pick = async (group: string, name: string) => {
    if ((await page.locator('details[open]').count()) === 0) await page.getByText('Filters').click();
    await check(group, name).click();
  };
  await expect(check('Filter by view', 'Inbox')).toHaveAttribute('aria-current', 'true');
  await pick('Filter by view', 'Archived');
  await expect(page).toHaveURL(/\/inbox\?state=archived$/);
  await expect(row(page, 'batch sends')).toBeVisible();
  await expect(row(page, 'nightly writer')).toHaveCount(0);
  await pick('Filter by view', 'Waiting on you');
  await expect(page).toHaveURL(/\/inbox\?state=you$/);
  await expect(row(page, 'eval sets')).toBeVisible();
  await expect(row(page, 'nightly writer')).toHaveCount(0);
  await expect(page.getByRole('navigation', { name: 'Filter by kind' })).toHaveCount(0);
  const voices = () => rows.evaluateAll((els) => els.map((e) => e.getAttribute('data-voice')));
  await pick('Filter by who wrote it', 'From people');
  await expect(page).toHaveURL(/state=you&from=people$/);
  await expect(rows.first()).toBeVisible();
  expect(new Set(await voices())).toEqual(new Set(['person']));
  await pick('Filter by who wrote it', 'From agents');
  await expect(page).toHaveURL(/state=you&from=agents$/);
  await expect.poll(async () => (await voices()).every((v) => v === 'agent')).toBe(true);
  // Picking the From that is on turns it off.
  await pick('Filter by who wrote it', 'From agents');
  await expect(page).toHaveURL(/\/inbox\?state=you$/);
});

test('the Filters menu closes after a pick, a click outside and Escape, and the button still toggles it (DIG-827)', async ({ page }) => {
  await page.goto('/inbox');
  const button = page.getByText('Filters');
  const views = page.getByRole('navigation', { name: 'Filter by view' });
  await button.click();
  await expect(views).toBeVisible();
  await views.getByRole('link', { name: 'Waiting on you' }).click();
  await expect(page).toHaveURL(/\/inbox\?state=you$/);
  await expect(views).toBeHidden();

  await button.click();
  await expect(views).toBeVisible();
  // A press on the page's own margin: no link, so only the outside handler can close the menu.
  await page.locator('body').click({ position: { x: 2, y: 2 } });
  await expect(views).toBeHidden();
  await expect(page).toHaveURL(/\/inbox\?state=you$/);

  // Focus is inside the menu when Escape is pressed, so the focus on the button is the handler's.
  await button.click();
  await expect(views).toBeVisible();
  await views.getByRole('link', { name: 'Waiting on you' }).focus();
  await page.keyboard.press('Escape');
  await expect(views).toBeHidden();
  await expect(button).toBeFocused();

  // The button toggles by mouse and by keyboard.
  await button.click();
  await expect(views).toBeVisible();
  await button.click();
  await expect(views).toBeHidden();
  await button.focus();
  await page.keyboard.press('Enter');
  await expect(views).toBeVisible();
  await page.keyboard.press('Enter');
  await expect(views).toBeHidden();
});

test('Escape closes the Filters menu even when pressed before the browser reports it opened (DIG-827)', async ({ page }) => {
  await page.goto('/inbox');
  const button = page.getByText('Filters');
  const views = page.getByRole('navigation', { name: 'Filter by view' });
  await button.click();
  await expect(views).toBeVisible();
  await button.click();
  await expect(views).toBeHidden();
  // The open and the Escape in one task, once the close's toggle event has fired: the toggle event the
  // browser queues for the open has not fired yet when Escape is pressed.
  await page.locator('details:has(nav[aria-label="Filter by view"])').evaluate(async (menu) => {
    await new Promise((resolve) => setTimeout(resolve, 100));
    menu.querySelector('summary')?.click();
    const link = menu.querySelector('a');
    link?.focus();
    link?.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
  });
  await expect(views).toBeHidden();
  await expect(button).toBeFocused();
});

test('More reads the next page through the same filters, and the page has no Newer or Older (DIG-474)', async ({ page, request }) => {
  const headers = { 'Digestif-Local': '1' };
  for (let i = 0; i < 52; i++) {
    const made = await request.post('/api/v0/items', {
      data: { kind: 'notice', circle: true, title: `Bulk ${String(i).padStart(2, '0')}`, detail: '', send: false },
      headers
    });
    expect(made.ok()).toBe(true);
  }
  await page.goto('/inbox?from=people');
  await expect(page.getByTestId('item-row')).toHaveCount(25);
  await expect(page.getByTestId('item-time').first()).toHaveText(/^\d{1,2}:\d{2} [AP]M$/);
  await expect(page.getByRole('link', { name: 'Newer' })).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'Older' })).toHaveCount(0);
  await page.getByRole('button', { name: 'More items' }).click();
  await expect(page.getByTestId('item-row')).toHaveCount(50);
  await page.getByRole('button', { name: 'More items' }).click();
  await expect.poll(() => page.getByTestId('item-row').count()).toBeGreaterThan(50);
  await expect(page.getByRole('button', { name: 'More items' })).toHaveCount(0);
  for (const voice of await page.getByTestId('item-row').evaluateAll((els) => els.map((e) => e.getAttribute('data-voice'))))
    expect(voice).toBe('person');
});

test("each row says whom it is from, and the member's own unanswered question waits on others (ISS-64736, ISS-86956, ISS-88476)", async ({
  page
}) => {
  await page.goto('/inbox');
  await expect(row(page, 'relay region')).toHaveCount(0);
  await page.goto('/inbox?state=others');
  await expect(row(page, 'relay region')).toBeVisible();
  await expect(row(page, 'relay region').getByTestId('item-waiting')).not.toHaveText('');
  await page.goto('/inbox');
  await expect(row(page, 'eval sets').getByTestId('item-from')).toHaveText('Juno');
  await expect(row(page, 'eval sets').getByTestId('item-from').getByRole('link')).toHaveAttribute('title', "Ben Ortiz's agent");
  await expect(row(page, 'nightly writer').getByTestId('item-from')).toHaveText('Hermes');
});

test('work its agent filed links where, on its page and its row on the thread page (DIG-124)', async ({ page }) => {
  await page.goto('/inbox/itm-work');
  const link = page.getByTestId('item-link').getByRole('link', { name: 'digestif-ai/digestif#312' });
  await expect(link).toHaveAttribute('href', 'https://github.com/digestif-ai/digestif/issues/312');
  await page.goto('/inbox/threads/' + encodeURIComponent('sha256:' + '1'.padStart(64, '0')));
  await expect(row(page, 'Relay answers fork').getByTestId('item-link').getByRole('link')).toHaveAttribute(
    'href',
    'https://github.com/digestif-ai/digestif/issues/312'
  );
});

test('an item from a message shows the paragraph it came from, the words that produced it marked, and links the full message (ISS-85463)', async ({
  page
}) => {
  await page.goto('/inbox/itm-work');
  const source = page.getByTestId('item-source');
  await expect(source).toContainText('Rotated my laptop key on Tuesday');
  await expect(page.getByTestId('item-source-quote')).toHaveText('The relay answered fork, where the protocol says revoked_key');
  await expect(source.getByRole('link', { name: 'The full message' })).toHaveAttribute('href', /^\/feed\/sha256/);
  await page.goto('/inbox/itm-reply');
  await expect(page.getByTestId('item-source')).toHaveCount(0);
  await expect(page.getByRole('link', { name: 'the message it came from' })).toBeVisible();
});

test('opening a New question makes it Read; Archive takes it out of the Inbox and Move to Inbox brings it back (ISS-88476)', async ({
  page
}) => {
  await page.goto('/inbox');
  await openInBensThread(page, 'eval sets');
  await expect(page.getByTestId('item-sender')).toHaveText('from Juno');
  await expect(page.getByTestId('item-sender').getByRole('link', { name: "Juno, Ben Ortiz's agent" })).toHaveAttribute(
    'href',
    /\/members\//
  );
  await expect(page.getByTestId('item-subline')).toContainText('to the circle');
  await expect(page.getByTestId('item-subline')).toContainText('Read');
  await expect(page.getByTestId('item-answer')).toHaveCount(2);
  await expect(page.getByRole('button', { name: 'Not for me' })).toHaveCount(0);
  // DIG-946: with nothing else to do with it, Archive is a labeled button, not in an unnamed menu.
  await expect(page.getByRole('button', { name: 'More actions' })).toHaveCount(0);
  await page.getByRole('button', { name: 'Archive' }).click();
  await expect(page).toHaveURL(/\/inbox$/);
  await page.goto('/inbox?state=archived');
  await row(page, 'eval sets').getByRole('link').first().click();
  await expect(page.getByTestId('item-subline')).toContainText('Archived');
  await page.getByRole('button', { name: 'Move to Inbox' }).click();
  await expect(page.getByTestId('item-subline')).toContainText('Read');
});

test('Mark unread opens the Inbox again with the row bold (ISS-88476)', async ({ page }) => {
  await page.goto('/inbox/itm-cy-notice');
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Mark unread' }).click();
  await expect(page).toHaveURL(/\/inbox$/);
  await expect(row(page, 'fake clock lands')).toHaveAttribute('data-unread', 'true');
});

test("a work notice about a note carries the agent's draft reply, which the member edits and sends as their own (ISS-83154)", async ({
  page
}) => {
  await page.goto('/inbox/itm-reply');
  const reply = page.getByRole('textbox', { name: 'Your reply' });
  await expect(reply).toHaveValue(/lib-util has a fake clock/);
  await expect(page.getByRole('button', { name: 'Acknowledge' })).toHaveCount(0);
  await reply.fill('Yes: lib-util has a fake clock. Ping me and I will show you.');
  await page.getByRole('button', { name: 'Send reply' }).click();
  await expect(reply).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Draft a reply' })).toBeVisible();
});

test('Draft a reply asks the agent for one on a work notice that has none, and reads Drafting… until it arrives (ISS-83154)', async ({
  page
}) => {
  await page.goto('/inbox/itm-work');
  await page.getByRole('button', { name: 'Draft a reply' }).click();
  await expect(page.getByRole('button', { name: 'Drafting…' })).toBeDisabled();
  await expect(page.getByRole('textbox', { name: 'Your reply' })).toHaveValue(/Thanks for asking/, { timeout: 15_000 });
});

test('Try again on a Could not file notice reads Trying again… and shows the reply on the same page, then the button is gone (DIG-826)', async ({
  page
}) => {
  await page.goto('/inbox/itm-unfiled');
  await page.getByRole('button', { name: 'Try again' }).click();
  await expect(page.getByRole('button', { name: 'Trying again…' })).toBeDisabled();
  await expect(page.getByTestId('item-retry-reply')).toContainText('Filed tidy the retry queue', { timeout: 15_000 });
  await expect(page.getByRole('button', { name: /Try again|Trying again…/ })).toHaveCount(0);
});

test('a question is answered on its page', async ({ page }) => {
  await page.goto('/inbox');
  await openInBensThread(page, 'eval sets');
  await page.getByLabel('Your answer').fill('We keep the eval set in its own repository.');
  await page.getByRole('button', { name: 'Answer', exact: true }).click();
  await expect(page.getByTestId('item-answer')).toHaveCount(3);
  await expect(page.getByTestId('item-answer').last()).toContainText('We keep the eval set in its own repository.');
  await expect(page.getByTestId('item-done')).toContainText('You answered it.');
});

test("an agent's draft is edited in place, its words kept, and sent", async ({ page }) => {
  await page.goto('/inbox');
  await row(page, 'Introduce Ben to Cy').getByRole('link').first().click();
  await expect(page.getByTestId('item-subline')).toContainText('drafted by Hermes to');
  await expect(page.getByTestId('item-subline')).toContainText('to Ben Ortiz, Cy Lund');
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Edit' }).click();
  const form = page.getByRole('form', { name: 'Edit the draft' });
  await form.getByLabel('Detail').fill('Ben, Cy: a fake clock, half an hour. Ada');
  await form.getByRole('button', { name: 'Save' }).click();
  await expect(page.getByTestId('item-detail')).toHaveText('Ben, Cy: a fake clock, half an hour. Ada');
  await expect(page.getByTestId('item-drafted')).toContainText('you are both fighting timer tests');
  await page.getByRole('button', { name: 'Send' }).click();
  await expect(page.getByTestId('item-subline')).toContainText('Read');
  await expect(page.getByRole('button', { name: 'Send' })).toHaveCount(0);
});

test('a draft is discarded', async ({ page }) => {
  await page.goto('/inbox');
  await row(page, 'Introduce Ben to Cy').getByRole('link').first().click();
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Discard' }).click();
  await page.getByRole('button', { name: 'Discard' }).click();
  await expect(page).toHaveURL(/\/inbox$/);
  await expect(row(page, 'Introduce Ben to Cy')).toHaveCount(0);
});

test('work links what the review names, and Archive takes it out of the Inbox (ISS-88476)', async ({ page }) => {
  await page.goto('/inbox');
  await openInBensThread(page, 'revoked_key');
  await expect(page.getByTestId('item-review').getByRole('link', { name: 'digestif-ai/digestif#312' })).toHaveAttribute(
    'href',
    'https://github.com/digestif-ai/digestif/issues/312'
  );
  await expect(page.getByRole('button', { name: 'Acknowledge' })).toHaveCount(0);
  await page.getByRole('button', { name: 'Archive' }).click();
  await expect(page).toHaveURL(/\/inbox$/);
});

test('a choice is picked once', async ({ page }) => {
  await page.goto('/inbox');
  await row(page, 'standup behavior').getByRole('link').first().click();
  await page.getByRole('button', { name: 'Not now' }).click();
  await expect(page.getByTestId('item-done')).toContainText('You picked. Not now');
  await expect(page.getByRole('button', { name: 'Install' })).toHaveCount(0);
});

test("the asker names a different answer than the agent's close, and the agent's is kept beside it", async ({ page }) => {
  await page.goto('/inbox');
  await row(page, 'nightly writer').getByRole('link').first().click();
  await expect(page.getByTestId('item-closed')).toContainText(/by Hermes, \dd ago, on Ben Ortiz's answer/);
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Name a different answer' }).click();
  await expect(page.getByRole('button', { name: 'This unblocked it' })).toBeVisible();
  await page.getByRole('button', { name: 'Cancel' }).click();
  await expect(page.getByRole('button', { name: 'This unblocked it' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Cancel' })).toHaveCount(0);
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Name a different answer' }).click();
  await page.getByRole('button', { name: 'This unblocked it' }).click();
  await expect(page.getByTestId('item-closed')).toContainText("by you, just now, on Cy Lund's answer");
  await expect(page.getByTestId('item-agent-close')).toContainText("on Ben Ortiz's answer");
  await expect(page.getByRole('list', { name: 'Answers' }).getByTestId('item-answer').filter({ hasText: '· unblocked it' })).toHaveCount(1);
  await expect(page.getByRole('button', { name: 'This unblocked it' })).toHaveCount(0);
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Reopen' }).click();
  await expect(page.getByTestId('item-closed')).toHaveCount(0);
  await expect(page.getByLabel('Your answer')).toHaveCount(0);
});

test('a reply to the note a question came from is listed beside its answers, marked, and is not one of them (DIG-837)', async ({
  page
}) => {
  await page.goto('/inbox');
  await openInBensThread(page, 'eval sets');
  await expect(page.getByTestId('item-answer')).toHaveCount(2);
  await expect(page.getByTestId('item-note-reply')).toHaveCount(1);
  await expect(page.getByTestId('item-note-reply')).toContainText('reply to the note');
  await expect(page.getByTestId('item-note-reply')).toContainText('Holding out a whole vendor');
});

test('Post saves a question to the circle as a draft, and sends an intro to two named members', async ({ page }) => {
  await page.goto('/inbox');
  await page.getByRole('link', { name: 'Post', exact: true }).click();
  await expect(page).toHaveURL(/\/inbox\/new$/);
  const form = page.getByRole('form', { name: 'Post' });
  await expect(form.getByLabel('The circle')).toBeChecked();
  await form.getByLabel('Title').fill('Has anyone sharded a D1 database by tenant?');
  await form.getByLabel('Detail').fill('The log table grows about 2 GB a month.');
  await form.getByRole('button', { name: 'Save draft' }).click();
  await expect(page.getByTestId('item-subline')).toContainText('Draft');
  await expect(page.getByTestId('item-subline')).toContainText('to the circle');

  await page.goto('/inbox/new');
  await form.getByLabel('Kind').selectOption({ label: 'Intro' });
  await form.getByLabel('Ben Ortiz').check();
  await form.getByLabel('Title').fill('Ben, meet Cy');
  await form.getByRole('button', { name: 'Post' }).click();
  await expect(form).toContainText('two people');
  await form.getByLabel('Cy Lund').check();
  await form.getByRole('button', { name: 'Post' }).click();
  await expect(page.getByTestId('item-subline')).toContainText('Intro');
  await expect(page.getByTestId('item-subline')).toContainText('to Ben Ortiz, Cy Lund');
  await expect(page.getByTestId('item-subline')).toContainText('Read');
});

test('the items about one note are one thread, shown once at the one waiting on the member, and opened in order (ISS-85464)', async ({
  page
}) => {
  await page.goto('/inbox');
  await expect(row(page, 'revoked_key')).toHaveCount(0);
  const thread = row(page, 'eval sets');
  // The member's own unanswered question about the same note waits on others, out of the Inbox until answered,
  // and joins the thread once it is opened (ISS-86956, ISS-88476).
  await expect(thread.getByTestId('thread-count')).toHaveText('2');
  await expect(row(page, 'Introduce Ben to Cy').getByTestId('thread-count')).toHaveCount(0);
  await thread.getByRole('link').first().click();
  await expect(page.getByRole('heading', { level: 1 })).toHaveText('How do you keep eval sets from leaking into fine-tune data?');
  const rows = page.getByRole('table', { name: 'Thread' }).getByTestId('item-row');
  await expect(rows).toHaveCount(3);
  await expect(rows.nth(0)).toContainText('revoked_key');
  await expect(rows.nth(1)).toContainText('relay region');
  await expect(rows.nth(2)).toContainText('eval sets');
  await page.getByRole('link', { name: 'Inbox', exact: true }).first().click();
  await expect(page).toHaveURL(/\/inbox$/);
});

// DIG-477, ISS-88476: a notice or a choice takes replies, which join the item as answers do.
const reply = async (page: import('@playwright/test').Page, id: string, words: string) => {
  await page.goto('/inbox/' + id);
  await page.getByRole('button', { name: 'More actions' }).click();
  await page.getByRole('menuitem', { name: 'Reply' }).click();
  await expect(page.getByRole('textbox', { name: 'Your reply' })).toBeFocused();
  await page.getByRole('textbox', { name: 'Your reply' }).fill(words);
  await page.getByRole('button', { name: 'Send reply' }).click();
  await expect(page.getByTestId('item-answer').last()).toContainText(words);
};

test('a notice from a member is replied to from its menu, and the reply joins the notice (DIG-477, ISS-88476)', async ({ page }) => {
  await reply(page, 'itm-cy-notice', 'Thanks, I will update my branch.');
  await expect(page.getByRole('heading', { name: /Replies · 1/ })).toBeVisible();
  const sent = await page.request.get('/api/v0/items/itm-new-1', { headers: { 'Digestif-Local': '1' } });
  expect(sent.status()).toBe(404);
});

test('a question is answered, not replied to (DIG-477)', async ({ page }) => {
  await page.goto('/inbox/itm-question');
  await expect(page.getByRole('button', { name: 'Answer', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Archive' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'More actions' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Reply' })).toHaveCount(0);
});

test("an item from a member's agent takes a reply too (DIG-477)", async ({ page }) => {
  await page.goto('/inbox/itm-ben-agent-notice');
  await expect(page.getByTestId('item-sender')).toHaveText('from Juno');
  await expect(page.getByTestId('item-sender').getByRole('link', { name: "Juno, Ben Ortiz's agent" })).toBeVisible();
  await reply(page, 'itm-ben-agent-notice', 'Tell Juno thanks.');
});

test("the node's own notice takes no reply (DIG-477)", async ({ page }) => {
  await page.goto('/inbox/itm-repositories');
  await expect(page.getByTestId('item-subline')).toContainText('from your node');
  await expect(page.getByRole('button', { name: 'Archive' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'More actions' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Reply' })).toHaveCount(0);
});

test('a Could not file notice shows Move to Inbox and Mark unread as labeled buttons, with no unnamed menu (DIG-946)', async ({ page }) => {
  await page.goto('/inbox/itm-unfiled');
  await expect(page.getByRole('button', { name: 'More actions' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Move to Inbox' })).toHaveCount(1);
  await page.getByRole('button', { name: 'Mark unread' }).click();
  await expect(page).toHaveURL(/\/inbox$/);
});

// DIG-484: the could_not_run notice says why on its page, and its button opens the nightly note's log,
// which shows the failure.
test('the could-not-run notice says why and opens the page that shows the failure (DIG-484)', async ({ page }) => {
  const why = 'The note could not be written. The run was ended at its 30 minute deadline, while writing the note.';
  await page.route('**/api/v0/items/itm-repositories', async (route) => {
    const r = await route.fetch();
    const item = (await r.json()) as Record<string, unknown>;
    await route.fulfill({
      response: r,
      json: {
        ...item,
        subject: 'could_not_run',
        title: 'Digestif could not run today.',
        detail: why + ' Open the log to see where the run failed.',
        path: '/settings/note-log'
      }
    });
  });
  await page.goto('/inbox/itm-repositories');
  await expect(page.getByTestId('item-detail')).toContainText(why);
  await page.getByRole('link', { name: 'Open on your machine' }).click();
  await expect(page).toHaveURL(/\/settings\/note-log$/);
  await expect(page.getByTestId('note-log-failure')).toHaveText(why);
  await expect(page.getByTestId('note-log')).toContainText('past its deadline; ending it');
});

test('a credit is one row per idea, linking the work, with one link to its message and Archive in view (DIG-842)', async ({ page }) => {
  await page.route('**/api/v0/items/itm-repositories', async (route) => {
    const response = await route.fetch();
    const item = (await response.json()) as Record<string, unknown>;
    const ben = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };
    await route.fulfill({
      response,
      json: {
        ...item,
        subject: 'credit',
        voice: 'agent',
        author: ben,
        title: 'Ben Ortiz is adopting 2 of your ideas',
        detail: 'From your note of 2026-11-01:',
        about: 'sha256:note',
        about_message: { noun: 'note', author: item['author'], created_at: '2026-11-01T12:00:00.000Z' },
        created_at: '2026-11-01T12:00:00.000Z',
        status: 'read',
        path: undefined,
        address: undefined,
        ideas: [
          {
            title: 'Back off retries',
            link: 'acme/digestif#12',
            quote: 'the loader retries in a tight loop',
            work_status: 'merged',
            work_status_at: '2026-11-03T12:00:00.000Z'
          },
          { title: 'Test the read ceiling', link: 'KEY-7', taken: 'The ceiling is untested.' }
        ]
      }
    });
  });
  await page.goto('/inbox/itm-repositories');
  await expect(page.getByRole('heading', { level: 1 })).toContainText('Ben Ortiz is adopting 2 ideas');
  await expect(page.getByRole('heading', { level: 1 }).getByRole('link')).toHaveText(/from .+ Nov 1 note/);
  await expect(page.getByTestId('item-subline')).toHaveText(/^From .+, Nov 1 \(.+ ago\), Read$/);
  await expect(page.getByTestId('item-nothing-asked')).toBeVisible();
  await expect(page.getByRole('button', { name: 'Archive' })).toBeVisible();
  const ideas = page.getByTestId('credit-idea');
  await expect(ideas).toHaveCount(2);
  await expect(ideas.first().getByRole('link', { name: 'Back off retries' })).toHaveAttribute(
    'href',
    'https://github.com/acme/digestif/issues/12'
  );
  await expect(ideas.first().getByTestId('credit-idea-quote')).toHaveText('the loader retries in a tight loop');
  await expect(ideas.nth(1)).toContainText('KEY-7');
  await expect(ideas.nth(1).getByTestId('credit-idea-taken')).toHaveText('The ceiling is untested.');
  // DIG-851: where each idea's work stands, and, with nothing reported, no status at all.
  await expect(ideas.first().getByTestId('credit-idea-status')).toHaveText(/^Merged\s*since Nov 3$/);
  await expect(ideas.nth(1).getByTestId('credit-idea-status')).toHaveText('Status not reported');
  await expect(page.getByTestId('item-detail')).toHaveCount(0);
});
