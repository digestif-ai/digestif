// docs/protocol.md, Signed release documents: a signer_set or release_revocation body, or the
// document it carries, that is not wholly of its shape changes nothing, the same verdict
// node/core/signed_document.ml reaches (node/update/test/test_update.ml, "one document, both
// readers"). ISS-188199
import { test } from "node:test";
import assert from "node:assert/strict";
import "../src/node-crypto.ts";
import { REVOCATION_DOMAIN, SIGNERS_DOMAIN, SignerSet, signedBody } from "../src/admission.ts";
import type { Json } from "../src/encoding.ts";
import { isEd25519Point, Signer } from "../src/keys.ts";

const mike = Signer.random();
const roman = Signer.random();
const carol = Signer.random();
const by = [mike, roman, carol];

function promotion(entries: Array<{ [key: string]: Json }>): string {
  return JSON.stringify({ format: "digestif-signers-v0", created_at: "2026-11-14T15:00:00.000Z", signers: entries });
}

const entry = (name: string, s: Signer, extra: { [key: string]: Json } = {}) => ({ name, key: s.key, ...extra });
const good = promotion([entry("Mike", mike), entry("Roman", roman), entry("Carol", carol)]);

function adopts(body: Json): boolean {
  return new SignerSet([mike.key, roman.key]).adopt(body);
}

test("a well-formed promotion every key signed is adopted", () => {
  assert.equal(adopts(signedBody(SIGNERS_DOMAIN, good, by)), true);
});

test("a signature entry of any other shape refuses the body whole", () => {
  const body = signedBody(SIGNERS_DOMAIN, good, by);
  for (const bad of [5, { key: 5, signature: "x" }, { key: "nope", signature: "x" }, { key: mike.key }] as Json[]) {
    assert.equal(adopts({ ...body, signatures: [...body.signatures, bad] }), false, JSON.stringify(bad));
  }
});

test("a well-formed signature that does not verify counts for nobody and refuses nothing", () => {
  const body = signedBody(SIGNERS_DOMAIN, good, by);
  assert.equal(adopts({ ...body, signatures: [...body.signatures, { key: Signer.random().key, signature: "AAAA" }] }), true);
});

test("an entry with an empty or missing name, or an identity that is not an ed25519 key, refuses the set", () => {
  for (const bad of [
    promotion([entry("Mike", mike), entry("Roman", roman), entry("", carol)]),
    promotion([entry("Mike", mike), entry("Roman", roman), { key: carol.key }]),
    promotion([entry("Mike", mike), entry("Roman", roman), entry("Carol", carol, { identity: "nope" })]),
  ]) {
    assert.equal(adopts(signedBody(SIGNERS_DOMAIN, bad, by)), false, bad);
  }
});

test("a revocation needs an ed25519 key and a revoked_at", () => {
  const revokes = (doc: { [key: string]: Json }) => new SignerSet([mike.key, roman.key]).revoke(signedBody(REVOCATION_DOMAIN, JSON.stringify(doc), [mike]));
  const base = { format: "digestif-revocation-v0", key: roman.key };
  assert.equal(revokes({ ...base, revoked_at: "2026-10-29T00:00:00.000Z" }), true);
  assert.equal(revokes(base), false);
  assert.equal(revokes({ ...base, key: "nope", revoked_at: "2026-10-29T00:00:00.000Z" }), false);
  assert.equal(revokes({ ...base, reason: 5, revoked_at: "2026-10-29T00:00:00.000Z" }), false);
});

// 32 bytes of the ed25519 text form that are no point on the curve: y = 2 has no x.
const notAPoint = "ed25519:AgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

// The same vectors node/test/test_core.ml checks Crypto.is_ed25519_public against, so the relay's
// reader and the node's reach one verdict on every 32 bytes. ISS-188895
const pointVectors: Array<[string, string, boolean]> = [
  ["y = 1, the neutral point", "0100000000000000000000000000000000000000000000000000000000000000", true],
  ["y = 2", "0200000000000000000000000000000000000000000000000000000000000000", false],
  ["y = 7", "0700000000000000000000000000000000000000000000000000000000000000", false],
  ["y = 1, x = 0 with its sign bit set", "0100000000000000000000000000000000000000000000000000000000000080", true],
  ["y = p + 1, read modulo p", "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", true],
  ["y = p - 1", "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", true],
  ["y = 2 with its sign bit set", "0200000000000000000000000000000000000000000000000000000000000080", false],
  ["RFC 8032 test 1's public key", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", true],
  ["every bit set", "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", true],
];

test("a 32-byte key is a point exactly when the node's crypto says so", () => {
  for (const [what, hex, want] of pointVectors) {
    assert.equal(isEd25519Point(Uint8Array.from(Buffer.from(hex, "hex"))), want, what);
  }
  for (let i = 0; i < 20; i++) {
    const key = Signer.random().key;
    assert.equal(isEd25519Point(Uint8Array.from(Buffer.from(key.slice("ed25519:".length), "base64url"))), true, key);
  }
});

test("a signer key, an identity or a revoked key that is 32 bytes but no point refuses the document", () => {
  for (const bad of [
    promotion([entry("Mike", mike), entry("Roman", roman), entry("Carol", carol, { identity: notAPoint })]),
    promotion([entry("Mike", mike), entry("Roman", roman), entry("Carol", carol), { name: "Ghost", key: notAPoint }]),
  ]) {
    assert.equal(adopts(signedBody(SIGNERS_DOMAIN, bad, by)), false, bad);
  }
  const doc = { format: "digestif-revocation-v0", key: notAPoint, revoked_at: "2026-10-29T00:00:00.000Z" };
  assert.equal(new SignerSet([mike.key, roman.key]).revoke(signedBody(REVOCATION_DOMAIN, JSON.stringify(doc), [mike])), false);
});

test("a signature entry's key is read by its form alone: one that is no point counts for nobody and refuses nothing", () => {
  const body = signedBody(SIGNERS_DOMAIN, good, by);
  assert.equal(adopts({ ...body, signatures: [...body.signatures, { key: notAPoint, signature: "AAAA" }] }), true);
});

test("a change that drops a lost key needs no signature by it, and nothing else loosens", () => {
  const roman2 = Signer.random();
  const replaced = promotion([entry("Mike", mike), entry("Roman", roman2)]);
  const set = (lost: string[]) => new SignerSet([mike.key, roman.key], new Map(), lost);
  const body = signedBody(SIGNERS_DOMAIN, replaced, [mike, roman2]);
  assert.equal(set([]).adopt(body), false);
  assert.equal(set([roman.key]).adopt(body), true);
  // The surviving key still signs, a change keeping the lost key still needs it, and a set lost whole needs every key.
  assert.equal(set([roman.key]).adopt(signedBody(SIGNERS_DOMAIN, replaced, [roman2])), false);
  assert.equal(set([roman.key]).adopt(signedBody(SIGNERS_DOMAIN, good, [mike, carol])), false);
  assert.equal(set([mike.key, roman.key]).adopt(signedBody(SIGNERS_DOMAIN, promotion([entry("Carol", carol), entry("Roman", roman2)]), [carol, roman2])), false);
});
