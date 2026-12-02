import { createHash } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import type {
  Device,
  FeedItem,
  IdeaRow,
  Item,
  ItemSummary,
  Member,
  Message,
  NodeError,
  NodeStatus,
  Note,
  NotePrompt,
  Notes,
  QuestionSummary,
  Source,
  Suggestion,
  SuggestionSummary
} from '#generated/ai-digestif-digestif-node.ts';
import type { IdeaDetail } from '#lib/ideas.ts';
import { MockNode } from './node.ts';

const body = <T>(node: MockNode, method: string, path: string, payload?: unknown): T =>
  node.handle(method, '/api/v0/' + path, payload).body as T;

describe('mock node', () => {
  it('starts on first run with nothing selected', () => {
    const node = new MockNode();
    expect(body<NodeStatus>(node, 'GET', 'status').first_run).toBe(true);
    expect(body<Source[]>(node, 'GET', 'sources').every((s) => !s.selected)).toBe(true);
  });

  it('serves a version in the status, for the header (DIG-523)', () => {
    const node = new MockNode();
    expect(body<NodeStatus>(node, 'GET', 'status').version).toBe('1.2.3');
  });

  it('the mock leaves first run when its sources are saved', () => {
    const node = new MockNode();
    expect(node.handle('PUT', '/api/v0/sources', { selected: [] }).status).toBe(200);
    expect(body<NodeStatus>(node, 'GET', 'status').first_run).toBe(false);
  });

  it('adds a command source, refuses a relative program and a taken name, and removes only command sources', () => {
    const node = new MockNode();
    const add = (label: string, command: string[]) => node.handle('POST', '/api/v0/sources', { label, command });
    expect(add('Athena', ['athena']).status).toBe(422);
    expect(add('Athena', ['/usr/local/bin/athena', 'activity']).status).toBe(201);
    expect(add('athena', ['/bin/echo']).status).toBe(422);
    expect(body<Source[]>(node, 'GET', 'sources').find((s) => s.id === 'command-athena')?.selected).toBe(false);
    expect(node.handle('DELETE', '/api/v0/sources/git').status).toBe(422);
    expect(node.handle('DELETE', '/api/v0/sources/command-athena').status).toBe(200);
    expect(node.handle('DELETE', '/api/v0/sources/command-athena').status).toBe(404);
  });

  it('refuses a post the deny layer trips, naming the rule and not the text', () => {
    const node = new MockNode();
    const out = node.handle('POST', '/api/v0/messages', { text: 'see internal.example.com/x' });
    const m = out.body as Message;
    expect(out.status).toBe(201);
    expect(m.status).toBe('refused');
    expect(m.refused_rule).toBe('deny: domain');
    expect(m.text).toBeUndefined();
  });

  it('refuses a secret shape with no deny entry', () => {
    const node = new MockNode();
    const m = body<Message>(node, 'POST', 'messages', { text: 'key AKIAABCDEFGHIJKLMNOP' });
    expect(m.refused_rule).toBe('detector: secret shape');
  });

  it('pages notes, items, members and the deny list by cursor, as the node does (ISS-41988)', () => {
    const node = new MockNode();
    const ids = (path: string, idOf: (row: Record<string, string>) => string, key?: string): string[] => {
      const answered = body<unknown>(node, 'GET', path);
      const rows = (key === undefined ? answered : (answered as Record<string, unknown>)[key]) as Record<string, string>[];
      return rows.map(idOf);
    };
    const lists: [string, (row: Record<string, string>) => string, string | undefined][] = [
      ['notes', (r) => r['id'] ?? '', 'notes'],
      ['items', (r) => r['id'] ?? '', undefined],
      ['members', (r) => r['identity'] ?? '', undefined],
      ['rules/deny', (r) => r['id'] ?? '', undefined]
    ];
    for (const [path, idOf, key] of lists) {
      const full = ids(path, idOf, key);
      const walked: string[] = [];
      for (;;) {
        const cursor = walked.length === 0 ? '' : '&cursor=' + encodeURIComponent(walked[walked.length - 1] ?? '');
        const page = ids(path + '?limit=1' + cursor, idOf, key);
        if (page.length === 0) break;
        walked.push(...page);
      }
      expect(walked).toEqual(full);
      expect(node.handle('GET', '/api/v0/' + path + '?cursor=nope').status).toBe(422);
      expect(node.handle('GET', '/api/v0/' + path + '?limit=0').status).toBe(422);
    }
  });

  it('approves a waiting note and suggests auto approval after five unchanged', () => {
    const node = new MockNode();
    expect(body<Notes>(node, 'GET', 'notes').suggest_auto_approval).toBe(false);
    const n = body<Note>(node, 'GET', 'notes/n3');
    expect(n.can_approve).toBe(true);
    expect(node.handle('POST', '/api/v0/notes/n3/approve', { version_id: n.version?.id }).status).toBe(200);
    expect(body<Notes>(node, 'GET', 'notes').suggest_auto_approval).toBe(true);
    expect(node.handle('POST', '/api/v0/notes/n3/approve', { version_id: n.version?.id }).status).toBe(422);
    expect(node.handle('POST', '/api/v0/notes/suggestion/dismiss').status).toBe(204);
    expect(body<Notes>(node, 'GET', 'notes').suggest_auto_approval).toBe(false);
  });

  it('an edit makes a newer version whose checks run, and the page keeps the one being read', () => {
    const node = new MockNode();
    const n = body<Note>(node, 'GET', 'notes/n3');
    const out = node.handle('POST', '/api/v0/notes/n3/versions', {
      text: 'Worked on: the UI.',
      edited_version_id: n.version?.id,
      approve: false
    });
    expect(out.status).toBe(201);
    const after = out.body as Note;
    expect(after.version?.number).toBe(1);
    expect(after.newer_version_id).toBe('n3-v2');
    expect(after.can_approve).toBe(false);
    const v2 = body<Note>(node, 'GET', 'notes/n3?version=n3-v2').version;
    expect(v2?.checks.pii).toBe('running');
    expect(v2?.text).toBeUndefined();
  });

  it('keeps quiet hours on the rules and clears them', () => {
    const node = new MockNode();
    expect(node.handle('GET', '/api/v0/rules/quiet_hours').status).toBe(404);
    expect(node.handle('PUT', '/api/v0/rules/quiet_hours', { start: '7pm', end: '07:00' }).status).toBe(422);
    expect(node.handle('PUT', '/api/v0/rules/quiet_hours', { start: '22:00', end: '07:00' }).status).toBe(200);
    expect(body<{ quiet_hours?: { start: string } }>(node, 'GET', 'rules').quiet_hours?.start).toBe('22:00');
    expect(node.handle('DELETE', '/api/v0/rules/quiet_hours').status).toBe(204);
    expect(node.handle('GET', '/api/v0/rules/quiet_hours').status).toBe(404);
  });

  it('lists a revoked member after Onboarding, and leaves them out of search (DES-376)', () => {
    const node = new MockNode();
    const gone = node.store.members.find((m) => m.identity !== node.store.self && m.stage === 'active');
    expect(gone).toBeDefined();
    if (gone === undefined) return;
    gone.status = 'revoked' as Member['status'];
    const rows = body<Member[]>(node, 'GET', 'members');
    expect(rows[rows.length - 1]?.identity).toBe(gone.identity);
    expect(rows[rows.length - 1]?.status).toBe('revoked');
    const found = body<{ members: Member[] }>(node, 'GET', 'search?q=' + encodeURIComponent(gone.name)).members;
    expect(found.map((m) => m.identity)).not.toContain(gone.identity);
  });

  it('will not let a member mute themselves', () => {
    const node = new MockNode();
    expect(node.handle('PUT', '/api/v0/members/' + encodeURIComponent(node.store.self) + '/mute', { muted: true }).status).toBe(422);
  });

  it('pairs a phone from a well-formed code and refuses a mistyped one', () => {
    const node = new MockNode();
    const keys = Buffer.alloc(64 + 1216, 7);
    const code = 'p2.' + keys.toString('base64url') + '.' + createHash('sha256').update(keys).digest().subarray(0, 3).toString('base64url');
    const old = Buffer.alloc(64, 7);
    const p1 = 'p1.' + old.toString('base64url') + '.' + createHash('sha256').update(old).digest().subarray(0, 3).toString('base64url');
    const phrase = Array.from({ length: 24 }, () => 'abandon').join(' ');
    const bad = node.handle('POST', '/api/v0/phones', { pairing_code: code.slice(0, -1) + 'A', recovery_phrase: phrase });
    expect(bad.status).toBe(422);
    expect((bad.body as NodeError[])[0]?.field).toBe('pairing_code');
    const older = node.handle('POST', '/api/v0/phones', { pairing_code: p1, recovery_phrase: phrase });
    expect(older.status).toBe(422);
    expect((older.body as NodeError[])[0]?.message).toMatch(/older phone app/);
    const out = node.handle('POST', '/api/v0/phones', { pairing_code: code, recovery_phrase: phrase });
    expect(out.status).toBe(201);
    const device = out.body as Device;
    const me = body<Member[]>(node, 'GET', 'members').find((m) => m.is_self);
    expect(me).toBeDefined();
    const member = body<Member>(node, 'GET', 'members/' + encodeURIComponent(me?.identity ?? ''));
    expect(member.devices.map((d) => d.key)).toContain(device.key);
  });

  it('reads the member this node is, and a thread by its key whatever its age (DIG-225)', () => {
    const node = new MockNode();
    const self = body<Member>(node, 'GET', 'members/self');
    expect(self.is_self).toBe(true);
    expect(self.identity).toBe(node.store.self);
    const note = body<Message>(node, 'POST', 'messages', { text: 'Hosting dinner 3.' });
    const reply = body<Message>(node, 'POST', 'messages', { text: 'I can come.', reply_to: note.hash });
    const thread = body<FeedItem[]>(node, 'GET', 'feed/threads/' + encodeURIComponent(note.hash));
    expect(thread.map((m) => m.hash)).toEqual([note.hash, reply.hash]);
    expect(thread.map((m) => m.created_at)).toEqual(thread.map((m) => m.created_at).sort());
    expect(node.handle('GET', '/api/v0/feed/threads/nothing').status).toBe(404);
    const items = [
      ...body<ItemSummary[]>(node, 'GET', 'items?limit=200'),
      ...body<ItemSummary[]>(node, 'GET', 'items?limit=200&state=others&state=archived')
    ];
    for (const item of items) {
      const key = item.about ?? item.id;
      expect(body<ItemSummary[]>(node, 'GET', 'items/threads/' + encodeURIComponent(key)).map((i) => i.id)).toContain(item.id);
    }
  });

  it('serves the note prompt and its suggestions, refuses a suggestion without the rules placeholder, and withdraws only a judging one of its own', () => {
    const node = new MockNode();
    const np = body<NotePrompt>(node, 'GET', 'note_prompt');
    expect(np.adoption?.author.name).toBe('Ben Ortiz');
    expect(np.running?.change).toBe('Keep Stuck on to one line');
    expect(body<SuggestionSummary[]>(node, 'GET', 'suggestions').map((r) => r.status)).toEqual(['judging', 'adopted']);
    expect(node.handle('POST', '/api/v0/suggestions', { text: 'No placeholder', change: 'x' }).status).toBe(422);
    expect(node.handle('POST', '/api/v0/suggestions', { text: np.text, change: 'x' }).status).toBe(422);
    const made = node.handle('POST', '/api/v0/suggestions', {
      text: 'Shorter. {{always_on_rules}}',
      change: 'Shorter',
      judges: [np.adoption!.author.identity]
    });
    expect(made.status).toBe(201);
    const s = made.body as Suggestion;
    expect(s.judges.map((j) => j.name)).toEqual(['Ada Park', 'Ben Ortiz']);
    expect(s.running).toBe(false);
    const path = (h: string): string => 'suggestions/' + encodeURIComponent(h);
    expect(node.handle('DELETE', '/api/v0/' + path(np.adoption!.suggestion)).status).toBe(422);
    expect(node.handle('DELETE', '/api/v0/' + path(np.running!.hash)).status).toBe(204);
    expect(body<NotePrompt>(node, 'GET', 'note_prompt').running?.hash).toBe(s.hash);
  });

  it('a note in two versions approves either one, and the pick is recorded on the suggestion', () => {
    const node = new MockNode();
    const running = body<NotePrompt>(node, 'GET', 'note_prompt').running!;
    expect(node.handle('POST', '/api/v0/_note_pair', { id: 'n3' }).status).toBe(204);
    const n = body<Note>(node, 'GET', 'notes/n3');
    expect(n.pair?.length).toBe(2);
    expect(n.can_approve).toBe(true);
    const first = n.pair![0]!;
    expect(node.handle('POST', '/api/v0/notes/n3/approve', { version_id: first.id }).status).toBe(200);
    const after = body<Suggestion>(node, 'GET', 'suggestions/' + encodeURIComponent(running.hash));
    expect(after.rounds[0]?.picks.length).toBe(2);
    expect(after.rounds[0]?.result).toBeDefined();
  });
  it('keeps the Inbox: a draft edited keeps the agent words, is sent, and a question is answered or set aside (DES-51007)', () => {
    const node = new MockNode();
    const rows = body<ItemSummary[]>(node, 'GET', 'items');
    expect(rows.slice(0, 3).every((r) => r.status === 'draft' || r.status === 'new')).toBe(true);
    const count = (): number | undefined => body<NodeStatus>(node, 'GET', 'status').inbox;
    const before = count() ?? 0;

    const edited = body<Item>(node, 'PUT', 'items/itm-intro', { title: 'Ben, meet Cy', detail: 'Mine now.' });
    expect(edited.drafted?.title).toBe('Introduce Ben to Cy about clock testing');
    expect(body<Item>(node, 'PUT', 'items/itm-intro', { title: 'Ben, meet Cy again', detail: '' }).drafted?.title).toBe(
      'Introduce Ben to Cy about clock testing'
    );
    expect(node.handle('POST', '/api/v0/items/itm-intro/send').status).toBe(201);
    expect(node.handle('PUT', '/api/v0/items/itm-intro', { title: 'x', detail: '' }).status).toBe(422);
    expect(count()).toBe(before - 1);

    expect(body<Item>(node, 'POST', 'items/itm-question/read').status).toBe('read');
    expect(node.handle('POST', '/api/v0/items/itm-question/answers', { text: '  ' }).status).toBe(422);
    const answered = body<Item>(node, 'POST', 'items/itm-question/answers', { text: 'Hold out a whole vendor.' });
    expect([answered.status, answered.done, answered.answers.length]).toEqual(['read', 'answered', 3]);
    expect(node.handle('POST', '/api/v0/items/itm-mine/not_for_me').status).toBe(422);

    const reopened = body<Item>(node, 'PUT', 'items/itm-mine/close', { closed: false });
    expect([reopened.closed, reopened.closes.length]).toEqual([false, 2]);
    const closed = body<Item>(node, 'PUT', 'items/itm-mine/close', { closed: true, answer: reopened.answers[1]?.hash });
    expect([closed.close?.voice, closed.close?.answer, closed.closes.at(-1)?.voice]).toEqual([
      'person',
      reopened.answers[1]?.hash,
      'agent'
    ]);
  });

  it("leaves the member's own sent items out of the Inbox until someone else acts on them (ISS-64736)", () => {
    const node = new MockNode();
    const ids = body<ItemSummary[]>(node, 'GET', 'items').map((r) => r.id);
    expect(ids).not.toContain('itm-asked');
    expect(ids).toContain('itm-mine');
    expect(ids).toContain('itm-intro');
    expect(ids).toContain('itm-work');
    expect(body<Item>(node, 'GET', 'items/itm-asked').title).toContain('relay region');
  });

  it("reads Waiting on others, the member's own unanswered items, past what the Inbox leaves out, the Archive, and filters kinds by subject (ISS-86956, ISS-88476)", () => {
    const node = new MockNode();
    const ids = (q: string): string[] => body<ItemSummary[]>(node, 'GET', 'items?' + q).map((r) => r.id);
    expect(ids('state=others')).toContain('itm-asked');
    expect(ids('state=you&state=archived')).not.toContain('itm-asked');
    expect(ids('state=archived')).toContain('itm-done');
    expect(ids('state=done')).toContain('itm-done');
    expect(ids('')).not.toContain('itm-done');
    expect(ids('state=others&subject=note_question')).toContain('itm-asked');
    expect(ids('state=others&kind=question')).not.toContain('itm-asked');
    expect(node.handle('GET', '/api/v0/items?state=later').status).toBe(422);
  });

  it('keeps a choice in Waiting on others after a reply alone, and a pick ends it (DIG-535)', () => {
    const node = new MockNode();
    const x = node.items.items.find((i) => i.id === 'itm-asked');
    const cy = body<Member[]>(node, 'GET', 'members').find((m) => m.identity !== x?.author.identity);
    if (x === undefined || cy === undefined) throw new Error('seed missing');
    Object.assign(x, {
      kind: 'choice',
      options: [
        { id: 'yes', label: 'Yes', recommended: false },
        { id: 'no', label: 'No', recommended: true }
      ],
      default_option: 'no'
    });
    const waiting = (): Item['waiting'] => body<Item>(node, 'GET', 'items/itm-asked').waiting;
    expect(waiting()?.on).toBe('others');
    x.answers.push({
      hash: 'sha256:' + 'b'.repeat(64),
      author: cy,
      voice: 'person',
      text: 'Maybe.',
      created_at: new Date().toISOString()
    } as Item['answers'][number]);
    expect(waiting()?.on).toBe('others');
    expect(body<ItemSummary[]>(node, 'GET', 'items?state=others').map((r) => r.id)).toContain('itm-asked');
    x.picks.push({ member: cy, option_id: 'yes', picked_at: new Date().toISOString() });
    expect(waiting()).toBeUndefined();
  });

  it('archives an item, moves it back, marks it unread, and takes a reply on a notice (ISS-88476)', () => {
    const node = new MockNode();
    const ids = (q: string): string[] => body<ItemSummary[]>(node, 'GET', 'items?' + q).map((r) => r.id);
    const archived = body<Item>(node, 'POST', 'items/itm-cy-notice/archive');
    expect(archived.archived_at).toBeDefined();
    expect(ids('')).not.toContain('itm-cy-notice');
    expect(ids('state=archived')).toContain('itm-cy-notice');
    expect(body<Item>(node, 'DELETE', 'items/itm-cy-notice/archive').archived_at).toBeUndefined();
    expect(ids('')).toContain('itm-cy-notice');
    body<Item>(node, 'POST', 'items/itm-cy-notice/read');
    expect(body<Item>(node, 'POST', 'items/itm-cy-notice/unread').status).toBe('new');
    const replied = body<Item>(node, 'POST', 'items/itm-cy-notice/answers', { text: 'Glad to meet.' });
    expect([replied.answers.length, replied.done]).toEqual([1, undefined]);
    const toSelf = node.handle('POST', '/api/v0/items/itm-work/answers', { text: 'A note to myself.' });
    expect(toSelf.status).toBe(422);
    expect(JSON.stringify(toSelf.body)).toContain('to_self');
  });

  it('refuses an answer on a closed question, and takes a reply on a closed choice', () => {
    const node = new MockNode();
    const refused = node.handle('POST', '/api/v0/items/itm-done/answers', { text: 'We do.' });
    expect(refused.status).toBe(422);
    expect(JSON.stringify(refused.body)).toContain('closed');
    expect(body<Item>(node, 'GET', 'items/itm-done').answers).toHaveLength(0);
    // A pick closes a choice to one member, and a pick carries no text, so a reply explains it.
    body<Item>(node, 'POST', 'items/itm-behavior/picks', { option_id: 'not_now' });
    const closed = body<Item>(node, 'GET', 'items/itm-behavior');
    expect(closed.closed).toBe(true);
    const replied = node.handle('POST', '/api/v0/items/itm-behavior/answers', { text: 'Not until Monday.' });
    expect(replied.status).toBe(201);
    expect((replied.body as Item).closed).toBe(true);
  });

  it('writes a New item as a draft or sends it, refusing an intro that does not name two', () => {
    const node = new MockNode();
    const draft = body<Item>(node, 'POST', 'items', { kind: 'question', circle: true, title: 'Sharded D1?', detail: '', send: false });
    expect([draft.status, draft.to.circle]).toEqual(['draft', true]);
    expect(node.handle('POST', '/api/v0/items', { kind: 'question', circle: true, title: ' ', detail: '', send: true }).status).toBe(422);
    const ben = body<Member[]>(node, 'GET', 'members').find((m) => m.name === 'Ben Ortiz');
    const intro = { kind: 'notice', subject: 'intro', circle: false, members: [ben?.identity], title: 'Meet', detail: '', send: true };
    expect(node.handle('POST', '/api/v0/items', intro).status).toBe(422);
    expect(node.handle('POST', '/api/v0/items', { ...intro, subject: 'work' }).status).toBe(422);
    expect(
      node.handle('POST', '/api/v0/items', {
        kind: 'question',
        circle: true,
        title: 'notes at internal.example.com',
        detail: '',
        send: true
      }).status
    ).toBe(422);
  });

  describe('GET /ideas (DIG-904)', () => {
    const enc = encodeURIComponent;
    const list = (node: MockNode, q = ''): IdeaRow[] => body<IdeaRow[]>(node, 'GET', 'ideas?' + q);
    const memberId = (node: MockNode, first: string): string => node.store.members.find((m) => m.name.startsWith(first))?.identity ?? '';
    const refused = (node: MockNode, q: string): NodeError[] => {
      const out = node.handle('GET', '/api/v0/ideas?' + q);
      expect(out.status).toBe(422);
      return out.body as NodeError[];
    };

    it('mock ideas list', () => {
      const node = new MockNode();
      const all = list(node, 'limit=200');
      // More than 25, by several authors, counts from 0 up, one adopted by the viewer, one with a retracted source.
      expect(all.length).toBeGreaterThan(25);
      expect(new Set(all.map((r) => r.author.identity)).size).toBeGreaterThan(3);
      expect(all.some((r) => r.adoptions === 0)).toBe(true);
      expect(Math.max(...all.map((r) => r.adoptions))).toBeGreaterThan(2);
      expect(all.some((r) => r.you_adopted)).toBe(true);
      expect(all.some((r) => r.source_retracted)).toBe(true);

      // Newest by default, 25 a page.
      const first = list(node);
      expect(first).toHaveLength(25);
      expect(first.map((r) => r.appeared_at)).toEqual(first.map((r) => r.appeared_at).sort().reverse());
      expect(list(node, 'sort=newest')).toEqual(first);

      // Most adopted: the count falls, the newest first among equals.
      const most = list(node, 'sort=most_adopted&limit=200');
      expect(most.map((r) => r.adoptions)).toEqual(most.map((r) => r.adoptions).sort((a, b) => b - a));
      expect(most[0]?.adoptions).toBeGreaterThan(2);
      for (let i = 1; i < most.length; i++) {
        if (most[i]?.adoptions === most[i - 1]?.adoptions) expect(most[i]!.appeared_at < most[i - 1]!.appeared_at).toBe(true);
      }

      // Paging by the cursor of the last row walks every idea once, for either sort.
      for (const sort of ['newest', 'most_adopted']) {
        const keys: string[] = [];
        let cursor = '';
        for (let n = 0; n < 10; n++) {
          const rows = list(node, 'sort=' + sort + '&limit=7' + (cursor === '' ? '' : '&cursor=' + enc(cursor)));
          if (rows.length === 0) break;
          keys.push(...rows.map((r) => r.key));
          cursor = rows[rows.length - 1]!.cursor;
        }
        expect(keys).toEqual((sort === 'newest' ? all : most).map((r) => r.key));
      }

      // The filters: an author, an adopter, both (AND).
      const ben = memberId(node, 'Ben');
      const cy = memberId(node, 'Cy');
      const byBen = list(node, 'limit=200&author=' + enc(ben));
      expect(byBen.length).toBeGreaterThan(0);
      expect(byBen.every((r) => r.author.identity === ben)).toBe(true);
      expect(byBen).toEqual(all.filter((r) => r.author.identity === ben));
      const byCy = node.ideas.filter((x) => x.adopters.includes(cy)).map((x) => x.key);
      expect(list(node, 'limit=200&adopter=' + enc(cy)).map((r) => r.key).sort()).toEqual(byCy.sort());
      expect(byCy.length).toBeGreaterThan(0);
      const both = list(node, 'limit=200&author=' + enc(ben) + '&adopter=' + enc(cy));
      expect(both.map((r) => r.key)).toEqual(byBen.filter((r) => node.ideas.find((x) => x.key === r.key)?.adopters.includes(cy)).map((r) => r.key));
      expect(list(node, 'adopter=' + enc(node.store.self)).every((r) => r.you_adopted)).toBe(true);

      // Answers 422 naming the field: a sort, a member the node does not know, a limit, a cursor (also one of the other sort).
      expect(refused(node, 'sort=oldest')[0]?.field).toBe('sort');
      expect(refused(node, 'author=ed25519:nobody')[0]?.field).toBe('author');
      expect(refused(node, 'adopter=ed25519:nobody')[0]?.field).toBe('adopter');
      for (const limit of ['0', '201', 'x', '1.5']) expect(refused(node, 'limit=' + limit)[0]?.field).toBe('limit');
      expect(refused(node, 'cursor=zz')[0]?.field).toBe('cursor');
      expect(refused(node, 'sort=most_adopted&cursor=' + enc(first[0]!.cursor))[0]?.field).toBe('cursor');
      expect(list(node, 'author=&adopter=&sort=&cursor=&limit=')).toEqual(first);
    });
  });

  describe('GET /ideas/:key (DIG-817)', () => {
    const detail = (node: MockNode, key: string): IdeaDetail => body<IdeaDetail>(node, 'GET', 'ideas/' + key);

    it('mock idea detail', () => {
      const node = new MockNode();
      const me = node.store.self;
      const mockOf = (key: string) => node.ideas.find((x) => x.key === key)!;
      const byAuthor = node.ideas.find((x) => x.author.identity === me && x.adopters.length > 0 && x.source_held && !x.source_retracted)!;
      const byAdopter = node.ideas.find((x) => x.author.identity !== me && x.adopters.includes(me) && !x.source_retracted)!;
      const byThird = node.ideas.find((x) => x.author.identity !== me && !x.adopters.includes(me) && x.adopters.length > 0 && !x.source_retracted)!;

      // The author: every adopter with how and when, the tracker link on the work ones only, no agent record.
      const a = detail(node, byAuthor.key);
      expect(a.key).toBe(byAuthor.key);
      expect(a.adoptions.map((x) => x.member.identity)).toEqual(byAuthor.adopters);
      expect(a.adoptions.every((x) => x.how === 'as_work' || x.how === 'as_how_agent_works')).toBe(true);
      expect(a.adoptions.some((x) => x.link !== undefined)).toBe(true);
      expect(a.adoptions.every((x) => (x.link !== undefined) === (x.how === 'as_work'))).toBe(true);
      expect(a.adoptions.every((x) => x.at !== '' && x.credit_item_id !== undefined)).toBe(true);
      expect(a.your_agent).toBeUndefined();
      expect(a.you_adopted).toBe(false);
      expect(a.source?.quote).toBe(a.quote);
      expect(a.quote).toBe(byAuthor.title);

      // An adopter: the same adopters, no link anywhere, and their own agent record, the same how and time as their row.
      const b = detail(node, byAdopter.key);
      expect(b.you_adopted).toBe(true);
      expect(b.adoptions.map((x) => x.member.identity)).toEqual(byAdopter.adopters);
      expect(b.adoptions.every((x) => x.link === undefined)).toBe(true);
      expect(b.your_agent?.link).toBeUndefined();
      const own = b.adoptions.find((x) => x.member.identity === me)!;
      expect({ how: b.your_agent?.how, at: b.your_agent?.at }).toEqual({ how: own.how, at: own.at });

      // A third reader: the same blocks without a link and without the agent record.
      const c = detail(node, byThird.key);
      expect(c.adoptions.length).toBe(byThird.adopters.length);
      expect(c.adoptions.every((x) => x.link === undefined)).toBe(true);
      expect(c.your_agent).toBeUndefined();

      // Related: the other ideas of the same note, each naming the other; none for an idea alone on its note.
      const [first, second] = [node.ideas[1]!, node.ideas[2]!];
      expect(first.adopters.length).toBeGreaterThan(0);
      expect(second.adopters.length).toBeGreaterThan(0);
      expect(detail(node, first.key).related).toEqual([second.key]);
      expect(detail(node, second.key).related).toEqual([first.key]);
      expect(a.related).toEqual([]);

      // A retracted source has no title, quote or paragraph; a note not held has none either but keeps its title and quote.
      const retracted = detail(node, node.ideas.find((x) => x.source_retracted)!.key);
      expect(retracted.source_retracted).toBe(true);
      expect([retracted.title, retracted.quote, retracted.source]).toEqual(['', undefined, undefined]);
      expect(retracted.adoptions.length).toBeGreaterThan(0);
      const unheld = mockOf(node.ideas.find((x) => !x.source_held)!.key);
      const u = detail(node, unheld.key);
      expect([u.source, u.title, u.quote]).toEqual([undefined, unheld.title, unheld.title]);

      // An unknown key, and a key with no counted adoption, are the same 404 as the node's, and an uncounted idea is never related.
      const missing = node.handle('GET', '/api/v0/ideas/NOSUCHKEY');
      expect(missing.status).toBe(404);
      expect((missing.body as NodeError[])[0]?.code).toBe('not_found');
      const none = node.ideas.find((x) => x.adopters.length === 0)!;
      expect(node.handle('GET', '/api/v0/ideas/' + none.key)).toEqual(missing);
      none.about = first.about;
      expect(detail(node, first.key).related).toEqual([second.key]);
    });
  });

  describe('GET /questions (DIG-798)', () => {
    const ids = (node: MockNode, q = ''): string[] => body<QuestionSummary[]>(node, 'GET', 'questions?' + q).map((r) => r.id);
    const at = (node: MockNode, id: string): string => node.items.items.find((i) => i.id === id)?.created_at ?? '';
    const memberId = (node: MockNode, first: string): string => node.store.members.find((m) => m.name.startsWith(first))?.identity ?? '';
    const enc = encodeURIComponent;
    const newestFirst = [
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

    it('mock questions readable set', () => {
      const node = new MockNode();
      // Own, circle, named, agent, closed, a revoked member's: all in, newest first, one row each. Ben's question to Cy alone,
      // the notices and the choice are out.
      expect(ids(node)).toEqual(newestFirst);
      expect(ids(node)).not.toContain('itm-q-private');
      const rows = body<QuestionSummary[]>(node, 'GET', 'questions');
      expect(rows.map((r) => r.created_at)).toEqual(rows.map((r) => r.created_at).sort().reverse());
      const by = (id: string) => rows.find((r) => r.id === id);
      expect(by('itm-q-revoked')?.author.name).toBe('Gus Vane');
      expect(by('itm-question')?.voice).toBe('agent');
      expect(by('itm-q-named')?.to.members.map((m) => m.name)).toEqual(['Ada Park']);
      // Closed by a close, by none (the clock), and open.
      expect([by('itm-mine')?.closed, by('itm-q-closed-bare')?.closed, by('itm-q-clock')?.closed, by('itm-asked')?.closed]).toEqual([
        true,
        true,
        true,
        false
      ]);
      // A passed clock deadline reads closed, though nothing stored says so.
      const open = node.items.items.find((i) => i.id === 'itm-q-clock');
      if (open === undefined) throw new Error('seed missing');
      open.closed = false;
      expect(body<QuestionSummary[]>(node, 'GET', 'questions').find((r) => r.id === 'itm-q-clock')?.closed).toBe(true);
      // One that was never sent is out.
      const asked = node.items.items.find((i) => i.id === 'itm-asked');
      if (asked === undefined) throw new Error('seed missing');
      delete asked.sent_at;
      expect(ids(node)).not.toContain('itm-asked');
    });

    it('mock questions filters', () => {
      const node = new MockNode();
      const ben = memberId(node, 'Ben');
      const cy = memberId(node, 'Cy');
      const dee = memberId(node, 'Dee');
      const gus = 'ed25519:' + 'gus'.padEnd(43, 'x');
      const only = (want: string[], q: string): void => expect(ids(node, q)).toEqual(newestFirst.filter((i) => want.includes(i)));
      only(['itm-question'], 'asker=' + enc(ben));
      only(['itm-question', 'itm-asked', 'itm-mine', 'itm-q-clock'], 'voice=agent');
      only(['itm-q-named', 'itm-q-own-named', 'itm-q-closed-bare', 'itm-q-late', 'itm-done', 'itm-q-revoked'], 'voice=person');
      // The late answer by Dee counts, and so does the one on a question she never wrote.
      only(['itm-question', 'itm-q-closed-bare', 'itm-q-late'], 'answerer=' + enc(dee));
      // A revoked member's identity is known.
      only(['itm-q-revoked'], 'asker=' + enc(gus));
      only(['itm-q-revoked'], 'asker=' + enc(gus) + '&voice=person&answerer=' + enc(memberId(node, 'Ben')));
      // The range is half open: since in, until out.
      only(['itm-asked'], 'since=' + enc(at(node, 'itm-asked')) + '&until=' + enc(at(node, 'itm-question')));
      only(['itm-asked'], 'since=' + enc(at(node, 'itm-asked')) + '&until=' + enc(at(node, 'itm-question')) + '&voice=agent');
      expect(ids(node, 'until=' + enc(at(node, 'itm-question')))).not.toContain('itm-question');
      expect(ids(node, 'since=' + enc(at(node, 'itm-question')))).toEqual(['itm-question']);
      // An offset reads as an instant.
      const off = at(node, 'itm-q-named').replace('Z', '+00:00');
      expect(ids(node, 'since=' + enc(off))).toEqual(newestFirst.slice(0, 3));
      // Between filters AND, among the values of one OR.
      only(['itm-question', 'itm-q-named'], 'asker=' + enc(ben) + '&asker=' + enc(cy));
      only(['itm-question'], 'asker=' + enc(ben) + '&asker=' + enc(cy) + '&voice=agent');
      // The member's own questions and Cy's, whatever the voice.
      only(
        ['itm-asked', 'itm-q-named', 'itm-q-own-named', 'itm-q-closed-bare', 'itm-mine', 'itm-q-late', 'itm-q-clock'],
        'voice=agent&voice=person&asker=' + enc(cy) + '&asker=' + enc(memberId(node, 'Ada'))
      );
      only([], 'asker=' + enc(ben) + '&voice=person');
      only(
        ['itm-question', 'itm-q-own-named', 'itm-q-closed-bare', 'itm-mine', 'itm-q-late', 'itm-q-revoked'],
        'answerer=' + enc(dee) + '&answerer=' + enc(cy) + '&answerer=' + enc(ben)
      );
      // An empty value is no value.
      expect(ids(node, 'asker=&voice=&answerer=&since=&until=')).toEqual(newestFirst);
      // A cursor and a limit page the filtered list, with nothing skipped or repeated.
      const walked: string[] = [];
      for (;;) {
        const cursor = walked.length === 0 ? '' : '&cursor=' + enc(walked[walked.length - 1] ?? '');
        const page = ids(node, 'voice=person&limit=2' + cursor);
        if (page.length === 0) break;
        walked.push(...page);
      }
      expect(walked).toEqual(ids(node, 'voice=person'));
    });

    it('mock questions counts', () => {
      const node = new MockNode();
      const rows = body<QuestionSummary[]>(node, 'GET', 'questions');
      for (const r of rows) expect(r.answer_count).toBe(body<Item>(node, 'GET', 'items/' + r.id).answers.length);
      const by = (id: string) => rows.find((r) => r.id === id);
      // A question with no answers, and one with a late one: signed after its close, still counted.
      expect([by('itm-asked')?.answer_count, by('itm-asked')?.answerers, by('itm-asked')?.last_answer_at]).toEqual([0, [], undefined]);
      const late = node.items.items.find((i) => i.id === 'itm-q-late');
      expect(Date.parse(late?.answers[1]?.created_at ?? '')).toBeGreaterThan(Date.parse(late?.close?.at ?? ''));
      expect(by('itm-q-late')?.answer_count).toBe(2);
      expect(by('itm-q-late')?.answerers.map((m) => m.name)).toEqual(['Ben Ortiz', 'Dee Rao']);
      expect(by('itm-q-late')?.last_answer_at).toBe(late?.answers[1]?.created_at);
      // A closed question with an answer named says who unblocked it; one with none says nothing.
      expect(by('itm-mine')?.unblocked_by?.name).toBe('Ben Ortiz');
      expect(by('itm-q-closed-bare')?.unblocked_by).toBeUndefined();
      // An answer sent now joins the count.
      body<Item>(node, 'POST', 'items/itm-question/answers', { text: 'Hold out a whole vendor.' });
      expect(body<QuestionSummary[]>(node, 'GET', 'questions').find((r) => r.id === 'itm-question')?.answer_count).toBe(3);
    });

    it('mock questions 422', () => {
      const node = new MockNode();
      const field = (q: string): [number, string | undefined] => {
        const out = node.handle('GET', '/api/v0/questions?' + q);
        return [out.status, (out.body as NodeError[])[0]?.field];
      };
      const ben = enc(memberId(node, 'Ben'));
      const bad: [string, string][] = [
        ['asker=ed25519:nobody', 'asker'],
        ['asker=' + ben + '&asker=ed25519:nobody', 'asker'],
        ['answerer=ed25519:nobody', 'answerer'],
        ['voice=robot', 'voice'],
        ['voice=node', 'voice'],
        ['voice=person&voice=robot', 'voice'],
        ['since=2025-03-10T00:00:00', 'since'],
        ['since=2025-03-10', 'since'],
        ['since=yesterday', 'since'],
        ['until=2025-03-10T00:00:00', 'until'],
        ['until=not-a-time', 'until'],
        ['since=2025-03-11T00:00:00Z&until=2025-03-10T00:00:00Z', 'since'],
        ['since=2025-03-10T00:00:00Z&until=2025-03-10T00:00:00Z', 'since'],
        ['since=' + enc('2025-03-10T05:00:00+05:00') + '&until=' + enc('2025-03-10T00:00:00Z'), 'since'],
        ['limit=0', 'limit'],
        ['limit=201', 'limit'],
        ['limit=many', 'limit'],
        ['cursor=nope', 'cursor']
      ];
      for (const [q, want] of bad) expect([q, ...field(q)]).toEqual([q, 422, want]);
      for (const q of ['since=' + enc('2025-03-10T00:00:00+05:30'), 'until=' + enc('2025-03-10T00:00:00.5-05:00'), 'asker=' + ben + '&asker=', 'limit=200'])
        expect([q, field(q)[0]]).toEqual([q, 200]);
    });
  });

  it('refuses a run asked for now while a note waits or writing is paused, as the node does (DIG-212)', () => {
    const node = new MockNode();
    const run = () => node.handle('POST', '/api/v0/notes/runs');
    // A pending first note is written again whatever the fixture holds (ISS-48141).
    node.handle('POST', '/api/v0/_first_note', { progress: { state: 'stopped', sources: [] } });
    expect(run().status).toBe(202);
    node.handle('POST', '/api/v0/_first_note', { note: 'n3' });
    expect((run().body as NodeError[])[0]?.code).toBe('note_waiting');
    expect(node.handle('POST', '/api/v0/notes/n3/dismiss').status).toBeLessThan(300);
    expect(run().status).toBe(202);
    expect(node.handle('POST', '/api/v0/paused').status).toBeLessThan(300);
    expect((run().body as NodeError[])[0]?.code).toBe('paused');
  });
});
