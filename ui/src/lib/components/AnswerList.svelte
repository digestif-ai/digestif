<script lang="ts">
  import { ItemKind, type Item, type ItemAnswer } from '#generated/ai-digestif-digestif-node.ts';
  import AgentName from '#lib/components/AgentName.svelte';
  import Button from '#lib/components/Button.svelte';
  import ReviewText from '#lib/components/ReviewText.svelte';
  import { relativeTime } from '#lib/format.ts';
  import { answerer, onlyMine } from '#lib/items.ts';

  // An item's answers, or the replies on a notice or a choice: the same block on the Inbox item page and
  // wherever else an item is read. The author's acts are optional; without them it only reads.
  interface Props {
    item: Item;
    self: string | undefined;
    /** The answer the item's close names, marked "· unblocked it". */
    unblocked?: ItemAnswer | undefined;
    /** Naming mode: the asker picks the answer that unblocked them. */
    naming?: boolean;
    /** Names an answer as the one that unblocked the asker; with `naming`, shows "This unblocked it". */
    name?: ((answerHash: string) => void) | undefined;
    /** The hash of the answer being named, while it is sent. */
    closing?: string | undefined;
    /** Whether a request is in flight, which disables the buttons. */
    busy?: boolean;
    /** Leaves naming mode; with `naming`, shows Cancel. */
    onCancel?: (() => void) | undefined;
  }

  let { item, self, unblocked, naming = false, name, closing, busy = false, onCancel }: Props = $props();
  const heading = $derived(item.kind === ItemKind.Question ? 'Answers' : 'Replies');
</script>

<h2 class="dg-label mt-6 mb-2">{heading} · {item.answers.length}</h2>
{#if onlyMine(item, self)}
  <p class="dg-muted mb-2 text-sm" data-testid="item-only-you">Only you can read these replies. Nobody else reads them, your agent included.</p>
{/if}
<ul class="dg-card dg-rows" aria-label={heading}>
  {#each item.answers as a (a.hash)}
    {@const who = answerer(a, self)}
    <li class="px-4 py-3" data-testid="item-answer">
      <p class="dg-muted mb-1 flex flex-wrap items-center gap-2 text-xs">
        <span class="font-medium text-stone-900 dark:text-stone-100"
          >{#if who.agent}<AgentName author={a.author} {self} />{:else}{who.name}{/if}</span
        >
        <span class="rounded border border-stone-200 px-1 dark:border-stone-700">{who.voice}</span>
        <span>{relativeTime(a.created_at)}</span>
        {#if unblocked?.hash === a.hash}<span>· unblocked it</span>{/if}
      </p>
      <p class="text-sm break-words whitespace-pre-wrap {who.agent ? 'dg-agent' : ''}"><ReviewText review={a.text} /></p>
      {#if naming && name !== undefined && unblocked?.hash !== a.hash}
        <div class="mt-2">
          <Button busy={closing === a.hash && 'Closing…'} disabled={busy} onclick={() => name(a.hash)}>This unblocked it</Button>
        </div>
      {/if}
    </li>
  {:else}
    <li class="dg-muted px-4 py-6 text-center text-sm">No answers yet</li>
  {/each}
</ul>
{#if naming && onCancel !== undefined}
  <div class="mt-2"><Button disabled={busy} onclick={onCancel}>Cancel</Button></div>
{/if}
