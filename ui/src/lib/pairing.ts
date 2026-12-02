import { b64url, sha256, unb64url } from '#lib/mail.ts';

/**
 * The pairing code the phone web app shows (docs/protocol.md, The phone):
 * `p2.<base64url of 1280 key bytes>.<base64url of the first 3 bytes of their sha256>`. A phone app
 * before the hybrid key shows `p1.`, which a node refuses, since it holds no X-Wing key to seal the
 * enrollment to. This mirrors the
 * node's own parse (node/mail/phone.ml, parse_pairing_code) and its sentences, so the page can say a
 * code is mistyped while it is typed; the node still decides when the form is sent.
 */
export const NOT_A_CODE = 'Not a pairing code: it starts with p2. and comes from the phone.';
export const CHECK_MISMATCH = "The pairing code's check does not match; retype it.";
export const OLD_CODE =
  'This code is from an older phone app, which holds no hybrid key. Reload the app on the phone and paste the code it shows then, which starts with p2.';

export type CodeCheck = { state: 'empty' } | { state: 'ok' } | { state: 'mistyped'; message: string };

const B64URL = /^[A-Za-z0-9_-]+$/;

/** The spaces a paste picked up are ignored, as the node ignores them. */
export async function checkPairingCode(input: string): Promise<CodeCheck> {
  const code = input.trim().replace(/\s+/g, '');
  if (code === '') return { state: 'empty' };
  const parts = code.split('.');
  const [prefix, keys, check] = parts;
  if (parts.length === 3 && prefix === 'p1') return { state: 'mistyped', message: OLD_CODE };
  if (parts.length !== 3 || prefix !== 'p2' || keys === undefined || check === undefined || !B64URL.test(keys))
    return { state: 'mistyped', message: NOT_A_CODE };
  let raw: Uint8Array<ArrayBuffer>;
  try {
    raw = unb64url(keys);
  } catch {
    return { state: 'mistyped', message: NOT_A_CODE };
  }
  if (raw.length !== 64 + 1216) return { state: 'mistyped', message: NOT_A_CODE };
  const expected = b64url((await sha256(raw)).slice(0, 3));
  return expected === check ? { state: 'ok' } : { state: 'mistyped', message: CHECK_MISMATCH };
}
