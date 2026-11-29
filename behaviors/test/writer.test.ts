// The writer against a fake harness that answers from recorded fixtures. The real Claude Code is
// never called.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, afterEach, beforeEach, test } from "node:test";
import { AwakeClock, holdAwake, SLEEP_GAP_MS } from "../src/awake.ts";
import { fetchContext } from "../src/context.ts";
import { agentOf, ALWAYS_ON_RULES, buildSystemPrompt, CODEX_CATALOG_NO_TOOLS, CODEX_FILING_FEATURES, CODEX_TOOL_FEATURES, codexArgs, codexCatalog, FILING_TOOLS, codexResult, DEFAULT_RULES, harnessArgs, isOutOfBudget, isSignedOut, resetInstant, resultEvent, sessionCookieName, usageLimitDetail, usageLimitOf, writeNote, type UsageReset } from "../src/writer.ts";
import { noLoopback } from "./loopback.ts";
import { assertGone } from "./processes.ts";

const here = import.meta.dirname;
const harness = join(here, "fake-harness.mjs");
const agent = join(here, "fake-agent.mjs");
const fixture = (n: string) => join(here, "harness-fixtures", n);
const bin = join(here, "..", "bin", "write.ts");
const digest = ["session: Fix the fetcher", "commit: Add a retry to the fetcher"];

let dir: string;
let log: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "digestif-writer-test-"));
  log = join(dir, "harness.log");
  process.env["FAKE_LOG"] = log;
  process.env["ANTHROPIC_API_KEY"] = "not-a-real-key";
});
afterEach(() => {
  for (const k of ["FAKE_LOG", "FAKE_NO_CATALOG", "FAKE_FIXTURE", "FAKE_EXIT", "FAKE_SUBTYPE", "FAKE_FAIL", "FAKE_SLEEP_MS", "FAKE_TRICKLE_MS", "FAKE_GRANDCHILD", "ANTHROPIC_API_KEY", "DIGESTIF_SESSION"]) delete process.env[k];
  rmSync(dir, { recursive: true, force: true });
});
after(() => rmSync(dir, { recursive: true, force: true }));
const calls = () => readFileSync(log, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { argv: string[]; cwd: string; stdin: string; pid: number; grandchild?: number; apiKey: boolean; session: boolean });

test("a note comes back, from a run with no tools, a budget, an empty temp directory and no API key", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["DIGESTIF_SESSION"] = "not-a-real-session";
  const r = await writeNote(digest, { harness, brief: "I build a fetcher.", rules: "Keep it short.", maxBudgetUsd: 0.25 });
  assert.equal(r.status, "note");
  assert.match((r as { note: string }).note, /^Worked on: .*\nLearned: .*\nStuck on: /);
  const [c] = calls();
  assert.ok(c);
  assert.deepEqual(c.argv.slice(0, 3), ["-p", "--tools", ""]);
  assert.ok(c.argv.includes("--no-session-persistence"));
  assert.ok(c.argv.includes("--strict-mcp-config"), "no MCP server adds tools back");
  assert.ok(!c.argv.includes("--mcp-config") && !c.argv.includes("--allowedTools"));
  assert.equal(c.argv[c.argv.indexOf("--max-budget-usd") + 1], "0.25");
  assert.equal(c.argv[c.argv.indexOf("--output-format") + 1], "stream-json", "streamed, so silence means a hang");
  assert.ok(c.argv.includes("--verbose") && c.argv.includes("--include-partial-messages"));
  const system = c.argv[c.argv.indexOf("--system-prompt") + 1]!;
  assert.match(system, /Worked on:[\s\S]*Learned:[\s\S]*Stuck on:/);
  assert.ok(system.includes("I build a fetcher.") && system.includes("Keep it short.") && system.includes(DEFAULT_RULES));
  assert.ok(c.stdin.includes("commit: Add a retry to the fetcher"));
  assert.ok(!c.stdin.includes("Keep it short."), "the digest is the user message; context is the system prompt");
  assert.ok(c.cwd.includes("digestif-writer-"), "an empty temp directory");
  assert.equal(c.apiKey, false, "the harness runs under the login, not a key");
  assert.equal(c.session, false, "the node's session cookie stays out of the harness");
});

test("Codex writes the note in a read-only sandbox with every tool off: the system prompt as its instructions, the digest on stdin", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const r = await writeNote(digest, { harness: agent, agent: "codex", brief: "I build a fetcher.", rules: "Keep it short." });
  assert.equal(r.status, "note");
  assert.match((r as { note: string }).note, /^Worked on: /, "the last agent message, not the one before it");
  const [c] = calls() as unknown as { argv: string[]; stdin: string; cwd: string; system: string }[];
  assert.ok(c);
  assert.deepEqual(c.argv.slice(0, 3), ["exec", "--skip-git-repo-check", "--ephemeral"]);
  assert.equal(c.argv[c.argv.indexOf("--sandbox") + 1], "read-only");
  assert.ok(c.argv.includes("--json"), "streamed, so silence means a hang");
  for (const f of ["shell_tool", "unified_exec", "code_mode_host", "multi_agent", "goals", "plugins", "apps"]) assert.ok(CODEX_TOOL_FEATURES.includes(f), f);
  for (const f of CODEX_TOOL_FEATURES) assert.ok(c.argv.includes(`features.${f}=false`), f);
  assert.ok(c.argv.includes("agents.enabled=false"), "no collaboration tools: spawn_agent, send_message, wait_agent, followup_task");
  assert.ok(c.argv.includes("mcp_servers={}"), "no MCP server adds tools back");
  assert.ok(c.argv.includes('web_search="disabled"'));
  assert.ok(!c.argv.some((a) => a.startsWith("--dangerously") || a === "--full-auto"));
  assert.equal(c.argv.at(-1), "-", "the prompt is read from stdin");
  assert.ok(c.system.includes("I build a fetcher.") && c.system.includes("Keep it short.") && c.system.includes(DEFAULT_RULES));
  assert.ok(c.stdin.includes("commit: Add a retry to the fetcher"));
  assert.ok(!c.stdin.includes("Keep it short."), "the digest is the prompt; context is the instructions");
  assert.ok(c.cwd.includes("digestif-writer-"), "an empty temp directory");
});

type CodexCall = { argv: string[]; cwd: string; catalogPath?: string; catalog?: { models: Record<string, unknown>[] } };

test("Codex is offered no tool: no question to the user, and a model catalog with no code mode and no sub-agents", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const r = await writeNote(digest, { harness: agent, agent: "codex" });
  assert.equal(r.status, "note");
  const [c] = calls() as unknown as CodexCall[];
  assert.ok(c);
  assert.ok(c.argv.includes("tools.experimental_request_user_input={enabled=false}"));
  assert.ok(c.catalogPath && c.catalog, "the run is given the catalog");
  assert.ok(!c.catalogPath.startsWith(c.cwd), "beside the run's directory, which stays empty");
  assert.ok(!existsSync(c.catalogPath), "removed with the run");
  const [fake1, old] = c.catalog.models;
  assert.deepEqual(fake1, { slug: "fake-1", shell_type: "unified_exec", ...CODEX_CATALOG_NO_TOOLS });
  assert.deepEqual(old, { slug: "fake-old", shell_type: "unified_exec" }, "a field the model lacks is not added");
});

test("a Codex that prints no catalog still writes the note, without one", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_NO_CATALOG"] = "1";
  const r = await writeNote(digest, { harness: agent, agent: "codex" });
  assert.equal(r.status, "note");
  const [c] = calls() as unknown as CodexCall[];
  assert.ok(c);
  assert.ok(!c.argv.some((a) => a.startsWith("model_catalog_json=")));
  assert.ok(c.argv.includes("tools.experimental_request_user_input={enabled=false}"));
});

test("the no-tools catalog is undefined for anything that is not a catalog", () => {
  assert.equal(codexCatalog("not json"), undefined);
  assert.equal(codexCatalog("[]"), undefined);
  assert.equal(codexCatalog('{"models": {}}'), undefined);
  assert.deepEqual(JSON.parse(codexCatalog('{"models": [{"tool_mode": "code_mode_only"}, 3]}')!), { models: [{ tool_mode: "direct" }, 3] });
});

test("a Codex harness is known by its name when no kind is recorded; anything else is Claude Code", () => {
  assert.equal(agentOf("/opt/homebrew/bin/codex"), "codex");
  assert.equal(agentOf("/Users/m/.local/bin/claude"), "claude_code");
  assert.equal(agentOf("claude"), "claude_code");
});

test("Codex's failed turn is a failure, its sign-in failure signed_out, and a warning item is neither", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_FAIL"] = "stream disconnected before completion";
  const r = await writeNote(digest, { harness: agent, agent: "codex" });
  assert.equal(r.status, "failed");
  assert.match((r as { message: string }).message, /stream disconnected/);
  process.env["FAKE_FAIL"] = "401 Unauthorized: Not signed in. Run codex login.";
  assert.deepEqual(await writeNote(digest, { harness: agent, agent: "codex" }), { status: "signed_out" });
  assert.deepEqual(codexResult('{"type":"item.completed","item":{"type":"error","message":"ignored"}}\n{"type":"item.completed","item":{"type":"agent_message","text":"hi"}}'), { isError: false, text: "hi", subtype: "success" });
  assert.equal(codexResult('{"type":"turn.completed"}\nnot json'), undefined);
  assert.deepEqual(codexResult('{"type":"error","message":"boom"}'), { isError: true, text: "boom", subtype: "error" });
});

test("a typed path is given the prompt as its one argument, and its stdout is the note", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const r = await writeNote(digest, { harness: agent, agent: "other", brief: "I build a fetcher." });
  assert.equal(r.status, "note");
  assert.match((r as { note: string }).note, /^Worked on: /);
  const [c] = calls();
  assert.ok(c);
  assert.equal(c.argv.length, 1, "no flags: Digestif knows none for it");
  assert.ok(c.argv[0]!.includes("I build a fetcher.") && c.argv[0]!.includes("commit: Add a retry to the fetcher"));
  assert.ok(c.argv[0]!.indexOf("I build a fetcher.") < c.argv[0]!.indexOf("commit: Add a retry"), "the instructions, then the data");
  assert.equal(c.stdin, "");
  process.env["FAKE_EXIT"] = "1";
  assert.equal((await writeNote(digest, { harness: agent, agent: "other" })).status, "failed");
});

test("an empty answer is no note", async () => {
  process.env["FAKE_FIXTURE"] = fixture("empty.txt");
  assert.deepEqual(await writeNote(digest, { harness }), { status: "empty" });
});

test("the harness's sign-in failure maps to signed_out, a plain failure to failed", async () => {
  process.env["FAKE_FIXTURE"] = fixture("signed-out.txt");
  process.env["FAKE_EXIT"] = "1";
  assert.deepEqual(await writeNote(digest, { harness }), { status: "signed_out" });
  process.env["FAKE_FIXTURE"] = fixture("empty.txt");
  assert.equal((await writeNote(digest, { harness })).status, "failed");
  assert.equal((await writeNote(digest, { harness: join(dir, "missing") })).status, "failed");
  assert.equal(isSignedOut(0, "Not logged in"), false, "a note that says so is a note");
});

test("a run the harness stopped at its budget is out_of_budget, whatever it had written", async () => {
  // Claude Code's own ending: exit 1 and a result event of subtype error_max_budget_usd.
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_EXIT"] = "1";
  process.env["FAKE_SUBTYPE"] = "error_max_budget_usd";
  assert.deepEqual(await writeNote(digest, { harness }), { status: "out_of_budget" });
  process.env["FAKE_SUBTYPE"] = "error_during_execution";
  assert.equal((await writeNote(digest, { harness })).status, "failed", "another error is a failure");
  assert.equal(isOutOfBudget(resultEvent('{"type":"result","subtype":"error_max_budget_usd","is_error":true,"errors":["Reached maximum budget ($2)"]}')), true);
  assert.equal(isOutOfBudget(resultEvent('{"type":"result","subtype":"success","is_error":false,"result":"error_max_budget_usd"}')), false);
});

test("a harness that goes quiet is hung: it and its process group are killed", async () => {
  process.env["FAKE_SLEEP_MS"] = "20000";
  process.env["FAKE_GRANDCHILD"] = "1";
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const t = Date.now();
  // The limit leaves room for a loaded machine to start the harness and let it log before the quiet limit runs out.
  assert.deepEqual(await writeNote(digest, { harness, quietMs: 2000 }), { status: "hung", quietMs: 2000 });
  assert.ok(Date.now() - t < 15_000);
  const { pid, grandchild } = calls()[0]!;
  await assertGone(pid, "the harness");
  assert.ok(grandchild !== undefined);
  await assertGone(grandchild, "the grandchild, which dies with the group");
});

test("a run that keeps writing is not hung, however long it takes", async () => {
  process.env["FAKE_SLEEP_MS"] = "1500";
  process.env["FAKE_TRICKLE_MS"] = "100";
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  assert.equal((await writeNote(digest, { harness, quietMs: 700 })).status, "note");
});

test("a sleep in the middle of the writer is a pause, not silence", async () => {
  // The harness is quiet for 1.5 seconds of real time; the wall clock jumps an hour in the middle,
  // as it does when the lid closes. A wall-clock limit would read the hour as a hang.
  process.env["FAKE_SLEEP_MS"] = "1500";
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const start = Date.now();
  const now = () => Date.now() + (Date.now() - start > 500 ? 3_600_000 : 0);
  // The quiet limit is far above the real quiet time, so a loaded machine cannot trip it; only the hour's jump could.
  assert.equal((await writeNote(digest, { harness, quietMs: 5_000, now })).status, "note");
});

test("the awake clock counts the time between readings and skips a gap as sleep", () => {
  let t = 0;
  const c = new AwakeClock(() => t);
  t = 1000;
  assert.equal(c.read(), 1000);
  t += SLEEP_GAP_MS + 1;
  assert.equal(c.read(), 1000, "a gap is a sleep");
  t += 500;
  assert.equal(c.read(), 1500);
  assert.equal(c.slept(), SLEEP_GAP_MS + 1);
});

test("the power assertion is caffeinate -i -w on macOS, waiting on this process, and nothing elsewhere", () => {
  const seen: { cmd: string; args: string[] }[] = [];
  const fake = ((cmd: string, args: string[]) => {
    seen.push({ cmd, args });
    return spawn(process.execPath, ["-e", ""], { stdio: "ignore" });
  }) as Parameters<typeof holdAwake>[1];
  assert.equal(holdAwake("linux", fake, 42), undefined);
  assert.deepEqual(seen, []);
  assert.ok(holdAwake("darwin", fake, 42));
  assert.deepEqual(seen, [{ cmd: "/usr/bin/caffeinate", args: ["-i", "-w", "42"] }]);
});

test("the stream's result event is the answer; every other line is progress", () => {
  assert.deepEqual(resultEvent('{"type":"result","subtype":"success","is_error":false,"result":"hi"}'), { isError: false, text: "hi", subtype: "success" });
  assert.deepEqual(resultEvent('{"is_error":true,"type":"result","subtype":"error_max_budget_usd"}'), { isError: true, text: "", subtype: "error_max_budget_usd" });
  assert.equal(resultEvent('{"type":"stream_event"}'), undefined);
  assert.equal(resultEvent("not json"), undefined);
});

test("the prompt fills the brief and the rules, and the conservative rules always apply", () => {
  const p = buildSystemPrompt("A={{always_on_rules}} B={{brief}} D={{default_rules}} R={{rules}}", "", "");
  assert.equal(p, `A=${ALWAYS_ON_RULES} B=(none) D=${DEFAULT_RULES} R=(none)`);
  assert.deepEqual(harnessArgs("sys", 1).slice(0, 2), ["-p", "--tools"]);
});

test("the filing run's one tool is the shell, with no MCP server, under the member's own permissions (DIG-215)", () => {
  const claude = harnessArgs("sys", 1, true);
  assert.deepEqual(claude.slice(0, 4), ["-p", "--tools", FILING_TOOLS, "--strict-mcp-config"]);
  assert.equal(FILING_TOOLS, "Bash");
  const codex = codexArgs("sys", "/c.json", true);
  for (const f of CODEX_TOOL_FEATURES) assert.equal(codex.includes(`features.${f}=false`), !CODEX_FILING_FEATURES.includes(f), f);
  for (const v of ["agents.enabled=false", "mcp_servers={}", 'web_search="disabled"', "tools.experimental_request_user_input={enabled=false}", 'model_catalog_json="/c.json"']) assert.ok(codex.includes(v), v);
  assert.ok(!codex.includes("--sandbox"), "the member's own sandbox and approvals");
});

function cli(input: string, args: string[], env: Record<string, string> = {}) {
  return spawnSync(process.execPath, [bin, "--harness", harness, ...args], { input, encoding: "utf8", env: { ...process.env, ...env } });
}

test("bin/write.ts follows the node's DIGESTIF_WRITER contract", () => {
  const ok = cli(digest.join("\n") + "\n", [], { FAKE_FIXTURE: fixture("note.txt") });
  assert.equal(ok.status, 0);
  assert.match(ok.stdout, /^Worked on:/);
  assert.equal(cli(digest.join("\n") + "\n", [], { FAKE_FIXTURE: fixture("empty.txt") }).status, 1);
  assert.equal(cli(digest.join("\n") + "\n", [], { FAKE_FIXTURE: fixture("signed-out.txt"), FAKE_EXIT: "1" }).status, 4);
  assert.equal(cli("", [], { FAKE_FIXTURE: fixture("note.txt") }).status, 1);
  assert.equal(cli("x\n", ["--bogus"]).status, 2);
  const t = cli(digest.join("\n"), ["--quiet-seconds", "0.3"], { FAKE_FIXTURE: fixture("note.txt"), FAKE_SLEEP_MS: "20000" });
  assert.equal(t.status, 1);
});

test("--brief and --rules reach the system prompt", () => {
  writeFileSync(join(dir, "brief.txt"), "BRIEF-TEXT");
  writeFileSync(join(dir, "rules.txt"), "RULES-TEXT");
  cli("x\n", ["--brief", join(dir, "brief.txt"), "--rules", join(dir, "rules.txt")], { FAKE_FIXTURE: fixture("note.txt") });
  const system = calls()[0]!.argv.join("\n");
  assert.ok(system.includes("BRIEF-TEXT") && system.includes("RULES-TEXT"));
});

test("DIGESTIF_WRITER_TASK=brief drafts from the brief prompt, with the card and the sources as data", () => {
  const input = ["name: Ada Park", "agent: Athena", ...digest].join("\n") + "\n";
  const r = cli(input, [], { FAKE_FIXTURE: fixture("note.txt"), DIGESTIF_WRITER_TASK: "brief" });
  assert.equal(r.status, 0);
  const c = calls()[0]!;
  const system = c.argv.join("\n");
  assert.ok(system.includes("You draft a first brief") && !system.includes("nightly note"));
  assert.match(c.stdin, /^The person's card and sources, as data:\n\nname: Ada Park\nagent: Athena\n/);
  assert.equal(cli(input, [], { FAKE_FIXTURE: fixture("note.txt"), DIGESTIF_WRITER_TASK: "poem" }).status, 2);
});

test("with a node and a session, the brief and rules are read from the node's local API, a file taking the place of its field", { skip: noLoopback }, async () => {
  const seen: { url?: string; cookie?: string; local?: string }[] = [];
  const server = createServer((req, res) => {
    seen.push({ url: req.url ?? "", cookie: req.headers.cookie ?? "", local: String(req.headers["digestif-local"]) });
    res.setHeader("content-type", "application/json");
    if (req.url === "/api/v0/learnings") {
      res.statusCode = 501;
      res.end("[]");
    } else if (req.url === "/api/v0/rules/deny") {
      res.end(JSON.stringify([{ id: "d1", kind: "domain", value: "acme.example", created_at: "2026-10-29T00:00:00Z", trips: 0 }, { kind: "bogus" }]));
    } else if (req.url?.split("?")[0] === "/api/v0/members") {
      res.end(JSON.stringify([{ identity: "a", name: "Ada", agent_name: "Athena" }, { identity: "b", name: "Ed", agent_name: "" }]));
    } else res.end(JSON.stringify({ text: req.url === "/api/v0/brief" ? "API-BRIEF" : "API-RULES" }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  try {
    const addr = server.address() as { port: number };
    const node = `http://127.0.0.1:${addr.port}`;
    // Learnings the node does not serve yet read as empty; the deny list keeps only its entries; the
    // circle's names are every member's and agent's.
    assert.deepEqual(await fetchContext({ node, session: "s1" }), {
      brief: "API-BRIEF",
      rules: "API-RULES",
      learnings: "",
      deny: [{ kind: "domain", value: "acme.example" }],
      names: ["Ada", "Athena", "Ed"],
    });
    assert.deepEqual(seen[0], { url: "/api/v0/brief", cookie: `digestif_session_${addr.port}=s1`, local: "1" });
    assert.equal(seen[1]?.url, "/api/v0/rules");
    await assert.rejects(fetchContext({ node: "https://relay.example.org", session: "s1" }), /loopback/);
    assert.equal(seen.length, 5, "the cookie goes to no other host");
    writeFileSync(join(dir, "brief.txt"), "FILE-BRIEF");
    const r = await new Promise<number | null>((resolve) => {
      const c = spawn(process.execPath, [bin, "--harness", harness, "--brief", join(dir, "brief.txt")], {
        env: { ...process.env, FAKE_FIXTURE: fixture("note.txt"), DIGESTIF_NODE: node, DIGESTIF_SESSION: "s1" },
        stdio: ["pipe", "ignore", "ignore"],
      });
      c.on("close", resolve);
      c.stdin.end("x\n");
    });
    assert.equal(r, 0);
    const system = calls()[0]!.argv.join("\n");
    // --brief takes the place of the node's brief alone: the node's rules still reach the writer.
    assert.ok(system.includes("FILE-BRIEF") && !system.includes("API-BRIEF") && system.includes("API-RULES"));
  } finally {
    server.close();
  }
});

test("a context read that fails rejects, Learnings included, and never reads as empty (DIG-204)", { skip: noLoopback }, async () => {
  let failing = "/api/v0/learnings";
  const server = createServer((req, res) => {
    res.setHeader("content-type", "application/json");
    if (req.url?.split("?")[0] === failing) {
      res.statusCode = 500;
      res.end("{}");
    } else if (req.url === "/api/v0/rules/deny") res.end("[]");
    else if (req.url?.split("?")[0] === "/api/v0/members") res.end("[]");
    else res.end(JSON.stringify({ text: "T" }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  try {
    const node = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
    await assert.rejects(fetchContext({ node, session: "s1" }), /learnings: HTTP 500/);
    failing = "/api/v0/rules";
    await assert.rejects(fetchContext({ node, session: "s1" }), /rules: HTTP 500/);
    failing = "/api/v0/rules/deny";
    await assert.rejects(fetchContext({ node, session: "s1" }), /rules\/deny: HTTP 500/);
    failing = "/api/v0/members";
    await assert.rejects(fetchContext({ node, session: "s1" }), /members: HTTP 500/);
  } finally {
    server.close();
  }
});

test("each node's session cookie is named for its port, so two nodes on one machine keep two (DIG-275)", () => {
  assert.equal(sessionCookieName(new URL("http://127.0.0.1:7420")), "digestif_session");
  assert.equal(sessionCookieName(new URL("http://127.0.0.1:7421/api/v0/")), "digestif_session_7421");
  assert.equal(sessionCookieName(new URL("http://[::1]:7533")), "digestif_session_7533");
  assert.equal(sessionCookieName(new URL("http://127.0.0.1")), "digestif_session");
});

test("a usage limit is its own answer, with the reset the agent named (DIG-371)", async () => {
  process.env["FAKE_FIXTURE"] = fixture("usage-limit.txt");
  process.env["FAKE_EXIT"] = "1";
  const r = await writeNote(digest, { harness });
  assert.equal(r.status, "usage_limited");
  assert.deepEqual((r as { reset?: UsageReset }).reset, { kind: "clock", hour: 7, minute: 30, zone: "America/New_York" });
  assert.match((r as { message: string }).message, /^Claude's usage limit was reached: You've hit your 5-hour limit/);
});

test("usageLimitOf reads Claude Code's and Codex's wording, and nothing else (DIG-371)", () => {
  assert.deepEqual(usageLimitOf("You've hit your 5-hour limit, resets 7:30am (America/New_York)"), { reset: { kind: "clock", hour: 7, minute: 30, zone: "America/New_York" } });
  assert.deepEqual(usageLimitOf("You've hit your limit · resets 7pm (Europe/London)"), { reset: { kind: "clock", hour: 19, minute: 0, zone: "Europe/London" } });
  assert.deepEqual(usageLimitOf("Weekly limit reached ∙ resets Nov 24, 10am"), { reset: { kind: "clock", hour: 10, minute: 0, month: 11, day: 24 } });
  assert.deepEqual(usageLimitOf("Claude AI usage limit reached|1763814600"), { reset: { kind: "at", at: 1763814600000 } });
  assert.deepEqual(usageLimitOf("You've hit your usage limit. Upgrade to Pro or try again in 2 hours 5 minutes."), { reset: { kind: "in", ms: (2 * 60 + 5) * 60_000 } });
  assert.deepEqual(usageLimitOf("You've hit your usage limit. Upgrade to Plus or try again at 3:12 PM."), { reset: { kind: "clock", hour: 15, minute: 12 } });
  assert.deepEqual(usageLimitOf("You've hit your usage limit."), {}, "a limit with no reset");
  assert.equal(usageLimitOf("API Error: 529 overloaded"), undefined);
  assert.equal(usageLimitOf("Not logged in · Please run /login"), undefined);
});

test("resetInstant is the next time the zone's clock reads the reset (DIG-371)", () => {
  // 2026-11-22 12:04 UTC is 7:04 AM in New York: 7:30 AM is 26 minutes on.
  const now = Date.parse("2026-11-22T12:04:00Z");
  assert.equal(resetInstant({ kind: "clock", hour: 7, minute: 30, zone: "America/New_York" }, now), Date.parse("2026-11-22T12:30:00Z"));
  // At 7:45 AM the reset is the next day's.
  assert.equal(resetInstant({ kind: "clock", hour: 7, minute: 30, zone: "America/New_York" }, Date.parse("2026-11-22T12:45:00Z")), Date.parse("2026-11-23T12:30:00Z"));
  // Across the change to summer time.
  assert.equal(resetInstant({ kind: "clock", hour: 7, minute: 30, zone: "America/New_York" }, Date.parse("2026-03-08T05:00:00Z")), Date.parse("2026-03-08T11:30:00Z"));
  assert.equal(resetInstant({ kind: "clock", month: 11, day: 24, hour: 10, minute: 0, zone: "UTC" }, now), Date.parse("2026-11-24T10:00:00Z"));
  assert.equal(resetInstant({ kind: "in", ms: 60_000 }, now), now + 60_000);
  assert.equal(resetInstant({ kind: "clock", hour: 7, minute: 30, zone: "Not/AZone" }, now) > 0, true, "an unknown zone reads as the machine's");
});

test("usageLimitDetail names the cause and when the work runs again, in the member's time (DIG-371)", () => {
  const now = Date.parse("2026-11-22T12:04:00Z");
  assert.equal(usageLimitDetail("claude_code", "the note", Date.parse("2026-11-22T12:30:00Z"), true, now, "America/New_York"), "Claude's usage limit was reached; the note runs again after 7:30 AM");
  assert.equal(usageLimitDetail("codex", "the note", Date.parse("2026-11-23T12:30:00Z"), false, now, "America/New_York"), "Codex's usage limit was reached; the note tries again after Nov 23, 7:30 AM");
});
