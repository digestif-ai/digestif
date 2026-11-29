// The capped body reader every route that reads a caller's or a channel's body shares (src/body.ts).
import { describe, expect, it } from "vitest";
import { readCapped } from "../src/body.ts";

class Over extends Error {
  constructor(readonly max: number, readonly bytes: number | undefined) {
    super("over");
  }
}

const tooLarge = (max: number, bytes: number | undefined) => new Over(max, bytes);

/** A stream of `chunks` chunks of `size` bytes, counting how many were pulled and whether it was cancelled. */
function stream(chunks: number, size: number) {
  const seen = { pulled: 0, cancelled: false };
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (seen.pulled === chunks) return controller.close();
      seen.pulled += 1;
      controller.enqueue(new Uint8Array(size).fill(120));
    },
    cancel() {
      seen.cancelled = true;
    },
  });
  return { body, seen };
}

describe("readCapped", () => {
  it("answers every byte of a body at the limit", async () => {
    const { body } = stream(4, 25);
    expect((await readCapped(body, "100", 100, tooLarge)).byteLength).toBe(100);
  });

  it("answers an empty body for no stream", async () => {
    expect((await readCapped(null, null, 10, tooLarge)).byteLength).toBe(0);
  });

  it("refuses on the declared length before reading a byte", async () => {
    const { body, seen } = stream(4, 25);
    const refused = await readCapped(body, "101", 100, tooLarge).catch((e: unknown) => e);
    expect(refused).toBeInstanceOf(Over);
    expect(refused).toMatchObject({ max: 100, bytes: 101 });
    expect(seen.pulled).toBeLessThanOrEqual(1);
    expect(seen.cancelled).toBe(true);
  });

  it("refuses a body that declares no length, or understates it, once the bytes read pass the limit", async () => {
    for (const declared of [null, "10"]) {
      const { body, seen } = stream(1000, 25);
      const refused = await readCapped(body, declared, 100, tooLarge).catch((e: unknown) => e);
      expect(refused, String(declared)).toMatchObject({ max: 100, bytes: undefined });
      expect(seen.pulled).toBeLessThan(10);
      expect(seen.cancelled).toBe(true);
    }
  });
});
