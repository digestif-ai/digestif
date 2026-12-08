<script lang="ts">
  import type { Snippet } from 'svelte';
  import { goto, refreshAll } from '$app/navigation';
  import { page } from '$app/state';
  import { CircleApprovalKind, type CircleApproval } from '#generated/ai-digestif-digestif-node.ts';
  import { canRemoveAdmin, isAdmin } from '#lib/approvals.ts';
  import { createClient } from '#lib/api/client.ts';
  import ActionMenu, { type Action } from '#lib/components/ActionMenu.svelte';
  import Button from '#lib/components/Button.svelte';
  import CommandBlock from '#lib/components/CommandBlock.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import PageHeader from '#lib/components/PageHeader.svelte';
  import Tabs from '#lib/components/Tabs.svelte';
  import { href } from '#lib/href.ts';
  import { refresh, trash } from '#lib/icons.ts';
  import { admins, removeCommand } from '#lib/review.ts';
  import { Submission } from '#lib/submission.svelte.ts';
  import type { LayoutData } from './$types';

  interface Props {
    data: LayoutData;
    children: Snippet;
  }

  let { data, children }: Props = $props();
  const member = $derived(data.member);

  const client = createClient();
  const submission = new Submission();

  async function handleMute(): Promise<void> {
    await submission.run(
      () => client.mute(member.identity, !member.muted),
      () => refreshAll(),
      'mute'
    );
  }

  // DES-85466, member-detail: an admin promotes a member, or removes an admin to member while the set
  // keeps two keys after it; either files the approval and opens its Inbox item, where every admin signs.
  const signers = $derived('data' in data.signers ? data.signers.data : undefined);
  const viewerAdmin = $derived(isAdmin(data.self));
  const canPromote = $derived(
    viewerAdmin && signers !== undefined && !signers.halted && !isAdmin(member) && !member.is_self && member.status !== 'revoked'
  );
  const canRemove = $derived(viewerAdmin && signers !== undefined && isAdmin(member) && canRemoveAdmin(signers));

  // Member review (DES-376): an admin removes any member who holds no admin key, at any time, by the
  // command Remove shows; no page takes an admin key, and nothing is stored.
  const adminIds = $derived(new Set(admins(signers).map((a) => a.identity)));
  const canRemoveMember = $derived(
    viewerAdmin && !member.is_self && member.status !== 'revoked' && !isAdmin(member) && !adminIds.has(member.identity)
  );
  let removing = $state(false);
  // Re-invite: for a member who lost their machine and recovery phrase. The node offers it to an admin,
  // and says why when no such invite could pass.
  const reinvite = $derived(signers?.halted ? undefined : member.reinvite);
  const menu = $derived<Action[]>([
    ...(reinvite !== undefined && reinvite.problem === undefined
      ? [{ label: 'Re-invite', icon: refresh, onselect: () => void goto(href.reinvite(member.identity)) }]
      : []),
    ...(canRemoveMember && !removing ? [{ label: 'Remove', icon: trash, danger: true, onselect: () => (removing = true) }] : [])
  ]);

  // The route, not the address, picks the lit tab: an identity can be written encoded or not.
  const tabs = $derived(
    [
      { label: 'Summary', href: href.member(member.identity), route: '' },
      { label: 'Devices', href: href.memberDevices(member.identity), route: '/devices' },
      { label: 'Recent', href: href.memberRecent(member.identity), route: '/recent' }
    ].map((tab) => ({ ...tab, active: page.route.id === '/(node)/members/[identity]' + tab.route }))
  );

  async function start(kind: CircleApprovalKind.Promotion | CircleApprovalKind.Removal): Promise<void> {
    await submission.run(
      () => client.startApproval({ kind, member: member.identity }),
      (a: CircleApproval) => (a.item === undefined ? refreshAll() : goto(href.item(a.item), { invalidateAll: true })),
      kind
    );
  }
</script>

<PageHeader title={member.name} crumbs={[{ label: 'Members', href: href.members() }]}>
  {#snippet actions()}
    {#if canPromote}
      <Button
        busy={submission.pending(CircleApprovalKind.Promotion) && 'Asking…'}
        disabled={submission.busy()}
        onclick={() => start(CircleApprovalKind.Promotion)}>Promote to Admin</Button
      >
    {:else if canRemove}
      <Button
        busy={submission.pending(CircleApprovalKind.Removal) && 'Asking…'}
        disabled={submission.busy()}
        onclick={() => start(CircleApprovalKind.Removal)}>Remove as Admin</Button
      >
    {/if}
    {#if !member.is_self && member.status !== 'revoked'}
      <Button
        busy={submission.pending('mute') && (member.muted ? 'Unmuting…' : 'Muting…')}
        disabled={submission.busy()}
        onclick={handleMute}>{member.muted ? 'Unmute' : 'Mute'}</Button
      >
    {/if}
    {#if menu.length > 0}<ActionMenu actions={menu} disabled={submission.busy()} />{/if}
  {/snippet}
</PageHeader>
<ErrorBanner errors={submission.errors} />

{#if removing}
  <div class="mb-4" data-testid="member-remove">
    <CommandBlock label="Remove" command={removeCommand(member.identity)} />
    <div class="mt-2"><Button onclick={() => (removing = false)}>Done</Button></div>
  </div>
{/if}

<Tabs label="Member" items={tabs} />
{@render children()}
