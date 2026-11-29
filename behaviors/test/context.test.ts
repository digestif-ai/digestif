// What every behaviour run's writer and checks run against (src/context.ts).
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { memberChecks, runChecks, removesNothing } from "../src/checks.ts";
import { resolveContext, type NodeGet } from "../src/context.ts";

/** A node's reader over fixed bodies; a number is that HTTP status. */
const node =
  (bodies: Record<string, unknown>): NodeGet =>
  (path) => {
    const b = bodies[path];
    if (typeof b === "number") return Promise.reject(new Error(`${path}: HTTP ${b}`));
    return Promise.resolve(b);
  };
const served = {
  brief: { text: "NODE-BRIEF" },
  rules: { text: "NODE-RULES" },
  learnings: { text: "NODE-LEARNINGS" },
  "rules/deny": [{ kind: "name", value: "Initech" }],
  members: [
    { identity: "a", name: "Ada", agent_name: "Athena" },
    { identity: "b", name: "Ed", agent_name: "Hermes" },
  ],
};

test("each override file takes the place of its own field alone, and config's names stand beside the circle's", async () => {
  const dir = mkdtempSync(join(tmpdir(), "digestif-context-test-"));
  try {
    writeFileSync(join(dir, "brief.txt"), "FILE-BRIEF");
    const c = await resolveContext(node(served), { brief: join(dir, "brief.txt"), allow: ["Ada", "Zed"] });
    assert.deepEqual(c, {
      brief: "FILE-BRIEF",
      rules: "NODE-RULES",
      learnings: "NODE-LEARNINGS",
      deny: [{ kind: "name", value: "Initech" }],
      allow: ["Ada", "Zed", "Athena", "Ed", "Hermes"],
    });
    writeFileSync(join(dir, "rules.txt"), "FILE-RULES");
    const r = await resolveContext(node(served), { rules: join(dir, "rules.txt") });
    assert.equal(r.brief, "NODE-BRIEF");
    assert.equal(r.rules, "FILE-RULES");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("every read is strict but Learnings a node does not serve (DIG-204)", async () => {
  for (const status of [404, 501]) assert.equal((await resolveContext(node({ ...served, learnings: status }))).learnings, "");
  for (const path of ["brief", "rules", "rules/deny", "members"]) {
    await assert.rejects(resolveContext(node({ ...served, [path]: 404 })), new RegExp(`${path}: HTTP 404`));
  }
  await assert.rejects(resolveContext(node({ ...served, learnings: 500 })), /learnings: HTTP 500/);
  await assert.rejects(resolveContext(node({ ...served, members: { text: "" } })), /members: not a list/);
});

test("no node is the overrides alone", async () => {
  assert.deepEqual(await resolveContext(null, { allow: ["Ada"] }), { brief: "", rules: "", learnings: "", deny: [], allow: ["Ada"] });
});

test("memberChecks never cuts a circle name on the deny list, as the node signs it", async () => {
  const c = await resolveContext(node({ ...served, "rules/deny": [{ kind: "name", value: "Hermes" }, { kind: "name", value: "Initech" }] }));
  const checks = memberChecks({ harness: "/nonexistent" }, c);
  const r = await runChecks("Worked on: Hermes shipped it. Initech asked.\n", { ...checks, pii: removesNothing, rules: removesNothing });
  assert.equal(r.status, "passed");
  assert.equal(r.status === "passed" ? r.text : "", "Worked on: Hermes shipped it.");
});
