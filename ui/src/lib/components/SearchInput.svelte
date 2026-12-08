<script lang="ts">
  import { onDestroy } from 'svelte';
  import type { HTMLInputAttributes } from 'svelte/elements';
  import { beforeNavigate } from '$app/navigation';
  import { SEARCH_PAUSE_MS } from '#lib/search-pause.ts';

  // The one keyword search box: it applies itself once typing stops, and at once on Enter and on
  // Clear. Leaving the page drops a search still waiting, so it cannot pull the member back.
  interface Props extends Omit<HTMLInputAttributes, 'value' | 'type' | 'oninput'> {
    value: string;
    /** Applies the box's words; [entered] when the member pressed Enter. */
    onsearch: (entered: boolean) => void;
    element?: HTMLInputElement | undefined;
  }

  let { value = $bindable(), onsearch, element = $bindable(), onkeydown, ...rest }: Props = $props();

  let timer: ReturnType<typeof setTimeout> | undefined;
  const drop = (): void => clearTimeout(timer);

  function apply(entered: boolean): void {
    drop();
    onsearch(entered);
  }

  // The browser's Clear, like deleting every character, arrives as an input of nothing.
  function handleInput(): void {
    drop();
    if (value === '') apply(false);
    else timer = setTimeout(() => apply(false), SEARCH_PAUSE_MS);
  }

  function handleKeydown(event: KeyboardEvent & { currentTarget: EventTarget & HTMLInputElement }): void {
    onkeydown?.(event);
    // an Enter that picks an input method's candidate is not a search
    if (event.key !== 'Enter' || event.isComposing) return;
    event.preventDefault();
    apply(true);
  }

  beforeNavigate(drop);
  onDestroy(drop);
</script>

<input
  {...rest}
  type="search"
  enterkeyhint="search"
  autocomplete="off"
  bind:value
  bind:this={element}
  oninput={handleInput}
  onkeydown={handleKeydown}
/>
