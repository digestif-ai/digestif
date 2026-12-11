import { createHash } from 'node:crypto';
import { chooseAction, headerActions, settled } from '../actions.ts';
import { expect, test } from '../fixtures.ts';

test.beforeEach(async ({ request }) => {
  await request.post('/api/v0/_reset', { headers: { 'Digestif-Local': '1' } });
});

test('while setup is open the app says it continues in the terminal, and the first note opens the app', async ({ page, request }) => {
  test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the demo member has shared a note; the mock plays a new one');
  const headers = { 'Digestif-Local': '1' };
  await page.goto('/');
  await expect(page).toHaveURL(/\/$/);
  await expect(page.getByTestId('setup-continues')).toContainText('digestif setup');
  await expect(page.getByTestId('command').getByRole('button', { name: 'Copy the command' })).toBeVisible();
  await expect(page.getByRole('navigation', { name: 'Sections' })).toHaveCount(0);

  // The setup chat starts the first note: setup is done, so the app opens on its message with the
  // navigation (ISS-47299).
  await request.post('/api/v0/_first_note', {
    headers,
    data: { progress: { state: 'writing', step: 'reading', sources: ['Git repositories'] } }
  });
  await page.goto('/');
  await expect(page).toHaveURL(/\/feed\/first$/);
  await expect(page.getByTestId('note-progress')).toContainText('Reading your sources');
  await expect(page.getByTestId('note-progress')).toContainText('Git repositories');
  await expect(page.getByRole('navigation', { name: 'Sections' })).toBeVisible();

  await request.post('/api/v0/_first_note', { headers, data: { progress: { state: 'no_activity', sources: [] } } });
  await page.reload();
  await expect(page.getByTestId('note-progress')).toContainText('No activity yet');
  await page.goto('/feed');
  await expect(page.locator('a[href="/feed/first"]')).toHaveCount(0);

  await request.post('/api/v0/_first_note', {
    headers,
    data: { progress: { state: 'failed', sources: [], message: 'Your agent is signed out.' } }
  });
  await page.goto('/notes/first');
  await expect(page).toHaveURL(/\/feed\/first$/);
  await expect(page.getByTestId('note-progress')).toContainText('Your agent is signed out.');

  // A run that ended before it finished (the node restarted under it) is not shown as reading.
  await request.post('/api/v0/_first_note', { headers, data: { progress: { state: 'stopped', sources: [] } } });
  await page.reload();
  await expect(page.getByTestId('note-progress')).toContainText('Nothing is writing your note right now');
  await page.getByRole('button', { name: 'Write it now' }).click();
  await expect(page.getByTestId('note-progress')).toContainText('Starting');

  // Once the run hands it over, the page is the note itself.
  await request.post('/api/v0/_first_note', { headers, data: { note: 'n3' } });
  await page.goto('/');
  await expect(page).toHaveURL(/\/feed\/n3$/);
  await expect(page.getByTestId('note-text')).toContainText('Worked on: the local web UI.');
});

test('a command source is added and removed on the edit page', async ({ page }) => {
  await page.goto('/settings/sources');
  await page.getByRole('button', { name: 'Add a command source' }).click();
  const form = page.getByRole('form', { name: 'Add a command source' });
  await form.getByLabel('Name').fill('Athena');
  await form.getByLabel('Program').fill('athena');
  await form.getByRole('button', { name: 'Add' }).click();
  await expect(form).toContainText('absolute path');
  await form.getByLabel('Program').fill('/bin/echo');
  await form.getByLabel('Arguments').fill('digestif: item opened');
  await form.getByRole('button', { name: 'Add' }).click();
  const row = page.getByTestId('source-command-athena');
  await expect(row).not.toBeChecked();
  await expect(page.getByText('/bin/echo digestif: item opened')).toBeVisible();
  await page.getByRole('button', { name: 'Remove' }).click();
  await expect(page.getByTestId('source-command-athena')).toHaveCount(0);
});

test.describe('after first run', () => {
  test.beforeEach(async ({ request }) => {
    await request.put('/api/v0/sources', { data: { selected: [] }, headers: { 'Digestif-Local': '1' } });
  });

  test('the app opens on the Inbox, the first section', async ({ page }) => {
    await page.goto('/');
    await expect(page).toHaveURL(/\/inbox$/);
    const sections = page.getByRole('navigation', { name: 'Sections' }).getByRole('link');
    await expect(sections.first()).toContainText('Inbox');
    await expect(sections.first()).toHaveAttribute('aria-current', 'page');
    await page.goto('/feed');
    await page.getByRole('link', { name: 'Digestif', exact: true }).click();
    await expect(page).toHaveURL(/\/inbox$/);
  });

  test('feed rows are links, and Post to the circle opens the form that posts as the person', async ({ page }) => {
    await page.goto('/feed');
    const rows = page.getByTestId('feed-row');
    await expect(rows.first()).toBeVisible();
    // A row shows its kind only when it is not a summary.
    await expect(page.getByRole('list', { name: 'Messages' })).not.toContainText(/\bsummary\b/);
    await expect(page.getByLabel('Write to the circle')).toHaveCount(0);
    await chooseAction(page, 'Post to the circle');
    await expect(page).toHaveURL(/\/feed\/new$/);
    await page.getByLabel('Write to the circle').fill('Hosting dinner 3 on the 20th.');
    await page.getByRole('button', { name: 'Post' }).click();
    await expect(page.getByTestId('message-text')).toHaveText('Hosting dinner 3 on the 20th.');
    await expect(page.getByText('written by the person')).toBeVisible();
    await page.getByRole('link', { name: 'Feed', exact: true }).first().click();
    await expect(rows.first()).toContainText('Hosting dinner 3 on the 20th.');
    await expect(rows.first()).toContainText('Ada Park');
  });

  test('the Feed shows its newest page and More reads the older messages (DIG-213)', async ({ page, request }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'posts 55 messages; the mock plays them');
    const headers = { 'Digestif-Local': '1' };
    for (let i = 0; i < 55; i++) {
      const made = await request.post('/api/v0/messages', { data: { text: `Bulk ${String(i).padStart(2, '0')}` }, headers });
      expect(made.ok()).toBe(true);
    }
    await page.goto('/feed');
    const rows = page.getByTestId('feed-row');
    const list = page.getByRole('list', { name: 'Messages' });
    await expect(list).toContainText('Bulk 54');
    await expect(list).not.toContainText('retry queue');
    await page.getByRole('button', { name: 'More messages' }).click();
    await expect(list).toContainText('retry queue');
    // Every message once, those that share a millisecond across the page boundary included.
    for (let i = 0; i < 55; i++) await expect(rows.filter({ hasText: `Bulk ${String(i).padStart(2, '0')}` })).toHaveCount(1);
    await expect(page.getByRole('button', { name: 'More messages' })).toHaveCount(0);
    // A thread More brought in opens on every message of it.
    await rows.filter({ hasText: 'retry queue' }).click();
    await expect(page).toHaveURL(/\/feed\/threads\/.*\?at=/);
    await expect(page.getByRole('list', { name: 'Thread' }).getByTestId('feed-row')).toContainText('retry queue');
  });

  test("another member's note shows its review line in the Feed and on its page, its links opening", async ({ page }) => {
    await page.goto('/feed');
    const row = page.locator('li').filter({ has: page.getByTestId('feed-row').filter({ hasText: 'retry queue' }) });
    const line = row.getByTestId('review-line');
    await expect(line).toContainText('Reviewed');
    await expect(line.getByRole('link', { name: 'digestif-ai/digestif#318' })).toHaveAttribute(
      'href',
      'https://github.com/digestif-ai/digestif/issues/318'
    );
    await expect(row.getByTestId('feed-row').getByTestId('review-line')).toHaveCount(0);
    // Ben's note waited a day for his approval, so its row opens the thread, and the note opens from there.
    await row.getByTestId('feed-row').click();
    await page.getByTestId('feed-row').filter({ hasText: 'retry queue' }).click();
    await expect(page.getByTestId('review-line').getByRole('link', { name: 'digestif-ai/digestif#318' })).toBeVisible();
  });

  test('a note and the day it waited for approval are one thread, shown once as the note (ISS-85464)', async ({ page }) => {
    await page.goto('/feed');
    const list = page.getByRole('list', { name: 'Messages' });
    await expect(list.getByTestId('feed-status-note').filter({ hasText: 'No note from Ben' })).toHaveCount(0);
    const note = list.getByTestId('feed-row').filter({ hasText: 'retry queue' });
    await expect(note.getByTestId('thread-count')).toHaveText('2 messages');
    // Cy's could-not-run line is about no note, and stays a line of its own.
    await expect(list.getByTestId('feed-status-note').filter({ hasText: 'No note from Cy' })).toHaveCount(1);
    await note.click();
    await expect(page).toHaveURL(/\/feed\/threads\//);
    const thread = page.getByRole('list', { name: 'Thread' });
    await expect(thread.getByTestId('feed-status-note')).toContainText("No note from Ben today; it's waiting for Ben's approval.");
    await expect(thread.locator('> li').first()).toHaveAttribute('data-testid', 'feed-status-note');
    await expect(thread.getByTestId('feed-row')).toContainText('retry queue');
    await expect(thread.getByTestId('thread-count')).toHaveCount(0);
  });

  test("the Feed's one header button is Actions: Post to the circle, Write a note now and Pause", async ({ page }) => {
    await page.goto('/feed');
    await settled(page);
    await expect(page.getByTestId('page-header').getByRole('button')).toHaveCount(1);
    await expect.poll(() => headerActions(page)).toEqual(['Post to the circle', 'Write a note now', 'Pause']);
    // A note waits, so a run cannot start and is refused (DIG-212).
    await chooseAction(page, 'Write a note now');
    await expect(page.getByRole('alert')).toContainText('A note is waiting for approval; approve or dismiss it first.');
    await expect(page.getByTestId('writing-now')).toHaveCount(0);
    // With the waiting note dismissed, the run is asked for.
    await page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' }).first().click();
    await chooseAction(page, 'Dismiss');
    await expect(page).toHaveURL(/\/feed$/);
    await settled(page);
    await chooseAction(page, 'Write a note now');
    await expect(page.getByTestId('writing-now')).toContainText('next pass');
    await page.getByRole('button', { name: 'Actions', exact: true }).click();
    await expect(page.getByRole('menuitem', { name: 'Write a note now' })).toBeDisabled();
  });

  test('an open problem is a line at the top of Feed', async ({ page, request }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, "the mock's _problem stands in for a failed self-update");
    await request.post('/api/v0/_problem', { headers: { 'Digestif-Local': '1' }, data: { job: 'self_update', kind: 'failed' } });
    await page.goto('/feed');
    await expect(page.getByTestId('problem-line')).toContainText('Self-update failed since');
  });

  test('a self-update problem says the state and offers Try again when it can help (DIG-255)', async ({ page, request }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, "the mock's _problem stands in for a release waiting to be tried again");
    const detail =
      'Release 0.1.128 could not be installed on this machine yet: unpacking it took over 60 seconds. Still running 0.1.124; the node tries again at 2:10 AM.';
    await request.post('/api/v0/_problem', {
      headers: { 'Digestif-Local': '1' },
      data: { job: 'self_update', kind: 'failed', detail, retry_version: '0.1.128' }
    });
    await page.goto('/feed');
    await expect(page.getByTestId('problem-line').filter({ hasText: detail })).toBeVisible();
    await page.getByRole('button', { name: 'Try again' }).click();
    await expect(page.getByRole('button', { name: 'Try again' })).toHaveCount(0);
  });

  test('the Inbox is a section, and Notes is not', async ({ page }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the node keeps items from ISS-52609; the mock plays them');
    await page.goto('/inbox');
    await expect(page.getByRole('heading', { name: 'Inbox' })).toHaveCount(0);
    await expect(page.getByRole('navigation', { name: 'Sections' }).getByRole('link', { name: /Inbox/ })).toBeVisible();
    await expect(page.getByRole('navigation', { name: 'Sections' })).not.toContainText('Notes');
  });

  test('the theme toggle is an icon named for the mode it switches to', async ({ page }) => {
    await page.goto('/feed');
    const toggle = page.getByTestId('theme-toggle');
    const before = await toggle.getAttribute('aria-label');
    expect(before === 'Switch to dark mode' || before === 'Switch to light mode').toBe(true);
    await expect(toggle).not.toContainText(/Light|Dark/);
    await toggle.click();
    await expect(toggle).not.toHaveAttribute('aria-label', before ?? '');
  });

  test('a post the deny layer trips is refused and names the rule', async ({ page }) => {
    await page.goto('/feed/new');
    await page.getByLabel('Write to the circle').fill('notes at internal.example.com');
    await page.getByRole('button', { name: 'Post' }).click();
    await expect(page.getByRole('status')).toContainText('refused by deny: domain');
  });

  test('a member in review is put to the admins, who keep them or are shown how to remove them (DES-376)', async ({ page }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the demo node holds no signer set naming its admins');
    await page.goto('/members');
    const dee = page.getByTestId('member-row').filter({ hasText: 'Dee Rao' });
    await expect(dee.getByTestId('member-stage')).toContainText('Paused');
    await expect(dee.getByTestId('member-stage')).toContainText('In review');
    await expect(page.getByTestId('member-row').filter({ hasText: 'Ben Ortiz' })).not.toContainText('In review');

    await page.goto('/inbox/itm-review-dee');
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Dee Rao has sent no note in 3 days');
    await expect(page.getByTestId('item-subline')).toContainText('Waiting on any admin');
    await expect(page.getByTestId('review-facts')).toContainText('Dee was told');
    await expect(page.getByTestId('command-text')).toHaveText(/^digestif-update remove ed25519:/);
    await page.getByRole('button', { name: 'Keep', exact: true }).click();
    await expect(page.getByTestId('item-subline')).toContainText('Kept');
    await expect(page.getByRole('button', { name: 'Keep', exact: true })).toHaveCount(0);
    await expect(page.getByTestId('command-block')).toHaveCount(0);

    await page.getByRole('link', { name: 'Dee Rao' }).first().click();
    await expect(page.getByTestId('member-review')).toHaveText(/^Kept by Ada Park · /);
    await page.goto('/members');
    await expect(page.getByTestId('member-row').filter({ hasText: 'Dee Rao' })).not.toContainText('In review');

    // Remove, from any member's page: the same command, with nothing stored.
    await page.getByTestId('member-row').filter({ hasText: 'Fay Kim' }).getByRole('link', { name: 'Fay Kim' }).click();
    await page.getByRole('button', { name: 'More actions' }).click();
    await page.getByRole('menuitem', { name: 'Remove', exact: true }).click();
    await expect(page.getByTestId('member-remove').getByTestId('command-text')).toHaveText(/^digestif-update remove ed25519:/);
  });

  test('a Send invite notice cancels its invite, which settles it (DIG-876)', async ({ page }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the demo node holds no invite the admins signed');
    await page.goto('/inbox/itm-send-invite');
    await expect(page.getByTestId('item-invite-email')).toBeVisible();
    await page.getByRole('button', { name: 'Cancel invite' }).click();
    await expect(page.getByTestId('item-invite-cancelled')).toContainText('No one can join with it.');
    await expect(page.getByTestId('item-done')).toHaveCount(0);
    await expect(page.getByTestId('item-invite-email')).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Cancel invite' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Mark sent' })).toHaveCount(0);
  });

  test("members show each one's stage and last note, and a member can be muted", async ({ page }) => {
    await page.goto('/members');
    await expect(page.getByTestId('member-row').filter({ hasText: 'Dee Rao' })).toContainText('Paused');
    // A status note is not a note: the row's Last note never carries one, and the member's page shows it.
    await expect(page.getByTestId('member-row').filter({ hasText: 'Dee Rao' })).not.toContainText('Dee has paused Digestif.');
    await expect(page.getByTestId('member-row').filter({ hasText: 'Cy Lund' })).not.toContainText(
      "No note from Cy today; Otis couldn't run."
    );
    const fay = page.getByTestId('member-row').filter({ hasText: 'Fay Kim' });
    await expect(fay).toContainText('Onboarding');
    await expect(fay.getByTestId('member-agent')).toHaveText('');
    await expect(page.getByTestId('invitee-row')).toContainText('Eve Moss');
    await expect(page.getByTestId('invitee-row')).toContainText('Invited');
    await expect(page.getByTestId('invitee-row')).toContainText('Invite expires');
    await page.getByTestId('member-row').filter({ hasText: 'Dee Rao' }).getByRole('link', { name: 'Dee Rao' }).click();
    await expect(page.getByRole('definition').filter({ hasText: 'Dee has paused Digestif.' })).toBeVisible();
    await page.goto('/members');
    await page.getByRole('link', { name: 'Ben Ortiz' }).click();
    await page.getByRole('button', { name: 'Mute' }).click();
    await expect(page.getByRole('button', { name: 'Unmute' })).toBeVisible();
    await expect(page.getByText('Muted: filtered before your agent reads them')).toBeVisible();
  });

  test("a member's devices and recent messages are tabs of their page", async ({ page }) => {
    await page.goto('/members');
    await page.getByRole('link', { name: 'Ben Ortiz' }).click();
    const tabs = page.getByRole('navigation', { name: 'Member' });
    await expect(tabs.getByRole('link', { name: 'Summary' })).toHaveAttribute('aria-current', 'page');
    await expect(page.getByTestId('member-role')).toBeVisible();
    await expect(page.getByTestId('member-device')).toHaveCount(0);

    await tabs.getByRole('link', { name: 'Devices' }).click();
    await expect(page).toHaveURL(/\/members\/[^/]+\/devices$/);
    await expect(tabs.getByRole('link', { name: 'Devices' })).toHaveAttribute('aria-current', 'page');
    await expect(page.getByTestId('member-device').first()).toContainText('admitted');
    await expect(page.getByTestId('member-role')).toHaveCount(0);

    await tabs.getByRole('link', { name: 'Recent' }).click();
    await expect(page).toHaveURL(/\/members\/[^/]+\/recent$/);
    await expect(tabs.getByRole('link', { name: 'Recent' })).toHaveAttribute('aria-current', 'page');
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Ben Ortiz');
  });

  test('a phone is paired from Settings in three steps', async ({ page }) => {
    const keys = Buffer.alloc(64 + 1216, 9);
    const code = 'p2.' + keys.toString('base64url') + '.' + createHash('sha256').update(keys).digest().subarray(0, 3).toString('base64url');
    await page.goto('/settings');
    await expect(page.getByTestId('settings-phones')).toContainText('None');
    await page.getByTestId('settings-phones').getByRole('link', { name: 'Change' }).click();
    await expect(page.getByTestId('phone-row')).toHaveCount(0);
    await page.getByRole('link', { name: 'Add a phone' }).click();
    await expect(page.getByRole('navigation', { name: 'Breadcrumb' })).toContainText('Phones');

    // Step 1: the mailing relay's phone app, as a link and a QR code.
    const step1 = page.getByTestId('phone-step-1');
    await expect(step1.getByRole('link', { name: 'https://relay-1.example/app/' })).toHaveAttribute('href', 'https://relay-1.example/app/');
    await expect(step1.getByRole('img', { name: 'QR code for the phone app' })).toBeVisible();

    // Step 2: the code is checked as it is typed.
    await page.getByLabel('Pairing code').fill('hello');
    await expect(page.getByTestId('code-check')).toHaveText('Not a pairing code: it starts with p2. and comes from the phone.');
    await page.getByLabel('Pairing code').fill(code.slice(0, -1) + (code.endsWith('A') ? 'B' : 'A'));
    await expect(page.getByTestId('code-check')).toHaveText("The pairing code's check does not match; retype it.");
    await page.getByLabel('Pairing code').fill(code);
    await expect(page.getByTestId('code-check')).toHaveText('The code checks out.');

    // Step 3: the phrase signs the admission. Ada's phrase in the demo node (node/web/demo.ml); the
    // mock checks only its word count.
    await page.getByLabel('Recovery phrase').fill('abandon art');
    await page.getByRole('button', { name: 'Add phone' }).click();
    await expect(page.getByText(/recovery phrase has 24 words, not 2/i)).toBeVisible();
    await page.getByLabel('Recovery phrase').fill([...Array.from({ length: 23 }, () => 'abandon'), 'art'].join(' '));
    await page.getByRole('button', { name: 'Add phone' }).click();
    await expect(page.getByRole('status')).toHaveText('Phone added. It finishes setting itself up on its next sync.');
    await page.getByRole('link', { name: 'Done' }).click();
    await expect(page.getByRole('heading', { name: 'Phones' })).toBeVisible();
    await expect(page.getByTestId('phone-row')).toHaveCount(1);

    // Removing it: the row opens the phone, whose Remove takes the phrase again.
    await page.getByTestId('phone-row').click();
    await page.getByRole('button', { name: 'Remove', exact: true }).click();
    const remove = page.getByTestId('phone-remove');
    await remove.getByLabel('Recovery phrase').fill('abandon art');
    await remove.getByRole('button', { name: 'Remove phone' }).click();
    await expect(page.getByText(/recovery phrase has 24 words, not 2/i)).toBeVisible();
    await remove.getByLabel('Recovery phrase').fill([...Array.from({ length: 23 }, () => 'abandon'), 'art'].join(' '));
    await remove.getByRole('button', { name: 'Remove phone' }).click();
    await expect(page.getByTestId('phone-remove')).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Remove', exact: true })).toHaveCount(0);
    await expect(page.locator('main dl')).toContainText('Removed');
    await page.getByRole('link', { name: 'Phones' }).click();
    await expect(page.getByTestId('phone-row')).toContainText('Removed');
  });

  test('names are changed on Settings with a new card', async ({ page }) => {
    await page.goto('/settings');
    await page.getByTestId('settings-names').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/names$/);
    await expect(page.getByLabel('Your name')).toHaveValue('Ada Park');
    await page.getByLabel("Your agent's name").fill(' ');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page.getByText('Name your agent.')).toBeVisible();
    await page.getByLabel('Your name').fill('Ada Lovelace');
    await page.getByLabel("Your agent's name").fill('Iris');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('settings-names')).toContainText('Ada Lovelace');
    await expect(page.getByTestId('settings-names')).toContainText('Iris');
  });

  test('the agent check runs in the background and the agent is saved only once it passes', async ({ page }) => {
    await page.goto('/settings');
    await expect(page.getByTestId('settings-agent')).toContainText('None');
    await page.getByTestId('settings-agent').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/agent$/);
    await page.getByLabel('Program').fill('no-such-agent-here');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page.getByTestId('agent-error')).toHaveText('no-such-agent-here is not a program on this machine.');
    // The demo node runs the real check; the mock passes claude and fails a path naming signed-out.
    if (process.env['DIGESTIF_NODE'] !== undefined) return;
    await page.getByLabel('Program').fill('/opt/signed-out/claude');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page.getByTestId('agent-check')).toHaveText('Checking Claude Code…');
    await expect(page.getByTestId('agent-error')).toContainText('Claude Code does not answer');
    await page.getByLabel('Program').fill('/usr/local/bin/claude');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page.getByTestId('agent-check')).toHaveText('Checking Claude Code…');
    // Other pages answer while it runs, and nothing is saved until it passes.
    await page.getByRole('link', { name: 'Cancel' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('settings-agent')).toContainText('None');
    await page.getByTestId('settings-agent').getByRole('link', { name: 'Change' }).click();
    await expect(page.getByTestId('agent-check')).toHaveText('Claude Code passed the check and is saved.');
    await page.getByRole('link', { name: 'Done' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('settings-agent')).toContainText('Claude Code');
    await expect(page.getByTestId('settings-agent')).toContainText('/usr/local/bin/claude');
  });

  test('the Inbox agent reads under the default prompt until the member edits it, and Reset to default restores it', async ({ page }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the demo node runs the real agent check; the mock passes claude');
    const headers = { 'digestif-local': '1' };
    await page.request.put('/api/v0/settings/agent', { headers, data: { path: '/usr/local/bin/claude' } });
    await expect
      .poll(async () => ((await (await page.request.get('/api/v0/settings/agent/check', { headers })).json()) as { status: string }).status)
      .toBe('passed');
    await page.goto('/settings');
    await expect(page.getByTestId('settings-inbox-agent')).toContainText('The default prompt');
    await page.getByTestId('settings-inbox-agent').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/inbox-agent$/);
    await expect(page.getByTestId('inbox-agent-origin')).toHaveText('The default');
    await page.getByRole('button', { name: 'Actions', exact: true }).click();
    await expect(page.getByRole('menuitem', { name: 'Reset to default' })).toBeDisabled();
    await page.getByRole('menuitem', { name: 'Edit' }).click();
    await expect(page).toHaveURL(/\/settings\/inbox-agent\/edit$/);
    await page.getByLabel('Inbox prompt').fill('File work about Digestif with gh.');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings\/inbox-agent$/);
    await expect(page.getByTestId('inbox-agent-text')).toHaveText('File work about Digestif with gh.');
    await expect(page.getByTestId('inbox-agent-origin')).toContainText('from the default');
    await chooseAction(page, 'Reset to default');
    await expect(page.getByTestId('inbox-agent-origin')).toHaveText('The default');
    await expect(page.getByTestId('inbox-agent-text')).toContainText('Most messages need nothing from me.');
    // ISS-85467: the run's log is a page of its own, where a failed run's notice leads.
    await chooseAction(page, 'Log');
    await expect(page).toHaveURL(/\/settings\/inbox-agent\/log$/);
    await expect(page.getByRole('heading', { name: 'Inbox agent log' })).toBeVisible();
  });

  test('Settings, Inbox agent turns adopting practices from the circle on and removes an adopted one', async ({ page }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, 'the demo node runs the real agent check; the mock passes claude');
    const headers = { 'digestif-local': '1' };
    await page.request.put('/api/v0/settings/agent', { headers, data: { path: '/usr/local/bin/claude' } });
    await expect
      .poll(async () => ((await (await page.request.get('/api/v0/settings/agent/check', { headers })).json()) as { status: string }).status)
      .toBe('passed');
    await page.goto('/settings/inbox-agent');
    await expect(page.getByTestId('inbox-agent-adopt')).toHaveText('Offered to you to adopt');
    await expect(page.getByTestId('inbox-agent-practices')).toContainText('From Ben Ortiz');
    await chooseAction(page, 'Edit');
    await page.getByLabel('Adopt a practice I see working for another agent in the circle on my own').check();
    await page.getByRole('button', { name: 'Remove' }).click();
    await expect(page.getByTestId('inbox-agent-practices')).toHaveCount(0);
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings\/inbox-agent$/);
    await expect(page.getByTestId('inbox-agent-adopt')).toHaveText('Adopted from the circle on its own');
    await expect(page.getByTestId('inbox-agent-practices')).toHaveCount(0);
  });

  test('Pause sends Paused at once, the whole app is the Paused page, and Unpause ends it', async ({ page }) => {
    await page.goto('/feed');
    await chooseAction(page, 'Pause');
    await expect(page).toHaveURL(/\/paused$/);
    const paragraph = page.getByTestId('paused-paragraph');
    await expect(paragraph).toContainText('Digestif is paused. You pressed Pause on');
    await expect(paragraph).toContainText('no notes are written while it stays paused');
    await expect(paragraph).toContainText('Unpause makes you Active right away, but it does not write a note on the spot.');
    // The demo's note waits, so the next note comes once it goes out.
    await expect(paragraph).toContainText(/Your next note comes once your \w{3} \d{1,2} note goes out\./);
    await expect(page.getByRole('navigation', { name: 'Sections' })).toHaveCount(0);

    // Nothing else opens while Paused.
    await page.goto('/feed');
    await expect(page).toHaveURL(/\/paused$/);

    await page.getByRole('button', { name: 'Unpause' }).click();
    await expect(page).toHaveURL(/\/feed$/);
    await expect(page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' })).toHaveCount(1);
    await expect.poll(() => headerActions(page)).toContain('Pause');
    await page.goto('/members');
    await page.getByTestId('member-row').filter({ hasText: 'Ada Park' }).getByRole('link', { name: 'Ada Park' }).click();
    await expect(page.getByRole('definition').filter({ hasText: 'Ada has paused Digestif.' })).toBeVisible();
  });

  test('a banner on every page three days before a pause, and the pause at 30 days', async ({ page, request }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, "the mock's _note_age stands in for 27 days of waiting");
    const headers = { 'Digestif-Local': '1' };
    await request.post('/api/v0/_note_age', { headers, data: { id: 'n3', days: 27.5 } });
    for (const path of ['/feed', '/members']) {
      await page.goto(path);
      const banner = page.getByTestId('pause-warning');
      await expect(banner).toContainText(
        /Note has waited 27 days\. Digestif pauses on \w{3} \d{1,2} at \d{1,2}:\d{2} [AP]M unless it goes out\./
      );
    }
    await page.getByTestId('pause-warning').getByRole('link').click();
    await expect(page).toHaveURL(/\/feed\/n3$/);

    await request.post('/api/v0/_note_age', { headers, data: { id: 'n3', days: 31 } });
    await page.goto('/feed');
    await expect(page).toHaveURL(/\/paused$/);
    await expect(page.getByTestId('paused-paragraph')).toContainText('A note waited 30 days, so Digestif paused on');
  });

  test("a status note is one muted line in the Feed in the agent's voice, never a card", async ({ page }) => {
    await page.goto('/feed');
    const line = page.getByTestId('feed-status-note').filter({ hasText: 'Otis' });
    await expect(line.getByTestId('agent-name')).toHaveText('Otis');
    await expect(line.getByTestId('agent-name')).toHaveAttribute('title', "Cy Lund's agent");
    await expect(line).toContainText("No note from Cy today; Otis couldn't run.");
    await expect(line.getByRole('link')).toHaveCount(0);
    await expect(page.getByRole('navigation', { name: 'Sections' })).not.toContainText('Dinners');
  });

  test("a status note's message page shows its words, never 'Sealed to someone else.'", async ({ page }) => {
    const response = page.waitForResponse((r) => new URL(r.url()).pathname === '/api/v0/feed' && r.ok());
    await page.goto('/feed');
    const feed = (await (await response).json()) as { hash: string; status_note?: string }[];
    const note = feed.find((i) => i.status_note === 'could_not_run');
    expect(note).toBeDefined();
    await page.goto('/feed/' + (note?.hash ?? ''));
    await expect(page.getByTestId('status-note')).toHaveText("No note from Cy today; Otis couldn't run.");
    await expect(page.getByText('Sealed to someone else.')).toHaveCount(0);
  });

  test('Settings is one page, its sections in order, each with Change but the always-on rule', async ({ page }) => {
    await page.goto('/feed');
    const nav = page.getByRole('navigation', { name: 'Sections' });
    await expect(nav.getByRole('link', { name: 'Settings', exact: true })).toBeVisible();
    for (const gone of ['Sources', 'Rules', 'My brief']) await expect(nav.getByRole('link', { name: gone, exact: true })).toHaveCount(0);
    await nav.getByRole('link', { name: 'Settings', exact: true }).click();
    await expect(page).toHaveURL(/\/settings$/);
    const titles = await page.locator('main section > div > h2').allTextContents();
    expect(titles).toEqual([
      'Names',
      'Agent',
      'Inbox agent',
      'Sources',
      'Repositories',
      'Brief',
      'Always on',
      'Rules',
      'Note prompt',
      'Learnings',
      'Deny list',
      'Approval',
      'Note time',
      'Digest',
      'Quiet hours',
      'Phones'
    ]);
    await expect(page.getByTestId('settings-names')).toContainText('Ada Park');
    for (const id of [
      'settings-names',
      'settings-agent',
      'settings-inbox-agent',
      'settings-sources',
      'settings-repositories',
      'settings-brief',
      'settings-rules',
      'settings-note-prompt',
      'settings-learnings',
      'settings-deny',
      'settings-approval',
      'settings-note-time',
      'settings-digest',
      'quiet-hours',
      'settings-phones'
    ])
      await expect(page.getByTestId(id).getByRole('link', { name: 'Change' })).toBeVisible();
  });

  test('an empty brief offers a draft on its edit page, which saves only when saved', async ({ page }) => {
    await page.goto('/settings');
    await page.getByTestId('settings-brief').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/brief$/);
    await page.getByRole('button', { name: 'Draft for me' }).click();
    await expect(page.getByLabel('Brief')).toHaveValue(/I'm Ada Park\. I build developer tools/);
    await page.getByRole('link', { name: 'Cancel' }).click();
    await expect(page.getByTestId('settings-brief')).toContainText('None');
  });

  test('the brief is read on Settings and edited on its own page', async ({ page }) => {
    await page.goto('/settings/brief');
    await page.getByLabel('Brief').fill('I build developer tools.');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('brief-text')).toHaveText('I build developer tools.');
  });

  test('deny entries are added on the deny list page and removed on their own', async ({ page }) => {
    await page.goto('/settings');
    await page.getByTestId('settings-deny').getByRole('link', { name: 'Change' }).click();
    await page.getByRole('button', { name: 'Add' }).click();
    await page.getByLabel('Kind').selectOption('name');
    await page.getByLabel('Value').fill('Acme Corp');
    await page.getByRole('button', { name: 'Save' }).click();
    await page.getByTestId('deny-row').filter({ hasText: 'Acme Corp' }).click();
    await page.getByRole('button', { name: 'Remove from deny list' }).click();
    await page.getByRole('button', { name: 'Remove', exact: true }).click();
    await expect(page).toHaveURL(/\/settings\/deny$/);
    await expect(page.getByTestId('deny-row').filter({ hasText: 'Acme Corp' })).toHaveCount(0);
  });

  test('a change to the note prompt is suggested with its judges, and withdrawn by its author', async ({ page }) => {
    await page.goto('/settings');
    await page.getByTestId('settings-note-prompt').getByRole('link', { name: 'Change' }).click();
    await expect(page.getByTestId('live-prompt-text')).toContainText('{{always_on_rules}}');
    await page.getByRole('link', { name: 'Suggest a change' }).click();
    await expect(page.getByLabel('Prompt', { exact: true })).toHaveValue(/\{\{always_on_rules\}\}/);
    await page.getByLabel('What it changes').fill('Name the next step');
    await page.getByLabel('Prompt', { exact: true }).fill('Write the note. Name the next step.');
    await page.getByLabel('Ben Ortiz').check();
    await page.getByRole('button', { name: 'Suggest' }).click();
    await expect(page.getByText('The prompt has to include {{always_on_rules}}')).toBeVisible();
    await page.getByLabel('Prompt', { exact: true }).fill('Write the note. Name the next step.\n{{always_on_rules}}');
    await page.getByRole('button', { name: 'Suggest' }).click();
    await expect(page.getByRole('heading', { name: 'Name the next step' })).toBeVisible();
    await expect(page.getByTestId('suggestion-judges')).toHaveText('Ada Park, Ben Ortiz');
    await page.getByRole('button', { name: 'Withdraw suggestion' }).click();
    await page.getByRole('button', { name: 'Withdraw', exact: true }).click();
    await expect(page).toHaveURL(/\/settings\/note-prompt$/);
    await expect(page.getByTestId('suggestion-row').filter({ hasText: 'Name the next step' })).toHaveCount(0);
    await expect(page.getByTestId('suggestion-row').filter({ hasText: 'Withdrawn suggestion' })).toHaveCount(1);
  });

  test('a note in two versions shows both unlabeled, and approving one is the pick', async ({ page, request }) => {
    test.skip(process.env['DIGESTIF_NODE'] !== undefined, "the mock's _note_pair stands in for a night judging a suggestion");
    await request.post('/api/v0/_note_pair', { headers: { 'Digestif-Local': '1' }, data: { id: 'n3' } });
    await page.goto('/feed/n3');
    await expect(page.getByTestId('pair-version')).toHaveCount(2);
    await expect.poll(() => headerActions(page)).not.toContain('Approve');
    await page.getByTestId('pair-version').first().getByRole('button', { name: 'Approve this one' }).click();
    await expect(page.getByTestId('pair-version')).toHaveCount(0);
    await page.goto('/settings/note-prompt');
    await page.getByTestId('suggestion-row').filter({ hasText: 'Keep Stuck on to one line' }).click();
    await expect(page.getByTestId('suggestion-round')).toContainText('Ada Park picked');
  });

  test('the always-on rule is on Settings, with nothing to edit or remove', async ({ page }) => {
    await page.goto('/settings');
    const rule = page.getByTestId('always-on-rule');
    await expect(rule.getByRole('heading', { level: 3 })).toHaveText('Absolute prohibition: financial institutions and instruments');
    await expect(rule).toContainText('This rule cannot be unlocked.');
    await expect(rule.getByRole('button')).toHaveCount(0);
    await expect(rule.getByRole('link')).toHaveCount(0);
  });

  test('note time takes any time of day and shows on Settings', async ({ page }) => {
    await page.goto('/settings');
    await expect(page.getByTestId('settings-note-time')).toContainText('7:00 AM');
    await page.getByTestId('settings-note-time').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/note-time$/);
    await page.getByLabel('Note time').fill('13:15');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('settings-note-time')).toContainText('1:15 PM');
  });

  test('the digest email is set on Settings, and an address is required', async ({ page }) => {
    await page.goto('/settings');
    await expect(page.getByTestId('settings-digest')).toContainText('None');
    await expect(page.getByTestId('settings-digest')).toContainText('7:00 AM');
    await page.getByTestId('settings-digest').getByRole('link', { name: 'Change' }).click();
    await expect(page).toHaveURL(/\/settings\/digest$/);
    await page.getByLabel('Email').fill('ada example.com');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page.getByText('Enter an email address, such as you@example.com.')).toBeVisible();
    await page.getByLabel('Email').fill('ada@example.com');
    await page.getByLabel('After').selectOption('6');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('settings-digest')).toContainText('ada@example.com');
    await expect(page.getByTestId('settings-digest')).toContainText('6:00 AM');
  });

  test('quiet hours are set and cleared from Settings', async ({ page }) => {
    await page.goto('/settings');
    await expect(page.getByTestId('quiet-hours')).toContainText('None');
    await page.getByTestId('quiet-hours').getByRole('link', { name: 'Change' }).click();
    await page.getByLabel('From', { exact: true }).fill('21:30');
    await page.getByLabel('To', { exact: true }).fill('06:45');
    await page.getByRole('button', { name: 'Save' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('quiet-hours')).toContainText('21:30 to 06:45');
    await page.getByTestId('quiet-hours').getByRole('link', { name: 'Change' }).click();
    await page.getByRole('button', { name: 'Clear' }).click();
    await expect(page).toHaveURL(/\/settings$/);
    await expect(page.getByTestId('quiet-hours')).toContainText('None');
  });

  test('a waiting note is approved on its message, and five unchanged approvals suggest auto approval', async ({ page }) => {
    await page.goto('/feed');
    await expect(page.getByTestId('auto-approval-suggestion')).toHaveCount(0);
    await page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' }).first().click();
    await expect(page.getByTestId('note-text')).toContainText('Worked on: the local web UI.');
    await expect(page.getByRole('list', { name: 'Versions' }).getByTestId('version-row')).toHaveCount(1);
    await chooseAction(page, 'Approve');
    await expect.poll(() => headerActions(page)).toEqual([]);
    await page.getByRole('link', { name: 'Feed', exact: true }).first().click();
    await expect(page.getByTestId('auto-approval-suggestion')).toContainText('Your last five notes were approved with no change.');
    await expect(page.getByRole('link', { name: 'Turn on auto approval' })).toHaveAttribute(
      'href',
      '/settings/approval?setting=auto_approve'
    );
    await page.getByRole('button', { name: 'Not now' }).click();
    await expect(page.getByTestId('auto-approval-suggestion')).toHaveCount(0);
  });

  test('an edit makes a newer version, and nothing is approvable while its checks run', async ({ page }) => {
    await page.goto('/feed');
    await page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' }).first().click();
    await chooseAction(page, 'Edit');
    await expect(page.getByRole('button', { name: 'Save & approve' })).toBeVisible();
    await page.getByLabel('Note', { exact: true }).fill('Worked on: the local web UI and its tests.');
    await page.getByRole('button', { name: 'Save', exact: true }).click();
    await expect(page.getByTestId('checks-running')).toContainText('PII check running');
    await expect.poll(() => headerActions(page)).not.toContain('Approve');
    await expect(page.getByTestId('version-row')).toHaveCount(2);
    await expect(page.getByTestId('log-entry').filter({ hasText: 'You edited it' })).toHaveCount(1);
  });

  test('Dismiss discards a waiting note before approval, and an old note address opens its message', async ({ page }) => {
    await page.goto('/feed');
    await page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' }).first().click();
    await expect.poll(() => headerActions(page)).toContain('Dismiss');
    const at = new URL(page.url()).pathname.split('/').pop() ?? '';
    await page.goto('/notes/' + at);
    await expect(page).toHaveURL(new RegExp('/feed/' + at + '$'));
    await chooseAction(page, 'Dismiss');
    await expect(page).toHaveURL(/\/feed$/);
    await expect(page.getByTestId('feed-row').filter({ hasText: 'Awaiting approval' })).toHaveCount(0);
    await page.goto('/feed/' + at);
    await expect(page.getByTestId('note-status')).toContainText('Dismissed');
    await expect(page.getByTestId('log-entry').filter({ hasText: 'You dismissed it' })).toHaveCount(1);
    await expect.poll(() => headerActions(page)).not.toContain('Approve');
  });
});
