// Types for mail.mjs, for the TypeScript that imports it (the phone web app, the relay Worker).

export type Json =
  null | boolean | number | string | Json[] | { [key: string]: Json };

export interface Sealed {
  alg: string;
  recipients: {
    key: string;
    ephemeral?: string;
    encapsulation?: string;
    wrapped: string;
  }[];
  nonce: string;
  ciphertext: string;
}

export interface Envelope {
  version: number;
  author: string;
  seq: number;
  prev?: string;
  created_at: string;
  epoch: number;
  kind: string;
  body_hash: string;
  signature: string;
}

export interface SignedEnvelope {
  envelope: Envelope;
  body?: unknown;
}

/** An X-Wing key: its 32-byte secret and its 1216-byte public key. */
export interface HybridKey {
  secret: Uint8Array<ArrayBuffer>;
  public: Uint8Array<ArrayBuffer>;
}

export interface PhoneKeys {
  signing: CryptoKeyPair;
  sealing: CryptoKeyPair;
  hybrid: HybridKey;
  ed25519: Uint8Array<ArrayBuffer>;
  x25519: Uint8Array<ArrayBuffer>;
  code: string;
}

export const ALG: string;
export const HYBRID_ALG: string;
export const ENVELOPE_VERSION: number;
export function b64url(bytes: Uint8Array<ArrayBuffer>): string;
export function unb64url(text: string): Uint8Array<ArrayBuffer>;
export function jcs(value: unknown): string;
export function sha256(
  bytes: Uint8Array<ArrayBuffer>,
): Promise<Uint8Array<ArrayBuffer>>;
export function hashText(bytes: Uint8Array<ArrayBuffer>): Promise<string>;
export function keyTextEd25519(raw: Uint8Array<ArrayBuffer>): string;
export function keyRawEd25519(text: string): Uint8Array<ArrayBuffer>;
export function keyTextX25519(raw: Uint8Array<ArrayBuffer>): string;
export function keyRawX25519(text: string): Uint8Array<ArrayBuffer>;
export function keyTextXwing(raw: Uint8Array<ArrayBuffer>): string;
export function keyRawXwing(text: string): Uint8Array<ArrayBuffer>;
/** An X-Wing key as a recipient entry names it by its digest: `xwing-sha256:<base64url>`. */
export function xwingDigest(raw: Uint8Array<ArrayBuffer>): Promise<string>;
export function importHybridKey(
  secret: Uint8Array<ArrayBuffer>,
): Promise<HybridKey>;
export function importX25519Private(
  privateRaw: Uint8Array<ArrayBuffer>,
  publicRaw: Uint8Array<ArrayBuffer>,
): Promise<CryptoKey>;
export function importEd25519Private(
  seedRaw: Uint8Array<ArrayBuffer>,
  extractable?: boolean,
): Promise<CryptoKey>;
export function importEncryptionKey(
  privateRaw: Uint8Array<ArrayBuffer>,
): Promise<{ privateKey: CryptoKey; publicRaw: Uint8Array<ArrayBuffer> }>;
/** Seals to 1216-byte X-Wing keys under the hybrid alg; an X25519 recipient is refused. `byDigest` names each entry by its key's digest. */
export function seal(
  recipients: Uint8Array<ArrayBuffer>[],
  plaintext: unknown,
  options?: { byDigest?: boolean },
): Promise<Sealed>;
/** A body as a release before the hybrid key was required sealed it: the tests' and the mock's. */
export function sealAnyKeyType(
  recipients: Uint8Array<ArrayBuffer>[],
  plaintext: unknown,
  options?: { byDigest?: boolean },
): Promise<Sealed>;
/** A recipient as its holder publishes it: its X-Wing key. */
export interface Published {
  xwing: Uint8Array<ArrayBuffer>;
}
/** Undefined for a holder that publishes no X-Wing key, or one that does not decode. */
export function published(xwingText?: string): Published | undefined;
export function sealPublished(
  recipients: Published[],
  plaintext: unknown,
  options?: { byDigest?: boolean },
): Promise<Sealed>;
export function openSealed(
  privateKey: CryptoKey,
  publicRaw: Uint8Array<ArrayBuffer>,
  sealed: Sealed,
  hybrid?: HybridKey,
): Promise<Json>;
export function openLink(
  idText: string,
  secretText: string,
  sealedAnswerText: string,
): Promise<{ ask_title: string; label: string; signed: SignedEnvelope }>;
export function linkUrl(
  relay: string,
  idText: string,
  secretText: string,
): string;
export function verifyEnvelope(signed: SignedEnvelope): Promise<string>;
export function checkAnswer(
  payload: { signed: SignedEnvelope },
  opts: { mailKeys: string[]; ask: string },
): Promise<SignedEnvelope>;
export function pairingCode(
  ed25519Raw: Uint8Array<ArrayBuffer>,
  x25519Raw: Uint8Array<ArrayBuffer>,
  xwingRaw: Uint8Array<ArrayBuffer>,
): Promise<string>;
export function generatePhoneKeys(): Promise<PhoneKeys>;
export function openEnrollment(
  sealingPrivateKey: CryptoKey,
  sealingPublicRaw: Uint8Array<ArrayBuffer>,
  deviceBody: { enrollment: Sealed },
  phoneHybrid?: HybridKey,
): Promise<{
  encryptionKey: Uint8Array<ArrayBuffer>;
  hybridKey: Uint8Array<ArrayBuffer> | undefined;
  identityKey: string;
  relays: string[];
}>;
export function requestSignedString(r: {
  method: string;
  path: string;
  timestamp: string;
  nonce: string;
  body?: string;
}): Promise<string>;
export function signRequest(
  signingKey: CryptoKey,
  keyRaw: Uint8Array<ArrayBuffer>,
  r: {
    method: string;
    path: string;
    body?: string;
    timestamp?: string;
    nonce?: string;
  },
): Promise<Record<string, string>>;
export function signEnvelope(
  signingKey: CryptoKey,
  authorRaw: Uint8Array<ArrayBuffer>,
  fields: {
    seq: number;
    prev?: string | undefined;
    created_at?: string;
    epoch: number;
    kind: string;
  },
  body: unknown,
): Promise<{ signed: SignedEnvelope; hash: string }>;
export function verifyDevice(body: {
  identity_key: string;
  key: string;
  role: string;
  signature: string;
}): Promise<boolean>;
export function pickBody(
  recipients: Published[],
  item: string,
  option: string,
  options?: { byDigest?: boolean },
): Promise<{ item: string; sealed: Sealed }>;
