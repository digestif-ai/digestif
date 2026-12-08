// A body kept up to a limit and no further: refused on its declared length before a byte is kept,
// and, for a body that declares none or understates it, as soon as the bytes read pass the limit.
// Every route that reads a body a caller or a channel controls reads it here, and each says how it
// refuses. DIG-228 ISS-188190
//
// The rest of a refused request is read and thrown away before the refusal is answered, since the
// HTTP server closes a connection whose upload is left unread (workerd's allows about 64 KiB), and
// a caller still sending then loses the answer. A channel's body has no such caller and is cancelled.
// ISS-296752

/** What a route answers for a body over its limit: `bytes` is the declared length, when one was. */
export type TooLarge = (max: number, bytes: number | undefined) => Error;

/** The most of a refused request's body read to be thrown away; one longer is cancelled. */
export const MAX_DISCARDED_BYTES = 1024 * 1024;

/**
 * The bytes of `stream`, at most `max`; `declared` is its Content-Length header, if any. A refused
 * stream no longer than `discard` bytes is read to its end, none of it kept; a longer one is cancelled.
 */
export async function readCapped(
  stream: ReadableStream<Uint8Array> | null,
  declared: string | null,
  max: number,
  tooLarge: TooLarge,
  discard = 0,
): Promise<Uint8Array> {
  if (declared !== null && /^\d+$/.test(declared.trim())) {
    const bytes = Number(declared.trim());
    if (bytes > max) {
      if (stream !== null) {
        if (bytes > discard) await stream.cancel().catch(() => undefined);
        else await discardRest(stream.getReader(), discard);
      }
      throw tooLarge(max, bytes);
    }
  }
  if (stream === null) return new Uint8Array(0);
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > max) {
      await discardRest(reader, discard - total);
      throw tooLarge(max, undefined);
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let at = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, at);
    at += chunk.byteLength;
  }
  return bytes;
}

/** Reads `reader` to its end and keeps nothing, cancelling it once more than `budget` bytes came. */
async function discardRest(reader: ReadableStreamDefaultReader<Uint8Array>, budget: number): Promise<void> {
  try {
    let left = budget;
    while (left >= 0) {
      const { done, value } = await reader.read();
      if (done) return;
      left -= value.byteLength;
    }
    await reader.cancel();
  } catch {
    // The caller gave up sending: the refusal stands.
  }
}

/** A request's body, at most `max` bytes. */
export function readRequest(request: Request, max: number, tooLarge: TooLarge): Promise<Uint8Array> {
  return readCapped(request.body as ReadableStream<Uint8Array> | null, request.headers.get("content-length"), max, tooLarge, MAX_DISCARDED_BYTES);
}
