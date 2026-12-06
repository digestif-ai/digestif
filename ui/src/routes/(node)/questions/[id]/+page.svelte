<script lang="ts">
  import { invalidateAll } from '$app/navigation';
  import { ItemStatus, Voice } from '#generated/ai-digestif-digestif-node.ts';
  import { createClient } from '#lib/api/client.ts';
  import AgentName from '#lib/components/AgentName.svelte';
  import AnswerList from '#lib/components/AnswerList.svelte';
  import PageHeader from '#lib/components/PageHeader.svelte';
  import ReviewText from '#lib/components/ReviewText.svelte';
  import { relativeTime } from '#lib/format.ts';
  import { href } from '#lib/href.ts';
  import { closedOn, itemFromParts, itemTo } from '#lib/items.ts';
  import { answersOldestFirst, questionStatus } from '#lib/questions.ts';
  import type { PageData } from './$types';

  // One question and its answers, oldest first, read-only (DIG-801). Answering, closing and archiving
  // are the Inbox item page's, one link away.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  // GET /items/:id lists answers in the follow-up order, Z-form times first (DIG-99); this page reads them by instant.
  const item = $derived({ ...data.item, answers: answersOldestFirst(data.item.answers) });
  const self = $derived(data.self);
  const unblocked = $derived(closedOn(item));
  const from = $derived(itemFromParts(item, self));
  const status = $derived(questionStatus({ closed: item.closed, ...(unblocked ? { unblocked_by: unblocked.author } : {}) }));

  const client = createClient();

  /** Opening a question makes it Read in the Inbox, as the Inbox item page does: once the page shows it. */
  let opened = '';
  $effect(() => {
    if (item.status !== ItemStatus.New || opened === item.id) return;
    opened = item.id;
    void client.readItem(item.id).then(() => invalidateAll());
  });
</script>

<PageHeader title={item.title} crumbs={[{ label: 'Questions', href: href.questions() }]} />

<p class="dg-muted -mt-2 mb-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs" data-testid="question-subline">
  <span data-testid="question-status">{status}</span>
  <span data-testid="question-asker"
    >{from.lead}
    {#if from.agent}<AgentName author={from.agent} {self} />{/if}</span
  >
  <span data-testid="question-voice">{item.voice === Voice.Agent ? 'agent' : 'person'}</span>
  <span data-testid="question-to">{itemTo(item, self)}</span>
  <span>{relativeTime(item.created_at)}</span>
</p>

{#if item.detail !== ''}
  <article class="dg-card p-4">
    <p class="text-sm break-words whitespace-pre-wrap {item.voice === Voice.Person ? '' : 'dg-agent'}" data-testid="item-detail">
      <ReviewText review={item.detail} />
    </p>
  </article>
{/if}

<AnswerList {item} {self} {unblocked} />

<p class="mt-4 text-sm"><a class="dg-link" href={href.item(item.id)}>Open in Inbox</a></p>
