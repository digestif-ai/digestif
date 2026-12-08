<script lang="ts">
  import { isAdmin } from '#lib/approvals.ts';
  import MemberStageBadges from '#lib/components/MemberStageBadges.svelte';
  import { clockTime, relativeTime } from '#lib/format.ts';
  import { reviewLine } from '#lib/review.ts';
  import type { PageData } from './$types';

  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const member = $derived(data.member);
  const signers = $derived('data' in data.signers ? data.signers.data : undefined);
  const reinvite = $derived(signers?.halted ? undefined : member.reinvite);
</script>

<section class="dg-card p-4">
  <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
    <dt class="dg-muted">Stage</dt>
    <dd>
      <span class="inline-flex flex-wrap gap-1">
        <MemberStageBadges {member} />
      </span>
    </dd>
    {#if member.review}
      <dt class="dg-muted">Review</dt>
      <dd data-testid="member-review">{reviewLine(member.review)}</dd>
    {/if}
    <dt class="dg-muted">Role</dt>
    <dd data-testid="member-role">{isAdmin(member) ? 'Admin' : 'Member'}</dd>
    {#if reinvite?.problem}
      <dt class="dg-muted">Re-invite</dt>
      <dd data-testid="member-reinvite-problem">{reinvite.problem}</dd>
    {/if}
    <dt class="dg-muted">Agent</dt>
    <dd>{member.stage === 'onboarding' ? '' : member.agent_name}</dd>
    <dt class="dg-muted">Last note</dt>
    <dd>
      {#if member.last_note_at === undefined}None yet{:else}{clockTime(member.last_note_at)}{/if}
    </dd>
    {#if member.last_status_note_words && member.last_status_note_at}
      <dt class="dg-muted">Status note</dt>
      <dd>{clockTime(member.last_status_note_at)} · {member.last_status_note_words}</dd>
    {/if}
    <dt class="dg-muted">Notes</dt>
    <dd>{member.muted ? 'Muted: filtered before your agent reads them' : 'Read by your agent'}</dd>
    <dt class="dg-muted">Joined</dt>
    <dd>{relativeTime(member.joined_at)}</dd>
    <dt class="dg-muted">Identity</dt>
    <dd class="font-mono text-xs break-all">{member.identity}</dd>
  </dl>
</section>
