<script lang="ts">
  import { afterNavigate, goto } from '$app/navigation';
  import { MemberStatus } from '#generated/ai-digestif-digestif-node.ts';
  import { createClient } from '#lib/api/client.ts';
  import Button from '#lib/components/Button.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import MoreButton from '#lib/components/MoreButton.svelte';
  import QuestionTable from '#lib/components/QuestionTable.svelte';
  import { href } from '#lib/href.ts';
  import { More } from '#lib/more.svelte.ts';
  import {
    QUESTIONS_PAGE,
    QUESTION_VOICES,
    askedByMe,
    filterPhrases,
    filtersOn,
    questionFilter,
    readQuestions,
    toggleAskedByMe
  } from '#lib/questions.ts';
  import type { PageData } from './$types';

  // Every question the member can read, newest first, 25 a page with More (DIG-800). The row opens the
  // question. There is no Post button: a question is asked from the Inbox's Post. The Filters menu, built
  // like the Inbox's, narrows by who asked (people or agents only, or named members), who answered and a
  // range of local days; the filters live in the URL and the node applies them (DIG-802). Asked by me is
  // one press away beside it. More reads within the same filters.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const client = createClient();
  const view = $derived(data.view);
  const questions = $derived(
    new More(
      data.questions,
      (x) => x.id,
      (page) => readQuestions(client, questionFilter(data.view), page),
      QUESTIONS_PAGE
    )
  );
  const on = $derived(filtersOn(view));
  const mine = $derived(askedByMe(view, data.self));
  const names = $derived(new Map(data.members.map((m) => [m.identity, m.name])));
  const phrases = $derived(filterPhrases(view, (id) => names.get(id) ?? id));
  const clear = href.questions();
  // Only the member's own questions are asked for, and there are none: they have not asked one yet.
  const noneAsked = $derived(mine && view.voice === undefined && view.answerer.length === 0 && view.from === undefined && view.to === undefined);

  const toggle = (list: string[], id: string): string[] => (list.includes(id) ? list.filter((x) => x !== id) : [...list, id]);
  const label = (m: { name: string; status: MemberStatus }): string => (m.status === MemberStatus.Revoked ? m.name + ' (revoked)' : m.name);
  const askerLinks = $derived(
    data.members.map((m) => ({
      label: label(m),
      on: view.asker.includes(m.identity),
      href: href.questions({ ...view, asker: toggle(view.asker, m.identity) })
    }))
  );
  const voiceLinks = $derived(
    QUESTION_VOICES.map((v) => ({
      label: v.label,
      on: view.voice === v.voice,
      href: href.questions({ ...view, voice: view.voice === v.voice ? undefined : v.voice })
    }))
  );
  const answererLinks = $derived(
    data.members.map((m) => ({
      label: label(m),
      on: view.answerer.includes(m.identity),
      href: href.questions({ ...view, answerer: toggle(view.answerer, m.identity) })
    }))
  );
  const mineHref = $derived(data.self === undefined ? href.questions(view) : href.questions(toggleAskedByMe(view, data.self)));

  // The date range: two local days. Apply writes both to the URL; both empty removes the range.
  let from = $derived(view.from ?? '');
  let to = $derived(view.to ?? '');
  function apply(event: SubmitEvent): void {
    event.preventDefault();
    void goto(href.questions({ ...view, from: from === '' ? undefined : from, to: to === '' ? undefined : to }));
  }

  // The Filters menu is a <details>, closed by hand as the Inbox's is: after any navigation, on a press
  // outside it, and on Escape, which puts focus back on the Filters button (DIG-827).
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
      <nav aria-label="Filter by who asked">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">Asked by</p>
        {#each voiceLinks as link (link.label)}{@render check(link)}{/each}
        {#each askerLinks as link (link.href)}{@render check(link)}{/each}
      </nav>
      <nav aria-label="Filter by who answered" class="border-t border-stone-200 dark:border-stone-800">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">Answered by</p>
        {#each answererLinks as link (link.href)}{@render check(link)}{/each}
      </nav>
      <form aria-label="Filter by date" class="border-t border-stone-200 px-4 pb-3 dark:border-stone-800" onsubmit={apply}>
        <p class="dg-muted pt-2 text-xs font-medium">Date range</p>
        <label class="mt-1 block text-sm">From<input class="dg-input mt-1 min-h-11" type="date" bind:value={from} /></label>
        <label class="mt-1 block text-sm">To<input class="dg-input mt-1 min-h-11" type="date" bind:value={to} /></label>
        <div class="mt-2"><Button variant="secondary" type="submit">Apply</Button></div>
      </form>
    </div>
  </details>
  <a
    href={mineHref}
    aria-pressed={mine}
    class="inline-flex min-h-11 items-center rounded-md border px-3 text-sm {mine
      ? 'border-dg-accent bg-dg-accent text-white'
      : 'border-stone-300 bg-white dark:border-stone-700 dark:bg-stone-900'}">Asked by me</a
  >
</div>

{#if on}
  <p class="dg-muted mb-3 text-sm" data-testid="filters-summary">
    Showing questions {phrases.join(', ')}.
    <a class="dg-link inline-flex min-h-11 items-center" href={clear}>Clear filters</a>
  </p>
{/if}

<ErrorBanner errors={data.errors} />
{#if data.errors.length > 0}
  <p class="mb-4 text-sm"><a class="dg-link inline-flex min-h-11 items-center" href={clear}>Clear filters</a></p>
{:else}
  {#snippet clearLink()}<a class="dg-link inline-flex min-h-11 items-center" href={clear}>Clear filters</a>{/snippet}
  {#snippet postLink()}<a class="dg-link inline-flex min-h-11 items-center" href={href.newItem()}>Go to Post</a>{/snippet}
  <QuestionTable
    rows={questions.rows}
    self={data.self}
    label="Questions"
    empty={noneAsked
      ? "You have not asked a question yet. Ask one from the Inbox's Post page."
      : on
        ? 'No questions match these filters'
        : 'No questions yet. Questions you and others ask show here.'}
    action={noneAsked ? postLink : on ? clearLink : undefined}
  />
{/if}
<ErrorBanner errors={questions.errors} />
<MoreButton list={questions} label="More questions" />
