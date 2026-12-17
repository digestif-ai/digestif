<script lang="ts">
  import { goto, invalidateAll } from '$app/navigation';
  import {
    CreditAdopted,
    ItemArchivedWhy,
    ItemDone,
    ItemKind,
    ItemStatus,
    ItemSubject,
    Stage,
    Voice,
    type Item
  } from '#generated/ai-digestif-digestif-node.ts';
  import { createClient, type ApiResponse } from '#lib/api/client.ts';
  import { CircleApprovalKind, CircleApprovalState } from '#generated/ai-digestif-digestif-node.ts';
  import { approvalBadge, approvalTitle } from '#lib/approvals.ts';
  import ActionMenu, { type Action } from '#lib/components/ActionMenu.svelte';
  import { archiveBox, checkCircle, editPen, envelope, flag, inboxTray, refresh, reply as replyIcon, trash } from '#lib/icons.ts';
  import ApprovalPanel from '#lib/components/ApprovalPanel.svelte';
  import AgentName from '#lib/components/AgentName.svelte';
  import AnswerList from '#lib/components/AnswerList.svelte';
  import Button from '#lib/components/Button.svelte';
  import CreditIdeas from '#lib/components/CreditIdeas.svelte';
  import DraftReply from '#lib/components/DraftReply.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import PageHeader from '#lib/components/PageHeader.svelte';
  import ReviewPanel from '#lib/components/ReviewPanel.svelte';
  import ReviewText from '#lib/components/ReviewText.svelte';
  import StatusBadge from '#lib/components/StatusBadge.svelte';
  import { clockTime, dayAndAge, relativeTime } from '#lib/format.ts';
  import { href } from '#lib/href.ts';
  import {
    agentAskText,
    answerer,
    closedOn,
    creditHeading,
    itemActions,
    itemFromParts,
    itemKind,
    itemStatus,
    itemTo,
    noticeActions
  } from '#lib/items.ts';
  import { reviewPage } from '#lib/review.ts';
  import { Submission } from '#lib/submission.svelte.ts';
  import type { PageData } from './$types';

  // One item (DES-51007): what it says, then what the reader does with it. A draft is sent, edited in
  // place or discarded; a question is answered, and its asker closes it naming the answer that
  // unblocked them; a choice is picked; a notice or a choice takes replies, which join it as answers
  // do. Reply, Archive and Mark unread are acts of the header's menu with the rest (ISS-88476), and Archive
  // and Mark unread are buttons of their own where nothing else would share it (DIG-946).
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const item = $derived(data.item);
  const self = $derived(data.self);
  const can = $derived(itemActions(item, self));
  const agentName = $derived(data.status.agent_name ?? 'Your agent');
  const unblocked = $derived(closedOn(item));
  const from = $derived(itemFromParts(item, self));

  const client = createClient();
  const submission = new Submission();

  /** Opening an item makes it Read: once the page shows it, never on a hover's preload. */
  let opened = '';
  $effect(() => {
    if (item.status !== ItemStatus.New || opened === item.id) return;
    opened = item.id;
    void client.readItem(item.id).then(() => invalidateAll());
  });

  /** While the agent has not answered, the page looks again every few seconds. */
  $effect(() => {
    const waiting = (notice.agent?.action === 'ask' && notice.agent.disabled) || notice.retry?.waiting === true;
    if (!waiting) return;
    const timer = setInterval(() => void invalidateAll(), 3000);
    return () => clearInterval(timer);
  });

  type Mode = 'view' | 'edit' | 'discard' | 'name' | 'reply';
  let mode = $state<Mode>('view');
  let title = $state('');
  let detail = $state('');
  let answer = $state('');
  let reply = $state('');

  /** A question's answer starts from the one the member's agent wrote and kept for them. */
  let prefilled = '';
  $effect(() => {
    if (item.kind !== ItemKind.Question || item.agent_answer === undefined || prefilled === item.id) return;
    prefilled = item.id;
    if (answer === '') answer = item.agent_answer.text;
  });

  function startEdit(): void {
    title = item.title;
    detail = item.detail;
    mode = 'edit';
  }

  async function act<T>(key: string, request: () => Promise<ApiResponse<T>>): Promise<void> {
    await submission.run(
      request,
      async () => {
        mode = 'view';
        await invalidateAll();
      },
      key
    );
  }

  const save = (): Promise<void> => act('save', () => client.editItem(item.id, { title, detail }));
  const send = (): Promise<void> => act('send', () => client.sendItem(item.id));
  const pick = (id: string): Promise<void> => act('pick-' + id, () => client.pickItem(item.id, id));
  const askAgent = (): Promise<void> => act('ask-agent', () => client.askAgent(item.id));
  const retryFiling = (): Promise<void> => act('retry-filing', () => client.retryFiling(item.id));
  const markSent = (): Promise<void> => act('mark-sent', () => client.acknowledgeItem(item.id));
  const cancelInvite = (): Promise<void> => act('cancel-invite', () => client.cancelInvite(item.id));
  const moveBack = (): Promise<void> => act('archive', () => client.archiveItem(item.id, false));

  /** Archive and Mark unread are done with the item for now: the Inbox opens again, as in a mail client. */
  async function leave(key: string, request: () => Promise<ApiResponse<Item>>): Promise<void> {
    await submission.run(request, () => goto(href.inbox(), { invalidateAll: true }), key);
  }
  const archive = (): Promise<void> => leave('archive', () => client.archiveItem(item.id, true));
  const unread = (): Promise<void> => leave('unread', () => client.unreadItem(item.id));
  const close = (closed: boolean, on?: string): Promise<void> =>
    act('close-' + (on ?? String(closed)), () => client.closeItem(item.id, on === undefined ? { closed } : { closed, answer: on }));

  /** A refusal as closed means the question closed since the page loaded: reload so the form drops. */
  async function reloadIfClosed(): Promise<void> {
    if (submission.errors.some((e) => e.code === 'closed')) await invalidateAll();
  }

  async function handleAnswer(): Promise<void> {
    await submission.run(
      () => client.answerItem(item.id, answer),
      async () => {
        answer = '';
        await invalidateAll();
      },
      'answer'
    );
    await reloadIfClosed();
  }

  /** A reply joins the item as an answer does, for every reader of it, and is new activity for them (ISS-88476). */
  async function sendReply(): Promise<void> {
    await submission.run(
      () => client.answerItem(item.id, reply),
      async () => {
        reply = '';
        mode = 'view';
        await invalidateAll();
      },
      'reply'
    );
    await reloadIfClosed();
  }
  let replyBox: HTMLTextAreaElement | undefined = $state();
  /** The form opens with the cursor in it. */
  $effect(() => {
    if (mode === 'reply') replyBox?.focus();
  });

  async function discard(): Promise<void> {
    await submission.run(
      () => client.discardItem(item.id),
      () => goto(href.inbox(), { invalidateAll: true }),
      'discard'
    );
  }

  // DIG-842: a credit that carries its ideas is shown as rows: its heading links the message they
  // came from and it says nothing is asked.
  const ideas = $derived(item.ideas ?? []);
  const heading = $derived(ideas.length > 0 ? creditHeading(item, self) : undefined);

  // The item's own acts (Edit, Discard, Reply, Close and its kin), which the header's ⋯ holds.
  const itemActs = $derived.by(() => {
    const actions: Action[] = [];
    if (mode !== 'view') return actions;
    if (can.draft)
      actions.push(
        { label: 'Edit', icon: editPen, section: 'Draft', onselect: startEdit },
        { label: 'Discard', icon: trash, danger: true, onselect: () => (mode = 'discard') }
      );
    if (can.reply) actions.push({ label: 'Reply', icon: replyIcon, section: 'Reply', onselect: () => (mode = 'reply') });
    if (can.close) {
      if (item.answers.length > 0)
        actions.push({
          label: item.closed ? 'Name a different answer' : 'Close on an answer',
          icon: flag,
          section: 'Answer',
          onselect: () => (mode = 'name')
        });
      actions.push(
        item.closed
          ? { label: 'Reopen', icon: refresh, section: 'Answer', onselect: () => void close(false) }
          : { label: 'Close', icon: checkCircle, section: 'Answer', onselect: () => void close(true) }
      );
    }
    return actions;
  });

  // Archive (Move to Inbox once archived) and Mark unread, each with the verb it shows in flight.
  const inboxActs = $derived.by(() => {
    const acts: { action: Action; busy: string | false }[] = [];
    if (mode !== 'view') return acts;
    if (can.archive)
      acts.push(
        item.archived_at === undefined
          ? {
              action: { label: 'Archive', icon: archiveBox, section: 'Inbox', onselect: () => void archive() },
              busy: submission.pending('archive') && 'Archiving…'
            }
          : {
              action: { label: 'Move to Inbox', icon: inboxTray, section: 'Inbox', onselect: () => void moveBack() },
              busy: submission.pending('archive') && 'Moving…'
            }
      );
    if (can.unread)
      acts.push({
        action: { label: 'Mark unread', icon: envelope, section: 'Inbox', onselect: () => void unread() },
        busy: submission.pending('unread') && 'Marking unread…'
      });
    return acts;
  });

  // DIG-946: where the Inbox acts would be all the ⋯ held (a notice, a question nobody asks you to
  // close, a credit), they are labeled buttons of their own, so the header holds no unnamed control.
  // Beside the item's own acts they are its less frequent ones, inside the ⋯ (ISS-88476).
  const inboxButtons = $derived(itemActs.length === 0 || heading !== undefined);
  const menu = $derived(inboxButtons ? itemActs : [...itemActs, ...inboxActs.map((a) => a.action)]);
  const menuBusy = $derived(inboxButtons ? false : (inboxActs.find((a) => a.busy !== false)?.busy ?? false));

  const DONE: Record<ItemDone, string> = {
    [ItemDone.Answered]: 'You answered it.',
    [ItemDone.Picked]: 'You picked.',
    [ItemDone.Acknowledged]: 'You acknowledged it.',
    [ItemDone.NotForMe]: 'You set it aside: not for you.',
    [ItemDone.Closed]: 'It is closed.',
    [ItemDone.Resolved]: 'It cleared on its own.'
  };

  /** DIG-507: why the node archived it by itself, once it waited on nobody. */
  const ARCHIVED_WHY: Record<ItemArchivedWhy, string> = {
    [ItemArchivedWhy.Settled]: 'Archived for you a week after it settled.',
    [ItemArchivedWhy.Unchanged]: 'Archived for you after 30 days with nothing new.'
  };

  /** "by Hermes, 2d ago, on Ben Ortiz's answer". */
  function closeLine(c: NonNullable<Item['close']>): string {
    const by = c.voice === Voice.Agent ? agentName : 'you';
    const on = c.answer === undefined ? undefined : item.answers.find((a) => a.hash === c.answer);
    return 'by ' + by + ', ' + relativeTime(c.at) + (on === undefined ? '' : ', on ' + answerer(on, self).name + "'s answer");
  }
  /** The agent's close a person's overruled, kept beside it. */
  const overruled = $derived(
    item.close?.voice === Voice.Person ? item.closes.find((c) => c !== item.close && c.closed && c.voice === Voice.Agent) : undefined
  );

  const optionLabel = (id: string | undefined): string | undefined => item.options.find((o) => o.id === id)?.label;
  const myPick = $derived(item.picks.find((p) => p.member.identity === self));
  const options = $derived([...item.options].sort((a, b) => Number(b.recommended) - Number(a.recommended)));

  const notice = $derived(
    noticeActions(item, {
      self,
      hostname: typeof location === 'undefined' ? '' : location.hostname,
      // The agent connected on Setup, which runs on this machine (DIG-378).
      agentConnected: item.agent_connected === true
    })
  );
  // An approval (DES-85466): its page is this item. Decline, or Not now for the member a promotion
  // names, ends it with the device key; signing is the command's.
  const approval = $derived(item.approval);
  const pageTitle = $derived(approval === undefined ? (heading?.title ?? item.title) : approvalTitle(approval, self));
  const declineLabel = $derived(
    approval?.kind === CircleApprovalKind.Promotion && approval.member?.identity === self ? 'Not now' : 'Decline'
  );
  const decline = (): Promise<void> => act('decline', () => client.declineApproval(approval?.id ?? ''));

  // Member review (DES-376): the item the node raised about a member in review, or the notice a
  // removed member finds. An admin keeps the member with Keep; removing them is the command shown.
  const reviewed = $derived(data.review !== undefined && 'data' in data.review.member ? data.review.member.data : undefined);
  const reviewSigners = $derived(data.review !== undefined && 'data' in data.review.signers ? data.review.signers.data : undefined);
  const review = $derived(reviewPage(item, reviewed, self));
  const canKeep = $derived(review === 'admin' && reviewed?.in_review_since !== undefined && item.done === undefined);
  const keep = (): Promise<void> => act('keep', () => client.keep(reviewed?.identity ?? ''));
  const reviewBadge = $derived.by((): { label: string; tone: 'warn' | 'good' | 'bad' | 'neutral' } => {
    if (review === 'removed') return { label: 'Revoked', tone: 'bad' };
    if (review === 'kept') return { label: 'Kept', tone: 'good' };
    if (item.done === undefined && reviewed?.in_review_since !== undefined)
      return review === 'admin' ? { label: 'Waiting on any admin', tone: 'warn' } : { label: 'Waiting on you', tone: 'warn' };
    if (reviewed?.review !== undefined)
      return reviewed.review.outcome === 'kept' ? { label: 'Kept', tone: 'good' } : { label: 'Revoked', tone: 'bad' };
    return { label: 'Ended', tone: 'neutral' };
  });
  const reviewSince = $derived(
    review === 'admin' && reviewed?.in_review_since !== undefined
      ? 'in review since ' + clockTime(reviewed.in_review_since)
      : clockTime(item.created_at)
  );

  const reviewHeading = $derived(item.status === ItemStatus.Draft ? 'Why ' + agentName + ' drafted it' : agentName + "'s review");
</script>

<PageHeader
  title={pageTitle}
  crumbs={[{ label: 'Inbox', href: href.inbox() }]}
  source={heading && item.about ? { label: heading.source, href: href.message(item.about) } : undefined}
>
  {#snippet actions()}
    {#if canKeep}
      <Button busy={submission.pending('keep') && 'Keeping…'} disabled={submission.busy()} onclick={keep}>Keep</Button>
    {:else if review === 'member' && data.status.notes_awaiting_approval > 0}
      <Button variant="primary" href={href.feed()}>Open your waiting note</Button>
    {/if}
    {#if approval?.state === CircleApprovalState.Waiting}
      <Button busy={submission.pending('decline') && 'Declining…'} disabled={submission.busy()} onclick={decline}>{declineLabel}</Button>
    {/if}
    {#if inboxButtons}
      {#each inboxActs as { action, busy } (action.label)}
        {#if 'onselect' in action}
          <Button {busy} disabled={submission.busy()} onclick={action.onselect}>{action.label}</Button>
        {/if}
      {/each}
    {/if}
    <ActionMenu actions={menu} busy={menuBusy} disabled={submission.busy()} />
  {/snippet}
</PageHeader>

{#if review}
  <p class="dg-muted -mt-2 mb-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs" data-testid="item-subline">
    <StatusBadge wrap status={reviewBadge} />
    <span>From your node · {reviewSince}</span>
  </p>
{:else if approval}
  <p class="dg-muted -mt-2 mb-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs" data-testid="item-subline">
    <StatusBadge wrap status={approvalBadge(approval, self)} />
    <span>
      From {approval.started_by.identity === self ? 'you' : approval.started_by.name.split(' ')[0]} · {clockTime(approval.created_at)}
    </span>
  </p>
{:else if heading}
  <p class="dg-muted -mt-2 mb-4 text-xs" data-testid="item-subline">
    <span data-testid="item-sender">
      {from.lead.charAt(0).toUpperCase() + from.lead.slice(1)}
      {#if from.agent}<AgentName author={from.agent} {self} />{/if}
    </span>, {dayAndAge(item.created_at)}, {item.archived_at === undefined ? itemStatus(item.status).label : 'Archived'}
  </p>
  {#if item.status !== ItemStatus.Draft}<p class="mb-3 text-sm" data-testid="item-nothing-asked">A notice: nothing is asked of you.</p>{/if}
{:else}
  <p class="dg-muted -mt-2 mb-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs" data-testid="item-subline">
    <StatusBadge status={item.archived_at === undefined ? itemStatus(item.status) : { label: 'Archived', tone: 'neutral' }} />
    <span>{itemKind(item)}</span>
    <span data-testid="item-sender">
      {from.lead}
      {#if from.agent}<AgentName author={from.agent} {self} />{/if}
    </span>
    <span>{itemTo(item, self)}</span>
    <span>{relativeTime(item.created_at)}</span>
    {#if item.reviewed_at}<span>reviewed {relativeTime(item.reviewed_at)}</span>{/if}
  </p>
{/if}

<ErrorBanner errors={submission.errors} />

{#if review && reviewed}
  <ReviewPanel page={review} {item} member={reviewed} signers={reviewSigners} {self} />
{:else if approval}
  <ApprovalPanel {approval} {self} />
{:else if mode === 'edit'}
  <form
    class="dg-card p-4"
    aria-label="Edit the draft"
    onsubmit={(e) => {
      e.preventDefault();
      void save();
    }}
  >
    <label class="mb-4 block">
      <span class="dg-label mb-1 block">Title</span>
      <input class="dg-input" type="text" bind:value={title} />
    </label>
    <label class="mb-4 block">
      <span class="dg-label mb-1 block">Detail</span>
      <textarea class="dg-input min-h-40" bind:value={detail}></textarea>
    </label>
    <div class="flex flex-wrap justify-end gap-2">
      <Button disabled={submission.busy()} onclick={() => (mode = 'view')}>Cancel</Button>
      <Button variant="primary" type="submit" busy={submission.pending('save') && 'Saving…'} disabled={submission.busy()}>Save</Button>
    </div>
  </form>
{:else if heading}
  {#if item.adopted === CreditAdopted.AsHowAgentWorks}<p class="mb-3 text-sm">Taken into how their agent works.</p>{/if}
  <CreditIdeas {ideas} sent={item.status !== ItemStatus.Draft} />
{:else if item.detail !== '' || item.closed || (item.about && !item.source) || item.deadline_at || item.link}
  <article class="dg-card p-4">
    {#if item.detail !== ''}<p
        class="text-sm break-words whitespace-pre-wrap {item.voice === Voice.Person ? '' : 'dg-agent'}"
        data-testid="item-detail"
      >
        <ReviewText review={item.detail} />
      </p>{/if}
    {#if item.closed || (item.about && !item.source) || item.deadline_at || item.link}
      <dl class="mt-3 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
        {#if item.close?.closed}
          <dt class="dg-muted">Closed</dt>
          <dd data-testid="item-closed">{closeLine(item.close)}</dd>
        {/if}
        {#if overruled}
          <dt class="dg-muted">{agentName} closed it</dt>
          <dd data-testid="item-agent-close">{closeLine(overruled)}</dd>
        {/if}
        {#if item.deadline_at && !item.closed}
          <dt class="dg-muted">Deadline</dt>
          <dd>
            {relativeTime(item.deadline_at)}{#if optionLabel(item.default_option)}, then {optionLabel(item.default_option)}{/if}
          </dd>
        {/if}
        {#if item.link}
          <!-- DIG-124: where the idea was filed, or already was. -->
          <dt class="dg-muted">Filed as</dt>
          <dd data-testid="item-link"><ReviewText review={item.link} /></dd>
        {/if}
        {#if item.about && !item.source}
          <dt class="dg-muted">From</dt>
          <dd><a class="dg-link" href={href.message(item.about)}>the message it came from</a></dd>
        {/if}
      </dl>
    {/if}
  </article>
{/if}

{#if item.about && item.source && !heading}
  <!-- ISS-85463: the paragraph of the message it came from, the words that produced it marked. -->
  <h2 class="dg-label mt-6 mb-2">Where it came from</h2>
  <figure class="dg-card p-4" data-testid="item-source">
    <blockquote class="text-sm break-words whitespace-pre-wrap">
      {item.source.before}<mark class="rounded bg-amber-100 px-0.5 text-inherit dark:bg-amber-900/60" data-testid="item-source-quote">
        {item.source.quote}
      </mark>{item.source.after}
    </blockquote>
    <figcaption class="mt-3 text-sm"><a class="dg-link" href={href.message(item.about)}>The full message</a></figcaption>
  </figure>
{/if}

{#if item.drafted}
  <h2 class="dg-label mt-6 mb-2">{agentName}'s words</h2>
  <div class="dg-card p-4" data-testid="item-drafted">
    <p class="mb-2 text-sm font-medium">{item.drafted.title}</p>
    <p class="dg-muted text-sm break-words whitespace-pre-wrap"><ReviewText review={item.drafted.detail} /></p>
  </div>
{/if}

{#if (item.kind === ItemKind.Question || item.answers.length > 0) && !can.draft}
  <AnswerList
    {item}
    {self}
    {unblocked}
    naming={mode === 'name'}
    name={can.close ? (hash) => void close(true, hash) : undefined}
    closing={item.answers.find((a) => submission.pending('close-' + a.hash))?.hash}
    busy={submission.busy()}
    onCancel={can.close ? () => (mode = 'view') : undefined}
  />
  {#if (item.note_replies ?? []).length > 0}
    <h2 class="dg-label mt-6 mb-2">Replies to the note · {(item.note_replies ?? []).length}</h2>
    <ul class="dg-card dg-rows" aria-label="Replies to the note">
      {#each item.note_replies ?? [] as r (r.hash)}
        {@const who = answerer(r, self)}
        <li class="px-4 py-3" data-testid="item-note-reply">
          <p class="dg-muted mb-1 flex flex-wrap items-center gap-2 text-xs">
            <span class="font-medium text-stone-900 dark:text-stone-100">
              {#if who.agent}<AgentName author={r.author} {self} />{:else}{who.name}{/if}
            </span>
            <span class="rounded border border-stone-200 px-1 dark:border-stone-700">reply to the note</span>
            <span>{relativeTime(r.created_at)}</span>
            {#if unblocked?.hash === r.hash}<span>· unblocked it</span>{/if}
          </p>
          <p class="text-sm break-words whitespace-pre-wrap {who.agent ? 'dg-agent' : ''}"><ReviewText review={r.text} /></p>
        </li>
      {/each}
    </ul>
  {/if}
{/if}

{#if item.review}
  <h2 class="dg-label mt-6 mb-2">{reviewHeading}</h2>
  <div class="dg-card p-4">
    <p class="text-sm break-words" data-testid="item-review">
      <ReviewText review={item.review} />
    </p>
  </div>
{/if}

<!-- A cancelled invite says so in place of the email (item-invite-cancelled), which is why it settled. -->
{#if item.done !== undefined && item.done !== ItemDone.Closed && item.invite_cancelled_at === undefined}
  <p class="dg-muted mt-4 text-sm" data-testid="item-done">
    {DONE[item.done]}{#if myPick}&nbsp;{optionLabel(myPick.option_id)}, {relativeTime(myPick.picked_at)}.{/if}
  </p>
{/if}

{#if item.archived_at !== undefined && item.archived_why !== undefined}
  <p class="dg-muted mt-4 text-sm" data-testid="item-archived-why">{ARCHIVED_WHY[item.archived_why]}</p>
{/if}

{#if mode === 'discard'}
  <div class="mt-6 border-t border-stone-200 pt-4 dark:border-stone-800">
    <p class="mb-2 text-sm">Discard this draft? Nothing was sent.</p>
    <div class="flex gap-2">
      <Button variant="danger" busy={submission.pending('discard') && 'Discarding…'} disabled={submission.busy()} onclick={discard}>
        Discard
      </Button>
      <Button disabled={submission.busy()} onclick={() => (mode = 'view')}>Cancel</Button>
    </div>
  </div>
{:else if mode === 'reply'}
  <form
    class="mt-6"
    aria-label="Reply"
    onsubmit={(e) => {
      e.preventDefault();
      void sendReply();
    }}
  >
    <label class="dg-label mb-2 block" for="item-reply">Your reply</label>
    <div class="dg-card p-4">
      <textarea id="item-reply" class="dg-input min-h-24" bind:this={replyBox} bind:value={reply}></textarea>
      <div class="mt-3 flex justify-end gap-2">
        <Button disabled={submission.busy()} onclick={() => (mode = 'view')}>Cancel</Button>
        <Button
          variant="primary"
          type="submit"
          busy={submission.pending('reply') && 'Sending…'}
          disabled={submission.busy() || reply.trim() === ''}
        >
          Send reply
        </Button>
      </div>
    </div>
  </form>
{:else if mode === 'view'}
  {#if item.invite_cancelled_at}
    <p class="mt-4 text-sm" data-testid="item-invite-cancelled">
      You cancelled this invite {relativeTime(item.invite_cancelled_at)}. No one can join with it.
    </p>
  {:else if item.invite_email}
    <section class="dg-card mt-4 p-4" aria-label="The invite email" data-testid="item-invite-email">
      <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
        <dt class="dg-muted">To</dt>
        <dd class="break-words">{item.invite_email.to}</dd>
        <dt class="dg-muted">Subject</dt>
        <dd class="break-words">{item.invite_email.subject}</dd>
      </dl>
      <pre class="mt-3 font-sans text-sm break-words whitespace-pre-wrap" data-testid="item-invite-email-text">{item.invite_email
          .text}</pre>
      <div class="mt-3"><Button variant="secondary" href={item.invite_email.mailto}>Open in your mail app</Button></div>
    </section>
  {:else if item.invite_email_problem}
    <p class="mt-4 text-sm" role="alert" data-testid="item-invite-email-problem">
      The email cannot be shown: {item.invite_email_problem}. On your machine, <code>digestif invite email</code> prints it.
    </p>
  {/if}
  {#if notice.link}
    <p class="mt-4 text-sm"><a class="dg-link" href={notice.link.href} data-testid="item-path">{notice.link.text}</a></p>
  {:else if notice.address}
    <p class="mt-4 text-sm" data-testid="item-address">
      {notice.address.text}. On your machine, open <code>{notice.address.address}</code>
    </p>
  {/if}
  {#if notice.open}
    <div class="mt-4"><Button variant="primary" href={notice.open.href}>{notice.open.label}</Button></div>
  {/if}
  {#if notice.agent}
    <div class="mt-4">
      {#if notice.agent.action === 'ask'}
        <Button
          variant="secondary"
          busy={submission.pending('ask-agent') && 'Asking…'}
          disabled={submission.busy() || notice.agent.disabled}
          onclick={askAgent}
        >
          {notice.agent.label}
        </Button>
      {:else}
        <Button variant="secondary" href={notice.agent.href}>{notice.agent.label}</Button>
      {/if}
    </div>
  {/if}
  {#if notice.retry}
    <div class="mt-4">
      <Button
        variant="secondary"
        busy={(submission.pending('retry-filing') || notice.retry.waiting) && 'Trying again…'}
        disabled={submission.busy() || notice.retry.waiting}
        onclick={retryFiling}
      >
        {notice.retry.label}
      </Button>
    </div>
  {/if}
  <!-- Presses that end together share their time, so a reply is keyed by its place: replies only ever append, oldest first. -->
  {#each item.retry?.replies ?? [] as r, i (i)}
    <div class="dg-card mt-4 p-4" data-testid="item-retry-reply">
      <p class="text-sm break-words whitespace-pre-wrap"><ReviewText review={r.text} /></p>
      <p class="dg-muted mt-2 text-xs">{agentName}, {relativeTime(r.created_at)}</p>
    </div>
  {/each}
  {#if item.agent_ask}
    <div class="dg-card mt-4 p-4" data-testid="item-agent-ask">
      {#if agentAskText(item)}<p class="text-sm font-medium">{agentAskText(item)}</p>{/if}
      {#if item.agent_ask.reply}
        <p class="dg-muted mt-2 text-sm break-words whitespace-pre-wrap" data-testid="item-agent-reply">
          <ReviewText review={item.agent_ask.reply} />
        </p>
      {/if}
      <p class="dg-muted mt-2 text-xs">{agentName}, {relativeTime(item.agent_ask.at)}</p>
    </div>
  {/if}
  <div class="mt-4 flex flex-wrap gap-2">
    {#if can.draft}
      <Button variant="primary" busy={submission.pending('send') && 'Sending…'} disabled={submission.busy()} onclick={send}>Send</Button>
    {:else if can.pick && item.subject !== ItemSubject.Suggestion}
      {#each options as option (option.id)}
        <Button
          variant={option.recommended ? 'primary' : 'secondary'}
          busy={submission.pending('pick-' + option.id) && 'Picking…'}
          disabled={submission.busy()}
          onclick={() => pick(option.id)}
        >
          {option.label}
        </Button>
      {/each}
    {:else if can.markSent}
      <Button variant="primary" busy={submission.pending('mark-sent') && 'Marking sent…'} disabled={submission.busy()} onclick={markSent}>
        Mark sent
      </Button>
    {/if}
    {#if can.cancelInvite}
      <Button
        variant="danger"
        busy={submission.pending('cancel-invite') && 'Cancelling…'}
        disabled={submission.busy()}
        onclick={cancelInvite}
      >
        Cancel invite
      </Button>
    {/if}
  </div>
  {#if item.reply_to}
    <DraftReply
      replyTo={item.reply_to}
      {agentName}
      agentAnswer={item.agent_answer}
      draftReply={item.draft_reply}
      canPost={data.status.stage === Stage.Active}
      onposted={() => invalidateAll()}
    />
  {/if}
  {#if can.answer}
    <form
      class="mt-6"
      aria-label="Answer the question"
      onsubmit={(e) => {
        e.preventDefault();
        void handleAnswer();
      }}
    >
      <label class="dg-label mb-2 block" for="item-answer">Your answer</label>
      {#if item.agent_answer}<p class="dg-muted mb-2 text-sm" data-testid="item-agent-answer">
          From {agentName}'s draft{#if item.agent_answer.reason}: {item.agent_answer.reason}{/if}
        </p>{/if}
      <div class="dg-card p-4">
        <textarea id="item-answer" class="dg-input min-h-24" bind:value={answer}></textarea>
        <div class="mt-3 flex justify-end">
          <Button variant="primary" type="submit" busy={submission.pending('answer') && 'Answering…'} disabled={submission.busy()}>
            Answer
          </Button>
        </div>
      </div>
    </form>
  {/if}
{/if}
