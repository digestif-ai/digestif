<script lang="ts">
  export interface Tab {
    label: string;
    href: string;
    active: boolean;
    count?: number;
  }

  interface Props {
    /** What the tabs are of, for a screen reader. */
    label: string;
    items: Tab[];
  }

  let { label, items }: Props = $props();
</script>

<nav aria-label={label} class="-mx-3 mb-6 overflow-x-auto border-b border-stone-200 px-3 dark:border-stone-800">
  <ul class="flex gap-1 whitespace-nowrap">
    {#each items as item (item.href)}
      <li>
        <a
          href={item.href}
          aria-current={item.active ? 'page' : undefined}
          class="inline-flex min-h-11 items-center gap-1.5 border-b-2 px-3 text-sm {item.active
            ? 'border-dg-accent font-medium'
            : 'dg-muted border-transparent hover:text-stone-900 dark:hover:text-stone-100'}"
        >
          {item.label}
          {#if (item.count ?? 0) > 0}<span class="rounded-full bg-stone-200 px-1.5 text-xs dark:bg-stone-700">{item.count}</span>{/if}
        </a>
      </li>
    {/each}
  </ul>
</nav>
