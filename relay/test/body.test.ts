// The capped body reader every route that reads a caller's or a channel's body shares (src/body.ts).
import { describe, expect, it } from "vitest";
import { MAX_DISCARDED_BYTES, readCapped, readRequest } from "../src/body.ts";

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

  it("reads a refused body it may discard to its end, declared or not", async () => {
    for (const declared of ["200", null]) {
      const { body, seen } = stream(8, 25);
      const refused = await readCapped(body, declared, 100, tooLarge, 200).catch((e: unknown) => e);
      expect(refused, String(declared)).toBeInstanceOf(Over);
      expect(seen, String(declared)).toEqual({ pulled: 8, cancelled: false });
    }
  });

  it("cancels a refused body longer than it may discard", async () => {
    for (const declared of ["25000", null]) {
      const { body, seen } = stream(1000, 25);
      await expect(readCapped(body, declared, 100, tooLarge, 500)).rejects.toBeInstanceOf(Over);
      expect(seen.pulled, String(declared)).toBeLessThan(25);
      expect(seen.cancelled).toBe(true);
    }
  });

  it("refuses a body whose caller stops sending while the rest is discarded", async () => {
    let pulls = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulls += 1;
        if (pulls > 6) return controller.error(new Error("gone"));
        controller.enqueue(new Uint8Array(25));
      },
    });
    await expect(readCapped(body, null, 100, tooLarge, 1000)).rejects.toBeInstanceOf(Over);
  });

  it("discards a request's refused body", async () => {
    const { body, seen } = stream(8, 25);
    const request = new Request("https://relay.test/", { method: "POST", body, headers: { "content-length": "200" } });
    expect(200).toBeLessThan(MAX_DISCARDED_BYTES);
    await expect(readRequest(request, 100, tooLarge)).rejects.toBeInstanceOf(Over);
    expect(seen).toEqual({ pulled: 8, cancelled: false });
  });
});
