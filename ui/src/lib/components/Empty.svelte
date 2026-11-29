<script lang="ts">
  import type { Snippet } from 'svelte';

  interface Props {
    text: string;
    /** What the member can do about it: a link, shown under the text. */
    children?: Snippet | undefined;
  }

  let { text, children }: Props = $props();
</script>

<p class="dg-muted px-4 py-8 text-center text-sm">{text}</p>
{#if children !== undefined}
  <p class="-mt-4 pb-6 text-center text-sm">{@render children()}</p>
{/if}
