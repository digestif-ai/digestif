<script lang="ts">
  import FeedRow from '#lib/components/FeedRow.svelte';
  import { href } from '#lib/href.ts';
  import type { PageData } from './$types';

  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
</script>

<ul class="dg-card dg-rows overflow-hidden">
  {#each data.member.recent as item (item.hash)}
    <FeedRow {item} href={href.message(item.hash)} />
  {:else}
    <li class="dg-muted px-4 py-6 text-center text-sm">Nothing yet</li>
  {/each}
</ul>
