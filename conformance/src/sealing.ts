// The sealing construction (docs/protocol.md, Sealing) on `node:crypto`, for the node cases and
// the reference node: a random content key encrypts JCS(plaintext) with AES-256-GCM, and each
// recipient gets that key wrapped under HKDF-SHA256 of a shared secret of its own: an X25519
// exchange with an ephemeral key for an `x25519:` recipient, an X-Wing encapsulation
// (draft-connolly-cfrg-xwing-kem) for an `xwing:` one. The X-Wing here is built on node:crypto's own
// ML-KEM-768, SHAKE256 and SHA3-256, apart from the node's and the WebCrypto reference's, and
// fixtures/xwing-vectors.json, the draft's vectors, holds all three to the same answers. Node-only,
// like src/node-crypto.ts: a relay never opens a sealed body.
import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createPrivateKey,
  createPublicKey,
  decapsulate,
  diffieHellman,
  encapsulate,
  hkdfSync,
  randomBytes,
  type KeyObject,
} from "node:crypto";
import { b64url, bytesOf, fromB64url, jcs, type Json } from "./encoding.ts";

const ALG = "x25519-hkdf-sha256-a256gcm";
export const HYBRID_ALG = "xwing-hkdf-sha256-a256gcm";
const CONTENT_ADATA = "digestif-v0 sealed";
const WRAP_INFO = "digestif-v0 seal";
const PKCS8_X25519_PREFIX = Buffer.from("302e020100300506032b656e04220420", "hex");
const SPKI_X25519_PREFIX = Buffer.from("302a300506032b656e032100", "hex");

function privateKey(secret: Uint8Array): KeyObject {
  return createPrivateKey({ key: Buffer.concat([PKCS8_X25519_PREFIX, secret]), format: "der", type: "pkcs8" });
}

function publicKey(raw: Uint8Array): KeyObject {
  return createPublicKey({ key: Buffer.concat([SPKI_X25519_PREFIX, raw]), format: "der", type: "spki" });
}

function publicOf(secret: Uint8Array): Uint8Array {
  const der = createPublicKey(privateKey(secret)).export({ format: "der", type: "spki" });
  return new Uint8Array(der.subarray(SPKI_X25519_PREFIX.length));
}

/** An X25519 key a node opens sealed bodies with: its 32-byte secret and the `x25519:` public half. */
export class EncryptionKey {
  readonly secret: Uint8Array;
  readonly raw: Uint8Array;
  readonly key: string;

  constructor(secret: Uint8Array) {
    if (secret.length !== 32) throw new Error("an X25519 secret is 32 bytes");
    this.secret = secret;
    this.raw = publicOf(secret);
    this.key = `x25519:${b64url(this.raw)}`;
  }

  static random(): EncryptionKey {
    return new EncryptionKey(new Uint8Array(randomBytes(32)));
  }

  get secretText(): string {
    return b64url(this.secret);
  }
}

// ---- X-Wing on node:crypto.

const PKCS8_MLKEM768_SEED_PREFIX = Buffer.from("3054020100300b06096086480165030404020442804" + "0", "hex");
const SPKI_MLKEM768_PREFIX = Buffer.from("308204b2300b0609608648016503040402038204a100", "hex");
const XWING_LABEL = Buffer.from("5c2e2f2f5e5c", "hex");
export const XWING_PUBLIC_SIZE = 1216;

function x25519(secret: Uint8Array, point: Uint8Array): Uint8Array {
  return new Uint8Array(diffieHellman({ privateKey: privateKey(secret), publicKey: publicKey(point) }));
}

function xwingExpand(secret: Uint8Array): { mlkem: KeyObject; skX: Uint8Array; pkM: Uint8Array; pkX: Uint8Array } {
  const e = createHash("shake256", { outputLength: 96 }).update(secret).digest();
  const mlkem = createPrivateKey({ key: Buffer.concat([PKCS8_MLKEM768_SEED_PREFIX, e.subarray(0, 64)]), format: "der", type: "pkcs8" });
  const spki = createPublicKey(mlkem).export({ format: "der", type: "spki" });
  const skX = new Uint8Array(e.subarray(64, 96));
  return { mlkem, skX, pkM: new Uint8Array(spki.subarray(SPKI_MLKEM768_PREFIX.length)), pkX: publicOf(skX) };
}

function xwingCombine(ssM: Uint8Array, ssX: Uint8Array, ctX: Uint8Array, pkX: Uint8Array): Uint8Array {
  return new Uint8Array(createHash("sha3-256").update(Buffer.concat([ssM, ssX, ctX, pkX, XWING_LABEL])).digest());
}

/** The 1216-byte X-Wing encapsulation key of a 32-byte secret. */
export function xwingPublic(secret: Uint8Array): Uint8Array {
  const e = xwingExpand(secret);
  return new Uint8Array(Buffer.concat([e.pkM, e.pkX]));
}

/** A fresh encapsulation to the X-Wing key `pk`: the 32-byte shared secret and the 1120-byte ciphertext. */
export function xwingEncapsulate(pk: Uint8Array): { ss: Uint8Array; ct: Uint8Array } {
  if (pk.length !== XWING_PUBLIC_SIZE) throw new Error("an x-wing key is 1216 bytes");
  const pkX = pk.subarray(1184);
  const mlkem = createPublicKey({ key: Buffer.concat([SPKI_MLKEM768_PREFIX, pk.subarray(0, 1184)]), format: "der", type: "spki" });
  const ephemeral = EncryptionKey.random();
  const { sharedKey, ciphertext } = encapsulate(mlkem);
  const ss = xwingCombine(new Uint8Array(sharedKey), x25519(ephemeral.secret, pkX), ephemeral.raw, pkX);
  return { ss, ct: new Uint8Array(Buffer.concat([ciphertext, ephemeral.raw])) };
}

/** The shared secret of the 1120-byte X-Wing ciphertext `ct` for the 32-byte `secret`. */
export function xwingDecapsulate(secret: Uint8Array, ct: Uint8Array): Uint8Array {
  if (ct.length !== 1120) throw new Error("an x-wing ciphertext is 1120 bytes");
  const e = xwingExpand(secret);
  const ctX = ct.subarray(1088);
  const ssM = new Uint8Array(decapsulate(e.mlkem, ct.subarray(0, 1088)));
  return xwingCombine(ssM, x25519(e.skX, ctX), ctX, e.pkX);
}

/** An X-Wing key a node opens hybrid sealed bodies with: its 32-byte secret and the `xwing:` public half. */
export class HybridKey {
  readonly secret: Uint8Array;
  readonly raw: Uint8Array;
  readonly key: string;
  /** The key as a recipient entry names it by its digest: `xwing-sha256:` and SHA-256 of the raw key. */
  readonly digest: string;

  constructor(secret: Uint8Array) {
    if (secret.length !== 32) throw new Error("an X-Wing secret is 32 bytes");
    this.secret = secret;
    this.raw = xwingPublic(secret);
    this.key = `xwing:${b64url(this.raw)}`;
    this.digest = xwingDigest(this.raw);
  }

  static random(): HybridKey {
    return new HybridKey(new Uint8Array(randomBytes(32)));
  }

  get secretText(): string {
    return b64url(this.secret);
  }
}

/** An X-Wing key as a recipient entry names it by its digest (docs/protocol.md, Sealing). */
export function xwingDigest(raw: Uint8Array): string {
  return `xwing-sha256:${b64url(new Uint8Array(createHash("sha256").update(raw).digest()))}`;
}

function wrapKey(shared: Uint8Array, ephemeral: Uint8Array, recipient: Uint8Array): Buffer {
  return Buffer.from(hkdfSync("sha256", shared, Buffer.concat([ephemeral, recipient]), WRAP_INFO, 32));
}

function encrypt(key: Uint8Array, nonce: Uint8Array, data: Uint8Array, adata?: string): string {
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  if (adata !== undefined) cipher.setAAD(bytesOf(adata));
  return b64url(new Uint8Array(Buffer.concat([cipher.update(data), cipher.final(), cipher.getAuthTag()])));
}

function decrypt(key: Uint8Array, nonce: Uint8Array, data: Uint8Array, adata?: string): Uint8Array {
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  if (adata !== undefined) decipher.setAAD(bytesOf(adata));
  decipher.setAuthTag(data.subarray(data.length - 16));
  return new Uint8Array(Buffer.concat([decipher.update(data.subarray(0, data.length - 16)), decipher.final()]));
}

/**
 * `plaintext` sealed to every recipient's raw public key: 32 bytes is an X25519 key, 1216 an X-Wing
 * key. The alg is the hybrid one when every recipient is an X-Wing key. With `byDigest` each X-Wing
 * entry names its recipient by the key's digest, which every reader finds.
 */
export function seal(plaintext: Json, recipients: Uint8Array[], { byDigest = false }: { byDigest?: boolean } = {}): Json {
  const content = new Uint8Array(randomBytes(32));
  const nonce = new Uint8Array(randomBytes(12));
  const hybrid = recipients.length > 0 && recipients.every((r) => r.length === XWING_PUBLIC_SIZE);
  return {
    alg: hybrid ? HYBRID_ALG : ALG,
    recipients: recipients.map((recipient): Json => {
      if (recipient.length === XWING_PUBLIC_SIZE) {
        const { ss, ct } = xwingEncapsulate(recipient);
        return {
          key: byDigest ? xwingDigest(recipient) : `xwing:${b64url(recipient)}`,
          encapsulation: b64url(ct),
          wrapped: encrypt(wrapKey(ss, ct, recipient), new Uint8Array(12), content),
        };
      }
      const ephemeral = EncryptionKey.random();
      const shared = new Uint8Array(diffieHellman({ privateKey: privateKey(ephemeral.secret), publicKey: publicKey(recipient) }));
      return {
        key: `x25519:${b64url(recipient)}`,
        ephemeral: ephemeral.key,
        wrapped: encrypt(wrapKey(shared, ephemeral.raw, recipient), new Uint8Array(12), content),
      };
    }),
    nonce: b64url(nonce),
    ciphertext: encrypt(content, nonce, bytesOf(jcs(plaintext)), CONTENT_ADATA),
  };
}

/** A recipient as a card or a relay message names it: its `x25519:` key and, once it publishes one, its `xwing:` key. */
export interface PublishedRecipient {
  encryption_key: string;
  hybrid_key?: string;
}

/**
 * `plaintext` sealed as a node seals a new body (docs/protocol.md, Sealing): to each recipient's
 * X-Wing key under the hybrid alg, each entry naming its recipient by the key's digest (Naming a
 * recipient by its digest). A recipient that publishes no X-Wing key, or one that does not decode,
 * is refused by name: nothing is sealed to its X25519 key.
 */
export function sealNew(plaintext: Json, recipients: PublishedRecipient[]): Json {
  return seal(
    plaintext,
    recipients.map((r) => {
      const raw = r.hybrid_key?.startsWith("xwing:") ? fromB64url(r.hybrid_key.slice("xwing:".length)) : undefined;
      if (raw?.length !== XWING_PUBLIC_SIZE) throw new Error(`${r.encryption_key} publishes no hybrid key`);
      return raw;
    }),
    { byDigest: true },
  );
}

/**
 * The plaintext of `sealed` when it is sealed to `key` or to `hybrid` and opens, else undefined.
 * Never throws. An X-Wing entry is found by the key or by its digest. Under the hybrid alg an X25519
 * entry opens nothing.
 */
export function openSealed(
  sealed: Json | undefined,
  key: EncryptionKey,
  hybrid?: HybridKey,
  { byKeyOnly = false }: { byKeyOnly?: boolean } = {},
): Json | undefined {
  try {
    if (typeof sealed !== "object" || sealed === null || Array.isArray(sealed)) return undefined;
    const alg = sealed["alg"];
    if (alg !== ALG && alg !== HYBRID_ALG) return undefined;
    const recipients = sealed["recipients"];
    if (!Array.isArray(recipients)) return undefined;
    const find = (...names: string[]) =>
      recipients.find((r) => typeof r === "object" && r !== null && !Array.isArray(r) && typeof r["key"] === "string" && names.includes(r["key"]));
    const nonce = sealed["nonce"];
    const ciphertext = sealed["ciphertext"];
    if (typeof nonce !== "string" || typeof ciphertext !== "string") return undefined;
    let wrap: Buffer;
    let entry = hybrid === undefined ? undefined : byKeyOnly ? find(hybrid.key) : find(hybrid.key, hybrid.digest);
    if (hybrid !== undefined && typeof entry === "object" && entry !== null && !Array.isArray(entry)) {
      const ct = entry["encapsulation"];
      if (typeof ct !== "string") return undefined;
      const ctRaw = fromB64url(ct);
      wrap = wrapKey(xwingDecapsulate(hybrid.secret, ctRaw), ctRaw, hybrid.raw);
    } else {
      entry = find(key.key);
      if (typeof entry !== "object" || entry === null || Array.isArray(entry) || alg === HYBRID_ALG) return undefined;
      const ephemeralText = entry["ephemeral"];
      if (typeof ephemeralText !== "string" || !ephemeralText.startsWith("x25519:")) return undefined;
      const ephemeral = fromB64url(ephemeralText.slice("x25519:".length));
      const shared = new Uint8Array(diffieHellman({ privateKey: privateKey(key.secret), publicKey: publicKey(ephemeral) }));
      wrap = wrapKey(shared, ephemeral, key.raw);
    }
    const wrapped = entry["wrapped"];
    if (typeof wrapped !== "string") return undefined;
    const content = decrypt(wrap, new Uint8Array(12), fromB64url(wrapped));
    const plaintext = decrypt(content, fromB64url(nonce), fromB64url(ciphertext), CONTENT_ADATA);
    return JSON.parse(new TextDecoder().decode(plaintext)) as Json;
  } catch {
    return undefined;
  }
}
