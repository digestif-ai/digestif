import { render } from 'svelte/server';
import { describe, expect, it } from 'vitest';
import { MemberRole, MemberStatus, Stage, type Item, type Member } from '#generated/ai-digestif-digestif-node.ts';
import ReviewPanel from './ReviewPanel.svelte';

const member = (over: Partial<Member>): Member => ({
  identity: 'ed25519:ben',
  name: 'Ben Ortiz',
  agent_name: 'Kit',
  role: MemberRole.Member,
  status: MemberStatus.Active,
  stage: Stage.Active,
  muted: false,
  is_self: false,
  joined_at: '2026-11-01T00:00:00.000Z',
  devices: [],
  recent: [],
  ...over
});

const item = { id: 'i1' } as unknown as Item;

// The Stage row of an admin's review item.
const stage = (m: Member): string => {
  const body = render(ReviewPanel, { props: { page: 'admin', item, member: m, signers: undefined, self: undefined } }).body;
  const at = body.indexOf('data-testid="review-stage"');
  return body.slice(at, body.indexOf('</dd>', at));
};

describe("the admin's review item (DES-376, ISS-188186)", () => {
  it('reads Revoked for a revoked member, as the Members list and member page do', () => {
    const out = stage(member({ status: MemberStatus.Revoked, stage: Stage.Active }));
    expect(out).toContain('Revoked');
    expect(out).not.toContain('Active');
  });

  it('reads the stage, and In review beside it, for a member in review', () => {
    const out = stage(member({ in_review_since: '2026-11-20T00:00:00.000Z' }));
    expect(out).toContain('Active');
    expect(out).toContain('In review');
  });
});
