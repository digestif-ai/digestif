// What every behaviour run's writer and checks run against (src/context.ts).
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { memberChecks, runChecks, removesNothing } from "../src/checks.ts";
import { MEMBERS_PAGE, resolveContext, type NodeGet } from "../src/context.ts";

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

/** A node serving `members` in pages of MEMBERS_PAGE after a cursor, as node/web/api.ml member_page does. */
const pagedNode = (members: { identity: string; name: string; agent_name: string }[], asked: Record<string, string>[]): NodeGet => {
  const fixed = node(served);
  return (path, params = {}) => {
    if (path !== "members") return fixed(path, params);
    asked.push(params);
    const from = params["cursor"] === undefined ? 0 : members.findIndex((m) => m.identity === params["cursor"]) + 1;
    return Promise.resolve(members.slice(from, from + Number(params["limit"] ?? 100)));
  };
};

test("the circle's names come from every page of GET /members, not the first alone", async () => {
  const members = Array.from({ length: MEMBERS_PAGE + 5 }, (_, i) => ({ identity: `id${i}`, name: `Name${i}`, agent_name: `Agent${i}` }));
  const asked: Record<string, string>[] = [];
  const c = await resolveContext(pagedNode(members, asked));
  assert.ok(c.allow.includes(`Name${MEMBERS_PAGE + 4}`) && c.allow.includes(`Agent${MEMBERS_PAGE + 4}`));
  assert.equal(c.allow.length, 2 * members.length);
  assert.deepEqual(asked, [{ limit: String(MEMBERS_PAGE) }, { limit: String(MEMBERS_PAGE), cursor: `id${MEMBERS_PAGE - 1}` }]);
});

test("a members page that repeats a member, or a full page with no identity at its end, is a failed read", async () => {
  const full = Array.from({ length: MEMBERS_PAGE }, (_, i) => ({ identity: `id${i}`, name: `N${i}`, agent_name: "" }));
  const ignoresCursor: NodeGet = (path, params) => (path === "members" ? Promise.resolve(full) : node(served)(path, params));
  await assert.rejects(resolveContext(ignoresCursor), /members: the page after id199 repeats id0/);
  const noId = [...full.slice(0, -1), { name: "X" }];
  const anonymous: NodeGet = (path, params) => (path === "members" ? Promise.resolve(noId) : node(served)(path, params));
  await assert.rejects(resolveContext(anonymous), /a full page ends on a row with no identity/);
});
