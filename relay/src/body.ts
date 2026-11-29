// A body read up to a limit and no further: refused on its declared length before a byte is read,
// and, for a body that declares none or understates it, as soon as the bytes read pass the limit,
// with the rest of the stream cancelled. Every route that reads a body a caller or a channel
// controls reads it here, and each says how it refuses. DIG-228 ISS-188190

/** What a route answers for a body over its limit: `bytes` is the declared length, when one was. */
export type TooLarge = (max: number, bytes: number | undefined) => Error;

/** The bytes of `stream`, at most `max`; `declared` is its Content-Length header, if any. */
export async function readCapped(
  stream: ReadableStream<Uint8Array> | null,
  declared: string | null,
  max: number,
  tooLarge: TooLarge,
): Promise<Uint8Array> {
  if (declared !== null && /^\d+$/.test(declared.trim())) {
    const bytes = Number(declared.trim());
    if (bytes > max) {
      if (stream !== null) await stream.cancel().catch(() => undefined);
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
      await reader.cancel();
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

/** A request's body, at most `max` bytes. */
export function readRequest(request: Request, max: number, tooLarge: TooLarge): Promise<Uint8Array> {
  return readCapped(request.body as ReadableStream<Uint8Array> | null, request.headers.get("content-length"), max, tooLarge);
}
