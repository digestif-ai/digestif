# Digestif conformance suite

Executable versions of every line under "Conformance cases" in [docs/protocol.md](../docs/protocol.md),
run against any relay over HTTP and against any node through a small adapter command. It is
TypeScript with no runtime dependencies: Node 24.7 or later runs the `.ts` files directly (24.7 is the first with `crypto.encapsulate` and `crypto.decapsulate`, which `src/sealing.ts` uses for X-Wing).

| Piece | What it is |
|---|---|
| `bin/digestif-conformance.ts` | The runner: `relay`, `node`, `self-test`, `fake-relay`, `circle`, `list` |
| `fixtures/test-circle.json` | The test circle root: a throwaway founding dinner with no guests. Its seeds are public, so it must never root a real circle |
| `src/fake-relay.ts` | A local relay implementing `spec/digestif-relay.json` in memory, for testing a node before a real relay is deployed |
| `bin/reference-node.ts` | The reference node behind the node adapter contract |
| `src/fold.ts` | The admission fold both of the above share, importable by a relay or node outside Node |
| `src/crypto.ts` | The injectable Ed25519 and SHA-256 primitives every signature and hash goes through |
| `src/node-crypto.ts` | The `node:crypto` implementation of them, installed by default on Node |
| `src/sealing.ts` | The sealing construction on `node:crypto`, X-Wing included, for the node cases and the reference node |
| `fixtures/xwing-vectors.json` | X-Wing's own test vectors (draft-connolly-cfrg-xwing-kem, Appendix C), which `test/xwing.test.ts` runs; `node/mail/test/xwing_vectors.json` is the same file, for the node and the WebCrypto reference |

## Importing the fold

A relay or node in TypeScript imports `src/fold.ts` rather than copying it, so the protocol has one
TypeScript implementation. The fold and everything it imports (`crypto.ts`, `encoding.ts`, `keys.ts`,
`envelope.ts`) use no Node built-in and no `Buffer`; they take signing, verification and hashing from
the installed `SuiteCrypto`. On Node, every Node-only module of the suite installs the `node:crypto`
one, so nothing needs doing. Anywhere else, install one before the first fold:

```ts
import { installCrypto } from "../conformance/src/crypto.ts";
import { Fold } from "../conformance/src/fold.ts";

installCrypto({ ed25519PublicKey, ed25519Sign, ed25519Verify, sha256 });
```

The four functions take and return `Uint8Array` and are synchronous, because `Fold.apply` decides an
envelope in one call and a relay folds an append with no await between its check and its write.
WebCrypto's `crypto.subtle` answers with promises, so a Worker supplies a synchronous Ed25519 and
SHA-256: a pure-JS library such as `@noble/curves` (`ed25519`) and `@noble/hashes` (`sha256`), or
the Workers runtime's `node:crypto` under `nodejs_compat`. `test/portable.test.ts` fails the build if
the fold's import graph ever reaches a Node built-in.

## Running against a relay

A relay under test is configured with the test circle's root hash, the way a real relay is configured
with its circle's:

```sh
node conformance/bin/digestif-conformance.ts circle show
```

prints `root_hash` and the root dinner envelope. The suite appends the root dinner itself (a bootstrap
append), so the relay needs only the hash. Then:

```sh
node conformance/bin/digestif-conformance.ts relay --url https://relay-1.example --url https://relay-2.example
node conformance/bin/digestif-conformance.ts relay --url https://relay-1.example --case relay.clock
```

Output is TAP; the exit status is 1 when any case fails. `--case` takes an id, an id prefix
(`relay.bootstrap`) or a glob (`relay.*.refused`); one that matches no case exits 2 before any case
runs, so a mistyped case never passes by selecting nothing. With one `--url`, the cases needing two relays are
skipped.

Every case invites its own members through a dinner of its own, so a relay that already holds
earlier runs is as good a target as a fresh one, and the suite can be rerun against one deployment.
`relay.limits.daily-append-cap` makes `max_appends_per_device_per_day` appends from one fresh device
(500 requests at the default), and a run that crosses midnight UTC can fail it spuriously. Limits are
read from `GET /v0/circle`, so a relay configured with other limits is tested against its own.

## Running against a node

```sh
node conformance/bin/digestif-conformance.ts node --node "digestif conformance"
```

The node cases start three local fake relays per case, all rooted in a fresh circle: two checked
relays that play honest relays which each saw part of the history, and one unchecked relay that plays
a relay which accepted what it should not have (a join on a spent invite, a retract by the wrong
identity, an envelope whose signature or `body_hash` does not verify). The suite writes the history, runs the node's sync, and checks what the node concluded.
The fresh circle is a founding dinner; the admin revoke cases root theirs in a circle founded on its
own instead, whose `admins` are the suite's public test release signers, so the node folds the
circle's signer set from the root alone and needs no release signer set of its own. A node folding a
dinner root starts from the release signers it was built with, which never sign for the suite.
Without `--node` it runs the reference node.

### The node adapter contract

The suite runs the command it is given with these arguments appended:

```
sync --home <empty directory> --device-seed-file <file> [--encryption-seed-file <file>] [--hybrid-seed-file <file>] --relay <url> [--relay <url>...]
```

The node starts from the empty home, signs its relay requests with the device key whose 32-byte
Ed25519 seed is in the file (base64url, no padding, one line), reads every relay in the order given,
prints one JSON object on stdout and exits 0. The device key is the test circle's host device, so it
reads everything. With `--encryption-seed-file`, the node holds the X25519 key whose 32-byte secret is
in that file (base64url, no padding, one line) as its own encryption key, and opens with it every
sealed body sealed to it. With `--hybrid-seed-file`, it holds beside it the X-Wing key whose 32-byte
secret is in that file, in the same form, and opens with it every body sealed to that key
(docs/protocol.md, Sealing). The object:

```json
{
  "epoch": 2,
  "keys": [ { "key": "ed25519:...", "role": "identity | device | mail", "identity": "ed25519:...", "revoked": false } ],
  "feed": [ "sha256:<envelope hash>" ],
  "faults": [
    { "kind": "fork", "author": "ed25519:...", "seq": 3, "hashes": [ "sha256:...", "sha256:..." ] },
    { "kind": "invalid_envelope", "author": "ed25519:...", "seq": 4, "hashes": [ "sha256:..." ] }
  ],
  "gaps": [ { "author": "ed25519:...", "missing": [ 2 ] } ],
  "keeps": [ "sha256:<Keep id>" ]
}
```

- `epoch` and `keys` are the node's admission fold over every relay it read.
- `feed` is the content a person would see: every admitted content envelope except retracts, the
  targets of valid retracts, and both sides of a fork, ordered by `created_at` then hash.
- `faults` names every chained author holding two envelopes at one `seq` (`fork`, both hashes), and
  every envelope a relay served whose signature or `body_hash` does not verify (`invalid_envelope`,
  its one hash, at the `author` and `seq` it claims), once however many relays served it. An invalid
  envelope is never folded and never in `feed`.
- `keeps` names the id (`sha256(JCS(plaintext))`) of every Keep the node honours (docs/protocol.md,
  Member review), once however many copies it opened: every `keep` sealed to its encryption key whose
  signature verifies, by an admitted device of an identity other than the member kept that a key of
  the signer set the fold held at the Keep's `created_at` is bound to. Empty without an encryption key.
- `gaps` names, per device key, the `seq` numbers below its highest that no relay served. Mail keys
  are chainless and never have gaps.

`keys`, `faults`, `gaps` and `keeps` may come in any order; the suite sorts them. `feed` order is checked.

The suite also runs the command with

```
seal --plaintext-file <file> --recipients-file <file>
```

The first file holds a JSON plaintext; the second a JSON list of recipients, each as a card or a
`relay` message names it: `{ "encryption_key": "x25519:...", "hybrid_key": "xwing:..." }`, the
`hybrid_key` absent for a recipient that publishes none. The node seals the plaintext the way it
seals every new body (docs/protocol.md, Sealing), prints the sealed value on stdout and exits 0. When
a recipient publishes no hybrid key the node refuses: it prints nothing on stdout and exits nonzero,
naming the recipient on stderr. `node.seal.hybrid-only` checks that the value is under the hybrid alg,
names each recipient's X-Wing key and no X25519 key, and opens with each X-Wing key.

## Self-test

```sh
cd conformance && npm ci && npm run check && npm test
```

Every case passes against the fake relay and the reference node, and every case **fails** against a
fake relay or reference node told to skip the one rule that case is about (`FakeRelay`'s `breaks`,
`reference-node.ts --break`). The second half is what makes a pass against a real relay or node mean
something; a new case lands with the break that fails it.

## Cases

`node conformance/bin/digestif-conformance.ts list` prints the same list with each case's title.

| Protocol line | Relay cases | Node cases |
|---|---|---|
| Divergent histories | `relay.divergent.same-fold` (2 relays) | `node.divergent.same-fold-and-feed` |
| A relay missing a range | `relay.gap.missing-range-accepted` | `node.gap.backfilled-from-other-relay`, `node.gap.reported-when-unfilled` |
| Duplicates and forks | `relay.duplicate.idempotent`, `relay.fork.refused` | `node.duplicate.deduped`, `node.fork.surfaced` |
| Verification | | `node.verify.bad-signature`, `node.verify.bad-body-hash`, `node.verify.forged-author` |
| `seq` regression | `relay.seq.chained-regression-refused`, `relay.seq.mail-regression-allowed` | `node.seq.mail-gaps-allowed` |
| Revocation | `relay.revocation.device-refused`, `relay.revocation.identity-refused`, `relay.revocation.cutoff-required` | `node.revocation.ignored-from-revoke-forward`, `node.revocation.mail-read-by-listed-hashes` |
| Admin revoke | `relay.revocation.admin-revokes-member`, `relay.revocation.admin-may-not-revoke-admin` | `node.revocation.admin-revokes-member`, `node.revocation.admin-may-not-revoke-admin` |
| Keep | `relay.keep.served-to-readers` | `node.keep.admins-only` |
| Clock drift | `relay.clock.skew-inside-window`, `relay.clock.skew-outside-window`, `relay.clock.replayed-nonce` | |
| Bootstrap | `relay.circle.root`, `relay.bootstrap.valid-join`, `relay.bootstrap.unknown-invite-refused`, `relay.bootstrap.spent-invite-refused`, `relay.bootstrap.expired-invite-refused` | `node.bootstrap.bad-joins-not-admitted` |
| Pushed join | `relay.bootstrap.pushed-late-join-accepted`, `relay.bootstrap.pushed-join-after-expiry-refused`, `relay.bootstrap.pushed-join-revoked-pusher-refused` | `node.bootstrap.join-replicated-after-expiry` |
| Lost laptop | `relay.device.self-authored-accepted`, `relay.device.self-authored-bad-signature-refused` | `node.device.self-authored` |
| Invite cancel | `relay.invite-cancel.spends-invite`, `relay.invite-cancel.closed-invites-refused` | |
| Bootstrap read | `relay.bootstrap-read.open-invite`, `relay.bootstrap-read.closed-invites-unanswered` | |
| Epoch | `relay.epoch.newcomer-reads-from-join` | `node.gap.none-before-join` |
| Release revocation | `relay.release-revocation.served-to-newcomer` | |
| Release recall | `relay.release-recall.served-to-newcomer` | |
| Relay release | `relay.relay-release.served-to-newcomer` | |
| Relay version | `relay.circle.relay-version`, `relay.version.unsigned` | |
| Retract | `relay.retract.author-retracts`, `relay.retract.other-identity-refused` | `node.retract.author-only` |
| Limits | `relay.limits.oversized-refused`, `relay.limits.daily-append-cap` | |

Clock drift and limits are relay rules a node has no half of.

## Where the protocol is silent, the suite chooses

Each of these is a reading of docs/protocol.md the suite holds relays and nodes to. A relay author who
reads the protocol differently raises it on the protocol, and the suite follows.

- **Bootstrap appends** (the root, every join, and a `device` message authored by the key it
  admits) carry none of the four `Digestif-*` headers.
  A later dinner is an ordinary append signed by the host's device key.
- **Refusal statuses.** `not_admitted` is accepted as 401 or 422, since the spec lists it under both.
  `too_large` is accepted as 413 or 422. A second join on a spent invite is accepted as `not_admitted`
  or `fork`, since it is also a second envelope at the invite key's `seq` 1.
- **A join** is the invite key's only envelope: `seq` 1, no `prev`, `epoch` 0.
- **Content epoch.** The suite writes content at the relay's current epoch from `GET /v0/circle`.
- **Gaps on a relay.** A relay accepts a chained key's later `seq` when it never received the ones
  between; refusing it would leave the missing range nowhere to be backfilled from.
- **Content bodies** are not fixed by protocol v0. The suite sends `summary` as `{ "text" }` (plus
  `padding` in the size case), an `item` to named members as `{ "to", "sealed" }` and a pick on it
  (a `decision`) as `{ "item", "sealed" }`, a `keep` as `{ "to", "sealed" }`, each sealed part opaque bytes, and `retract` as
  `{ "target": "<envelope hash>" }`.
- **The node's merge order.** A node folds the union of every relay's envelopes by repeatedly taking,
  in `created_at`-then-hash order, every envelope that folds, until a pass folds nothing. The order
  depends only on the set of envelopes, which is what makes divergent histories merge to one fold
  and feed. An invite's expiry is judged against the join's `created_at`. A revoked device key is
  never read by this order: the node reads it up to the revoke's `after_seq`, and an envelope past
  the cutoff that folded ahead of the revoke is left out and the union folded again. A revoked mail
  key is read the same way by the envelope hashes the revoke's `mail_read` lists.
- **The signer set an admin revoke is judged by.** The test circle's root is a dinner, so its signer
  set is the release signers a relay under test is configured with. An admin revoke case first posts
  a `signer_set` naming those same keys, each bound to a member the case invites (`World.bindAdmins`):
  the keys do not change, so every admission the suite signs still counts, and a rerun binds them to
  its own members. The fake relay folds the same set and judges no admission.
- **Join epochs differ across relays.** Each relay folds in its own order, so two relays may give one
  member different `join_epoch` values. The divergent relay case compares epoch advances and the
  admitted set, never `join_epoch`.
