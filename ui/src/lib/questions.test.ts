import type { QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest';
import { href } from './href.ts';
import {
  QUESTIONS_PAGE,
  answersOldestFirst,
  askedByMe,
  filterPhrases,
  localDayStart,
  questionFilter,
  questionStatus,
  questionView,
  readQuestions,
  revokedLast,
  toggleAskedByMe,
  type QuestionView
} from './questions.ts';
import { MemberStatus, Voice } from '#generated/ai-digestif-digestif-node.ts';
import { createClient } from './api/client.ts';

const ben = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };

describe('questionStatus words', () => {
  it('is Open while the question is not closed, whoever answered', () => {
    expect(questionStatus({ closed: false })).toBe('Open');
    expect(questionStatus({ closed: false, unblocked_by: ben })).toBe('Open');
  });

  it('is Answered when it closed with an answer named', () => {
    expect(questionStatus({ closed: true, unblocked_by: ben })).toBe('Answered');
  });

  it('is Closed when it closed with no answer named, a clock close included', () => {
    // A clock close is closed:true from the deadline with no close that names an answer (ui/mock/items.ts, itm-q-clock).
    expect(questionStatus({ closed: true })).toBe('Closed');
  });
});

describe('readQuestions', () => {
  it('reads one page through the client with the filter and the page asked for', async () => {
    const rows: QuestionSummary[] = [];
    const questions = vi.fn().mockResolvedValue({ data: rows, status: 200 });
    const out = await readQuestions({ questions }, {}, { limit: QUESTIONS_PAGE + 1, cursor: 'itm-1' });
    expect(questions).toHaveBeenCalledWith({}, { limit: 26, cursor: 'itm-1' });
    expect(out).toEqual({ data: rows, status: 200 });
  });
});

const none: QuestionView = { asker: [], voice: undefined, answerer: [], from: undefined, to: undefined };

describe('filters round trip', () => {
  it('writes each filter to its URL key and reads it back', () => {
    const cases: [Partial<QuestionView>, string][] = [
      [{ asker: ['ed25519:ben'] }, 'asker=ed25519%3Aben'],
      [{ asker: ['ed25519:ben', 'ed25519:cy'] }, 'asker=ed25519%3Aben&asker=ed25519%3Acy'],
      [{ voice: Voice.Person }, 'voice=person'],
      [{ voice: Voice.Agent }, 'voice=agent'],
      [{ answerer: ['ed25519:dee', 'ed25519:cy'] }, 'answerer=ed25519%3Adee&answerer=ed25519%3Acy'],
      [{ from: '2026-11-01' }, 'from=2026-11-01'],
      [{ to: '2026-11-30' }, 'to=2026-11-30']
    ];
    for (const [set, query] of cases) {
      expect(href.questions(set)).toBe('/questions?' + query);
      expect(questionView(new URLSearchParams(query))).toEqual({ ...none, ...set });
    }
  });

  it('writes all of them together, and none is no query', () => {
    const all: QuestionView = {
      asker: ['ed25519:ben'],
      voice: Voice.Agent,
      answerer: ['ed25519:cy'],
      from: '2026-11-01',
      to: '2026-11-30'
    };
    expect(questionView(new URL('http://x' + href.questions(all)).searchParams)).toEqual(all);
    expect(href.questions()).toBe('/questions');
    expect(href.questions(none)).toBe('/questions');
    expect(questionView(new URLSearchParams('asker=&voice=robot&from=&to='))).toEqual(none);
  });

  it('keeps a hand-edited day as written, for the node to refuse', () => {
    expect(questionView(new URLSearchParams('from=foo')).from).toBe('foo');
    expect(questionFilter({ ...none, from: 'foo' })).toEqual({ since: 'foo' });
  });

  it('sends every filter in one request to the node', async () => {
    const fetched: string[] = [];
    const fake = ((url: string) => {
      fetched.push(url);
      return Promise.resolve(new Response('[]', { status: 200 }));
    }) as unknown as typeof fetch;
    const view: QuestionView = {
      asker: ['ed25519:ben'],
      voice: Voice.Person,
      answerer: ['ed25519:cy'],
      from: '2026-11-01',
      to: '2026-11-30'
    };
    await readQuestions(createClient(fake), questionFilter(view), { limit: 26, cursor: 'itm-9' });
    const url = new URL('http://x' + (fetched[0] ?? ''));
    expect(url.pathname).toBe('/api/v0/questions');
    expect(url.searchParams.getAll('asker')).toEqual(['ed25519:ben']);
    expect(url.searchParams.getAll('voice')).toEqual(['person']);
    expect(url.searchParams.getAll('answerer')).toEqual(['ed25519:cy']);
    // Local midnight of 1 Nov and of 1 Dec, from the Date constructor, whatever zone the run is in.
    const since = url.searchParams.get('since') ?? '';
    const until = url.searchParams.get('until') ?? '';
    expect(since).toMatch(/^2026-11-01T00:00:00[+-]\d\d:\d\d$/);
    expect(until).toMatch(/^2026-12-01T00:00:00[+-]\d\d:\d\d$/);
    expect(Date.parse(since)).toBe(new Date(2026, 10, 1).getTime());
    expect(Date.parse(until)).toBe(new Date(2026, 11, 1).getTime());
    expect([url.searchParams.get('limit'), url.searchParams.get('cursor')]).toEqual(['26', 'itm-9']);
  });

  it('names the filters on, and lists revoked members last', () => {
    const name = (id: string): string => ({ 'ed25519:ben': 'Ben Ortiz', 'ed25519:cy': 'Cy Lund' })[id] ?? id;
    expect(filterPhrases(none, name)).toEqual([]);
    expect(
      filterPhrases(
        { asker: ['ed25519:ben', 'ed25519:cy'], voice: Voice.Agent, answerer: ['ed25519:cy'], from: '2026-11-01', to: '2026-11-30' },
        name
      )
    ).toEqual(['asked by Ben Ortiz or Cy Lund', 'by agents only', 'answered by Cy Lund', 'from 2026-11-01', 'to 2026-11-30']);
    const rows = [
      { name: 'Gus', status: MemberStatus.Revoked },
      { name: 'Ada', status: MemberStatus.Active },
      { name: 'Hal', status: MemberStatus.Revoked },
      { name: 'Ben', status: MemberStatus.Active }
    ];
    expect(revokedLast(rows).map((m) => m.name)).toEqual(['Ada', 'Ben', 'Gus', 'Hal']);
  });
});

describe('local days to instants', () => {
  const zone = process.env['TZ'];
  beforeAll(() => {
    process.env['TZ'] = 'America/New_York';
  });
  afterAll(() => {
    if (zone === undefined) delete process.env['TZ'];
    else process.env['TZ'] = zone;
  });
  const hours = (a: string, b: string): number => (Date.parse(b) - Date.parse(a)) / 3_600_000;

  it('turns From into the start of the local day and To into the start of the next, with the offset', () => {
    expect(questionFilter({ ...none, from: '2026-07-04', to: '2026-07-04' })).toEqual({
      since: '2026-07-04T00:00:00-04:00',
      until: '2026-07-05T00:00:00-04:00'
    });
    expect(questionFilter({ ...none, from: '2026-01-15', to: '2026-12-31' })).toEqual({
      since: '2026-01-15T00:00:00-05:00',
      until: '2027-01-01T00:00:00-05:00'
    });
  });

  it('keeps the offset of each instant on the day the clocks go forward: a 23 hour day', () => {
    const f = questionFilter({ ...none, from: '2026-03-08', to: '2026-03-08' });
    expect(f).toEqual({ since: '2026-03-08T00:00:00-05:00', until: '2026-03-09T00:00:00-04:00' });
    expect(hours(f.since ?? '', f.until ?? '')).toBe(23);
  });

  it('keeps the offset of each instant on the day the clocks go back: a 25 hour day', () => {
    const f = questionFilter({ ...none, from: '2026-11-01', to: '2026-11-01' });
    expect(f).toEqual({ since: '2026-11-01T00:00:00-04:00', until: '2026-11-02T00:00:00-05:00' });
    expect(hours(f.since ?? '', f.until ?? '')).toBe(25);
  });

  it('carries the To day over a month and a leap day', () => {
    expect(localDayStart('2028-02-28', 1)).toBe('2028-02-29T00:00:00-05:00');
    expect(localDayStart('2026-02-28', 1)).toBe('2026-03-01T00:00:00-05:00');
  });

  it('returns what is not a real day as written', () => {
    for (const bad of ['foo', '2026-13-01', '2026-02-30', '2026-1-1', '']) expect(localDayStart(bad)).toBe(bad);
  });
});

describe('asked by me toggle', () => {
  const me = 'ed25519:me';

  it('turns on with one press, clearing other askers and keeping the other filters', () => {
    const view: QuestionView = { ...none, asker: ['ed25519:ben', 'ed25519:cy'], voice: Voice.Agent, from: '2026-11-01' };
    expect(askedByMe(view, me)).toBe(false);
    const on = toggleAskedByMe(view, me);
    expect(on).toEqual({ ...view, asker: [me] });
    expect(askedByMe(on, me)).toBe(true);
    expect(href.questions(on)).toBe('/questions?asker=ed25519%3Ame&voice=agent&from=2026-11-01');
  });

  it('turns off with a second press', () => {
    const on = toggleAskedByMe(none, me);
    const off = toggleAskedByMe(on, me);
    expect(off).toEqual(none);
    expect(askedByMe(off, me)).toBe(false);
    expect(href.questions(off)).toBe('/questions');
  });

  it('is off when the member is one of several askers, and with no self', () => {
    expect(askedByMe({ ...none, asker: [me, 'ed25519:ben'] }, me)).toBe(false);
    expect(askedByMe({ ...none, asker: [me] }, undefined)).toBe(false);
  });
});

describe('answersOldestFirst', () => {
  it('orders by instant whatever the offset form, as the node does not', () => {
    const node = [
      { hash: 'z', created_at: '2026-11-29T09:00:00Z' },
      { hash: 'offset', created_at: '2026-11-28T09:00:00+00:00' },
      { hash: 'plus2', created_at: '2026-11-29T10:00:00+02:00' }
    ];
    expect(answersOldestFirst(node).map((a) => a.hash)).toEqual(['offset', 'plus2', 'z']);
  });

  it('keeps the node order for equal instants and puts an unreadable time last', () => {
    const node = [
      { hash: 'bad', created_at: 'not a time' },
      { hash: 'a', created_at: '2026-11-29T09:00:00Z' },
      { hash: 'b', created_at: '2026-11-29T09:00:00+00:00' }
    ];
    expect(answersOldestFirst(node).map((a) => a.hash)).toEqual(['a', 'b', 'bad']);
    expect(node.map((a) => a.hash)).toEqual(['bad', 'a', 'b']);
  });
});
