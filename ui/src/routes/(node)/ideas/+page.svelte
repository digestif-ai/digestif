<script lang="ts">
  import { afterNavigate } from '$app/navigation';
  import { createClient, IDEAS_PAGE } from '#lib/api/client.ts';
  import Empty from '#lib/components/Empty.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import MoreButton from '#lib/components/MoreButton.svelte';
  import StatusBadge from '#lib/components/StatusBadge.svelte';
  import { href } from '#lib/href.ts';
  import { IDEA_SORTS, ideaCount, ideaFilter, ideaFiltersOn, ideaMeta, ideaPeople, ideaRetracted, ideaYouAdopted } from '#lib/ideas.ts';
  import { More } from '#lib/more.svelte.ts';
  import type { PageData } from './$types';

  // The ideas members have adopted, 25 a page with More (DIG-815). Each row is one link to its idea: the
  // title, who wrote the source and when, a neutral count pill and "You adopted" when the member did.
  // Color is only for the retracted badge. The Filters menu, built like the Inbox's, sorts (newest or most
  // adopted) and narrows by author and adopter; all three live in the URL and the node applies them (DIG-816).
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const client = createClient();
  const view = $derived(data.view);
  const ideas = $derived(
    new More(
      data.ideas,
      (x) => x.cursor,
      (page) => client.ideas(ideaFilter(data.view), page),
      IDEAS_PAGE
    )
  );
  const on = $derived(ideaFiltersOn(view));
  const people = $derived(
    ideaPeople(
      data.members,
      data.self,
      // The authors of the loaded rows, then any person the address names who is not among them, so the chosen one is always shown.
      [
        ...ideas.rows.map((r) => r.author),
        ...[view.author, view.adopter].filter((id): id is string => id !== undefined).map((id) => ({ identity: id, name: id }))
      ]
    )
  );
  const clear = href.ideas();
  const sortLinks = $derived(
    IDEA_SORTS.map((s) => ({
      label: s.label,
      on: (view.sort ?? 'newest') === s.sort,
      href: href.ideas({ ...view, sort: s.sort === 'newest' ? undefined : s.sort })
    }))
  );
  const authorLinks = $derived(
    people.map((p) => ({ label: p.label, on: view.author === p.identity, href: href.ideas({ ...view, author: p.identity }) }))
  );
  const adopterLinks = $derived(
    people.map((p) => ({ label: p.label, on: view.adopter === p.identity, href: href.ideas({ ...view, adopter: p.identity }) }))
  );

  // The Filters menu is a <details>, closed by hand as the Inbox's is: after any navigation, on a press
  // outside it, and on Escape, which puts focus back on the Filters button.
  let menu: HTMLDetailsElement | undefined = $state();
  let button: HTMLElement | undefined = $state();

  afterNavigate(() => {
    if (menu !== undefined) menu.open = false;
  });

  function outside(event: PointerEvent): void {
    if (menu?.open === true && event.target instanceof Node && !menu.contains(event.target)) menu.open = false;
  }

  function escape(event: KeyboardEvent): void {
    if (event.key !== 'Escape' || menu?.open !== true) return;
    menu.open = false;
    button?.focus();
  }
</script>

<svelte:window onpointerdown={outside} onkeydown={escape} />

{#snippet check(link: { label: string; on: boolean; href: string })}
  <a
    href={link.href}
    aria-current={link.on ? 'true' : undefined}
    class="flex min-h-11 items-center px-4 text-sm hover:bg-stone-50 dark:hover:bg-stone-800 {link.on ? 'font-medium' : ''}"
    ><span aria-hidden="true" class="mr-2 inline-block w-4">{link.on ? '✓' : ''}</span>{#if link.on}<span class="sr-only"
        >Showing
      </span>{/if}{link.label}</a
  >
{/snippet}

<div class="mb-3 flex flex-wrap items-center gap-3">
  <details class="relative" bind:this={menu}>
    <summary
      bind:this={button}
      class="inline-flex min-h-11 cursor-pointer list-none items-center rounded-md border border-stone-300 bg-white px-3 text-sm dark:border-stone-700 dark:bg-stone-900"
      >Filters{on ? ' (on)' : ''}</summary
    >
    <div class="dg-card absolute left-0 z-10 mt-1 max-h-[70vh] w-64 max-w-[calc(100vw-2rem)] overflow-x-hidden overflow-y-auto shadow-lg">
      <nav aria-label="Sort ideas">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">Sort</p>
        {#each sortLinks as link (link.label)}{@render check(link)}{/each}
      </nav>
      <nav aria-label="Filter by author" class="border-t border-stone-200 dark:border-stone-800">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">Author</p>
        {#each authorLinks as link (link.href)}{@render check(link)}{/each}
      </nav>
      <nav aria-label="Filter by adopter" class="border-t border-stone-200 dark:border-stone-800">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">Adopter</p>
        {#each adopterLinks as link (link.href)}{@render check(link)}{/each}
      </nav>
    </div>
  </details>
</div>

<ErrorBanner errors={data.errors} />
<div class="dg-card overflow-hidden">
  {#if ideas.rows.length === 0}
    {#if on}
      <Empty text="No ideas match these filters"><a class="dg-link inline-flex min-h-11 items-center" href={clear}>Clear filters</a></Empty>
    {:else}
      <Empty text="No ideas yet. Ideas you and others adopt from sources show here." />
    {/if}
  {:else}
    <ul aria-label="Ideas">
      {#each ideas.rows as idea (idea.key)}
        {@const retracted = ideaRetracted(idea)}
        {@const adopted = ideaYouAdopted(idea)}
        <li class="border-t border-stone-200 first:border-t-0 dark:border-stone-800" data-testid="idea-row">
          <a
            class="flex min-h-11 flex-col gap-1 px-3 py-2 text-sm hover:bg-stone-50 sm:flex-row sm:items-center sm:gap-3 dark:hover:bg-stone-900"
            href={href.idea(idea.key)}
          >
            <span class="min-w-0 flex-1">
              <span class="block break-words" data-testid="idea-title">{idea.title}</span>
              <span class="dg-muted block text-xs break-words" data-testid="idea-meta">{ideaMeta(idea)}</span>
            </span>
            <span class="flex flex-wrap items-center gap-2 sm:shrink-0 sm:gap-3">
              {#if retracted !== undefined}<StatusBadge status={retracted} />{/if}
              {#if adopted !== undefined}<span class="dg-muted text-xs" data-testid="idea-you-adopted">{adopted}</span>{/if}
              <span
                class="rounded-full bg-stone-100 px-2 py-0.5 text-xs font-medium text-stone-600 dark:bg-stone-800 dark:text-stone-300"
                data-testid="idea-count">{ideaCount(idea.adoptions)}</span
              >
            </span>
          </a>
        </li>
      {/each}
    </ul>
  {/if}
</div>
<ErrorBanner errors={ideas.errors} />
<MoreButton list={ideas} label="More ideas" />
