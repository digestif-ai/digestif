// Ed25519 keys in the `ed25519:<base64url>` form docs/protocol.md fixes. The primitives come from the
// installed SuiteCrypto (src/crypto.ts), so a Worker can import this file.
import { suiteCrypto } from "./crypto.ts";
import { b64url, bytesOf, fromB64url } from "./encoding.ts";

export class Signer {
  readonly seed: Uint8Array;
  readonly key: string;

  constructor(seed: Uint8Array) {
    if (seed.length !== 32) throw new Error("an Ed25519 seed is 32 bytes");
    this.seed = seed;
    this.key = `ed25519:${b64url(suiteCrypto().ed25519PublicKey(seed))}`;
  }

  static random(): Signer {
    return new Signer(crypto.getRandomValues(new Uint8Array(32)));
  }

  static fromSeed(seed: string): Signer {
    return new Signer(fromB64url(seed));
  }

  get seedText(): string {
    return b64url(this.seed);
  }

  /** Raw 64-byte signature, base64url without padding. */
  sign(data: string | Uint8Array): string {
    return b64url(suiteCrypto().ed25519Sign(this.seed, bytesOf(data)));
  }
}

export function verifySignature(key: string, data: string | Uint8Array, signature: string): boolean {
  if (typeof key !== "string" || !key.startsWith("ed25519:")) return false;
  if (typeof signature !== "string") return false;
  let raw: Uint8Array;
  let sig: Uint8Array;
  try {
    raw = fromB64url(key.slice("ed25519:".length));
    sig = fromB64url(signature);
  } catch {
    return false;
  }
  if (raw.length !== 32 || sig.length !== 64) return false;
  return suiteCrypto().ed25519Verify(raw, bytesOf(data), sig);
}

const P = (1n << 255n) - 19n;
// d = -121665/121666 mod p, the twisted Edwards curve constant of Ed25519 (RFC 8032, 5.1).
const D = 37095705934669439343138083508754565189542113879843219016388785533085940283555n;

function modPow(base: bigint, exponent: bigint): bigint {
  let result = 1n;
  let b = base % P;
  for (let e = exponent; e > 0n; e >>= 1n) {
    if (e & 1n) result = (result * b) % P;
    b = (b * b) % P;
  }
  return result;
}

/**
 * Whether `raw` is a 32-byte encoding of a point on the Ed25519 curve: the little-endian y, its top
 * bit the sign of x, decodes to a point when x² = (y² − 1)/(d·y² + 1) has a root. As
 * node/core/crypto.ml's is_ed25519_public (mirage-crypto's ge_frombytes) judges it: y is read
 * modulo p, and neither a small-order point nor x = 0 with its sign bit set is refused. Pure, with
 * no SuiteCrypto primitive, so a Worker reaches the same verdict.
 */
export function isEd25519Point(raw: Uint8Array): boolean {
  if (raw.length !== 32) return false;
  let y = 0n;
  for (let i = 31; i >= 0; i--) y = (y << 8n) | BigInt(i === 31 ? raw[i]! & 0x7f : raw[i]!);
  y %= P;
  const y2 = (y * y) % P;
  const u = (y2 - 1n + P) % P;
  const v = (D * y2 + 1n) % P; // never 0: −1/d is not a square
  const x2 = (u * modPow(v, P - 2n)) % P;
  return x2 === 0n || modPow(x2, (P - 1n) / 2n) === 1n;
}
