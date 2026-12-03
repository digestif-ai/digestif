import { IdeaSort, MemberStatus, type IdeaRow } from '#generated/ai-digestif-digestif-node.ts';
import { describe, expect, it } from 'vitest';
import { href } from './href.ts';
import {
  IDEA_NO_ADOPTION,
  ideaAdoptedBy,
  ideaCount,
  ideaFilter,
  ideaFiltersOn,
  ideaHow,
  ideaMeta,
  ideaNoteHeld,
  ideaParams,
  ideaPeople,
  ideaRetracted,
  ideaTrackerHref,
  ideaView,
  ideaYouAdopted
} from './ideas.ts';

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

describe('ideas detail words', () => {
  it('ideas how words', () => {
    expect(ideaHow('as_work')).toBe('Filed on their tracker');
    expect(ideaHow('as_how_agent_works')).toBe('Took it into how their agent works');
    expect(ideaHow('something_new')).toBe('something_new');
  });

  it('heads the adopters with their count and says when there are none', () => {
    expect(ideaAdoptedBy(0)).toBe('Adopted by (0)');
    expect(ideaAdoptedBy(3)).toBe('Adopted by (3)');
    expect(IDEA_NO_ADOPTION).toBe('No one has adopted this idea yet.');
  });

  it('holds the note whenever its source was not retracted, whether or not the quote was found', () => {
    expect(ideaNoteHeld({ source_retracted: false })).toBe(true);
    expect(ideaNoteHeld({ source_retracted: true })).toBe(false);
  });

  it('tracker link is an http or https URL only', () => {
    expect(ideaTrackerHref('https://github.com/o/r/issues/1')).toBe('https://github.com/o/r/issues/1');
    expect(ideaTrackerHref('http://tracker.example/7')).toBe('http://tracker.example/7');
    expect(ideaTrackerHref('javascript:alert(document.domain)')).toBeUndefined();
    expect(ideaTrackerHref(' JavaScript:alert(1)')).toBeUndefined();
    expect(ideaTrackerHref('data:text/html,<script>1</script>')).toBeUndefined();
    expect(ideaTrackerHref('not a url')).toBeUndefined();
    expect(ideaTrackerHref(undefined)).toBeUndefined();
  });
});

describe('ideas query', () => {
  it('ideas query round trip', () => {
    const view = { sort: IdeaSort.MostAdopted, author: 'ed25519:ben', adopter: 'ed25519:me' };
    expect(ideaParams(view).toString()).toBe('sort=most_adopted&author=ed25519%3Aben&adopter=ed25519%3Ame');
    expect(ideaView(ideaParams(view))).toEqual(view);
    expect(ideaView(new URLSearchParams('author=ed25519%3Aben'))).toEqual({ sort: undefined, author: 'ed25519:ben', adopter: undefined });
    expect(ideaView(new URLSearchParams('adopter=ed25519%3Ame'))).toEqual({ sort: undefined, author: undefined, adopter: 'ed25519:me' });
    expect(ideaParams(ideaView(new URLSearchParams())).toString()).toBe('');
  });

  it('reads the default newest, an unknown sort and empty values as not set', () => {
    expect(ideaView(new URLSearchParams('sort=newest&author=&adopter='))).toEqual({
      sort: undefined,
      author: undefined,
      adopter: undefined
    });
    expect(ideaView(new URLSearchParams('sort=oldest')).sort).toBeUndefined();
    expect(ideaParams({ sort: IdeaSort.Newest }).toString()).toBe('');
  });

  it('asks the node for the view, and is on for any non-default part', () => {
    const none = ideaView(new URLSearchParams());
    expect(ideaFiltersOn(none)).toBe(false);
    expect(ideaFiltersOn({ ...none, sort: IdeaSort.MostAdopted })).toBe(true);
    expect(ideaFiltersOn({ ...none, author: 'a' })).toBe(true);
    expect(ideaFiltersOn({ ...none, adopter: 'a' })).toBe(true);
    expect(ideaFilter({ sort: IdeaSort.MostAdopted, author: 'a', adopter: undefined })).toEqual({
      sort: 'most_adopted',
      author: 'a',
      adopter: undefined
    });
  });
});

describe('ideas people', () => {
  const members = [
    { identity: 'ed25519:gone', name: 'Dee Rao', status: MemberStatus.Revoked },
    { identity: 'ed25519:me', name: 'Ada Park', status: MemberStatus.Active },
    { identity: 'ed25519:ben', name: 'Ben Ortiz', status: MemberStatus.Active }
  ];

  it('lists Anyone, Me, members with revoked last, then a departed author, without repeating Me', () => {
    const authors = [
      { identity: 'ed25519:ben', name: 'Ben Ortiz' },
      { identity: 'ed25519:gus', name: 'Gus Vane' },
      { identity: 'ed25519:gus', name: 'Gus Vane' }
    ];
    expect(ideaPeople(members, 'ed25519:me', authors).map((p) => p.label)).toEqual([
      'Anyone',
      'Me',
      'Ben Ortiz',
      'Dee Rao (revoked)',
      'Gus Vane'
    ]);
    expect(ideaPeople(members, 'ed25519:me', authors).map((p) => p.identity)).toEqual([
      undefined,
      'ed25519:me',
      'ed25519:ben',
      'ed25519:gone',
      'ed25519:gus'
    ]);
  });

  it('leaves Me out before the member has joined', () => {
    expect(ideaPeople([], undefined, []).map((p) => p.label)).toEqual(['Anyone']);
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
