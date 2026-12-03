// The nightly run with a fake clock, a fake harness and a fake `digestif` that records its calls.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { MAX_ATTEMPTS, nightly, nodeQuestions, USAGE_LIMIT_BACKOFF_MS, USAGE_LIMIT_MARGIN_MS, noteTimeMinutes, readState, reportUnjudged, SOURCE_RETRY_DELAYS_MS, sourceFailedDetail, type NightlyOptions } from "../src/nightly.ts";
import { modelPiiCheck, removesNothing, type ModelCheck } from "../src/checks.ts";
import { jsonl, user } from "./fixtures.ts";
import { memberTime, resetInstant } from "../src/writer.ts";

const here = import.meta.dirname;
const harness = join(here, "fake-harness.mjs");
const fakeNode = join(here, "fake-digestif.mjs");
const fixture = (n: string) => join(here, "harness-fixtures", n);

let dir: string;
let stateDir: string;
let calls: string;
let repo: string;

function commit(subject: string, date: string) {
  writeFileSync(join(repo, "f.txt"), subject);
  const env = { ...process.env, GIT_AUTHOR_NAME: "M", GIT_AUTHOR_EMAIL: "m@example.com", GIT_COMMITTER_NAME: "M", GIT_COMMITTER_EMAIL: "m@example.com", GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null" };
  execFileSync("git", ["add", "."], { cwd: repo, env });
  execFileSync("git", ["commit", "-q", "-m", subject], { cwd: repo, env });
}

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "digestif-nightly-test-"));
  stateDir = join(dir, "state");
  calls = join(dir, "digestif.log");
  repo = join(dir, "repo");
  mkdirSync(repo);
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd: repo });
  // Local times, no zone: the days are the machine's, whatever zone that is.
  commit("Add a retry to the fetcher", "2026-10-28T12:00:00");
  commit("Fix the docs build", "2026-10-29T12:00:00");
  process.env["FAKE_DIGESTIF_LOG"] = calls;
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
});
afterEach(() => {
  for (const k of ["FAKE_DIGESTIF_LOG", "FAKE_DIGESTIF_EXIT", "FAKE_FIXTURE", "FAKE_EXIT", "FAKE_SUBTYPE", "FAKE_LOG"]) delete process.env[k];
  rmSync(dir, { recursive: true, force: true });
});

const selection = () => ({ sources: [{ id: "git", kind: "git" as const, label: "Git", paths: [repo], yields: [], selected: true }] });
const at = (t: string) => new Date(t);
const opts = (now: string, extra: Partial<NightlyOptions> = {}): NightlyOptions => ({ stateDir, selection: selection(), now: at(now), noteTime: "03:20", node: fakeNode, writer: { harness }, sleep: async () => {}, ...extra });
/** Every call the run made of the node. */
const allCalls = () => (existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n").map((l) => JSON.parse(l) as { args: string[]; stdin: string }) : []);
/** The calls that hand the node a note or a tick; the problem record's are problems(). */
const recorded = () => allCalls().filter((c) => c.args[0] !== "problem" && c.args[0] !== "skipped");
/** What the run told the node its reading left unjudged (`digestif skipped report`). */
const skippedReports = () => allCalls().filter((c) => c.args[0] === "skipped").map((c) => JSON.parse(c.stdin) as { projects: number; folders: { folder: string; reason: string }[] });
/** What the run reported to the node's problem record, as job, kind and source. */
const problems = () => allCalls().filter((c) => c.args[0] === "problem").map((c) => c.args.slice(1).join(" "));

test("the run waits for Note time, any time of day, and keeps the Note time it was given", async () => {
  assert.deepEqual(await nightly(opts("2026-10-29T03:19:00")), { status: "not_due", date: "2026-10-29", noteTime: "03:20" });
  assert.equal((await readState(stateDir))?.note_time, "03:20");
  assert.equal((await nightly({ ...opts("2026-10-29T03:25:00"), noteTime: undefined as unknown as string })).status, "posted", "the saved Note time");
  const evening = join(dir, "evening");
  assert.equal((await nightly(opts("2026-10-29T09:00:00", { stateDir: evening, noteTime: "18:30" }))).status, "not_due");
  assert.equal((await nightly(opts("2026-10-29T18:30:00", { stateDir: evening, noteTime: "18:30" }))).status, "posted");
  const fresh = join(dir, "fresh");
  await nightly({ ...opts("2026-10-29T02:00:00"), stateDir: fresh, noteTime: undefined as unknown as string });
  assert.equal((await readState(fresh))?.note_time, "07:00", "none given: the node's default");
  await assert.rejects(nightly(opts("2026-10-29T02:00:00", { stateDir: join(dir, "bad"), noteTime: "25:00" })), /HH:MM/);
  assert.equal(noteTimeMinutes("7:05"), 425);
  assert.equal(noteTimeMinutes("07:60"), undefined);
});

test("a state written before Note time is read without its minute and covered days", async () => {
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(join(stateDir, "nightly.json"), JSON.stringify({ version: 1, minute: 207, handled: "2026-10-28", covered: "2026-10-27", command_read: { x: 1 } }));
  assert.deepEqual(await readState(stateDir), { version: 1, handled: "2026-10-28" });
});

test("it posts once per local date, through `digestif note --text -`", async () => {
  const r = await nightly(opts("2026-10-29T03:21:00"));
  assert.deepEqual(r, { status: "posted", date: "2026-10-29" });
  const [c, ...rest] = recorded();
  assert.deepEqual(c?.args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  assert.match(c!.stdin, /^Worked on:/);
  assert.equal(rest.length, 0);
  assert.equal((await nightly(opts("2026-10-29T03:30:00"))).status, "already_handled");
  assert.equal((await nightly(opts("2026-10-29T20:00:00"))).status, "already_handled");
  assert.equal(recorded().length, 1);
  assert.equal((await readState(stateDir))?.handled, "2026-10-29");
  assert.equal((await nightly(opts("2026-10-30T03:30:00"))).status, "posted");
  assert.equal(recorded().length, 2);
});

test("a laptop closed at Note time posts when it next wakes", async () => {
  await nightly(opts("2026-10-29T02:00:00")); // asleep before Note time, and so on until morning
  const r = await nightly(opts("2026-10-29T09:41:00"));
  assert.equal(r.status, "posted");
  assert.equal(r.date, "2026-10-29");
  assert.equal(recorded().length, 1);
});

const digests = () =>
  readFileSync(join(dir, "harness.log"), "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l) as { stdin: string; check?: string })
    .filter((c) => c.check === undefined)
    .map((c) => c.stdin);

test("standalone, the first note reads its reach, and the next starts where the note handed over ended", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  assert.equal((await nightly(opts("2026-10-29T03:21:00"))).status, "posted");
  assert.ok(digests()[0]!.includes("Add a retry to the fetcher") && !digests()[0]!.includes("Fix the docs build"), "nothing after the read");
  assert.ok(Object.keys((await readState(stateDir))!.record!).some((k) => k.startsWith("repository:")));
  assert.equal((await nightly(opts("2026-10-30T03:21:00"))).status, "posted");
  const second = digests().at(-1)!;
  assert.ok(second.includes("Fix the docs build") && !second.includes("Add a retry"), "told once");
});

test("the writer is shown the earlier questions with their replies, and a question already asked is not in the note handed over (DIG-791)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  process.env["FAKE_FIXTURE"] = fixture("note-with-questions.txt");
  // The shape `digestif question list --recent 14` prints (node/web/api.ml, Questions.recent and json).
  process.env["FAKE_RECENT_QUESTIONS"] = JSON.stringify([
    {
      id: "q1",
      title: "Has anyone used a fake clock for timer tests?",
      detail: "",
      asked_at: "2026-10-27T10:00:00Z",
      state: "open",
      answers: [{ hash: "h1", author: { name: "Pia Gale" }, text: "A fake clock injected at startup.", created_at: "2026-10-28T09:00:00Z" }],
      note_replies: [],
    },
    { id: "q0", title: "A question from long ago?", detail: "", asked_at: "2026-09-01T10:00:00Z", state: "closed", answers: [] },
  ]);
  try {
    assert.equal((await nightly(opts("2026-10-29T03:21:00", { questions: nodeQuestions(fakeNode) }))).status, "posted");
  } finally {
    delete process.env["FAKE_RECENT_QUESTIONS"];
  }
  const system = readFileSync(join(dir, "harness.log"), "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l) as { argv: string[]; check?: string })
    .find((c) => c.check === undefined)!.argv;
  const prompt = system[system.indexOf("--system-prompt") + 1]!;
  assert.ok(prompt.includes("Asked 2026-10-27, open: Has anyone used a fake clock for timer tests?") && prompt.includes("Pia Gale: A fake clock injected at startup."), "the writer reads the question and its reply");
  assert.ok(!prompt.includes("A question from long ago"), "outside the 14 days");
  assert.ok(!prompt.includes("{{earlier_questions}}"));
  assert.ok(allCalls().some((c) => c.args.join(" ") === "question list --recent 14"));
  const note = recorded().find((c) => c.args[0] === "note")!.stdin;
  assert.ok(!note.includes("fake clock"), "the repeated question is dropped");
  assert.ok(note.includes("Which relay region answers fastest from Europe?"), "a new question stays");
  const log = readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8");
  assert.ok(log.includes("dropped 1 question already asked in the last 14 days"), "the log counts the dropped question");
  assert.ok(!log.includes("fake clock"), "the log names no question's text");
});

test("a run whose earlier questions cannot be read hands over no note (DIG-791)", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note-with-questions.txt");
  const questions = { ...nodeQuestions(fakeNode), recent: async () => Promise.reject(new Error("node down")) };
  assert.notEqual((await nightly(opts("2026-10-29T03:21:00", { questions }))).status, "posted");
  assert.equal(recorded().filter((c) => c.args[0] === "note").length, 0, "no note carries the repeated question");
});

test("a run that failed on every try moves nothing: the next run reads that work too", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  process.env["FAKE_FIXTURE"] = fixture("empty.txt");
  for (let i = 0; i < MAX_ATTEMPTS; i++) await nightly(opts(`2026-10-29T03:${21 + i}:00`));
  assert.equal((await readState(stateDir))?.record, undefined);
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  assert.equal((await nightly(opts("2026-10-30T03:21:00"))).status, "posted");
  const last = digests().at(-1)!;
  assert.ok(last.includes("Add a retry to the fetcher") && last.includes("Fix the docs build"));
});

test("--dry-run runs the pipeline, hands back the note, and posts and records nothing", async () => {
  const r = await nightly(opts("2026-10-29T01:00:00", { dryRun: true }));
  assert.equal(r.status, "dry_run");
  assert.match((r as { note: string }).note, /^Worked on:/);
  assert.equal(recorded().length, 0);
  assert.equal(existsSync(join(stateDir, "nightly.json")), false);
  assert.equal(existsSync(stateDir), false, "no log either");
  process.env["FAKE_FIXTURE"] = fixture("signed-out.txt");
  process.env["FAKE_EXIT"] = "1";
  assert.equal((await nightly(opts("2026-10-29T03:30:00", { dryRun: true }))).status, "signed_out");
  assert.equal(recorded().length, 0);
  assert.equal(existsSync(stateDir), false);
});

test("nothing to say records a quiet tick, once, and the writing's problem closes", async () => {
  const r = await nightly(opts("2026-10-29T03:21:00", { selection: { sources: [] } }));
  assert.equal(r.status, "quiet");
  assert.deepEqual(recorded().map((c) => c.args), [["tick"]]);
  assert.deepEqual(problems(), ["resolve --job write_version"]);
  await nightly(opts("2026-10-29T03:40:00", { selection: { sources: [] } }));
  assert.equal(recorded().length, 1);
});

test("a harness with no login is a problem in writing, added to on each run, and the note posts after sign-in", async () => {
  process.env["FAKE_FIXTURE"] = fixture("signed-out.txt");
  process.env["FAKE_EXIT"] = "1";
  assert.equal((await nightly(opts("2026-10-29T03:21:00"))).status, "signed_out");
  assert.equal((await nightly(opts("2026-10-29T03:26:00"))).status, "signed_out");
  assert.equal(recorded().length, 0, "no tick: the run did not happen");
  assert.deepEqual(
    problems().filter((p) => p.startsWith("report")),
    ["report --job write_version --kind signed_out", "report --job write_version --kind signed_out"],
  );
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_EXIT"] = "0";
  assert.equal((await nightly(opts("2026-10-29T10:00:00"))).status, "posted");
  assert.deepEqual(recorded().at(-1)?.args.slice(0, 3), ["note", "--text", "-"]);
});

test("a source that failed is its own problem, named by its label and never its output; one that read closes its own", async () => {
  const broken = join(dir, "broken");
  writeFileSync(broken, "#!/bin/sh\necho secret-output\nexit 2\n", { mode: 0o755 });
  const sel = { sources: [{ id: "command-athena", kind: "command" as const, label: "Athena", paths: [broken], yields: [], selected: true }] };
  const waits: number[] = [];
  const r = await nightly(opts("2026-10-29T03:21:00", { selection: sel, sleep: async (ms) => void waits.push(ms) }));
  assert.equal(r.status, "quiet");
  assert.deepEqual(waits, SOURCE_RETRY_DELAYS_MS, "tried again within the quarter hour before the note goes on without it");
  assert.deepEqual(recorded().map((c) => c.args), [["tick"]]);
  assert.deepEqual(problems(), [`report --job source --kind source_failed --source Athena --detail it exited with status 2; tried ${SOURCE_RETRY_DELAYS_MS.length + 1} times. The next note reads what it missed`, "resolve --job write_version"]);
  assert.ok(!JSON.stringify(allCalls()).includes("secret-output"));
  const fixed = join(dir, "fixed");
  writeFileSync(fixed, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  writeFileSync(calls, "");
  const again = { sources: [{ ...sel.sources[0]!, paths: [fixed] }] };
  await nightly(opts("2026-10-30T03:21:00", { selection: again }));
  assert.ok(problems().includes("resolve --job source --source Athena"), "the source read: its problem closes");
});

test("a source that fails at wake-up and reads on a retry is in the note, and its problem closes (DIG-127)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const count = join(dir, "count");
  const flaky = join(dir, "flaky");
  writeFileSync(flaky, `#!/bin/sh\nn=$(cat "${count}" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "${count}"\n[ $n -ge 2 ] || { echo "Could not resolve host" >&2; exit 6; }\necho "Released 1.2"\n`, { mode: 0o755 });
  const sel = { sources: [...selection().sources, { id: "command-changelog", kind: "command" as const, label: "Changelog", paths: [flaky], yields: [], selected: true }] };
  const r = await nightly(opts("2026-10-29T03:21:00", { selection: sel }));
  assert.equal(r.status, "posted");
  assert.ok(digests()[0]!.includes("Changelog: Released 1.2"), digests().join("\n"));
  assert.ok(problems().includes("resolve --job source --source Changelog"), problems().join("\n"));
  assert.ok(!problems().some((p) => p.includes("source_failed")), problems().join("\n"));
  assert.match(readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8"), /Changelog read on try 2/);
});

test("a source's problem says its cause, how it was tried and what happens next (DIG-127)", () => {
  assert.equal(
    sourceFailedDetail({ source: "Changelog", error: "it exited with status 6 (curl: (6) Could not resolve host: api.example.com)", tries: 5, overMs: 15 * 60_000 }),
    "it exited with status 6 (curl: (6) Could not resolve host: api.example.com); tried 5 times over 15 minutes. The next note reads what it missed",
  );
  assert.equal(sourceFailedDetail({ source: "Athena", error: "its program could not be started (ENOENT)", tries: 1, overMs: 0 }), "its program could not be started (ENOENT). The next note reads what it missed");
});

// The node's handoff: each source with its start, and first_note.
const hookRun = (date: string, spawned: string, sources: unknown[], extra: Partial<NightlyOptions> = {}) =>
  nightly(opts(spawned, { hookDate: date, firstNote: false, wall: () => at(spawned).getTime(), selection: { sources: sources as never }, ...extra }));

test("a revise run leaves the waiting note as it is while its source still fails, and spends no try of the date (DIG-133)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const broken = join(dir, "broken");
  writeFileSync(broken, "#!/bin/sh\necho 'Could not resolve host' >&2\nexit 6\n", { mode: 0o755 });
  const sources = [selection().sources[0], { id: "command-changelog", kind: "command", label: "Changelog", paths: [broken], yields: [], selected: true, start: at("2026-10-29T03:00:00").getTime(), recorded: true }];
  const waits: number[] = [];
  const r = await hookRun("2026-10-30", "2026-10-30T03:40:00", sources, { revise: { noteId: "sha256:n1", sources: ["Changelog"] }, sleep: async (ms) => void waits.push(ms) });
  assert.equal(r.status, "unrevised");
  assert.deepEqual(waits, [], "the node's own spacing is the retry: one try a run");
  assert.deepEqual(recorded(), [], "no note, no tick");
  assert.ok(problems().includes("report --job source --kind source_failed --source Changelog --detail it exited with status 6 (Could not resolve host). Tried again while the note waits; the next note reads what it missed"), problems().join("\n"));
  assert.ok(!problems().some((p) => p.includes("write_version")), "the writing has no problem: the note was written");
  assert.equal((await readState(stateDir))?.attempts, undefined, "no try of the date is spent");
  assert.ok(!existsSync(join(dir, "harness.log")), "nothing is written");
  assert.match(readFileSync(join(stateDir, "logs", "nightly-2026-10-30.log"), "utf8"), /revise: Changelog still could not be read; the note stays as it is/);
});

test("a revise run whose source now reads hands the waiting note a revised version with its own ends (DIG-133)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const program = join(dir, "changelog");
  writeFileSync(program, "#!/bin/sh\necho Released 1.2\n", { mode: 0o755 });
  const sources = [selection().sources[0], { id: "command-changelog", kind: "command", label: "Changelog", paths: [program], yields: [], selected: true, start: at("2026-10-29T03:00:00").getTime(), recorded: true }];
  const r = await hookRun("2026-10-30", "2026-10-30T03:50:00", sources, { revise: { noteId: "sha256:n1", sources: ["Changelog"] } });
  assert.equal(r.status, "revised");
  assert.ok(digests()[0]!.includes("Changelog: Released 1.2"), digests().join("\n"));
  const [c] = recorded();
  assert.deepEqual(c!.args.slice(0, 5), ["note", "--revise", "sha256:n1", "--text", "-"]);
  assert.ok(!c!.args.includes("--approve") && !c!.args.includes("--pair"), "a revised version waits for the member");
  const ends = JSON.parse(readFileSync(c!.args[c!.args.indexOf("--ends") + 1]!, "utf8")) as Record<string, { at: string }>;
  assert.equal(ends["source:command-changelog"]?.at, at("2026-10-30T03:50:00").toISOString(), "the source moves to this read once the revised version is approved");
  assert.ok(problems().includes("resolve --job source --source Changelog"));
});

test("a context that cannot be read fails the try: nothing is written, checked against nothing or approved (DIG-204)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const unreadable = async (): Promise<never> => {
    throw new Error("rules: The operation was aborted due to timeout");
  };
  const r = await hookRun("2026-10-30", "2026-10-30T03:21:00", [selection().sources[0]], { context: unreadable, autoApprove: async () => true });
  assert.deepEqual(r, { status: "failed", date: "2026-10-30", message: "the Rules, Learnings and deny list could not be read: rules: The operation was aborted due to timeout" });
  assert.deepEqual(recorded(), [], "no note is handed over, approved or not");
  assert.ok(!existsSync(join(dir, "harness.log")), "the writer never runs");
  assert.ok(
    problems().some((p) => p.startsWith("report --job write_version --kind failed --detail try 1 of 3 ended at the write step: the Rules, Learnings and deny list could not be read")),
    problems().join("\n"),
  );
  assert.equal((await readState(stateDir))?.attempts?.count, 1, "a try of the date is spent, and the node runs it again");

  const ok = await hookRun("2026-10-30", "2026-10-30T03:40:00", [selection().sources[0]], { context: async () => ({ brief: "B", rules: "R", learnings: "", deny: [], allow: [] }) });
  assert.equal(ok.status, "posted", "a context that reads again lets the note go over");
});

test("a revise run whose context cannot be read leaves the waiting note as it is (DIG-204)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const program = join(dir, "changelog");
  writeFileSync(program, "#!/bin/sh\necho Released 1.2\n", { mode: 0o755 });
  const sources = [selection().sources[0], { id: "command-changelog", kind: "command", label: "Changelog", paths: [program], yields: [], selected: true, start: at("2026-10-29T03:00:00").getTime(), recorded: true }];
  const unreadable = async (): Promise<never> => {
    throw new Error("rules/deny: HTTP 500");
  };
  const r = await hookRun("2026-10-30", "2026-10-30T03:50:00", sources, { revise: { noteId: "sha256:n1", sources: ["Changelog"] }, context: unreadable });
  assert.equal(r.status, "unrevised");
  assert.deepEqual(recorded(), [], "no revised version");
  assert.ok(!existsSync(join(dir, "harness.log")), "the writer never runs");
});

test("a revise run whose source reads with nothing in it leaves the note as it is (DIG-133)", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const empty = join(dir, "empty");
  writeFileSync(empty, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const sources = [selection().sources[0], { id: "command-changelog", kind: "command", label: "Changelog", paths: [empty], yields: [], selected: true, start: at("2026-10-29T03:00:00").getTime(), recorded: true }];
  const r = await hookRun("2026-10-30", "2026-10-30T03:50:00", sources, { revise: { noteId: "sha256:n1", sources: ["Changelog"] } });
  assert.deepEqual(r, { status: "unrevised", date: "2026-10-30", message: "Changelog read, with nothing in it" });
  assert.deepEqual(recorded(), []);
  assert.ok(problems().includes("resolve --job source --source Changelog"), "it read: its problem closes, and the node's retry ends");
});

test("hook mode reads each source from the start the node handed over and hands the note over with where it ends", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const program = join(dir, "athena");
  const seen = join(dir, "athena.since");
  writeFileSync(program, `#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = --since ] && echo "$2" >> "${seen}"; shift; done\necho an item\n`, { mode: 0o755 });
  const head = execFileSync("git", ["-C", repo, "rev-parse", "HEAD~1"], { encoding: "utf8" }).trim();
  const sources = [
    { id: "git", kind: "git", label: "Git", paths: [repo], yields: [], selected: true, repositories: [{ id: "github.com/m/repo", name: "repo", paths: [repo], start: at("2026-10-28T12:00:00").getTime(), sha: head, recorded: true }], authors: null },
    { id: "command-athena", kind: "command", label: "Athena", paths: [program], yields: [], selected: true, start: at("2026-10-29T03:00:00").getTime(), recorded: true },
  ];
  assert.equal((await hookRun("2026-10-30", "2026-10-30T03:21:00", sources)).status, "posted");
  assert.equal(Date.parse(readFileSync(seen, "utf8").trim()), at("2026-10-29T03:00:00").getTime());
  const d = digests()[0]!;
  assert.ok(d.includes("commit: repo ") && d.includes("Fix the docs build") && !d.includes("Add a retry"));
  assert.ok(d.includes("Athena: an item"));
  const [c] = recorded();
  assert.deepEqual(c!.args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  const e = c!.args.indexOf("--ends");
  assert.equal(e, 5, "where the note ends goes over beside its checks");
  const ends = JSON.parse(readFileSync(c!.args[e + 1]!, "utf8")) as Record<string, { at: string; sha?: string }>;
  assert.equal(ends["repository:github.com/m/repo"]?.sha, execFileSync("git", ["-C", repo, "rev-parse", "HEAD"], { encoding: "utf8" }).trim());
  assert.equal(ends["source:command-athena"]?.at, at("2026-10-30T03:21:00").toISOString());
  assert.equal((await readState(stateDir))?.record, undefined, "the node keeps the points");
});

test("a source that spends a third of the deadline is abandoned, named with its file, and the note is written from the others", async () => {
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  const sessions = join(dir, "sessions");
  mkdirSync(sessions);
  const transcript = join(sessions, "s.jsonl");
  writeFileSync(transcript, jsonl(Array.from({ length: 2000 }, (_, i) => user(`Prompt ${i}`, "2026-10-29T12:00:00.000Z"))));
  const sources = [
    selection().sources[0],
    { id: "claude-code", kind: "claude_code", label: "Claude Code sessions", paths: [sessions], yields: [], selected: true, start: at("2026-10-28T00:00:00").getTime(), recorded: true },
  ];
  // Every reading of the wall clock is two seconds of awake time: 2000 lines are far past a third of 30 minutes.
  let t = at("2026-10-30T03:21:00").getTime();
  // The run's home is its own, so the file is named as the nightly shortens it whatever TMPDIR is.
  const r = await hookRun("2026-10-30", "2026-10-30T03:21:00", sources, { home: dir, wall: () => (t += 2000), deadline: new Date(t + 30 * 60_000) });
  assert.equal(r.status, "posted");
  assert.ok(problems().includes("report --job source --kind source_failed --source Claude Code sessions --detail past its share of the deadline reading ~/sessions/s.jsonl"), problems().join("\n"));
  const d = digests()[0]!;
  assert.ok(d.includes("Fix the docs build") && !d.includes("Prompt "), "the note is the git source's");
  const ends = JSON.parse(readFileSync(recorded()[0]!.args[recorded()[0]!.args.indexOf("--ends") + 1]!, "utf8")) as Record<string, unknown>;
  assert.equal(ends["source:claude-code"], undefined, "the abandoned source does not move");
});

test("a source that runs out of its share after reading some sessions is partial: the note says so and the day is not failed (DIG-361)", async () => {
  const sessions = join(dir, "many");
  mkdirSync(sessions);
  for (let i = 0; i < 200; i++) {
    const f = join(sessions, `s${String(i).padStart(3, "0")}.jsonl`);
    // Each transcript's prompts come before its mtime, as Claude Code writes them.
    const when = new Date(Date.UTC(2026, 9, 29, 13) - i * 60_000);
    writeFileSync(f, jsonl([user(`Prompt ${i}`, new Date(when.getTime() - 20_000).toISOString()), user(`Again ${i}`, new Date(when.getTime() - 10_000).toISOString())]));
    utimesSync(f, when, when);
  }
  const sources = [{ id: "claude-code", kind: "claude_code", label: "Claude Code sessions", paths: [sessions], yields: [], selected: true, start: at("2026-10-28T00:00:00").getTime(), recorded: true }];
  let t = at("2026-10-30T03:21:00").getTime();
  const r = await hookRun("2026-10-30", "2026-10-30T03:21:00", sources, { wall: () => (t += 2000), deadline: new Date(t + 30 * 60_000) });
  assert.equal(r.status, "posted");
  assert.deepEqual(problems().filter((p) => p.includes("source_failed")), []);
  assert.match(recorded()[0]!.stdin, /\nReading was partial\. Claude Code sessions ran out of time, so its \d+ oldest sessions, last active \d{4}-\d\d-\d\d or earlier, are not in this note\.\n$/);
  assert.match(readFileSync(join(stateDir, "logs", "nightly-2026-10-30.log"), "utf8"), /reading was partial, Claude Code sessions ran out of time and left out its \d+ oldest transcripts/);
});

test("hook mode from a node that hands over no first_note hands the note over without --ends", async () => {
  assert.equal((await hookRun("2026-10-30", "2026-10-30T03:21:00", [selection().sources[0]], { firstNote: undefined as unknown as boolean })).status, "posted");
  const args = recorded()[0]!.args;
  assert.deepEqual(args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  assert.ok(!args.includes("--ends"));
});

test("a PII match is removed, not refused: the rest of the note goes over, and nothing logs the text", async () => {
  const leaked = join(dir, "leaky.txt");
  writeFileSync(leaked, `Worked on: the fetcher. Wrote to ${["jane", "example.org"].join("@")} about it.\nLearned: x\nStuck on: y\n`);
  process.env["FAKE_FIXTURE"] = leaked;
  const r = await nightly(opts("2026-10-29T03:21:00", { deny: [{ kind: "name", value: "Stuck" }] }));
  assert.deepEqual(r, { status: "posted", date: "2026-10-29" });
  const [c] = recorded();
  assert.equal(c!.stdin, "Worked on: the fetcher.\nLearned: x\n", "the sentence with the address, and the part the deny list emptied");
  assert.deepEqual(JSON.parse(c!.args[4]!)[0], {
    check: "pii",
    removals: [
      { part: "Worked on", cause: "detector", detector: "email address", count: 1 },
      { part: "Stuck on", cause: "deny_list", count: 1, passages: ["Stuck on: y"] },
    ],
  });
  assert.equal((await readState(stateDir))?.outcome, "posted");
  assert.ok(!readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8").includes("example.org"), "the log names the type, not the text");
  assert.equal((await nightly(opts("2026-10-29T03:40:00"))).status, "already_handled");
});

test("a failing writer or hand-over is retried, at most three times a date, and logged", async () => {
  process.env["FAKE_FIXTURE"] = fixture("empty.txt");
  for (let i = 0; i < MAX_ATTEMPTS - 1; i++) assert.equal((await nightly(opts(`2026-10-29T03:${21 + i}:00`))).status, "failed");
  assert.equal(recorded().length, 0, "nothing is handed over");
  const last = await nightly(opts("2026-10-29T03:30:00"));
  assert.deepEqual(last, { status: "gave_up", date: "2026-10-29", message: "the writer ended with empty" });
  assert.equal(recorded().length, 0, "no failed tick: the problem record says it");
  assert.deepEqual(
    problems().filter((p) => p.startsWith("report")),
    [
      "try 1 of 3 ended at the write step: the writer ended with empty",
      "try 2 of 3 ended at the write step: the writer ended with empty",
      "gave up after 3 tries, the last ended at the write step: the writer ended with empty",
    ].map((d) => `report --job write_version --kind failed --detail ${d}`),
    "each try is a problem in writing that says where and why (DIG-484)",
  );
  assert.equal((await nightly(opts("2026-10-29T04:00:00"))).status, "gave_up");
  assert.equal(problems().filter((p) => p.startsWith("report")).length, MAX_ATTEMPTS);
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_DIGESTIF_EXIT"] = "1";
  assert.equal((await nightly(opts("2026-10-30T03:21:00"))).status, "failed");
  process.env["FAKE_DIGESTIF_EXIT"] = "0";
  writeFileSync(calls, "");
  assert.equal((await nightly(opts("2026-10-30T03:30:00"))).status, "posted");
  assert.ok(readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8").includes("failed (try 3/3)"));
});

test("the checked text goes over with each run's removals; nothing is held or refused", async () => {
  const rules: ModelCheck = { ask: async (v) => ({ status: "spans", spans: v.includes("backoff") ? [{ text: "backoff", cause: "rules" }] : [] }) };
  const r = await nightly(opts("2026-10-29T03:21:00", { rules, pii: removesNothing }));
  assert.equal(r.status, "posted");
  const [c] = recorded();
  assert.deepEqual(c!.args.slice(0, 4), ["note", "--text", "-", "--checks"]);
  assert.ok(!c!.stdin.includes("backoff") && c!.stdin.includes("Worked on:"), "the sentence holding the span is gone");
  assert.deepEqual(JSON.parse(c!.args[4]!)[1], { check: "rules", removals: [{ part: "Learned", cause: "rules", count: 1, passages: ["a polite backoff beats a fixed delay."] }] });
  assert.ok(!readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8").includes("polite backoff"), "the run's own log names no passage");
  assert.ok(readFileSync(join(stateDir, "logs", "nightly-2026-10-29.log"), "utf8").includes("rules check: removed 1 from Learned (rules)"));
});

test("checks that empty the note write nothing: the day is Nothing to share", async () => {
  const pii: ModelCheck = { ask: async (v) => ({ status: "spans", spans: v.trim() === "" ? [] : [{ text: v.trim().split("\n")[0]!, cause: "person" }] }) };
  const r = await nightly(opts("2026-10-29T03:21:00", { pii, rules: removesNothing }));
  assert.equal(r.status, "emptied");
  assert.deepEqual(recorded().map((c) => c.args), [["tick"]], "a quiet tick and no text of it anywhere");
});

test("a check that could not finish hands the note over unchecked, naming the check; the writing is not run again", async () => {
  const down: ModelCheck = { ask: async () => ({ status: "could_not_finish", reason: "the model is unavailable" }) };
  assert.deepEqual(await nightly(opts("2026-10-29T03:21:00", { pii: down, rules: removesNothing })), { status: "unchecked", date: "2026-10-29" });
  const [c] = recorded();
  assert.deepEqual(c!.args.slice(0, 3), ["note", "--text", "-"]);
  assert.deepEqual(c!.args.slice(7), ["--could-not-finish", "pii", "--problem", "model_unavailable"]);
  assert.deepEqual(c!.args.slice(5, 7)[0], "--prompt", "the note names the prompt that wrote it");
  assert.match(c!.stdin, /^Worked on:/, "what the agent wrote, for the checks to run on again");
  assert.equal((await nightly(opts("2026-10-29T03:40:00"))).status, "already_handled", "the date is handled");
  writeFileSync(calls, "");
  const out: ModelCheck = { ask: async () => ({ status: "could_not_finish", reason: "signed out", problem: "signed_out" }) };
  assert.equal((await nightly(opts("2026-10-30T03:25:00", { pii: removesNothing, rules: out }))).status, "unchecked");
  assert.deepEqual(recorded()[0]!.args.slice(7), ["--could-not-finish", "rules", "--problem", "signed_out"]);
});

test("a writer the budget stopped is a failed try reported as out_of_budget", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_EXIT"] = "1";
  process.env["FAKE_SUBTYPE"] = "error_max_budget_usd";
  const r = await nightly(opts("2026-10-29T03:21:00"));
  assert.equal(r.status, "failed");
  assert.match((r as { message: string }).message, /budget/);
  assert.equal(recorded().length, 0, "nothing is handed over");
  assert.deepEqual(
    problems().filter((p) => p.startsWith("report")),
    ["report --job write_version --kind out_of_budget --detail try 1 of 3 ended at the write step: the writer reached its budget of $2"],
  );
});

test("a check the budget stopped could not finish, as out_of_budget", async () => {
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  const spent = modelPiiCheck({ harness, maxBudgetUsd: 0.01 });
  process.env["FAKE_EXIT"] = "1";
  process.env["FAKE_SUBTYPE"] = "error_max_budget_usd";
  assert.deepEqual(await spent.ask("Worked on: the fetcher."), { status: "could_not_finish", reason: "the agent is out of budget", problem: "out_of_budget" });
});

test("bin/nightly.ts: --now, --dry-run and the exit codes", () => {
  const sources = join(dir, "sources.json");
  writeFileSync(sources, JSON.stringify(selection()));
  const run = (extra: string[]) =>
    spawnSync(process.execPath, [join(here, "..", "bin", "nightly.ts"), "--sources", sources, "--state-dir", stateDir, "--node", fakeNode, "--harness", harness, ...extra], { encoding: "utf8", env: process.env });
  const dry = run(["--now", "2026-10-29T01:00", "--dry-run"]);
  assert.equal(dry.status, 0, dry.stderr);
  assert.match(dry.stdout, /^Worked on:/);
  assert.equal(recorded().length, 0);
  const real = run(["--now", "2026-10-29T03:30", "--note-time", "03:20"]);
  assert.equal(real.status, 0, real.stderr);
  assert.match(real.stderr, /posted/);
  assert.equal(recorded().length, 1);
  assert.equal(run(["--now", "garbage"]).status, 2);
});

test("hook mode tells the node what its sessions reading left unjudged, and nothing without a sessions source (ISS-81609)", async () => {
  const projects = join(dir, "projects");
  mkdirSync(projects);
  const sessions = { id: "claude-code", kind: "claude_code", label: "Claude Code sessions", paths: [projects], yields: [], selected: true, start: at("2026-10-28T00:00:00").getTime(), recorded: true };
  assert.equal((await hookRun("2026-10-30", "2026-10-30T03:21:00", [selection().sources[0], sessions])).status, "posted");
  assert.deepEqual(skippedReports(), [{ projects: 0, folders: [] }], "a reading that judged every project clears the notice");
  writeFileSync(calls, "");
  await hookRun("2026-10-31", "2026-10-31T03:21:00", [selection().sources[0]]);
  assert.deepEqual(skippedReports(), [], "no sessions source: nothing judged, nothing told");
});

test("a node that cannot take the skipped projects is logged, and the note still goes over (ISS-81609)", async () => {
  assert.deepEqual(await reportUnjudged(fakeNode, { projects: 1, folders: [{ folder: "/x", reason: "no_access" }] }), undefined);
  assert.deepEqual(skippedReports(), [{ projects: 1, folders: [{ folder: "/x", reason: "no_access" }] }]);
  process.env["FAKE_DIGESTIF_EXIT"] = "2";
  assert.match((await reportUnjudged(fakeNode, { projects: 0, folders: [] }))!, /^digestif skipped exited 2/);
});

test("a usage limit spends no try: the date waits for the reset and the problem says when the note runs (DIG-371)", async () => {
  process.env["FAKE_FIXTURE"] = fixture("usage-limit.txt");
  process.env["FAKE_EXIT"] = "1";
  const now = at("2026-10-29T03:21:00");
  const reset = resetInstant({ kind: "clock", hour: 7, minute: 30, zone: "America/New_York" }, now.getTime());
  const r = await nightly(opts("2026-10-29T03:21:00"));
  assert.deepEqual(r, { status: "waiting", date: "2026-10-29", until: reset + USAGE_LIMIT_MARGIN_MS, message: "Claude's usage limit was reached: You've hit your 5-hour limit, resets 7:30am (America/New_York)" });
  assert.deepEqual(problems().filter((p) => p.startsWith("report")), [`report --job write_version --kind model_unavailable --detail Claude's usage limit was reached; the note runs again after ${memberTime(reset, now.getTime())}`]);
  assert.equal((await readState(stateDir))?.attempts, undefined, "no try counted");
  // Every firing before the reset returns at once, however many: none is a try, none reads or writes.
  process.env["FAKE_LOG"] = join(dir, "harness.log");
  for (let i = 0; i <= MAX_ATTEMPTS; i++) assert.equal((await nightly({ ...opts("2026-10-29T03:21:00"), now: new Date(reset - 60_000) })).status, "waiting");
  assert.ok(!existsSync(join(dir, "harness.log")), "no harness ran before the reset");
  assert.equal(recorded().length, 0);
  // After the reset and its margin, the note is written.
  process.env["FAKE_FIXTURE"] = fixture("note.txt");
  process.env["FAKE_EXIT"] = "0";
  assert.equal((await nightly({ ...opts("2026-10-29T03:21:00"), now: new Date(reset + USAGE_LIMIT_MARGIN_MS) })).status, "posted");
  const st = await readState(stateDir);
  assert.equal(st?.waiting, undefined);
  assert.equal(st?.handled, "2026-10-29");
});

test("a usage limit that names no reset backs off past the limit's window, not the next pass (DIG-371)", async () => {
  const limit = join(dir, "limit.txt");
  writeFileSync(limit, "You've hit your usage limit.");
  process.env["FAKE_FIXTURE"] = limit;
  process.env["FAKE_EXIT"] = "1";
  let t = at("2026-10-29T03:21:00").getTime();
  let waited = 0;
  for (const wait of [...USAGE_LIMIT_BACKOFF_MS, USAGE_LIMIT_BACKOFF_MS.at(-1)!]) {
    const r = await nightly({ ...opts("2026-10-29T03:21:00"), now: new Date(t) });
    assert.deepEqual([r.status, (r as { until: number }).until], ["waiting", t + wait]);
    t += wait;
    waited += wait;
  }
  assert.ok(waited > 5 * 60 * 60_000, "the waits run past five hours");
  assert.match(problems().filter((p) => p.startsWith("report"))[0]!, /--detail Claude's usage limit was reached; the note tries again after /);
});
