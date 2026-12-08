// The release-signed documents the admission fold reads (docs/protocol.md, "The admission fold";
// docs/releases.md, "Changing the signer set" and "Revoking a release key"): a guest's
// digestif-admission-v0, a signer_set's digestif-signers-v0 and a release_revocation's
// digestif-revocation-v0. Each is the document's exact bytes in base64url and release-key
// signatures over a domain line plus those bytes. No node:crypto, so a Worker can import it.
import { b64url, bytesOf, fromB64url, type Json } from "./encoding.ts";
import { isEd25519Point, Signer, verifySignature } from "./keys.ts";
import { parseUnique } from "./strict-json.ts";

export const ADMISSION_DOMAIN = "DIGESTIF-ADMISSION-V0\n";
export const SIGNERS_DOMAIN = "DIGESTIF-SIGNERS-V0\n";
export const REVOCATION_DOMAIN = "DIGESTIF-REVOCATION-V0\n";

/** A document and its signatures as a circle message carries them, its bytes decoded. */
export interface SignedDocument {
  bytes: Uint8Array;
  value: { [key: string]: Json };
  signatures: Array<{ key: string; signature: string }>;
}

function isObject(value: Json | undefined): value is { [key: string]: Json } {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * Whether `text` is an ed25519 key in its text form: `ed25519:` and the base64url of 32 bytes. The
 * form, not whether it is a curve point, as node/core/signed_document.ml checks a signature's key.
 */
export function isEd25519Key(text: Json | undefined): text is string {
  if (typeof text !== "string" || !/^ed25519:[A-Za-z0-9_-]{43}$/.test(text)) return false;
  try {
    return fromB64url(text.slice("ed25519:".length)).length === 32;
  } catch {
    return false;
  }
}

/**
 * Whether `text` is an ed25519 public key: its text form (isEd25519Key) naming a point on the curve,
 * as node/core/keys.ml's parse_ed25519 reads a signer's key and identity and a revocation's key. A
 * signature entry's key is read by its form alone, on both sides.
 */
export function isEd25519PublicKey(text: Json | undefined): text is string {
  return isEd25519Key(text) && isEd25519Point(fromB64url(text.slice("ed25519:".length)));
}

/**
 * A signature list, each entry an object naming an ed25519 key and carrying its signature as a
 * string; undefined when it is not a list or any entry is of another shape (docs/protocol.md, Signed
 * release documents). A signature that is a string and does not verify is well-formed and counts for
 * nobody (validSigners).
 */
export function signaturesOf(list: Json | undefined): SignedDocument["signatures"] | undefined {
  if (!Array.isArray(list)) return undefined;
  const signatures: SignedDocument["signatures"] = [];
  for (const s of list) {
    if (!isObject(s) || !isEd25519Key(s["key"]) || typeof s["signature"] !== "string") return undefined;
    signatures.push({ key: s["key"], signature: s["signature"] });
  }
  return signatures;
}

/**
 * `{ document, signatures }` decoded, its document parsed as a JSON object; undefined when it is not
 * wholly of that shape (a signature entry of any other shape included), or when the document holds a
 * member twice (the signers were shown the first). node/core/signed_document.ml's of_body is the
 * node's copy.
 */
export function signedDocumentOf(body: Json | undefined): SignedDocument | undefined {
  if (!isObject(body) || typeof body["document"] !== "string") return undefined;
  const signatures = signaturesOf(body["signatures"]);
  if (signatures === undefined) return undefined;
  let bytes: Uint8Array;
  let value: Json;
  try {
    bytes = fromB64url(body["document"]);
    value = parseUnique(new TextDecoder().decode(bytes), "the document") as Json;
  } catch {
    return undefined;
  }
  if (!isObject(value)) return undefined;
  return { bytes, value, signatures };
}

/** The keys whose signature over the domain line and the document's bytes verifies, each once. */
export function validSigners(domain: string, doc: SignedDocument): Set<string> {
  const signed = new Uint8Array([...bytesOf(domain), ...doc.bytes]);
  const valid = new Set<string>();
  for (const { key, signature } of doc.signatures) {
    if (!valid.has(key) && verifySignature(key, signed, signature)) valid.add(key);
  }
  return valid;
}

/**
 * The keys a digestif-signers-v0 names, in order: at least two, none twice. Undefined when the
 * document is not one, which is also how node/update/release-signers.json is read: a `created_at`
 * that is not a string, or an entry without a non-empty `name` and an ed25519 public `key`, makes it none,
 * as node/core/signed_document.ml's parse_signers reads it.
 */
export function signerKeysOf(value: Json | undefined): string[] | undefined {
  if (!isObject(value) || value["format"] !== "digestif-signers-v0" || !Array.isArray(value["signers"])) return undefined;
  const createdAt = value["created_at"];
  if (createdAt !== undefined && createdAt !== null && typeof createdAt !== "string") return undefined;
  const keys: string[] = [];
  for (const s of value["signers"]) {
    if (!isObject(s) || typeof s["name"] !== "string" || s["name"] === "" || !isEd25519PublicKey(s["key"])) return undefined;
    keys.push(s["key"]);
  }
  if (keys.length < 2 || new Set(keys).size !== keys.length) return undefined;
  return keys;
}

/**
 * The optional `lost` of a release-signers.json, as node/core/signed_document.ml's parse_lost reads
 * it: absent is none, and undefined when it is anything but a list of ed25519 public keys.
 */
export function lostKeysOf(value: Json | undefined): string[] | undefined {
  const lost = isObject(value) ? value["lost"] : undefined;
  if (lost === undefined) return [];
  return Array.isArray(lost) && lost.every(isEd25519PublicKey) ? (lost as string[]) : undefined;
}

/**
 * The identity each entry of a digestif-signers-v0 (or a circle root's `admins`) binds its key to
 * (docs/protocol.md, circle): key to identity, for every entry naming an ed25519 public `identity` (isEd25519PublicKey). An
 * entry without one leaves its key unbound; undefined when an `identity` is present and not an
 * ed25519 public key.
 */
export function signerIdentitiesOf(entries: Json | undefined): Map<string, string> | undefined {
  const bound = new Map<string, string>();
  if (!Array.isArray(entries)) return bound;
  for (const s of entries) {
    if (!isObject(s) || typeof s["key"] !== "string" || s["identity"] === undefined) continue;
    const identity = s["identity"];
    if (!isEd25519PublicKey(identity)) return undefined;
    bound.set(s["key"], identity);
  }
  return bound;
}

function isRecord(value: Json | undefined): value is { [key: string]: Json } {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * A revoke's `after_seq`: device key to the last seq of that key's honest chain, a non-negative
 * integer. Undefined when the field is absent or not of that shape.
 */
export function parseAfterSeq(value: Json | undefined): Map<string, number> | undefined {
  if (!isRecord(value)) return undefined;
  const cutoffs = new Map<string, number>();
  for (const [key, seq] of Object.entries(value)) {
    if (typeof seq !== "number" || !Number.isInteger(seq) || seq < 0) return undefined;
    cutoffs.set(key, seq);
  }
  return cutoffs;
}

const HASH = /^sha256:[0-9a-f]{64}$/;

/**
 * A revoke's `mail_read`: mail key to the hashes of its envelopes the revoker holds, each an envelope
 * hash. Undefined when the field is absent or not of that shape.
 */
export function parseMailRead(value: Json | undefined): Map<string, Set<string>> | undefined {
  if (!isRecord(value)) return undefined;
  const reads = new Map<string, Set<string>>();
  for (const [key, hashes] of Object.entries(value)) {
    if (!Array.isArray(hashes) || !hashes.every((h) => typeof h === "string" && HASH.test(h))) return undefined;
    reads.set(key, new Set(hashes as string[]));
  }
  return reads;
}

/** A re-invite (docs/protocol.md, Approvals): the identity the guest replaces and the cutoffs its join revokes it under. */
export interface Replacement {
  identity: string;
  afterSeq: Map<string, number>;
  mailRead: Map<string, Set<string>>;
}

/** An admission document's `replaces`: undefined when it has none, null when it is there and not of its shape. */
export function replacementOf(document: { [key: string]: Json }): Replacement | undefined | null {
  const replaces = document["replaces"];
  if (replaces === undefined) return undefined;
  if (!isRecord(replaces)) return null;
  const identity = replaces["identity"];
  const afterSeq = parseAfterSeq(replaces["after_seq"]);
  const mailRead = parseMailRead(replaces["mail_read"]);
  if (!isEd25519PublicKey(identity) || afterSeq === undefined || mailRead === undefined) return null;
  return { identity, afterSeq, mailRead };
}

/** replacementOf, for the `admission` beside a guest entry; the caller has judged the admission itself. */
export function replacementOfBody(admission: Json | undefined): Replacement | undefined {
  const doc = signedDocumentOf(admission);
  return doc === undefined ? undefined : (replacementOf(doc.value) ?? undefined);
}

/**
 * The release signer set the admission fold judges dinners by, and the release keys revoked so far.
 * It starts from a set the folder trusts (a relay's build's release-signers.json) and changes only
 * by a signer_set and a release_revocation that verify against it, as a node's does.
 */
export class SignerSet {
  keys: string[];
  readonly revoked = new Set<string>();
  /** Key to the circle identity its entry names (docs/protocol.md, circle); an unbound key is absent. */
  identities: Map<string, string>;
  /**
   * The bytes (base64url) of every signers document this set adopted, never adopted again: a removal
   * followed by a replay of the promotion it undid would otherwise verify again against the smaller
   * set and seat the removed admin. The set it starts from was adopted from no document.
   */
  readonly adopted = new Set<string>();

  /** The keys the folder's build names lost (docs/protocol.md, The admission fold, A lost key). */
  readonly lost: ReadonlySet<string>;

  constructor(keys: string[], identities: ReadonlyMap<string, string> = new Map(), lost: Iterable<string> = []) {
    this.lost = new Set(lost);
    this.keys = [...keys];
    this.identities = new Map([...identities].filter(([key]) => keys.includes(key)));
  }

  /** True while a revoked key is in the set: admissions halt, as releases do. */
  get halted(): boolean {
    return this.keys.some((k) => this.revoked.has(k));
  }

  /**
   * A signer_set body adopted under the three conditions of a signer-set change: every key of this
   * set signed it, every key of the set it names signed it, and that set has at least two keys,
   * none twice and none revoked, and this set never adopted the same document before. Returns
   * whether it was adopted; one that does not verify changes nothing, so posting one grants nothing.
   */
  adopt(body: Json | undefined): boolean {
    const doc = signedDocumentOf(body);
    return doc !== undefined && this.adoptDocument(doc);
  }

  /** adopt, for a signer-set document already read: the relay's channel fold reads its bytes off the channel. */
  adoptDocument(doc: SignedDocument): boolean {
    // A fold that starts from no set (a node folding a dinner root it holds no release signers for)
    // adopts nothing: every key of an empty set "signed" any document.
    if (this.keys.length === 0) return false;
    const seen = b64url(doc.bytes);
    if (this.adopted.has(seen)) return false;
    const next = signerKeysOf(doc.value);
    const identities = signerIdentitiesOf(doc.value["signers"]);
    if (next === undefined || identities === undefined || next.some((k) => this.revoked.has(k))) return false;
    const valid = validSigners(SIGNERS_DOMAIN, doc);
    if (!this.neededFor(next).every((k) => valid.has(k)) || !next.every((k) => valid.has(k))) return false;
    this.keys = next;
    this.identities = identities;
    this.adopted.add(seen);
    return true;
  }

  /** The keys of this set whose signature a change naming `next` needs: all but the lost keys it drops. A set lost whole needs them all, as node/core/signed_document.ml's needed_of_current. */
  private neededFor(next: string[]): string[] {
    const allLost = this.keys.every((k) => this.lost.has(k));
    return this.keys.filter((k) => allLost || !this.lost.has(k) || next.includes(k));
  }

  /** True when the folder's build names a key of the set lost. */
  get holdsLost(): boolean {
    return this.keys.some((k) => this.lost.has(k));
  }

  /**
   * docs/protocol.md, revoke: the identity an admin key revokes as. Undefined unless `key` is in the
   * set, no key of the set is revoked, and every key of the set is bound to an identity, since a set
   * with an unbound key cannot tell a sitting admin from a member.
   */
  adminIdentity(key: string): string | undefined {
    if (!this.keys.includes(key) || this.halted || !this.keys.every((k) => this.identities.has(k))) return undefined;
    return this.identities.get(key);
  }

  /** True when a key of the set is bound to this identity: they are a sitting admin. */
  seats(identity: string): boolean {
    return this.keys.some((k) => this.identities.get(k) === identity);
  }

  /**
   * A release_revocation honored when any key of this set signed it, revoked or not, as
   * node/update/lib/policy.ml's apply_revocations does: a leaked key is still held by its owner,
   * and a revocation grants nobody more than they already had. Returns whether it was honored.
   */
  revoke(body: Json | undefined): boolean {
    const doc = signedDocumentOf(body);
    return doc !== undefined && this.revokeDocument(doc);
  }

  /**
   * revoke, for a revocation document already read: a digestif-revocation-v0 naming an ed25519
   * `key`, a string `revoked_at` and, if any, a string `reason`, as node/core/signed_document.ml's
   * parse_revocation reads it. Any other document revokes nothing.
   */
  revokeDocument(doc: SignedDocument): boolean {
    const { value } = doc;
    const key = value["key"];
    const reason = value["reason"];
    if (value["format"] !== "digestif-revocation-v0" || !isEd25519PublicKey(key) || typeof value["revoked_at"] !== "string") return false;
    if (reason !== undefined && reason !== null && typeof reason !== "string") return false;
    const valid = validSigners(REVOCATION_DOMAIN, doc);
    if (!this.keys.some((k) => valid.has(k))) return false;
    this.revoked.add(key);
    return true;
  }

  /**
   * A guest entry's `admission` counts when it is a digestif-admission-v0 naming this circle and the
   * entry's invite key, signed by every key of this set, and no key of the set is revoked.
   */
  admits(admission: Json | undefined, circle: string, inviteKey: string): boolean {
    if (this.halted) return false;
    const doc = signedDocumentOf(admission);
    if (doc === undefined) return false;
    const { value } = doc;
    if (value["format"] !== "digestif-admission-v0" || value["circle"] !== circle || value["invite_key"] !== inviteKey) return false;
    const replaces = replacementOf(value);
    if (replaces === null) return false;
    const valid = validSigners(ADMISSION_DOMAIN, doc);
    // A re-invite needs no signature by the identity it replaces, who cannot sign; a set those are
    // the whole of keeps them all.
    const others = replaces === undefined ? this.keys : this.keys.filter((k) => this.identities.get(k) !== replaces.identity);
    return (others.length === 0 ? this.keys : others).every((k) => valid.has(k));
  }

  /** Takes out every key bound to this identity, which a re-invite replaced and nobody can sign with. */
  drop(identity: string): void {
    this.keys = this.keys.filter((k) => this.identities.get(k) !== identity);
    for (const [key, bound] of this.identities) if (bound === identity) this.identities.delete(key);
  }
}

/**
 * The release signers the suite signs admissions with. Their seeds are public on purpose, like the
 * test circle's: a relay under test is configured to trust them (relay/wrangler.jsonc's top-level
 * RELEASE_SIGNERS), and no real relay ever is.
 */
export const TEST_RELEASE_SIGNER_SEEDS = ["Rnze2ASqA9B4VXaWdRCuI_dV2DE89eww4qut6_SrhvQ", "aCPgVHRxZ6Wy7WJNtDWJr2pd2ujyb_pu3Oc9lHAka70"] as const;

export function testReleaseSigners(): Signer[] {
  return TEST_RELEASE_SIGNER_SEEDS.map((seed) => Signer.fromSeed(seed));
}

/** A digestif-signers-v0 naming these keys, as text: what RELEASE_SIGNERS and release-signers.json hold. */
export function signersDocument(signers: Array<{ name: string; key: string }>, createdAt?: string): string {
  return JSON.stringify({ format: "digestif-signers-v0", ...(createdAt === undefined ? {} : { created_at: createdAt }), signers });
}

/** A document's bytes in base64url and each signer's signature over the domain line and those bytes. */
export function signedBody(domain: string, document: string, signers: Signer[]): { document: string; signatures: Array<{ key: string; signature: string }> } {
  const bytes = bytesOf(document);
  const signed = new Uint8Array([...bytesOf(domain), ...bytes]);
  return { document: b64url(bytes), signatures: signers.map((s) => ({ key: s.key, signature: s.sign(signed) })) };
}

/** The `admission` beside a guest entry: a digestif-admission-v0 for this circle and invite key, signed by every signer given. */
export function admissionFor(signers: Signer[], circle: string, guest: { name: string; invite_key: string }, createdAt = new Date().toISOString()): Json {
  const document = JSON.stringify({
    format: "digestif-admission-v0",
    circle,
    created_at: createdAt,
    guest: { name: guest.name, email: "guest@conformance.invalid" },
    role: "member",
    invite_key: guest.invite_key,
    subject: "Join the conformance circle",
    body: "conformance",
  });
  return signedBody(ADMISSION_DOMAIN, document, signers);
}
