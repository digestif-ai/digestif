// A re-invite's admission (docs/protocol.md, A re-invite): no signature by the identity it replaces,
// every other admin's, and nothing for a `replaces` that is not wholly of its shape.
import assert from "node:assert/strict";
import { test } from "node:test";
import { ADMISSION_DOMAIN, SignerSet, signedBody, testReleaseSigners } from "../src/admission.ts";
import type { Json } from "../src/encoding.ts";
import "../src/node-crypto.ts";

const [mike, roman] = testReleaseSigners() as [ReturnType<typeof testReleaseSigners>[number], ReturnType<typeof testReleaseSigners>[number]];
const lost = roman.key;

function admission(replaces: Json, signers = [mike]): Json {
  const document = { format: "digestif-admission-v0", circle: "c", invite_key: "k", replaces };
  return signedBody(ADMISSION_DOMAIN, JSON.stringify(document), signers);
}

const whole = { identity: lost, after_seq: {}, mail_read: {} };

test("a re-invite needs no signature by a key bound to the identity it replaces", () => {
  const set = new SignerSet([mike.key, roman.key], new Map([[roman.key, lost]]));
  assert.equal(set.admits(admission(whole), "c", "k"), true);
  assert.equal(set.admits(admission(whole, [roman]), "c", "k"), false);
  assert.equal(set.admits(admission({ identity: lost }), "c", "k"), false);
});

test("a key the set does not bind to the replaced identity is still needed", () => {
  const set = new SignerSet([mike.key, roman.key]);
  assert.equal(set.admits(admission(whole), "c", "k"), false);
  assert.equal(set.admits(admission(whole, [mike, roman]), "c", "k"), true);
});

test("a replaced identity's keys leave the set when dropped", () => {
  const set = new SignerSet([mike.key, roman.key], new Map([[roman.key, lost]]));
  set.drop(lost);
  assert.deepEqual(set.keys, [mike.key]);
});
