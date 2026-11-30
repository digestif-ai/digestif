// X-Wing on node:crypto against the draft's own vectors (draft-connolly-cfrg-xwing-kem, Appendix
// C), which the node's OCaml and the WebCrypto reference also run: node/mail/test/xwing_vectors.json
// is the same file, and this test fails when the two copies differ. node:crypto has no derandomized
// encapsulation, so the vectors prove the key and the decapsulation; a fresh encapsulation is proved
// by opening it.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { EncryptionKey, HYBRID_ALG, HybridKey, openSealed, seal, xwingDecapsulate, xwingEncapsulate, xwingPublic } from "../src/sealing.ts";

const fixture = new URL("../fixtures/xwing-vectors.json", import.meta.url);
const vectors = JSON.parse(readFileSync(fixture, "utf8")) as { seed: string; pk: string; eseed: string; ct: string; ss: string }[];
const hex = (s: string) => new Uint8Array(Buffer.from(s, "hex"));
const toHex = (b: Uint8Array) => Buffer.from(b).toString("hex");

test("the node's copy of the vectors is this one", () => {
  assert.equal(readFileSync(new URL("../../node/mail/test/xwing_vectors.json", import.meta.url), "utf8"), readFileSync(fixture, "utf8"));
});

test("X-Wing on node:crypto derives each vector's key and decapsulates its ciphertext", () => {
  assert.equal(vectors.length, 3);
  for (const v of vectors) {
    assert.equal(toHex(xwingPublic(hex(v.seed))), v.pk);
    assert.equal(toHex(xwingDecapsulate(hex(v.seed), hex(v.ct))), v.ss);
    const { ss, ct } = xwingEncapsulate(hex(v.pk));
    assert.deepEqual(xwingDecapsulate(hex(v.seed), ct), ss);
  }
});

test("seals to X-Wing keys under the hybrid alg, and beside an X25519 key under the X25519 alg", () => {
  const x = EncryptionKey.random();
  const h = HybridKey.random();
  const hybrid = seal({ a: 1 }, [h.raw]) as { alg: string };
  assert.equal(hybrid.alg, HYBRID_ALG);
  assert.deepEqual(openSealed(hybrid, x, h), { a: 1 });
  assert.equal(openSealed(hybrid, x), undefined);
  const mixed = seal({ a: 2 }, [h.raw, x.raw]) as { alg: string };
  assert.equal(mixed.alg, "x25519-hkdf-sha256-a256gcm");
  assert.deepEqual(openSealed(mixed, x), { a: 2 });
  assert.deepEqual(openSealed(mixed, x, h), { a: 2 });
  assert.equal(openSealed({ ...mixed, alg: HYBRID_ALG }, x), undefined);
});
