import { describe, expect, it } from 'vitest';
import { newestDevicesFirst } from './devices.ts';

describe('newestDevicesFirst', () => {
  const device = (key: string, admitted_at: string) => ({ key, role: 'device', admitted_at });

  it('lists the most recently admitted first and leaves what it was given alone', () => {
    const given = [device('a', '2026-10-31T12:00:00Z'), device('b', '2026-12-05T09:00:00Z'), device('c', '2026-11-15T00:00:00Z')];
    expect(newestDevicesFirst(given).map((d) => d.key)).toEqual(['b', 'c', 'a']);
    expect(given.map((d) => d.key)).toEqual(['a', 'b', 'c']);
  });
});
