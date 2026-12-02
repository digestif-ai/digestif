// The relay, as the phone reads and writes it: every request signed by the phone's own key
// (docs/protocol.md, Request signing). The mailing relay serves this app, so the relay is the page's
// own origin. The phone's circle is the one the page was opened for, `/app/?circle=<root hex>` (the
// Add a phone link of a circle the relay hosts), kept on the phone from then on; a phone opened with
// none reads the relay's home circle. Either is read and written at its address (docs/protocol.md,
// Hosted circles).
import { signRequest, type Json, type SignedEnvelope } from '#lib/mail.ts';
import { enrollment, heldCircle, saveCircle, type PhoneKeys } from './keystore.ts';

export interface Stored {
  relay_id: number;
  hash: string;
  envelope: SignedEnvelope['envelope'];
  body?: Json;
}

export type RelayResult<T> = { ok: true; data: T } | { ok: false; status: number; message: string };

/** The circle's address on this relay, once read: it never changes while the page lives. */
let address: string | undefined;

const ROOT_HEX = /^[0-9a-f]{64}$/;

/** The circle a page's query names, `?circle=<root hex>`, or undefined. */
export function circleOfSearch(search: string): string | undefined {
  const hex = new URLSearchParams(search).get('circle')?.toLowerCase();
  return hex !== undefined && ROOT_HEX.test(hex) ? hex : undefined;
}

/** What the phone's circle is chosen from: the circle it keeps, the page's query, and whether it is paired. */
export interface CircleChoice {
  held: () => Promise<string | undefined>;
  named: () => string | undefined;
  paired: () => Promise<boolean>;
  keep: (hex: string) => Promise<unknown>;
}

const browserChoice: CircleChoice = {
  held: () => (typeof indexedDB === 'undefined' ? Promise.resolve(undefined) : heldCircle()),
  named: () => (typeof location === 'undefined' ? undefined : circleOfSearch(location.search)),
  paired: async () => typeof indexedDB !== 'undefined' && (await enrollment()) !== undefined,
  keep: (hex) => (typeof indexedDB === 'undefined' ? Promise.resolve() : saveCircle(hex))
};

/**
 * The circle this phone reads, by its root hex: the one it keeps, else the one the page was opened
 * for, kept from then on. A phone paired before it kept a circle reads the relay's home, as it was
 * paired to; a page naming another circle does not move it, since the log it holds is that circle's.
 */
async function chosenCircle(choice: CircleChoice): Promise<string | undefined> {
  const held = await choice.held();
  if (held !== undefined) return held;
  const named = choice.named();
  if (named === undefined || (await choice.paired())) return undefined;
  await choice.keep(named);
  return named;
}

/**
 * The path of the phone's circle's address on the relay serving this page, `/c/<root hex>`: the
 * circle chosen above, else the home circle from the relay's own unsigned GET /v0/relay. Every
 * circle route lives under it; the unprefixed routes are dropped (DIG-350).
 */
export async function circleAddress(get: typeof fetch = fetch, choice: CircleChoice = browserChoice): Promise<RelayResult<string>> {
  if (address !== undefined) return { ok: true, data: address };
  const chosen = await chosenCircle(choice);
  if (chosen !== undefined) {
    address = '/c/' + chosen;
    return { ok: true, data: address };
  }
  let response: Response;
  try {
    response = await get('/v0/relay');
  } catch {
    return { ok: false, status: 0, message: 'The relay did not answer.' };
  }
  if (!response.ok) return { ok: false, status: response.status, message: response.statusText || 'The relay refused the request.' };
  let home: unknown;
  try {
    home = ((await response.json()) as { home?: unknown }).home;
  } catch {
    return { ok: false, status: response.status, message: 'The relay answered GET /v0/relay with something other than JSON.' };
  }
  if (typeof home !== 'string' || !/^sha256:[0-9a-f]{64}$/.test(home))
    return { ok: false, status: 404, message: 'This relay hosts no home circle for the phone to read.' };
  address = '/c/' + home.slice('sha256:'.length);
  return { ok: true, data: address };
}

/** Forgets the address read, as a fresh page starts: for the tests. */
export function forgetCircleAddress(): void {
  address = undefined;
}

async function call<T>(keys: PhoneKeys, method: string, route: string, body?: unknown): Promise<RelayResult<T>> {
  const at = await circleAddress();
  if (!at.ok) return at;
  const path = at.data + route;
  const raw = body === undefined ? '' : JSON.stringify(body);
  const headers = await signRequest(keys.signing, keys.ed25519, { method, path, body: raw });
  let response: Response;
  try {
    response = await fetch(path, {
      method,
      headers: { ...headers, ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
      ...(body === undefined ? {} : { body: raw })
    });
  } catch {
    return { ok: false, status: 0, message: 'The relay did not answer.' };
  }
  if (!response.ok) {
    let message = response.statusText || 'The relay refused the request.';
    try {
      const errs = (await response.json()) as { code?: string; message?: string } | { code?: string; message?: string }[];
      const first = Array.isArray(errs) ? errs[0] : errs;
      if (first?.message !== undefined && first.message !== '') message = first.message;
      else if (first?.code !== undefined) message = first.code;
    } catch {
      // keep the status line
    }
    return { ok: false, status: response.status, message };
  }
  return { ok: true, data: (await response.json()) as T };
}

/**
 * Every envelope the relay serves this phone after relay position [after], oldest first, and the
 * position to read after next time. 401 until the relay admits its key.
 */
export async function envelopes(keys: PhoneKeys, after = 0): Promise<RelayResult<{ envelopes: Stored[]; after: number }>> {
  const all: Stored[] = [];
  let cursor = after;
  for (;;) {
    const page = await call<{ envelopes: Stored[]; next?: number }>(keys, 'GET', '/v0/envelopes?after=' + String(cursor) + '&limit=500');
    if (!page.ok) return page;
    all.push(...page.data.envelopes);
    const last = page.data.envelopes.at(-1)?.relay_id;
    if (last !== undefined) cursor = Math.max(cursor, last);
    if (page.data.next === undefined || last === undefined) return { ok: true, data: { envelopes: all, after: cursor } };
    cursor = Math.max(page.data.next, cursor);
  }
}

export const circle = (keys: PhoneKeys): Promise<RelayResult<{ epoch: number }>> => call(keys, 'GET', '/v0/circle');

export const append = (keys: PhoneKeys, signed: SignedEnvelope): Promise<RelayResult<{ hash: string; relay_id: number }>> =>
  call(keys, 'POST', '/v0/envelopes', signed);
