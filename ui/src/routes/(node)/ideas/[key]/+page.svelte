<script lang="ts">
  import PageHeader from '#lib/components/PageHeader.svelte';
  import StatusBadge from '#lib/components/StatusBadge.svelte';
  import { relativeTime } from '#lib/format.ts';
  import { href } from '#lib/href.ts';
  import { IDEA_NO_ADOPTION, ideaAdoptedBy, ideaHow, ideaMeta, ideaNoteHeld, ideaRetracted, ideaTrackerHref } from '#lib/ideas.ts';
  import type { PageData } from './$types';

  // One idea in one column (DIG-817): its text, the paragraph of its source with the quote marked, who adopted it how and when,
  // the viewer's own agent record when they adopted it, and the other ideas from the same note, shown as related, nothing merged.
  // Only the idea's author is given the tracker link; the node leaves it out for everyone else. The discussion is not here.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const idea = $derived(data.idea);
  const retracted = $derived(ideaRetracted(idea));
</script>

<!-- The header's h1 is a flex item that cannot shrink below its longest word; here it may, so a long title wraps on a phone. -->
<div class="[&_h1]:min-w-0 [&_h1]:[overflow-wrap:anywhere]">
  <PageHeader title={idea.title === '' ? 'Idea' : idea.title} crumbs={[{ label: 'Ideas', href: href.ideas() }]} />
</div>

<p class="dg-muted -mt-2 mb-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs" data-testid="idea-subline">
  <span data-testid="idea-meta">{ideaMeta(idea)}</span>
  {#if retracted !== undefined}<StatusBadge status={retracted} />{/if}
  {#if ideaNoteHeld(idea)}<a class="dg-link inline-flex min-h-11 items-center" href={href.message(idea.about)}>Open the note</a>{/if}
</p>

<section class="dg-card mb-4 p-4" aria-label="Source">
  {#if retracted !== undefined}
    <p class="dg-muted text-sm" data-testid="idea-retracted">The note this idea came from was retracted.</p>
  {:else if idea.source !== undefined}
    <p class="text-sm break-words whitespace-pre-wrap" data-testid="idea-source">
      {idea.source.before}<mark class="rounded bg-amber-100 px-0.5 dark:bg-amber-900" data-testid="idea-quote">{idea.source.quote}</mark
      >{idea.source.after}
    </p>
  {:else}
    <p class="text-sm break-words whitespace-pre-wrap" data-testid="idea-text">{idea.quote ?? idea.title}</p>
  {/if}
</section>

<section class="dg-card mb-4" aria-labelledby="idea-adopters">
  <h2 id="idea-adopters" class="px-4 pt-3 text-sm font-medium" data-testid="idea-adopted-by">{ideaAdoptedBy(idea.adoptions.length)}</h2>
  {#if idea.adoptions.length === 0}
    <p class="dg-muted px-4 py-3 text-sm" data-testid="idea-no-adoption">{IDEA_NO_ADOPTION}</p>
  {:else}
    <ul>
      {#each idea.adoptions as adoption (adoption.member.identity)}
        {@const tracker = ideaTrackerHref(adoption.link)}
        <li class="border-t border-stone-200 px-4 py-3 text-sm first:border-t-0 dark:border-stone-800" data-testid="idea-adoption">
          <p><a class="dg-link" href={href.member(adoption.member.identity)}>{adoption.member.name}</a></p>
          <p class="dg-muted text-xs">
            <span data-testid="idea-how">{ideaHow(adoption.how)}</span> · {relativeTime(adoption.at)}
          </p>
          <p class="flex flex-wrap gap-x-4 text-xs">
            {#if tracker !== undefined}<a class="dg-link inline-flex min-h-11 items-center" href={tracker} data-testid="idea-link"
                >Open the tracker link</a
              >{/if}
            {#if adoption.credit_item_id !== undefined}<a
                class="dg-link inline-flex min-h-11 items-center"
                href={href.item(adoption.credit_item_id)}>Open the credit</a
              >{/if}
          </p>
        </li>
      {/each}
    </ul>
  {/if}
</section>

{#if idea.your_agent !== undefined}
  <section class="dg-card mb-4 p-4" aria-labelledby="idea-your-agent">
    <h2 id="idea-your-agent" class="text-sm font-medium">Your agent</h2>
    <p class="dg-muted text-xs">
      <span data-testid="idea-your-how">{ideaHow(idea.your_agent.how)}</span> · {relativeTime(idea.your_agent.at)}
    </p>
    {#if idea.your_agent.credit_item_id !== undefined}
      <p class="text-xs">
        <a class="dg-link inline-flex min-h-11 items-center" href={href.item(idea.your_agent.credit_item_id)}>Open the credit</a>
      </p>
    {/if}
  </section>
{/if}

{#if data.related.length > 0}
  <section class="dg-card mb-4" aria-labelledby="idea-related">
    <h2 id="idea-related" class="px-4 pt-3 text-sm font-medium">Other ideas from this note</h2>
    <ul>
      {#each data.related as other (other.key)}
        <li class="px-4 py-2 text-sm" data-testid="idea-related-row">
          <a class="dg-link inline-flex min-h-11 items-center" href={href.idea(other.key)}>{other.title}</a>
        </li>
      {/each}
    </ul>
  </section>
{/if}
