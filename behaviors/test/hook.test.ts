// Hook mode: the nightly run as the node's behavior, driven by a fake handoff on stdin against a
// fake `digestif` and the fake harness.
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { NIGHTLY_WAITING, writeProgress } from "../src/hook.ts";
import { MAX_ATTEMPTS, nightly } from "../src/nightly.ts";
import type { Source } from "../src/sources.ts";
import { fetchContext } from "../src/context.ts";
import { blocked, type Blocked } from "./blocked.ts";
import { noLoopback } from "./loopback.ts";
import { assertGone } from "./processes.ts";

const here = import.meta.dirname;
const bin = join(here, "..", "bin", "nightly.ts");
const harness = join(here, "fake-harness.mjs");
const fakeNode = join(here, "fake-digestif.mjs");
const fixture = (n: string) => join(here, "harness-fixtures", n);

let dir: string;
let data: string;
let repo: string;
let calls: string;
let harnessLog: string;
let own: string;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "digestif-hook-test-"));
  data = join(dir, "data");
  own = join(data, "behaviors", "nightly");
  repo = join(dir, "repo");
  calls = join(dir, "digestif.log");
  harnessLog = join(dir, "harness.log");
  mkdirSync(repo);
  mkdirSync(own, { recursive: true });
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd: repo });
  // An hour ago: hook mode reads the record at the real clock.
  const date = new Date(Date.now() - 3_600_000).toISOString();
  writeFileSync(join(repo, "f.txt"), "x");
  const env = { ...process.env, GIT_AUTHOR_NAME: "M", GIT_AUTHOR_EMAIL: "m@example.com", GIT_COMMITTER_NAME: "M", GIT_COMMITTER_EMAIL: "m@example.com", GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null" };
  execFileSync("git", ["add", "."], { cwd: repo, env });
  execFileSync("git", ["commit", "-q", "-m", "Add a retry to the fetcher"], { cwd: repo, env });
  writeFileSync(join(own, "config.json"), JSON.stringify({ harness }));
});
afterEach(() => {
  for (const k of ["FAKE_FIXTURE", "FAKE_DIGESTIF_LOG", "FAKE_LOG"]) delete process.env[k];
  rmSync(dir, { recursive: true, force: true });
});

const handoff = (extra: Record<string, unknown> = {}) => ({
  interface: 0,
  hook: "nightly",
  local_date: "2026-10-29",
  data_dir: data,
  digestif: fakeNode,
  api: null,
  sources: [{ id: "git", kind: "git", label: "Git", paths: [repo], yields: [] }],
  deadline: new Date(Date.now() + 3600_000).toISOString(),
  ...extra,
});
const env = (extra: Record<string, string> = {}) => ({ ...process.env, DIGESTIF_HOOK: "nightly", FAKE_DIGESTIF_LOG: calls, FAKE_LOG: harnessLog, FAKE_FIXTURE: fixture("note.txt"), ...extra });
const run = (h: unknown, e = env()) => spawnSync(process.execPath, [bin], { input: typeof h === "string" ? h : JSON.stringify(h), encoding: "utf8", env: e });
const recorded = () => (existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { args: string[]; stdin: string }) : []).filter((c) => c.args[0] !== "problem" && c.args[0] !== "question");
const harnessCalls = () => (existsSync(harnessLog) ? readFileSync(harnessLog, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { argv: string[]; stdin: string; pid: number; grandchild?: number; check?: string }).filter((c) => c.check === undefined) : []);

test("a handoff drives one run: the record, the handoff's binary and headers, and the node's state logic is skipped", { skip: noLoopback }, async () => {
  const seen: Record<string, string | string[] | undefined>[] = [];
  const server = createServer((req, res) => {
    seen.push(req.headers);
    res.setHeader("content-type", "application/json");
    if (req.url === "/api/v0/note_prompt") return void res.end("{}");
    if (req.url?.startsWith("/api/v0/suggestions") === true) return void res.end("[]");
    if (req.url?.split("?")[0] === "/api/v0/members") return void res.end(JSON.stringify([{ identity: "a", name: "Ada", agent_name: "Athena" }]));
    res.end(JSON.stringify({ text: req.url === "/api/v0/brief" ? "API-BRIEF" : "API-RULES" }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  try {
    const url = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
    const headers = { Cookie: "hook_session=abc", "Digestif-Local": "1", "X-Extra": "kept" };
    const child = spawn(process.execPath, [bin], { env: env(), stdio: ["pipe", "ignore", "pipe"] });
    let err = "";
    child.stderr.setEncoding("utf8").on("data", (d: string) => (err += d));
    child.stdin.end(JSON.stringify(handoff({ api: { url, headers } })));
    const code = await new Promise<number | null>((r) => child.on("close", r));
    assert.equal(code, 0, err);
    assert.equal(seen.length, 8, "brief, rules, Learnings, the deny list and the members, the note prompt, then the approval setting and the pull requests owed");
    for (const h of seen) {
      assert.equal(h["cookie"], "hook_session=abc");
      assert.equal(h["digestif-local"], "1");
      assert.equal(h["x-extra"], "kept");
    }
  } finally {
    server.close();
  }
  const [c, ...rest] = recorded();
  assert.deepEqual(c?.args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  assert.match(c!.stdin, /^Worked on:/);
  assert.equal(rest.length, 0);
  const [h] = harnessCalls();
  assert.match(h!.stdin, /^commit: repo [0-9a-f]{12}: Add a retry to the fetcher$/m, "no starts handed over: the first note's reach");
  const system = h!.argv[h!.argv.indexOf("--system-prompt") + 1]!;
  assert.ok(system.includes("API-BRIEF") && system.includes("API-RULES"));
  // The state keeps no Note time and no handled date, and lives under the behavior's own directory.
  const state = JSON.parse(readFileSync(join(own, "nightly.json"), "utf8")) as Record<string, unknown>;
  assert.equal(state["note_time"], undefined);
  assert.equal(state["handled"], undefined);
  assert.ok(existsSync(join(own, "logs", "nightly-2026-10-29.log")));
  // The node owns once-per-date: a second spawn for the same date runs again, at any hour.
  assert.equal(run(handoff()).status, 0);
  assert.equal(recorded().length, 2);
});

test("a null api means an empty brief and empty rules, and config.json carries what the handoff does not", () => {
  writeFileSync(join(dir, "brief.txt"), "FILE-BRIEF");
  writeFileSync(join(own, "config.json"), JSON.stringify({ harness, brief: join(dir, "brief.txt"), allow: ["Athena"] }));
  assert.equal(run(handoff()).status, 0);
  assert.ok(harnessCalls()[0]!.argv.join("\n").includes("FILE-BRIEF"));
  // No config: the default harness is `claude` on PATH.
  rmSync(join(own, "config.json"));
  rmSync(harnessLog);
  const bindir = join(dir, "bin");
  mkdirSync(bindir);
  writeFileSync(join(bindir, "claude"), `#!/bin/sh\nexec ${process.execPath} ${harness} "$@"\n`, { mode: 0o755 });
  assert.equal(run(handoff(), env({ PATH: `${bindir}:${process.env["PATH"]}` })).status, 0);
  assert.equal(harnessCalls().length, 1);
  assert.equal(run(handoff(), env({ PATH: "/nonexistent" })).status, 1, "no harness: the run fails");
});

test("config.json's agent picks the harness's flags: a member who chose Codex has the note written by Codex", () => {
  writeFileSync(join(own, "config.json"), JSON.stringify({ harness: join(here, "fake-agent.mjs"), agent: "codex" }));
  assert.equal(run(handoff()).status, 0);
  const runs = existsSync(harnessLog) ? readFileSync(harnessLog, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { argv: string[]; check: boolean }) : [];
  assert.ok(runs.length >= 3, "the writer, then the PII and Rules checks");
  for (const r of runs) assert.equal(r.argv[0], "exec", "every run is Codex's");
  const [c] = recorded();
  assert.match(c!.stdin, /^Worked on:/);
  writeFileSync(join(own, "config.json"), JSON.stringify({ harness, agent: "gemini" }));
  assert.equal(run(handoff()).status, 2, "a kind the writer does not know is refused");
});

test("fetchContext takes the handoff's url and headers, keeps the loopback check, and null is empty", async () => {
  assert.deepEqual(await fetchContext(null), { brief: "", rules: "", learnings: "", deny: [], names: [] });
  await assert.rejects(fetchContext({ url: "https://relay.example.org", headers: { Cookie: "x" } }), /loopback/);
});

test("the PII check removes an address and the part it empties; the Log names part and type, never the text", () => {
  const leaked = join(dir, "leaky.txt");
  writeFileSync(leaked, `Worked on: writing to ${["jane", "example.org"].join("@")} about the fetcher.\nLearned: backoff beats a fixed delay.\nStuck on: nothing.\n`);
  assert.equal(run(handoff(), env({ FAKE_FIXTURE: leaked })).status, 0);
  const [note] = recorded();
  assert.equal(note!.stdin, "Learned: backoff beats a fixed delay.\nStuck on: nothing.\n");
  assert.deepEqual(note!.args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  assert.deepEqual(JSON.parse(note!.args[4]!), [
    { check: "pii", removals: [{ part: "Worked on", cause: "detector", detector: "email address", count: 1 }] },
    { check: "rules", removals: [] },
    { check: "pii", removals: [] },
  ]);
  assert.ok(!readFileSync(join(own, "logs", "nightly-2026-10-29.log"), "utf8").includes("example.org"));
});

test("an interface other than 0, or a hook other than nightly, exits 2 and runs nothing", () => {
  for (const bad of [handoff({ interface: 1 }), handoff({ hook: "read" }), "not json", handoff({ deadline: "soon" })]) {
    assert.equal(run(bad).status, 2);
  }
  assert.equal(run(handoff(), env({ DIGESTIF_HOOK: "read" })).status, 2);
  assert.equal(recorded().length, 0);
  assert.equal(harnessCalls().length, 0);
  assert.equal(existsSync(join(own, "nightly.json")), false);
});

test("the revise hook needs its note and sources, and a failing writer leaves the note as it is, exiting 0 with no try spent (DIG-133)", () => {
  const e = env({ DIGESTIF_HOOK: "revise", FAKE_FIXTURE: fixture("empty.txt") });
  assert.equal(run(handoff({ hook: "revise" }), e).status, 2, "no revise object");
  assert.equal(run(handoff({ hook: "revise", revise: { note_id: "", sources: [] } }), e).status, 2);
  const program = join(dir, "changelog");
  writeFileSync(program, "#!/bin/sh\necho Released 1.2\n", { mode: 0o755 });
  const sources = [{ id: "command-changelog", kind: "command", label: "Changelog", paths: [program], yields: [], start: new Date(Date.now() - 3_600_000).toISOString(), recorded: true }];
  const r = run(handoff({ hook: "revise", sources, revise: { note_id: "sha256:n1", sources: ["Changelog"] } }), e);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stderr, /unrevised/);
  assert.equal(recorded().length, 0, "nothing handed over");
  assert.equal(existsSync(join(own, "nightly.json")), false, "no try of the date");
  assert.equal(existsSync(join(own, "progress.json")), false, "the first note's page is not told");
});

test("SIGTERM mid-run kills the harness's group, logs where, and exits non-zero", async () => {
  const child = spawn(process.execPath, [bin], { env: env({ FAKE_SLEEP_MS: "30000", FAKE_GRANDCHILD: "1" }), stdio: ["pipe", "ignore", "ignore"] });
  child.stdin.end(JSON.stringify(handoff()));
  const closed = new Promise<{ code: number | null; signal: string | null }>((r) => child.on("close", (code, signal) => r({ code, signal })));
  const until = Date.now() + 10_000;
  while (!(existsSync(harnessLog) && harnessCalls()[0]?.grandchild !== undefined) && Date.now() < until) await new Promise((r) => setTimeout(r, 50));
  const { pid, grandchild } = harnessCalls()[0]!;
  assert.ok(grandchild !== undefined);
  child.kill("SIGTERM");
  const { code, signal } = await closed;
  assert.ok(code !== 0 || signal !== null, "non-zero");
  await assertGone(pid, "the harness");
  await assertGone(grandchild, "the harness's grandchild");
  assert.match(readFileSync(join(own, "logs", "nightly-2026-10-29.log"), "utf8"), /killed by SIGTERM at write \(try 1\/3\)/);
  assert.deepEqual(JSON.parse(readFileSync(join(own, "nightly.json"), "utf8")).attempts, { date: "2026-10-29", count: 1 }, "the deadline spends a try");
  assert.equal(recorded().length, 0);
});

/** Starts a hook, waits until its reading is blocked, and answers how it ended on SIGTERM and how long that took. */
async function endBlocked(h: unknown, e: NodeJS.ProcessEnv, isBlocked: () => boolean): Promise<{ code: number | null; signal: string | null; ms: number }> {
  const child = spawn(process.execPath, [bin], { env: e, stdio: ["pipe", "ignore", "ignore"] });
  child.stdin.end(JSON.stringify(h));
  const closed = new Promise<{ code: number | null; signal: string | null }>((r) => child.on("close", (code, signal) => r({ code, signal })));
  const until = Date.now() + 10_000;
  while (!isBlocked() && Date.now() < until) await new Promise((r) => setTimeout(r, 50));
  assert.ok(isBlocked(), "the hook blocked");
  const began = Date.now();
  child.kill("SIGTERM");
  // The node's SIGKILL, 30 seconds after its SIGTERM, cut to what a test can wait.
  const grace = setTimeout(() => child.kill("SIGKILL"), 15_000);
  const r = await closed;
  clearTimeout(grace);
  return { ...r, ms: Date.now() - began };
}

for (const hook of ["nightly", "revise"]) {
  test(`SIGTERM ends the ${hook} hook with 143 while a folder read is blocked (DIG-483)`, async () => {
    const projects = join(dir, "projects");
    mkdirSync(projects);
    const b: Blocked = blocked(dir, projects);
    try {
      const sources = [{ id: "claude-code", kind: "claude_code", label: "Claude Code sessions", paths: [projects], yields: [] }];
      const revise = hook === "revise" ? { revise: { note_id: "sha256:n1", sources: ["Changelog"] } } : {};
      const r = await endBlocked(handoff({ hook, sources, ...revise }), env({ ...b.env, DIGESTIF_HOOK: hook }), () => b.pids().length > 0);
      assert.deepEqual([r.code, r.signal], [143, null], `in ${r.ms} ms`);
      assert.match(readFileSync(join(own, "logs", "nightly-2026-10-29.log"), "utf8"), /killed by SIGTERM at read/);
    } finally {
      b.release();
    }
  });
}

test("SIGTERM ends the check hook with 143 while a file read is blocked (DIG-483)", async () => {
  const rules = join(dir, "rules.fifo");
  execFileSync("mkfifo", [rules]);
  writeFileSync(join(own, "config.json"), JSON.stringify({ harness, rules }));
  // Its rules are read right after it starts holding the machine awake.
  let at = 0;
  const r = await endBlocked(handoff({ hook: "check", edits: [] }), env({ DIGESTIF_HOOK: "check" }), () => Date.now() - (at ||= Date.now()) > 1_500);
  assert.deepEqual([r.code, r.signal], [143, null], `in ${r.ms} ms`);
});

test("a day whose third try is the deadline reports a problem that says where, so the Inbox can tell the member (DIG-361)", async () => {
  writeFileSync(join(own, "nightly.json"), JSON.stringify({ version: 1, attempts: { date: "2026-10-29", count: 2 } }));
  const child = spawn(process.execPath, [bin], { env: env({ FAKE_SLEEP_MS: "30000" }), stdio: ["pipe", "ignore", "ignore"] });
  child.stdin.end(JSON.stringify(handoff()));
  const closed = new Promise<void>((r) => child.on("close", () => r()));
  const until = Date.now() + 10_000;
  while (!existsSync(harnessLog) && Date.now() < until) await new Promise((r) => setTimeout(r, 50));
  child.kill("SIGTERM");
  await closed;
  const told = (existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { args: string[] }) : []).filter((c) => c.args[0] === "problem" && c.args[1] === "report");
  assert.equal(told.length, 1, JSON.stringify(told));
  assert.deepEqual(told[0]!.args.slice(0, 6), ["problem", "report", "--job", "write_version", "--kind", "failed"]);
  const detail = told[0]!.args[told[0]!.args.indexOf("--detail") + 1]!;
  assert.match(detail, /^gave up after 3 tries, the last ended at the write step$/);
  assert.equal(told.length, 1, "reported once");
});

test("a failed run exits 1 so the node tries again; the last try exits 0, and the problem record says why", () => {
  const e = env({ FAKE_FIXTURE: fixture("empty.txt") });
  assert.equal(run(handoff(), e).status, 1);
  assert.equal(run(handoff(), e).status, 1);
  assert.equal(recorded().length, 0);
  const last = run(handoff(), e);
  assert.equal(last.status, 0, "the date is over");
  assert.equal(recorded().length, 0, "no failed tick");
  assert.equal(run(handoff(), e).status, 0, "a date whose tries are spent is over");
  assert.equal(harnessCalls().length, 3);
});

test("a run its agent's usage limit held exits NIGHTLY_WAITING, spends no try, and runs nothing until the reset (DIG-371)", () => {
  const e = env({ FAKE_FIXTURE: fixture("usage-limit.txt"), FAKE_EXIT: "1" });
  assert.equal(run(handoff(), e).status, NIGHTLY_WAITING);
  for (let i = 0; i < MAX_ATTEMPTS + 1; i++) assert.equal(run(handoff(), e).status, NIGHTLY_WAITING, "still waiting, never given up");
  assert.equal(harnessCalls().length, 1, "the later passes run no harness before the reset");
  const st = JSON.parse(readFileSync(join(own, "nightly.json"), "utf8")) as { attempts?: unknown; waiting?: { date: string; until: number; waits: number } };
  assert.equal(st.attempts, undefined, "no try counted");
  assert.equal(st.waiting?.date, "2026-10-29");
  assert.ok(st.waiting!.until > Date.now(), "until the reset, still ahead");
  // The reset passed: the next pass writes the note.
  writeFileSync(join(own, "nightly.json"), JSON.stringify({ ...st, waiting: { ...st.waiting, until: Date.now() - 1000 } }));
  assert.equal(run(handoff()).status, 0);
  assert.equal(recorded().filter((c) => c.args[0] === "note").length, 1);
  assert.equal((JSON.parse(readFileSync(join(own, "nightly.json"), "utf8")) as { waiting?: unknown }).waiting, undefined, "the wait is over with the date");
});

test("a sleep during the run does not use up the node's deadline", async () => {
  const sources = [{ id: "git", kind: "git" as const, label: "Git", paths: [repo], yields: [], selected: true }];
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_DIGESTIF_LOG"] = calls;
  let slept = 0;
  const r = await nightly({
    stateDir: own,
    selection: { sources },
    now: new Date(),
    hookDate: "2026-10-29",
    node: fakeNode,
    writer: { harness },
    deadline: new Date(Date.now() + 120_000),
    // The lid closes for an hour after the extract: past the deadline on the wall, not awake.
    onStep: (s) => (slept = s === "write" ? 3_600_000 : slept),
    wall: () => Date.now() + slept,
  });
  assert.equal(r.status, "posted");
  assert.match(readFileSync(join(own, "logs", "nightly-2026-10-29.log"), "utf8"), /the machine slept 360\d seconds during the run/);
});

test("no step starts within a minute of the deadline", async () => {
  const sources = [{ id: "git", kind: "git" as const, label: "Git", paths: [repo], yields: [], selected: true }];
  const base = { stateDir: own, selection: { sources }, now: new Date(), hookDate: "2026-10-29", node: fakeNode, writer: { harness } };
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_DIGESTIF_LOG"] = calls;
  process.env["FAKE_LOG"] = harnessLog;
  const r = await nightly({ ...base, deadline: new Date(Date.now() + 30_000) });
  assert.equal(r.status, "failed");
  assert.equal(harnessCalls().length, 0);
  assert.equal(recorded().length, 0);
  assert.equal((await nightly({ ...base, deadline: new Date(Date.now() + 120_000) })).status, "posted");
});

test("bin/nightly-hook is executable and runs nightly.ts", () => {
  const launcher = join(here, "..", "bin", "nightly-hook");
  // git records only the executable bit; the rest of the mode is the checkout's umask.
  assert.equal(statSync(launcher).mode & 0o111, 0o111);
  const r = spawnSync(launcher, [], { input: JSON.stringify(handoff({ interface: 1 })), encoding: "utf8", env: env() });
  assert.equal(r.status, 2, r.stderr);
});

test("the first note's page reads each step of the run, by the note's own words", () => {
  const stateDir = mkdtempSync(join(tmpdir(), "digestif-progress-test-"));
  const source: Source = { id: "git", kind: "git", label: "Git repositories", paths: [], yields: [], selected: true };
  const read = () => JSON.parse(readFileSync(join(stateDir, "progress.json"), "utf8")) as unknown;
  writeProgress(stateDir, "read", [source]);
  assert.deepEqual(read(), { step: "reading", run_step: "read", sources: ["Git repositories"] });
  writeProgress(stateDir, "write", [source]);
  assert.deepEqual(read(), { step: "writing", run_step: "write", sources: ["Git repositories"] });
  writeProgress(stateDir, "check", [source]);
  assert.deepEqual(read(), { step: "checking", run_step: "check", sources: ["Git repositories"] });
  writeProgress(stateDir, "hand over", [source]);
  assert.deepEqual(read(), { step: "checking", run_step: "hand over", sources: ["Git repositories"] });
  rmSync(stateDir, { recursive: true, force: true });
});

for (const [launcher, script] of [
  ["nightly-hook", "nightly.ts"],
  ["read-hook", "read.ts"],
] as const) {
  test(`bin/${launcher} in a release runs ${script} with the release's own Node.js, not one on PATH`, () => {
    const release = mkdtempSync(join(tmpdir(), "digestif-release-"));
    mkdirSync(join(release, "behaviors", "bin"), { recursive: true });
    mkdirSync(join(release, "runtime", "bin"), { recursive: true });
    const path = join(release, "behaviors", "bin", launcher);
    copyFileSync(join(here, "..", "bin", launcher), path);
    chmodSync(path, 0o755);
    const runtime = join(release, "runtime", "bin", "node");
    writeFileSync(runtime, '#!/bin/sh\necho "runtime $1"\nexit 7\n');
    chmodSync(runtime, 0o755);
    const r = spawnSync(path, ["--x"], { encoding: "utf8", env: { PATH: "/usr/bin:/bin" } });
    assert.equal(r.status, 7, r.stderr);
    assert.equal(r.stdout.trim(), `runtime ${join(release, "behaviors", "bin")}/${script}`);
  });
}

// ISS-65250: the node sets a hook only to a program it may run, and git records only this bit.
test("every program under bin/ is committed executable", () => {
  for (const name of ["nightly-hook", "nightly.ts", "read-hook", "read.ts", "write.ts"]) {
    assert.equal(statSync(join(here, "..", "bin", name)).mode & 0o111, 0o111, name);
  }
});

test("before the note, the closer closes an answered question naming the answer, through the node", () => {
  const questions = [{ id: "item-q1", title: "Has anyone used a fake clock?", detail: "", asked_at: "2026-10-28T07:00:00Z", answers: [{ hash: "sha256:a1", author: { name: "Pia" }, text: "Inject one.", created_at: "2026-10-28T09:00:00Z" }] }];
  const r = run(handoff(), env({ FAKE_QUESTIONS: JSON.stringify(questions), FAKE_CLOSER_ANSWER: '{"close": true, "answer": 1}' }));
  assert.equal(r.status, 0, r.stderr);
  const all = readFileSync(calls, "utf8").trim().split("\n").map((l) => (JSON.parse(l) as { args: string[] }).args);
  const at = (a: string[]) => all.findIndex((x) => x.slice(0, a.length).join(" ") === a.join(" "));
  assert.deepEqual(all[at(["question", "close"])], ["question", "close", "item-q1", "--answer", "sha256:a1"]);
  assert.ok(at(["question", "list"]) < at(["question", "close"]) && at(["question", "close"]) < at(["note"]), "the closer runs before the note is handed over");
});
