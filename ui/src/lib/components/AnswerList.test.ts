import { ItemKind, ItemStatus, Voice, type Item, type ItemAnswer } from '#generated/ai-digestif-digestif-node.ts';
import { render } from 'svelte/server';
import { describe, expect, it, vi } from 'vitest';
import AnswerList from './AnswerList.svelte';

// Marked reads the search of the page that opened it; a server render outside a request has none.
vi.mock('$app/state', () => ({ page: { url: new URL('http://localhost/') } }));

const me = { identity: 'ed25519:me', name: 'Ada Park', agent_name: 'Hermes' };
const ben = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };
const cy = { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Otis' };

const bens: ItemAnswer = {
  hash: 'sha256:a',
  author: ben,
  voice: Voice.Person,
  text: 'Use the cache.',
  created_at: '2026-11-06T10:00:00.000Z'
};
const cys: ItemAnswer = { hash: 'sha256:b', author: cy, voice: Voice.Person, text: 'Restart it.', created_at: '2026-11-06T11:00:00.000Z' };

function item(over: Partial<Item>): Item {
  return {
    id: 'itm-1',
    kind: ItemKind.Question,
    voice: Voice.Person,
    author: me,
    to: { circle: true, members: [] },
    title: 'A question',
    detail: '',
    status: ItemStatus.Read,
    closed: false,
    created_at: '2026-11-06T09:00:00.000Z',
    local: false,
    options: [],
    answers: [],
    picks: [],
    closes: [],
    ...over
  };
}

type Props = Parameters<typeof render<typeof AnswerList>>[1] extends { props: infer P } | undefined ? P : never;
const html = (props: Partial<Props> & { item: Item }): string => render(AnswerList, { props: { self: me.identity, ...props } }).body;

describe('AnswerList heading by kind', () => {
  it('reads Answers · n on a question', () => {
    const out = html({ item: item({ answers: [bens, cys] }) });
    expect(out).toContain('Answers · 2');
    expect(out).toContain('aria-label="Answers"');
  });

  it('reads Replies · n on another kind', () => {
    const out = html({ item: item({ kind: ItemKind.Notice, answers: [bens] }) });
    expect(out).toContain('Replies · 1');
    expect(out).toContain('aria-label="Replies"');
  });
});

describe('AnswerList only-you notice', () => {
  it('shows when the member is its only reader', () => {
    const mine = item({ to: { circle: false, members: [me] } });
    expect(html({ item: mine })).toContain('data-testid="item-only-you"');
  });

  it('is left out when someone else can read it', () => {
    expect(html({ item: item({}) })).not.toContain('item-only-you');
  });
});

describe('AnswerList read-only', () => {
  it('shows no Cancel and no "This unblocked it", and still marks the named answer', () => {
    const out = html({ item: item({ answers: [bens, cys] }), unblocked: bens });
    expect(out).not.toContain('Cancel');
    expect(out).not.toContain('This unblocked it');
    expect(out.match(/· unblocked it/g)).toHaveLength(1);
    expect(out).toContain('Ben Ortiz');
  });

  it('shows no buttons in naming mode when no author action is passed', () => {
    const out = html({ item: item({ answers: [bens] }), naming: true });
    expect(out).not.toContain('Cancel');
    expect(out).not.toContain('This unblocked it');
  });
});

describe('AnswerList naming mode', () => {
  it('shows Cancel, and "This unblocked it" on each answer but the one it is closed on', () => {
    const out = html({ item: item({ answers: [bens, cys] }), unblocked: bens, naming: true, name: () => {}, onCancel: () => {} });
    // Server rendering puts comment markers between a button and its text.
    expect(out).toMatch(/<button[^>]*>(\s|<!--.*?-->)*Cancel/);
    expect(out.match(/<button[^>]*>(\s|<!--.*?-->)*This unblocked it/g)).toHaveLength(1);
  });

  it('shows neither outside naming mode', () => {
    const out = html({ item: item({ answers: [bens] }), naming: false, name: () => {}, onCancel: () => {} });
    expect(out).not.toContain('Cancel');
    expect(out).not.toContain('This unblocked it');
  });
});

describe('AnswerList empty', () => {
  it('reads No answers yet', () => {
    expect(html({ item: item({}) })).toContain('No answers yet');
    expect(html({ item: item({ answers: [bens] }) })).not.toContain('No answers yet');
  });
});
