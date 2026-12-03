import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  ENVELOPE_VERSION,
  checkAnswer,
  pickBody,
  importEd25519Private,
  importEncryptionKey,
  openEnrollment,
  signEnvelope,
  signRequest,
  verifyDevice,
  generatePhoneKeys,
  importX25519Private,
  jcs,
  linkUrl,
  openLink,
  openSealed,
  pairingCode,
  seal,
  sealAnyKeyType,
  xwingDigest,
  HYBRID_ALG,
  ALG,
  importHybridKey,
  unb64url,
  b64url as b64,
  verifyEnvelope,
  published,
  sealPublished,
  keyTextX25519,
  keyTextXwing,
} from "./mail.mjs";

const vectors = JSON.parse(
  readFileSync(process.env.DIGESTIF_MAIL_VECTORS ?? new URL("../test/vectors.json", import.meta.url), "utf8"),
);

import * as xwing from "./xwing.mjs";

const xwingVectors = JSON.parse(
  readFileSync(process.env.DIGESTIF_XWING_VECTORS ?? new URL("../test/xwing_vectors.json", import.meta.url), "utf8"),
);
const hex = (s) => Uint8Array.from(s.match(/../g), (h) => parseInt(h, 16));
const toHex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");

test("X-Wing matches the draft's vectors", async () => {
  assert.equal(xwingVectors.length, 3);
  for (const v of xwingVectors) {
    const pk = await xwing.publicKey(hex(v.seed));
    assert.equal(toHex(pk), v.pk);
    const { ss, ct } = await xwing.encapsulateDerand(pk, hex(v.eseed));
    assert.equal(toHex(ct), v.ct);
    assert.equal(toHex(ss), v.ss);
    assert.equal(toHex(await xwing.decapsulate(hex(v.seed), hex(v.ct))), v.ss);
  }
});

test("FIPS 202 known answers", () => {
  const abc = new TextEncoder().encode("abc");
  assert.equal(toHex(xwing.sha3_256(abc)), "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532");
  assert.equal(
    toHex(xwing.sha3_512(abc)),
    "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0",
  );
  assert.equal(toHex(xwing.shake128(new Uint8Array(), 32)), "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26");
  assert.equal(toHex(xwing.shake256(new Uint8Array(), 32)), "46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f");
  // A message longer than one block of every rate.
  const long = new Uint8Array(200).fill(0xa3);
  assert.equal(toHex(xwing.sha3_256(long)), "79f38adec5c20307a98ef76e8324afbfd46cfd81b22e3973c65fa1bd9de31787");
});

test("opens what the node sealed to X-Wing keys", async () => {
  const v = vectors.hybrid;
  assert.equal(v.sealed.alg, HYBRID_ALG);
  assert.equal(v.mixed.alg, ALG);
  const unrelated = await keyOf(vectors.seal.recipients[1]);
  for (const r of v.recipients) {
    const hybrid = await importHybridKey(unb64url(r.private));
    assert.deepEqual(hybrid.public, unb64url(r.public));
    assert.equal(jcs(await openSealed(unrelated[0], unrelated[1], v.sealed, hybrid)), v.plaintext_jcs);
  }
  const first = await importHybridKey(unb64url(v.recipients[0].private));
  assert.equal(jcs(await openSealed(unrelated[0], unrelated[1], v.mixed, first)), v.plaintext_jcs);
  // The mixed body's X25519 recipient opens it with its X25519 key alone, as the last release does.
  const [priv, pub] = await keyOf(vectors.seal.recipients[0]);
  assert.equal(jcs(await openSealed(priv, pub, v.mixed)), v.plaintext_jcs);
  await assert.rejects(openSealed(priv, pub, v.sealed), /not sealed to this key/);
  await assert.rejects(openSealed(priv, pub, { ...v.mixed, alg: HYBRID_ALG }), /hybrid alg/);
});

test("opens what the node sealed naming each X-Wing recipient by its digest", async () => {
  const v = vectors.hybrid;
  assert.equal(v.by_digest.alg, HYBRID_ALG);
  const unrelated = await keyOf(vectors.seal.recipients[1]);
  for (const [i, r] of v.recipients.entries()) {
    const hybrid = await importHybridKey(unb64url(r.private));
    assert.equal(v.by_digest.recipients[i].key, await xwingDigest(hybrid.public));
    assert.equal(jcs(await openSealed(unrelated[0], unrelated[1], v.by_digest, hybrid)), v.plaintext_jcs);
  }
  await assert.rejects(openSealed(unrelated[0], unrelated[1], v.by_digest, await xwing.generate()), /not sealed to this key/);
  // What the WebCrypto reference seals by digest opens too, beside an X25519 entry.
  const a = await xwing.generate();
  const [priv, pub] = await keyOf(vectors.seal.recipients[0]);
  const mixed = await sealAnyKeyType([a.public, pub], { q: 3 }, { byDigest: true });
  assert.equal(mixed.recipients[0].key, await xwingDigest(a.public));
  assert.deepEqual(await openSealed(priv, pub, mixed, a), { q: 3 });
  assert.deepEqual(await openSealed(priv, pub, mixed), { q: 3 });
});

test("seals to X-Wing keys what it opens", async () => {
  const a = await xwing.generate();
  const [priv, pub] = await keyOf(vectors.seal.recipients[0]);
  const sealed = await seal([a.public], { q: 1 });
  assert.equal(sealed.alg, HYBRID_ALG);
  assert.deepEqual(await openSealed(priv, pub, sealed, a), { q: 1 });
  // A new body names X-Wing keys alone (DIG-617).
  await assert.rejects(seal([a.public, pub], { q: 2 }), /X-Wing keys alone/);
  await assert.rejects(seal([pub], { q: 2 }), /X-Wing keys alone/);
  // One a release before it sealed beside an X25519 key still opens.
  const mixed = await sealAnyKeyType([a.public, pub], { q: 2 });
  assert.equal(mixed.alg, ALG);
  assert.deepEqual(await openSealed(priv, pub, mixed), { q: 2 });
  assert.deepEqual(await openSealed(priv, pub, mixed, a), { q: 2 });
});

const keyOf = async ({ private: priv, public: pub }) => [
  await importX25519Private(unb64url(priv), unb64url(pub)),
  unb64url(pub),
];

test("opens what the node sealed, for every recipient", async () => {
  for (const r of vectors.seal.recipients) {
    const [priv, pub] = await keyOf(r);
    const plain = await openSealed(priv, pub, vectors.seal.sealed);
    assert.equal(jcs(plain), vectors.seal.plaintext_jcs);
  }
});

test("opens a body sealed to its X25519 key, as a release before the hybrid key sealed one", async () => {
  const [priv, pub] = await keyOf(vectors.seal.recipients[0]);
  const sealed = await sealAnyKeyType([pub], { option: "yes" });
  assert.deepEqual(await openSealed(priv, pub, sealed), { option: "yes" });
});

test("opens an answer link and checks its decision", async () => {
  const v = vectors.link;
  const payload = await openLink(v.id, v.secret, v.sealed_answer);
  assert.equal(jcs(payload), v.payload_jcs);
  assert.equal(await verifyEnvelope(payload.signed), v.envelope_hash);
  const ask = payload.signed.envelope.prev;
  await checkAnswer(payload, { mailKeys: [payload.signed.envelope.author], ask });
  await assert.rejects(checkAnswer(payload, { mailKeys: [], ask }), /not_admitted/);
  const [priv, pub] = await keyOf(v.member);
  assert.deepEqual(await openSealed(priv, pub, payload.signed.body.sealed), { option: v.option });
  assert.equal(linkUrl("https://relay-1.example/", v.id, v.secret), v.url);
});

test("a wrong secret opens nothing", async () => {
  const v = vectors.link;
  await assert.rejects(openLink(v.id, v.id + v.id, v.sealed_answer));
});

test("a tampered decision does not verify", async () => {
  const payload = await openLink(vectors.link.id, vectors.link.secret, vectors.link.sealed_answer);
  payload.signed.envelope.seq += 1;
  await assert.rejects(verifyEnvelope(payload.signed), /bad_signature/);
});

test("pairing code matches the node's", async () => {
  const v = vectors.pairing;
  assert.equal(await pairingCode(unb64url(v.ed25519), unb64url(v.x25519), unb64url(v.xwing)), v.code);
  await assert.rejects(pairingCode(unb64url(v.ed25519), unb64url(v.x25519)), /X-Wing key/);
  const phone = await generatePhoneKeys();
  assert.match(phone.code, /^p2\.[A-Za-z0-9_-]{1707}\.[A-Za-z0-9_-]{4}$/);
});

test("signs a request exactly as the node does", async () => {
  const v = vectors.request;
  const seed = unb64url(v.seed);
  const key = await importEd25519Private(seed);
  const pub = unb64url(v["Digestif-Key"].slice("ed25519:".length));
  const headers = await signRequest(key, pub, {
    method: v.method,
    path: v.path,
    body: v.body,
    timestamp: v.timestamp,
    nonce: v.nonce,
  });
  for (const name of ["Digestif-Key", "Digestif-Timestamp", "Digestif-Nonce", "Digestif-Signature"])
    assert.equal(headers[name], v[name], name);
});

test("writes the node's envelope version", async () => {
  const payload = await openLink(vectors.link.id, vectors.link.secret, vectors.link.sealed_answer);
  assert.equal(ENVELOPE_VERSION, payload.signed.envelope.version);
});

test("signs an envelope the node verifies to the same hash", async () => {
  const v = vectors.link;
  const payload = await openLink(v.id, v.secret, v.sealed_answer);
  const e = payload.signed.envelope;
  const key = await importEd25519Private(unb64url(vectors.request.seed));
  const { signed, hash } = await signEnvelope(
    key,
    unb64url(e.author.slice("ed25519:".length)),
    { version: e.version, seq: e.seq, prev: e.prev, created_at: e.created_at, epoch: e.epoch, kind: e.kind },
    payload.signed.body,
  );
  assert.equal(hash, v.envelope_hash);
  assert.equal(signed.envelope.signature, e.signature);
  assert.equal(await verifyEnvelope(signed), v.envelope_hash);
});

test("imports the member's encryption key and opens what was sealed to it", async () => {
  const m = vectors.link.member;
  const { privateKey, publicRaw } = await importEncryptionKey(unb64url(m.private));
  assert.deepEqual(publicRaw, unb64url(m.public));
  const sealed = await sealAnyKeyType([publicRaw], { option: "no" });
  assert.deepEqual(await openSealed(privateKey, publicRaw, sealed), { option: "no" });
});

test("seals a pick to the picker and the choice's author", async () => {
  const picker = await generatePhoneKeys();
  const author = await generatePhoneKeys();
  const item = "sha256:" + "b".repeat(64);
  const body = await pickBody([{ xwing: picker.hybrid.public }, { xwing: author.hybrid.public }], item, "install");
  assert.equal(body.item, item);
  assert.equal(body.sealed.alg, HYBRID_ALG);
  assert.deepEqual(await openSealed(picker.sealing.privateKey, picker.x25519, body.sealed, picker.hybrid), { option: "install" });
  assert.deepEqual(await openSealed(author.sealing.privateKey, author.x25519, body.sealed, author.hybrid), { option: "install" });
});

// DIG-617: a new body is sealed to X-Wing keys alone; a holder that publishes none is no recipient.
test("seals hybrid to the X-Wing key each recipient publishes, and takes no holder without one", async () => {
  const a = await generatePhoneKeys();
  const b = await generatePhoneKeys();
  const pub = (k) => published(keyTextXwing(k.hybrid.public));
  const both = await sealPublished([pub(a), pub(b)], { q: 1 });
  assert.equal(both.alg, HYBRID_ALG);
  assert.ok(both.recipients.every((r) => r.key.startsWith("xwing:")));
  assert.deepEqual(await openSealed(a.sealing.privateKey, a.x25519, both, a.hybrid), { q: 1 });
  assert.deepEqual(await openSealed(b.sealing.privateKey, b.x25519, both, b.hybrid), { q: 1 });
  await assert.rejects(openSealed(a.sealing.privateKey, a.x25519, both), /not sealed to this key/);
  // DIG-697: named by each key's digest, it opens the same.
  const byDigest = await sealPublished([pub(a), pub(b)], { q: 2 }, { byDigest: true });
  assert.deepEqual(
    byDigest.recipients.map((r) => r.key),
    [await xwingDigest(a.hybrid.public), await xwingDigest(b.hybrid.public)],
  );
  assert.deepEqual(await openSealed(a.sealing.privateKey, a.x25519, byDigest, a.hybrid), { q: 2 });
  assert.deepEqual(await openSealed(b.sealing.privateKey, b.x25519, byDigest, b.hybrid), { q: 2 });
  assert.equal(published(undefined), undefined);
  assert.equal(published("xwing:nope"), undefined);
  assert.equal(published(keyTextX25519(a.x25519)), undefined);
});

test("opens an enrollment sealed to the phone", async () => {
  const phone = await generatePhoneKeys();
  const enrollment = await sealAnyKeyType([phone.x25519], {
    encryption_key: "BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU",
    identity_key: "ed25519:x",
    relays: ["https://relay-1.example"],
  });
  const opened = await openEnrollment(phone.sealing.privateKey, phone.x25519, { enrollment });
  assert.equal(opened.identityKey, "ed25519:x");
  assert.deepEqual(opened.relays, ["https://relay-1.example"]);
  assert.equal(opened.encryptionKey.length, 32);
  assert.equal(opened.hybridKey, undefined);
  // A p2 phone's enrollment, the one a node writes, is sealed to its X-Wing key and carries the
  // member's hybrid key.
  const hybrid = await seal([phone.hybrid.public], {
    encryption_key: "BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU",
    hybrid_key: "EhISEhISEhISEhISEhISEhISEhISEhISEhISEhISEhI",
    identity_key: "ed25519:x",
    relays: [],
  });
  await assert.rejects(openEnrollment(phone.sealing.privateKey, phone.x25519, { enrollment: hybrid }));
  const both = await openEnrollment(phone.sealing.privateKey, phone.x25519, { enrollment: hybrid }, phone.hybrid);
  assert.equal(both.hybridKey.length, 32);
});

test("checks a device body's identity signature", async () => {
  const identity = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const idRaw = new Uint8Array(await crypto.subtle.exportKey("raw", identity.publicKey));
  const triple = { identity_key: "ed25519:" + b64(idRaw), key: "ed25519:" + "A".repeat(43), role: "device" };
  const sig = new Uint8Array(
    await crypto.subtle.sign({ name: "Ed25519" }, identity.privateKey, new TextEncoder().encode(jcs(triple))),
  );
  assert.equal(await verifyDevice({ ...triple, signature: b64(sig) }), true);
  assert.equal(await verifyDevice({ ...triple, role: "mail", signature: b64(sig) }), false);
});
