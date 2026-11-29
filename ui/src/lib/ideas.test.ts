import type { IdeaRow } from '#generated/ai-digestif-digestif-node.ts';
import { describe, expect, it } from 'vitest';
import { href } from './href.ts';
import { ideaCount, ideaMeta, ideaRetracted, ideaYouAdopted } from './ideas.ts';

const row: IdeaRow = {
  key: 'abcdefghij0123456789',
  title: 'Write the decision down',
  author: { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' },
  about: 'sha256:aaaa',
  appeared_at: '2026-11-29T09:00:00.000Z',
  adoptions: 3,
  you_adopted: false,
  source_retracted: false,
  cursor: 'c1'
};
const now = new Date('2026-11-29T12:00:00.000Z');

describe('ideas row words', () => {
  it('names the author and when the source appeared', () => {
    expect(ideaMeta(row, now)).toBe('Ben Ortiz · 3h ago');
  });

  it('counts adoptions for 0, 1 and 3', () => {
    expect(ideaCount(0)).toBe('0 adopted');
    expect(ideaCount(1)).toBe('1 adopted');
    expect(ideaCount(3)).toBe('3 adopted');
  });

  it('says You adopted only on an adopted row', () => {
    expect(ideaYouAdopted({ ...row, you_adopted: true })).toBe('You adopted');
    expect(ideaYouAdopted(row)).toBeUndefined();
  });

  it('badges a retracted row with the retracted wording', () => {
    expect(ideaRetracted({ ...row, source_retracted: true })).toEqual({ label: 'Retracted', tone: 'neutral' });
    expect(ideaRetracted(row)).toBeUndefined();
  });
});

describe('ideas addresses', () => {
  it('has no params on the bare list', () => {
    expect(href.ideas()).toBe('/ideas');
  });

  it('sets sort, author and adopter as query params', () => {
    expect(href.ideas({ sort: 'most_adopted', author: 'ed25519:ben' })).toBe('/ideas?sort=most_adopted&author=ed25519%3Aben');
    expect(href.ideas({ adopter: 'ed25519:me' })).toBe('/ideas?adopter=ed25519%3Ame');
  });

  it('addresses one idea by its key, escaped when it needs it', () => {
    expect(href.idea('abcdefghij0123456789')).toBe('/ideas/abcdefghij0123456789');
    expect(href.idea('a/b c')).toBe('/ideas/a%2Fb%20c');
  });
});
