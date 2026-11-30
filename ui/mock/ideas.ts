// The mock node's ideas (DIG-904): the fixtures and GET /ideas, as the node's Idea_list answers it
// (node/web/api.ml Idea_list, node/web/ideas.ml). Made-up members only.
import { IdeaSort, type IdeaRow, type Member, type MemberRef, type NodeError } from '#generated/ai-digestif-digestif-node.ts';
import type { IdeaDetail, IdeaRecord } from '#lib/ideas.ts';
import type { MockResponse } from './node.ts';

/** An idea as the mock keeps it: the row's fields, and who adopted it (the row shows only how many and whether the viewer did). */
export interface MockIdea {
  key: string;
  title: string;
  author: MemberRef;
  about: string;
  appeared_at: string;
  adopters: string[];
  source_retracted: boolean;
  /** Whether this node holds the source's text: when not, the detail has no paragraph and the note cannot be opened. */
  source_held: boolean;
}

const err = (code: string, message: string): MockResponse => ({
  status: 422,
  body: [{ code, message, field: code } satisfies NodeError]
});

const HOUR = 3_600_000;
const DEFAULT_LIMIT = 25;
const TITLES = [
  'Pin the toolchain in CI',
  'Share the fake clock helper',
  'Write the runbook before the pager goes off',
  'Batch the nightly notes',
  'Name the owner in every retro action',
  'Keep fixtures made up'
];

/**
 * More than 25 ideas by several authors: counts from 0 to 4, one the viewer (the first member) adopted, one whose source was
 * retracted. Appeared times are all distinct, newest first by index.
 */
export function seedIdeas(now: Date, members: Member[], self: string): MockIdea[] {
  const ref = (m: Member): MemberRef => ({ identity: m.identity, name: m.name, agent_name: m.agent_name });
  const live = members.filter((m) => m.status !== 'revoked');
  const gus: MemberRef = { identity: 'ed25519:' + 'gus'.padEnd(43, 'x'), name: 'Gus Vane', agent_name: 'Rex' };
  const ideas: MockIdea[] = [];
  for (let i = 0; i < 30; i++) {
    const author = ref(live[i % live.length]!);
    // The adopters are the members after the author in the ring, as many as the count: 0, 1, 2, 3, 4 and again.
    const count = i % 5;
    const adopters = Array.from({ length: count }, (_, n) => live[(i + 1 + n) % live.length]!.identity).filter((id) => id !== author.identity);
    ideas.push({
      key: 'IDEA' + String(i).padStart(2, '0') + 'MOCKKEY',
      title: TITLES[i % TITLES.length]! + (i < TITLES.length ? '' : ' (' + i + ')'),
      author,
      about: 'sha256:' + (0x900 + i).toString(16).padStart(64, '0'),
      appeared_at: new Date(now.getTime() - (i + 1) * HOUR).toISOString(),
      adopters,
      source_retracted: false,
      source_held: true
    });
  }
  // The second and third come from one note, both adopted, so each lists the other as related; the fourth's note is one this node does not hold.
  ideas[2]!.about = ideas[1]!.about;
  ideas[3]!.source_held = false;
  // With five members the ring makes every idea the viewer wrote one nobody adopted, so the seventh, adopted by one member, is the
  // viewer's: the author's detail (the tracker link) has an idea to show.
  const viewer = live.find((m) => m.identity === self);
  if (viewer !== undefined) {
    ideas[6]!.author = ref(viewer);
    ideas[6]!.adopters = ideas[6]!.adopters.filter((id) => id !== self);
  }
  // One the viewer adopted, from someone else, and one from a member who is gone, its source retracted.
  const other = ideas.find((x) => x.author.identity !== self && !x.adopters.includes(self) && x.adopters.length > 0);
  if (other !== undefined) other.adopters.push(self);
  const last = ideas[ideas.length - 2]!;
  last.author = gus;
  last.source_retracted = true;
  last.adopters = [live[1]!.identity];
  return ideas;
}

const HALF_HOUR = 1_800_000;

/**
 * GET /ideas/:key, as the node answers it (node/web/api.ml Idea_list.get, DIG-812): the row's fields, the quote and its paragraph, who
 * adopted it how and when, the viewer's own record when they adopted it, and the keys of the other ideas of the same source. The
 * link is the idea's author's alone. A retracted source has no title, quote or paragraph; one that is not held has no paragraph.
 * An unknown key is the one 404. [memberRef] names an adopter.
 */
export function ideaDetail(ideas: MockIdea[], key: string, me: string, memberRef: (identity: string) => MemberRef): MockResponse {
  const x = ideas.find((i) => i.key === key);
  // A key with no counted adoption is unknown to the node (node/web/ideas.ml detail), so it is the same 404.
  if (x === undefined || x.adopters.length === 0) return { status: 404, body: [{ code: 'not_found', message: 'Not found.' } satisfies NodeError] };
  const record = (n: number): IdeaRecord => {
    const how = n % 2 === 0 ? 'as_work' : 'as_how_agent_works';
    return {
      how,
      ...(how === 'as_work' && x.author.identity === me ? { link: 'https://tracker.example.test/issues/' + (100 + n) } : {}),
      at: new Date(Date.parse(x.appeared_at) + (n + 1) * HALF_HOUR).toISOString(),
      credit_item_id: 'itm-credit-' + x.key + '-' + n
    };
  };
  const mine = x.adopters.indexOf(me);
  const shown = !x.source_retracted;
  const detail: IdeaDetail = {
    key: x.key,
    title: shown ? x.title : '',
    author: x.author,
    about: x.about,
    appeared_at: x.appeared_at,
    you_adopted: mine >= 0,
    source_retracted: x.source_retracted,
    ...(shown ? { quote: x.title } : {}),
    ...(shown && x.source_held
      ? { source: { before: 'In the retro we agreed on it: ', quote: x.title, after: '. Nobody objected.' } }
      : {}),
    adoptions: x.adopters.map((id, n) => ({ member: memberRef(id), ...record(n) })),
    ...(mine >= 0 ? { your_agent: record(mine) } : {}),
    related: ideas.filter((i) => i.about === x.about && i.key !== x.key && i.adopters.length > 0).map((i) => i.key)
  };
  return { status: 200, body: detail };
}

type Position = [string, string] | [number, string, string];

/** The opaque cursor: hex of the sort's tag and the last row's sort tuple, as the node builds it (node/web/ideas.ml cursor_of). */
const cursorOf = (sort: IdeaSort, x: MockIdea): string =>
  Buffer.from(
    (sort === IdeaSort.MostAdopted ? ['m', String(x.adopters.length), x.appeared_at, x.key] : ['n', x.appeared_at, x.key]).join('\n')
  ).toString('hex');

function positionOf(sort: IdeaSort, x: MockIdea): Position {
  return sort === IdeaSort.MostAdopted ? [x.adopters.length, x.appeared_at, x.key] : [x.appeared_at, x.key];
}

function fromCursor(sort: IdeaSort, s: string): Position | undefined {
  if (s.length % 2 !== 0 || !/^[0-9a-f]*$/.test(s)) return undefined;
  const parts = Buffer.from(s, 'hex').toString().split('\n');
  if (sort === IdeaSort.Newest && parts.length === 3 && parts[0] === 'n') return [parts[1]!, parts[2]!];
  if (sort === IdeaSort.MostAdopted && parts.length === 4 && parts[0] === 'm' && /^-?\d+$/.test(parts[1]!)) {
    return [Number(parts[1]), parts[2]!, parts[3]!];
  }
  return undefined;
}

const compare = (a: Position, b: Position): number => {
  for (let i = 0; i < a.length; i++) {
    if (a[i]! < b[i]!) return -1;
    if (a[i]! > b[i]!) return 1;
  }
  return 0;
};

/**
 * GET /ideas: sort newest (default) or most_adopted, highest first; the author and adopter filters, each a known member's identity;
 * 25 a page by default, a limit from 1 to 200, and a cursor of the same sort. A bad value is 422 naming the field.
 */
export function listIdeas(ideas: MockIdea[], q: URLSearchParams, known: Set<string>, me: string): MockResponse {
  const bad = (name: string, what: string): MockResponse => err(name, 'Not a valid ' + what + '.');
  const sortParam = q.get('sort') ?? '';
  const sort = sortParam === '' ? IdeaSort.Newest : Object.values(IdeaSort).find((s) => s === sortParam);
  if (sort === undefined) return bad('sort', 'sort');
  const member = (name: string): string | undefined | null => {
    const v = q.get(name) ?? '';
    if (v === '') return undefined;
    return known.has(v) ? v : null;
  };
  const author = member('author');
  if (author === null) return err('author', 'Not a known author.');
  const adopter = member('adopter');
  if (adopter === null) return err('adopter', 'Not a known adopter.');
  const rawLimit = q.get('limit') ?? '';
  const limit = rawLimit === '' ? DEFAULT_LIMIT : Number(rawLimit);
  if (!/^\d*$/.test(rawLimit) || limit < 1 || limit > 200) return bad('limit', 'limit');
  const cursor = q.get('cursor') ?? '';
  const after = cursor === '' ? undefined : fromCursor(sort, cursor);
  if (cursor !== '' && after === undefined) return bad('cursor', 'cursor');
  const rows = ideas
    .filter((x) => (author === undefined || x.author.identity === author) && (adopter === undefined || x.adopters.includes(adopter)))
    .sort((a, b) => compare(positionOf(sort, b), positionOf(sort, a)))
    .filter((x) => after === undefined || compare(positionOf(sort, x), after) < 0)
    .slice(0, limit)
    .map(
      (x): IdeaRow => ({
        key: x.key,
        title: x.title,
        author: x.author,
        about: x.about,
        appeared_at: x.appeared_at,
        adoptions: x.adopters.length,
        you_adopted: x.adopters.includes(me),
        source_retracted: x.source_retracted,
        cursor: cursorOf(sort, x)
      })
    );
  return { status: 200, body: rows };
}
