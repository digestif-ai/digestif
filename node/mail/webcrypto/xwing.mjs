// X-Wing (draft-connolly-cfrg-xwing-kem), the X25519 plus ML-KEM-768 hybrid KEM, for the mailing
// relay's Worker and the phone web app (docs/protocol.md, Sealing). WebCrypto offers X25519 but no
// ML-KEM, so ML-KEM-768 (FIPS 203) and the Keccak functions it and X-Wing run on (FIPS 202) are
// here in plain JavaScript, with no dependency; X25519 is WebCrypto's. The OCaml node's
// Digestif_core.Xwing is the same construction; ../test/xwing_vectors.json, the draft's own
// vectors, and ../test/vectors.json prove the two agree.

const subtle = globalThis.crypto.subtle;

// ---- Keccak-f[1600], the sponge, SHA3 and SHAKE (FIPS 202). A lane is two 32-bit words, low first.

const RC = [
  [0x00000001, 0x00000000], [0x00008082, 0x00000000], [0x0000808a, 0x80000000], [0x80008000, 0x80000000],
  [0x0000808b, 0x00000000], [0x80000001, 0x00000000], [0x80008081, 0x80000000], [0x00008009, 0x80000000],
  [0x0000008a, 0x00000000], [0x00000088, 0x00000000], [0x80008009, 0x00000000], [0x8000000a, 0x00000000],
  [0x8000808b, 0x00000000], [0x0000008b, 0x80000000], [0x00008089, 0x80000000], [0x00008003, 0x80000000],
  [0x00008002, 0x80000000], [0x00000080, 0x80000000], [0x0000800a, 0x00000000], [0x8000000a, 0x80000000],
  [0x80008081, 0x80000000], [0x00008080, 0x80000000], [0x80000001, 0x00000000], [0x80008008, 0x80000000],
];

// The rho rotation of lane x + 5y.
const ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];

function keccakF(s) {
  const c = new Uint32Array(10);
  const b = new Uint32Array(50);
  for (let round = 0; round < 24; round++) {
    // theta
    for (let x = 0; x < 5; x++) {
      c[2 * x] = s[2 * x] ^ s[2 * x + 10] ^ s[2 * x + 20] ^ s[2 * x + 30] ^ s[2 * x + 40];
      c[2 * x + 1] = s[2 * x + 1] ^ s[2 * x + 11] ^ s[2 * x + 21] ^ s[2 * x + 31] ^ s[2 * x + 41];
    }
    for (let x = 0; x < 5; x++) {
      const p = (x + 4) % 5;
      const n = (x + 1) % 5;
      const lo = c[2 * n];
      const hi = c[2 * n + 1];
      const dlo = c[2 * p] ^ ((lo << 1) | (hi >>> 31));
      const dhi = c[2 * p + 1] ^ ((hi << 1) | (lo >>> 31));
      for (let y = 0; y < 25; y += 5) {
        s[2 * (x + y)] ^= dlo;
        s[2 * (x + y) + 1] ^= dhi;
      }
    }
    // rho and pi: lane (x, y) moves to (y, 2x + 3y)
    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 5; y++) {
        const i = x + 5 * y;
        const lo = s[2 * i];
        const hi = s[2 * i + 1];
        const r = ROT[i];
        let rlo;
        let rhi;
        if (r === 0) {
          rlo = lo;
          rhi = hi;
        } else if (r < 32) {
          rlo = (lo << r) | (hi >>> (32 - r));
          rhi = (hi << r) | (lo >>> (32 - r));
        } else if (r === 32) {
          rlo = hi;
          rhi = lo;
        } else {
          const m = r - 32;
          rlo = (hi << m) | (lo >>> (32 - m));
          rhi = (lo << m) | (hi >>> (32 - m));
        }
        const j = y + 5 * ((2 * x + 3 * y) % 5);
        b[2 * j] = rlo;
        b[2 * j + 1] = rhi;
      }
    }
    // chi
    for (let y = 0; y < 25; y += 5) {
      for (let x = 0; x < 5; x++) {
        const i = 2 * (x + y);
        const i1 = 2 * (((x + 1) % 5) + y);
        const i2 = 2 * (((x + 2) % 5) + y);
        s[i] = b[i] ^ (~b[i1] & b[i2]);
        s[i + 1] = b[i + 1] ^ (~b[i1 + 1] & b[i2 + 1]);
      }
    }
    // iota
    s[0] ^= RC[round][0];
    s[1] ^= RC[round][1];
  }
}

function sponge(rate, domain, input, outLen) {
  const s = new Uint32Array(50);
  const absorb = (block, len) => {
    for (let i = 0; i < len; i++) s[i >>> 2] ^= block[i] << (8 * (i & 3));
  };
  let off = 0;
  while (input.length - off >= rate) {
    absorb(input.subarray(off, off + rate), rate);
    keccakF(s);
    off += rate;
  }
  const last = new Uint8Array(rate);
  last.set(input.subarray(off));
  last[input.length - off] ^= domain;
  last[rate - 1] ^= 0x80;
  absorb(last, rate);
  keccakF(s);
  const out = new Uint8Array(outLen);
  for (let o = 0; ; ) {
    for (let i = 0; i < rate && o < outLen; i++, o++) out[o] = (s[i >>> 2] >>> (8 * (i & 3))) & 0xff;
    if (o >= outLen) return out;
    keccakF(s);
  }
}

export const sha3_256 = (m) => sponge(136, 0x06, m, 32);
export const sha3_512 = (m) => sponge(72, 0x06, m, 64);
export const shake128 = (m, n) => sponge(168, 0x1f, m, n);
export const shake256 = (m, n) => sponge(136, 0x1f, m, n);

const concat = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) {
    out.set(p, o);
    o += p.length;
  }
  return out;
};

// ---- ML-KEM-768 (FIPS 203).

const Q = 3329;
const K = 3;
const ETA1 = 2;
const ETA2 = 2;
const DU = 10;
const DV = 4;
const mod = (x) => ((x % Q) + Q) % Q;

const bitrev7 = (i) => {
  let r = 0;
  for (let b = 0; b < 7; b++) r |= ((i >> b) & 1) << (6 - b);
  return r;
};
const powmod = (base, e) => {
  let r = 1;
  for (let i = 0; i < e; i++) r = (r * base) % Q;
  return r;
};
const ZETAS = Array.from({ length: 128 }, (_, i) => powmod(17, bitrev7(i)));
const GAMMAS = Array.from({ length: 128 }, (_, i) => powmod(17, 2 * bitrev7(i) + 1));

function ntt(f) {
  const a = f.slice();
  let i = 1;
  for (let len = 128; len >= 2; len >>= 1) {
    for (let start = 0; start < 256; start += 2 * len) {
      const zeta = ZETAS[i++];
      for (let j = start; j < start + len; j++) {
        const t = (zeta * a[j + len]) % Q;
        a[j + len] = mod(a[j] - t);
        a[j] = (a[j] + t) % Q;
      }
    }
  }
  return a;
}

function invNtt(f) {
  const a = f.slice();
  let i = 127;
  for (let len = 2; len <= 128; len <<= 1) {
    for (let start = 0; start < 256; start += 2 * len) {
      const zeta = ZETAS[i--];
      for (let j = start; j < start + len; j++) {
        const t = a[j];
        a[j] = (t + a[j + len]) % Q;
        a[j + len] = (zeta * mod(a[j + len] - t)) % Q;
      }
    }
  }
  for (let j = 0; j < 256; j++) a[j] = (a[j] * 3303) % Q;
  return a;
}

function mulNtt(f, g) {
  const h = new Array(256);
  for (let i = 0; i < 128; i++) {
    const a0 = f[2 * i];
    const a1 = f[2 * i + 1];
    const b0 = g[2 * i];
    const b1 = g[2 * i + 1];
    h[2 * i] = (a0 * b0 + ((a1 * b1) % Q) * GAMMAS[i]) % Q;
    h[2 * i + 1] = (a0 * b1 + a1 * b0) % Q;
  }
  return h;
}

const add = (f, g) => f.map((x, i) => (x + g[i]) % Q);
const sub = (f, g) => f.map((x, i) => mod(x - g[i]));

// Algorithm 7: a polynomial in the NTT domain from SHAKE128 of the seed and two indices.
function sampleNtt(seed) {
  for (let len = 504; ; len += 168) {
    const b = shake128(seed, len);
    const a = [];
    for (let o = 0; o + 3 <= b.length && a.length < 256; o += 3) {
      const d1 = b[o] + 256 * (b[o + 1] & 15);
      const d2 = (b[o + 1] >> 4) + 16 * b[o + 2];
      if (d1 < Q) a.push(d1);
      if (d2 < Q && a.length < 256) a.push(d2);
    }
    if (a.length === 256) return a;
  }
}

// Algorithm 8, for eta = 2.
function cbd(bytes) {
  const f = new Array(256);
  for (let i = 0; i < 256; i++) {
    const bit = (k) => (bytes[k >> 3] >> (k & 7)) & 1;
    const x = bit(4 * i) + bit(4 * i + 1);
    const y = bit(4 * i + 2) + bit(4 * i + 3);
    f[i] = mod(x - y);
  }
  return f;
}

const prf = (s, n) => shake256(concat(s, Uint8Array.of(n)), 64 * ETA1);

// Algorithms 5 and 6.
function byteEncode(f, d) {
  const out = new Uint8Array(32 * d);
  let bit = 0;
  for (let i = 0; i < 256; i++) {
    for (let j = 0; j < d; j++, bit++) out[bit >> 3] |= ((f[i] >> j) & 1) << (bit & 7);
  }
  return out;
}

function byteDecode(b, d) {
  const f = new Array(256).fill(0);
  let bit = 0;
  for (let i = 0; i < 256; i++) {
    for (let j = 0; j < d; j++, bit++) f[i] |= ((b[bit >> 3] >> (bit & 7)) & 1) << j;
  }
  return d === 12 ? f.map((x) => x % Q) : f;
}

const compress = (f, d) => f.map((x) => Math.floor((x * 2 ** (d + 1) + Q) / (2 * Q)) % 2 ** d);
const decompress = (f, d) => f.map((y) => Math.floor((Q * y + 2 ** (d - 1)) / 2 ** d));

function matrix(rho) {
  const a = [];
  for (let i = 0; i < K; i++) {
    a.push([]);
    for (let j = 0; j < K; j++) a[i].push(sampleNtt(concat(rho, Uint8Array.of(j, i))));
  }
  return a;
}

// Algorithm 13.
function pkeKeyGen(d) {
  const g = sha3_512(concat(d, Uint8Array.of(K)));
  const rho = g.subarray(0, 32);
  const sigma = g.subarray(32, 64);
  const a = matrix(rho);
  let n = 0;
  const s = [];
  const e = [];
  for (let i = 0; i < K; i++) s.push(ntt(cbd(prf(sigma, n++))));
  for (let i = 0; i < K; i++) e.push(ntt(cbd(prf(sigma, n++))));
  const t = [];
  for (let i = 0; i < K; i++) {
    let acc = e[i];
    for (let j = 0; j < K; j++) acc = add(acc, mulNtt(a[i][j], s[j]));
    t.push(acc);
  }
  return {
    ek: concat(...t.map((p) => byteEncode(p, 12)), rho),
    dk: concat(...s.map((p) => byteEncode(p, 12))),
  };
}

// Algorithm 14.
function pkeEncrypt(ek, m, r) {
  const t = [];
  for (let i = 0; i < K; i++) t.push(byteDecode(ek.subarray(384 * i, 384 * (i + 1)), 12));
  const a = matrix(ek.subarray(384 * K));
  let n = 0;
  const y = [];
  const e1 = [];
  for (let i = 0; i < K; i++) y.push(ntt(cbd(prf(r, n++))));
  for (let i = 0; i < K; i++) e1.push(cbd(prf(r, n++)));
  const e2 = cbd(prf(r, n));
  const u = [];
  for (let i = 0; i < K; i++) {
    let acc = new Array(256).fill(0);
    for (let j = 0; j < K; j++) acc = add(acc, mulNtt(a[j][i], y[j]));
    u.push(add(invNtt(acc), e1[i]));
  }
  let tv = new Array(256).fill(0);
  for (let j = 0; j < K; j++) tv = add(tv, mulNtt(t[j], y[j]));
  const mu = decompress(byteDecode(m, 1), 1);
  const v = add(add(invNtt(tv), e2), mu);
  return concat(...u.map((p) => byteEncode(compress(p, DU), DU)), byteEncode(compress(v, DV), DV));
}

// Algorithm 15.
function pkeDecrypt(dk, c) {
  const u = [];
  for (let i = 0; i < K; i++) u.push(decompress(byteDecode(c.subarray(32 * DU * i, 32 * DU * (i + 1)), DU), DU));
  const v = decompress(byteDecode(c.subarray(32 * DU * K), DV), DV);
  let acc = new Array(256).fill(0);
  for (let i = 0; i < K; i++) acc = add(acc, mulNtt(byteDecode(dk.subarray(384 * i, 384 * (i + 1)), 12), ntt(u[i])));
  return byteEncode(compress(sub(v, invNtt(acc)), 1), 1);
}

const EK_SIZE = 384 * K + 32;
const CT_SIZE = 32 * (DU * K + DV);

const equal = (a, b) => {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i] ^ b[i];
  return d === 0;
};

// Algorithm 16: the encapsulation key and the expanded decapsulation key of seed d || z.
export function mlkemKeyGen(d, z) {
  const { ek, dk } = pkeKeyGen(d);
  return { ek, dk: concat(dk, ek, sha3_256(ek), z) };
}

// Algorithm 17, with the encapsulation key check of section 7.2.
export function mlkemEncaps(ek, m) {
  if (ek.length !== EK_SIZE) throw new Error("an ml-kem-768 key is 1184 bytes");
  for (let i = 0; i < K; i++) {
    const p = ek.subarray(384 * i, 384 * (i + 1));
    if (!equal(byteEncode(byteDecode(p, 12), 12), p)) throw new Error("bad ml-kem encapsulation key");
  }
  const g = sha3_512(concat(m, sha3_256(ek)));
  return { ss: g.slice(0, 32), ct: pkeEncrypt(ek, m, g.subarray(32, 64)) };
}

// Algorithm 18: implicit rejection, so a ciphertext that does not re-encrypt yields J(z || c).
export function mlkemDecaps(dk, c) {
  if (c.length !== CT_SIZE) throw new Error("an ml-kem-768 ciphertext is 1088 bytes");
  const dkPke = dk.subarray(0, 384 * K);
  const ek = dk.subarray(384 * K, 768 * K + 32);
  const h = dk.subarray(768 * K + 32, 768 * K + 64);
  const z = dk.subarray(768 * K + 64);
  const m = pkeDecrypt(dkPke, c);
  const g = sha3_512(concat(m, h));
  const rejected = shake256(concat(z, c), 32);
  return equal(pkeEncrypt(ek, m, g.subarray(32, 64)), c) ? g.slice(0, 32) : rejected;
}

// ---- X-Wing.

const LABEL = Uint8Array.from([0x5c, 0x2e, 0x2f, 0x2f, 0x5e, 0x5c]);
const PKCS8_X25519 = Uint8Array.from([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20]);
const BASEPOINT = Uint8Array.from({ length: 32 }, (_, i) => (i === 0 ? 9 : 0));

export const SECRET_SIZE = 32;
export const PUBLIC_SIZE = 1216;
export const CIPHERTEXT_SIZE = 1120;

// X25519 of a raw 32-byte scalar with a raw point, through WebCrypto, which refuses an all-zero
// result; the OCaml side refuses it too.
async function x25519(scalar, point) {
  const priv = await subtle.importKey("pkcs8", concat(PKCS8_X25519, scalar), { name: "X25519" }, false, ["deriveBits"]);
  const pub = await subtle.importKey("raw", point, { name: "X25519" }, true, []);
  return new Uint8Array(await subtle.deriveBits({ name: "X25519", public: pub }, priv, 256));
}

async function expand(secret) {
  if (secret.length !== SECRET_SIZE) throw new Error("an x-wing secret is 32 bytes");
  const e = shake256(secret, 96);
  const { ek, dk } = mlkemKeyGen(e.subarray(0, 32), e.subarray(32, 64));
  const skX = e.slice(64, 96);
  return { dkM: dk, skX, pkM: ek, pkX: await x25519(skX, BASEPOINT) };
}

const combiner = (ssM, ssX, ctX, pkX) => sha3_256(concat(ssM, ssX, ctX, pkX, LABEL));

/** The 1216-byte encapsulation key of a 32-byte X-Wing secret. */
export async function publicKey(secret) {
  const e = await expand(secret);
  return concat(e.pkM, e.pkX);
}

/** A fresh X-Wing key: its 32-byte secret and its 1216-byte public key. */
export async function generate() {
  const secret = crypto.getRandomValues(new Uint8Array(SECRET_SIZE));
  return { secret, public: await publicKey(secret) };
}

/** Encapsulate to [pk] with the 64-byte [eseed]; only the vectors pass a fixed one. */
export async function encapsulateDerand(pk, eseed) {
  if (pk.length !== PUBLIC_SIZE) throw new Error("an x-wing key is 1216 bytes");
  if (eseed.length !== 64) throw new Error("an x-wing eseed is 64 bytes");
  const pkM = pk.subarray(0, 1184);
  const pkX = pk.slice(1184);
  const ekX = eseed.slice(32, 64);
  const ctX = await x25519(ekX, BASEPOINT);
  const ssX = await x25519(ekX, pkX);
  const { ss: ssM, ct: ctM } = mlkemEncaps(pkM, eseed.subarray(0, 32));
  return { ss: combiner(ssM, ssX, ctX, pkX), ct: concat(ctM, ctX) };
}

export const encapsulate = (pk) => encapsulateDerand(pk, crypto.getRandomValues(new Uint8Array(64)));

/** The 32-byte shared secret of ciphertext [ct] for the X-Wing [secret]. */
export async function decapsulate(secret, ct) {
  if (ct.length !== CIPHERTEXT_SIZE) throw new Error("an x-wing ciphertext is 1120 bytes");
  const e = await expand(secret);
  const ctX = ct.slice(1088);
  const ssM = mlkemDecaps(e.dkM, ct.subarray(0, 1088));
  const ssX = await x25519(e.skX, ctX);
  return combiner(ssM, ssX, ctX, e.pkX);
}
