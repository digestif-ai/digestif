import type { Device } from '#generated/ai-digestif-digestif-node.ts';

/** A member's devices, the most recently admitted first; the node lists them by key. */
export function newestDevicesFirst(devices: Device[]): Device[] {
  return [...devices].sort((a, b) => b.admitted_at.localeCompare(a.admitted_at));
}
