<script lang="ts">
  import { afterNavigate } from '$app/navigation';
  import { createClient } from '#lib/api/client.ts';
  import Button from '#lib/components/Button.svelte';
  import ErrorBanner from '#lib/components/ErrorBanner.svelte';
  import ItemTable from '#lib/components/ItemTable.svelte';
  import MoreButton from '#lib/components/MoreButton.svelte';
  import { href } from '#lib/href.ts';
  import { INBOX_PAGE, readInbox } from '#lib/inbox.ts';
  import { INBOX_FROM, INBOX_VIEWS, isUnread } from '#lib/items.ts';
  import { More } from '#lib/more.svelte.ts';
  import { itemThreads } from '#lib/threads.ts';
  import type { PageData } from './$types';

  // The Inbox (DES-51007, ISS-88476): every item addressed to the member and their drafts, unread first,
  // one Gmail-style row each (DIG-474), bold until read; what they sent joins it once someone answers
  // (ISS-64736), and what they archived leaves it until new activity brings it back. The row opens the
  // item, where everything done to it is done. Items about one message are one thread, shown once as its
  // newest unread item, else its latest; a thread of several opens on all of them (ISS-85464). The
  // Filters menu picks a view (the Inbox, Waiting on you, Waiting on others, Archived) (DIG-476) and
  // whose words, From people or From agents (DIG-128), which the node applies (ISS-86956); threads are
  // formed from the items that pass, 25 at a time, and More's rows join the threads above.
  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
  const client = createClient();
  const items = $derived(
    new More(
      data.items,
      (x) => x.id,
      (page) => readInbox(client, { state: data.state, from: data.from }, page),
      INBOX_PAGE
    )
  );
  const threads = $derived(itemThreads(items.rows));
  const view = $derived({ state: data.state, from: data.from });
  const stateLinks = $derived(
    INBOX_VIEWS.map((x) => ({
      label: x.label,
      on: data.state === x.state,
      href: href.inbox({ ...view, state: x.state })
    }))
  );
  // Picking the From that is on turns it off: everyone's words again.
  const fromLinks = $derived(
    INBOX_FROM.map((f) => ({
      label: f.label,
      on: data.from === f.from,
      href: href.inbox({ ...view, from: data.from === f.from ? undefined : f.from })
    }))
  );
  const filtered = $derived(data.from !== undefined || data.state !== undefined);
  const viewLabel = $derived(INBOX_VIEWS.find((x) => x.state === data.state)?.label ?? 'Inbox');

  // The Filters menu is a <details>. Its links navigate client side and keep this page mounted, so it is
  // closed by hand: after any navigation (a pick), on a press outside it, and on Escape, which puts focus
  // back on the Filters button (DIG-827). The handlers read and write the element's own open: a state bound
  // to it lags the click that opens it until the toggle event, which the browser queues, so an Escape
  // pressed before that event would find the menu closed and leave it open.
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

<div class="mb-3 flex items-center justify-between gap-3">
  <details class="relative" bind:this={menu}>
    <summary
      bind:this={button}
      class="inline-flex min-h-11 cursor-pointer list-none items-center rounded-md border border-stone-300 bg-white px-3 text-sm dark:border-stone-700 dark:bg-stone-900"
      >Filters{filtered ? ' (on)' : ''}</summary
    >
    <div class="dg-card absolute left-0 z-10 mt-1 w-64 max-w-[calc(100vw-2rem)] overflow-hidden shadow-lg">
      <nav aria-label="Filter by view">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">View</p>
        {#each stateLinks as link (link.label)}{@render check(link)}{/each}
      </nav>
      <nav aria-label="Filter by who wrote it" class="border-t border-stone-200 dark:border-stone-800">
        <p class="dg-muted px-4 pt-2 text-xs font-medium">From</p>
        {#each fromLinks as link (link.label)}{@render check(link)}{/each}
      </nav>
    </div>
  </details>
  <Button variant="primary" href={href.newItem()}>Post</Button>
</div>

<ItemTable
  label={viewLabel}
  rows={threads.map((th) => ({
    item: th.shown,
    count: th.rows.length,
    unread: th.rows.some(isUnread),
    href: th.rows.length > 1 ? href.itemThread(th.key) : href.item(th.shown.id)
  }))}
  self={data.self}
  empty={data.state === undefined ? 'Nothing in your Inbox' : 'Nothing ' + viewLabel.toLowerCase()}
/>
<ErrorBanner errors={items.errors} />
<MoreButton list={items} label="More items" />
