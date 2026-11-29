<script lang="ts">
  import { createClient, IDEAS_PAGE } from '#lib/api/client.ts';
  import Empty from '#lib/components/Empty.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import MoreButton from '#lib/components/MoreButton.svelte';
  import StatusBadge from '#lib/components/StatusBadge.svelte';
  import { href } from '#lib/href.ts';
  import { ideaCount, ideaMeta, ideaRetracted, ideaYouAdopted } from '#lib/ideas.ts';
  import { More } from '#lib/more.svelte.ts';
  import type { PageData } from './$types';

  // The ideas members have adopted, 25 a page with More (DIG-815). Each row is one link to its idea: the
  // title, who wrote the source and when, a neutral count pill and "You adopted" when the member did.
  // Color is only for the retracted badge.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const client = createClient();
  const ideas = $derived(
    new More(
      data.ideas,
      (x) => x.cursor,
      (page) => client.ideas({}, page),
      IDEAS_PAGE
    )
  );
</script>

<div class="dg-card overflow-hidden">
  {#if ideas.rows.length === 0}
    <Empty text="No ideas yet. Ideas you and others adopt from sources show here." />
  {:else}
    <ul aria-label="Ideas">
      {#each ideas.rows as idea (idea.key)}
        {@const retracted = ideaRetracted(idea)}
        {@const adopted = ideaYouAdopted(idea)}
        <li class="border-t border-stone-200 first:border-t-0 dark:border-stone-800" data-testid="idea-row">
          <a
            class="flex min-h-11 items-center gap-3 px-3 py-2 text-sm hover:bg-stone-50 dark:hover:bg-stone-900"
            href={href.idea(idea.key)}
          >
            <span class="min-w-0 flex-1">
              <span class="block" data-testid="idea-title">{idea.title}</span>
              <span class="dg-muted block text-xs" data-testid="idea-meta">{ideaMeta(idea)}</span>
            </span>
            {#if retracted !== undefined}<StatusBadge status={retracted} />{/if}
            {#if adopted !== undefined}<span class="dg-muted shrink-0 text-xs" data-testid="idea-you-adopted">{adopted}</span>{/if}
            <span
              class="shrink-0 rounded-full bg-stone-100 px-2 py-0.5 text-xs font-medium text-stone-600 dark:bg-stone-800 dark:text-stone-300"
              data-testid="idea-count">{ideaCount(idea.adoptions)}</span
            >
          </a>
        </li>
      {/each}
    </ul>
  {/if}
</div>
<ErrorBanner errors={ideas.errors} />
<MoreButton list={ideas} label="More ideas" />
