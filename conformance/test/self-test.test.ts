// The suite's own tests: every case passes against the fake relay and the reference node, and every
// case FAILS against a fake relay or reference node that skips the rule the case is about. The
// second half is what makes a pass against Roman's Worker or the OCaml node worth something.
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { TestCircle } from "../src/circle.ts";
import { FakeRelay, type RelayBreak } from "../src/fake-relay.ts";
import { unmatchedPatterns, type Outcome } from "../src/harness.ts";
import { REFERENCE_NODE } from "../src/node-runner.ts";
import type { NodeBreak } from "../src/reference-node.ts";
import { runNodeSuite, runRelaySuite } from "../src/suites.ts";
import { nodeCases } from "../src/cases/node.ts";
import { relayCases } from "../src/cases/relay.ts";

const quiet = { log: () => {} };

async function relaySuite(
  breaks: RelayBreak[],
  only?: string[],
  relays = 2,
): Promise<Outcome[]> {
  const circle = new TestCircle(TestCircle.create("self-test", []));
  // The second relay is stamped with a relay release and the first is not, so relay.circle.relay-version and relay.version.unsigned read both shapes.
  const fakes = Array.from(
    { length: relays },
    (_, i) =>
      new FakeRelay({
        root: circle.rootHash,
        breaks,
        ...(i === 1 ? { relayVersion: "0.1.0" } : {}),
      }),
  );
  const urls = await Promise.all(fakes.map((f) => f.listen()));
  try {
    return await runRelaySuite(circle, urls, {
      ...quiet,
      ...(only ? { only } : {}),
    });
  } finally {
    await Promise.all(fakes.map((f) => f.close()));
  }
}

function failed(outcomes: Outcome[]): string[] {
  return outcomes
    .filter((o) => o.result === "fail")
    .map((o) => `${o.id}: ${o.message}`);
}

test("every relay case passes against the fake relay", async () => {
  const outcomes = await relaySuite([]);
  assert.deepEqual(failed(outcomes), []);
  assert.equal(
    outcomes.filter((o) => o.result === "pass").length,
    relayCases.length,
  );
});

test("the suite is rerunnable against a relay that already holds an earlier run", async () => {
  const circle = new TestCircle(TestCircle.create("rerun", []));
  const fake = new FakeRelay({ root: circle.rootHash });
  const url = await fake.listen();
  try {
    const only = [
      "relay.duplicate",
      "relay.bootstrap",
      "relay.epoch",
      "relay.retract",
    ];
    assert.deepEqual(
      failed(await runRelaySuite(circle, [url], { ...quiet, only })),
      [],
    );
    assert.deepEqual(
      failed(await runRelaySuite(circle, [url], { ...quiet, only })),
      [],
    );
  } finally {
    await fake.close();
  }
});

test("two-relay cases skip, not fail, with one relay", async () => {
  const outcomes = await relaySuite([], ["relay.divergent"], 1);
  assert.deepEqual(
    outcomes.map((o) => o.result),
    ["skip"],
  );
});

test("every node case passes against the reference node", async () => {
  const outcomes = await runNodeSuite(REFERENCE_NODE, quiet);
  assert.deepEqual(failed(outcomes), []);
  assert.equal(
    outcomes.filter((o) => o.result === "pass").length,
    nodeCases.length,
  );
});

test("every node case passes when every clock read lands in one millisecond", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.now() });
  assert.deepEqual(failed(await runNodeSuite(REFERENCE_NODE, quiet)), []);
});

const relayBreaks: Array<[RelayBreak, string]> = [
  ["duplicate", "relay.duplicate.idempotent"],
  ["fork", "relay.fork.refused"],
  ["sequence", "relay.seq.chained-regression-refused"],
  ["mail-sequence", "relay.seq.mail-regression-allowed"],
  ["revocation", "relay.revocation.device-refused"],
  ["revocation", "relay.revocation.identity-refused"],
  ["cutoff-shape", "relay.revocation.cutoff-required"],
  ["host-device-dinner", "relay.revocation.host-device-revokes-joiner"],
  ["admin-revoke", "relay.revocation.admin-revokes-member"],
  ["admin-revoke-admin", "relay.revocation.admin-may-not-revoke-admin"],
  ["signer-set-replay", "relay.signer-set.replay-adopts-nothing"],
  ["signer-set-lenient", "relay.signer-set.malformed-adopts-nothing"],
  ["keep-kind", "relay.keep.served-to-readers"],
  ["skew", "relay.clock.skew-outside-window"],
  ["nonce", "relay.clock.replayed-nonce"],
  ["spent", "relay.bootstrap.spent-invite-refused"],
  ["invite-cancel", "relay.invite-cancel.spends-invite"],
  ["spent", "relay.invite-cancel.closed-invites-refused"],
  ["expiry", "relay.bootstrap.expired-invite-refused"],
  ["expiry", "relay.bootstrap.pushed-join-after-expiry-refused"],
  ["pushed-join-clock", "relay.bootstrap.pushed-late-join-accepted"],
  ["pushed-join-signer", "relay.bootstrap.pushed-join-revoked-pusher-refused"],
  ["self-device", "relay.device.self-authored-accepted"],
  ["device-signature", "relay.device.self-authored-bad-signature-refused"],
  ["expiry", "relay.bootstrap-read.closed-invites-unanswered"],
  ["invite-signer", "relay.bootstrap-read.closed-invites-unanswered"],
  ["epoch", "relay.epoch.newcomer-reads-from-join"],
  ["release-revocation-shape", "relay.release-revocation.served-to-newcomer"],
  ["release-recall-shape", "relay.release-recall.served-to-newcomer"],
  ["relay-release-shape", "relay.relay-release.served-to-newcomer"],
  ["signer-set-shape", "relay.signer-set.malformed-refused"],
  ["prompt-shape", "relay.prompt.served-to-newcomer"],
  ["relay-version", "relay.circle.relay-version"],
  ["relay-version", "relay.version.unsigned"],
  ["version-signed", "relay.version.unsigned"],
  ["item-kinds", "relay.items.served-to-readers"],
  ["replaced-kinds", "relay.items.replaced-kinds-refused"],
  ["deny-list-kind", "relay.deny-list.served-to-phone"],
  ["service-health-kind", "relay.service-health.served-to-circle"],
  ["retract-drop", "relay.retract.author-retracts"],
  ["retract-author", "relay.retract.other-identity-refused"],
  ["size", "relay.limits.oversized-refused"],
  ["rate", "relay.limits.daily-append-cap"],
];

for (const [rule, id] of relayBreaks) {
  test(`${id} fails against a relay that skips ${rule}`, async () => {
    const outcomes = await relaySuite([rule], [id]);
    assert.deepEqual(
      outcomes.map((o) => [o.id, o.result]),
      [[id, "fail"]],
    );
  });
}

const nodeBreaks: Array<[NodeBreak, string]> = [
  ["keep-admin", "node.keep.admins-only"],
  ["keep-at", "node.keep.admins-only"],
  ["hybrid", "node.keep.hybrid"],
  ["hybrid-digest", "node.keep.hybrid"],
  ["seal-x25519", "node.seal.hybrid-only"],
  ["relay-order", "node.divergent.same-fold-and-feed"],
  ["backfill", "node.gap.backfilled-from-other-relay"],
  ["gap", "node.gap.reported-when-unfilled"],
  ["join-floor", "node.gap.none-before-join"],
  ["dedupe", "node.duplicate.deduped"],
  ["fork", "node.fork.surfaced"],
  ["verify", "node.verify.bad-signature"],
  ["verify", "node.verify.bad-body-hash"],
  ["verify", "node.verify.forged-author"],
  ["mail", "node.seq.mail-gaps-allowed"],
  ["revocation", "node.revocation.ignored-from-revoke-forward"],
  ["cutoff", "node.revocation.ignored-from-revoke-forward"],
  ["revocation", "node.revocation.mail-read-by-listed-hashes"],
  ["cutoff", "node.revocation.mail-read-by-listed-hashes"],
  ["mail-cutoff", "node.revocation.mail-read-by-listed-hashes"],
  ["host-device-window", "node.revocation.host-device-window"],
  ["admin-revoke", "node.revocation.admin-revokes-member"],
  ["admin-revoke-admin", "node.revocation.admin-may-not-revoke-admin"],
  ["signer-set-replay", "node.signer-set.replay-adopts-nothing"],
  ["signer-set-lenient", "node.signer-set.malformed-adopts-nothing"],
  ["bootstrap", "node.bootstrap.bad-joins-not-admitted"],
  ["replicate", "node.bootstrap.join-replicated-after-expiry"],
  ["self-device", "node.device.self-authored"],
  ["device-signature", "node.device.self-authored"],
  ["retract-author", "node.retract.author-only"],
];

for (const [rule, id] of nodeBreaks) {
  test(`${id} fails against a node that gets ${rule} wrong`, async () => {
    const outcomes = await runNodeSuite(`${REFERENCE_NODE} --break ${rule}`, {
      ...quiet,
      only: [id],
    });
    assert.deepEqual(
      outcomes.map((o) => [o.id, o.result]),
      [[id, "fail"]],
    );
  });
}

test("every case has a break that fails it, or is a positive control", () => {
  const broken = new Set([
    ...relayBreaks.map(([, id]) => id),
    ...nodeBreaks.map(([, id]) => id),
  ]);
  const controls = new Set([
    "relay.circle.root",
    "relay.divergent.same-fold",
    "relay.gap.missing-range-accepted",
    "relay.clock.skew-inside-window",
    "relay.bootstrap.valid-join",
    "relay.bootstrap.unknown-invite-refused",
    "relay.bootstrap-read.open-invite",
  ]);
  const uncovered = [...relayCases, ...nodeCases]
    .map((c) => c.id)
    .filter((id) => !broken.has(id) && !controls.has(id));
  assert.deepEqual(uncovered, []);
});

test("a --case pattern is unmatched only when it selects no case", () => {
  const cases = [...relayCases, ...nodeCases];
  assert.deepEqual(unmatchedPatterns(cases, undefined), []);
  assert.deepEqual(
    unmatchedPatterns(cases, [
      "relay.clock",
      "relay.*.refused",
      "node.verify.forged-author",
    ]),
    [],
  );
  assert.deepEqual(
    unmatchedPatterns(cases, [
      "relay.clock",
      "relay.clok",
      "node.verify.forged",
    ]),
    ["relay.clok", "node.verify.forged"],
  );
});

test("the runner exits 2 on a --case that matches nothing, before running anything", async () => {
  const runner = new URL("../bin/digestif-conformance.ts", import.meta.url)
    .pathname;
  for (const args of [
    ["node", "--case", "node.fork.surfaced", "--case", "node.frok"],
    ["relay", "--url", "http://127.0.0.1:9", "--case", "relay.clok"],
    ["self-test", "--case", "nothing.here"],
  ]) {
    const error = await promisify(execFile)(process.execPath, [
      runner,
      ...args,
    ]).then(
      () => undefined,
      (e: { code?: number; stdout?: string; stderr?: string }) => e,
    );
    assert.equal(error?.code, 2, `${args.join(" ")} exits 2`);
    assert.match(error?.stderr ?? "", /matches no case/);
    assert.equal(error?.stdout, "", `${args.join(" ")} runs no case`);
  }
});
