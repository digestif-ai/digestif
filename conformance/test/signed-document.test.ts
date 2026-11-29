// docs/protocol.md, Signed release documents: a signer_set or release_revocation body, or the
// document it carries, that is not wholly of its shape changes nothing, the same verdict
// node/core/signed_document.ml reaches (node/update/test/test_update.ml, "one document, both
// readers"). ISS-188199
import { test } from "node:test";
import assert from "node:assert/strict";
import "../src/node-crypto.ts";
import { REVOCATION_DOMAIN, SIGNERS_DOMAIN, SignerSet, signedBody } from "../src/admission.ts";
import type { Json } from "../src/encoding.ts";
import { Signer } from "../src/keys.ts";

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
