<script lang="ts">
  import type { CreditIdea } from '#generated/ai-digestif-digestif-node.ts';
  import { noteDate } from '#lib/format.ts';
  import { reviewParts, workStatus } from '#lib/items.ts';
  import Marked from './Marked.svelte';
  import StatusBadge from './StatusBadge.svelte';

  // DIG-842: a credit's ideas, one row each: the idea, which opens the work filed for it, then the
  // message's words it came from, and what was taken when that says more. A tracker key opens
  // nowhere, so it stands beside the title as text.
  // DIG-851: on a sent credit each filed idea ends with where its work stands, as the adopter's node
  // last reported it; with nothing reported it says that, never a status.
  interface Props {
    ideas: CreditIdea[];
    sent: boolean;
  }

  let { ideas, sent }: Props = $props();

  const target = (link: string | undefined): string | undefined => {
    const parts = link === undefined ? [] : reviewParts(link);
    const only = parts.length === 1 ? parts[0] : undefined;
    return only !== undefined && 'href' in only ? String(only.href) : undefined;
  };
</script>

<ul class="dg-card dg-rows" aria-label="Ideas">
  {#each ideas as idea, i (i)}
    {@const url = target(idea.link)}
    <li class="relative px-4 py-3 text-sm break-words" data-testid="credit-idea">
      <p class="font-medium">
        {#if url}<a class="dg-link after:absolute after:inset-0" href={url} rel="noopener noreferrer"><Marked text={idea.title} /></a
          >{:else}<Marked text={idea.title} />{#if idea.link}<span class="dg-muted ml-2 font-normal">{idea.link}</span>{/if}{/if}
      </p>
      {#if idea.quote}<p class="dg-muted mt-1" data-testid="credit-idea-quote"><Marked text={idea.quote} /></p>{/if}
      {#if idea.taken}<p class="mt-1" data-testid="credit-idea-taken"><Marked text={idea.taken} /></p>{/if}
      {#if sent && idea.link}
        {@const work = idea.work_status === undefined ? undefined : workStatus(idea.work_status)}
        <p class="dg-muted mt-1 flex items-center gap-2 text-xs" data-testid="credit-idea-status">
          {#if work && idea.work_status_at}<StatusBadge status={work} /><span>since {noteDate(idea.work_status_at)}</span>{:else}Status not
            reported{/if}
        </p>
      {/if}
    </li>
  {/each}
</ul>
