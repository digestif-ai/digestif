<script lang="ts">
  import StatusBadge from '#lib/components/StatusBadge.svelte';
  import { newestDevicesFirst } from '#lib/devices.ts';
  import { relativeTime, shortKey } from '#lib/format.ts';
  import type { PageData } from './$types';

  interface Props {
    data: PageData;
  }

  let { data }: Props = $props();
</script>

<ul class="dg-card dg-rows overflow-hidden">
  {#each newestDevicesFirst(data.member.devices) as device (device.key)}
    <li class="flex min-h-11 items-center gap-3 px-4 py-3 text-sm" data-testid="member-device">
      <span class="font-mono text-xs">{shortKey(device.key)}</span>
      <span class="dg-muted">{device.role} · admitted {relativeTime(device.admitted_at)}</span>
      {#if device.revoked_at}<span class="ml-auto"><StatusBadge status={{ label: 'Revoked', tone: 'bad' }} /></span>{/if}
    </li>
  {:else}
    <li class="dg-muted px-4 py-6 text-center text-sm">Nothing yet</li>
  {/each}
</ul>
