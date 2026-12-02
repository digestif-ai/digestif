// Reading large Claude Code transcripts (digestif#233): a transcript is streamed and only its tail
// is read past a byte cap, and a source that spends its share of the deadline is abandoned while
// the others are read. Every transcript here is made up in a temp directory.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, closeSync, constants, readlinkSync, symlinkSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, utimesSync, writeFileSync, writeSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { readRecord, type SourceProgress } from "../src/extract.ts";
import { DEFAULT_MAX_TRANSCRIPT_BYTES, FINANCIAL_MARK, folderFilter, maxTranscriptBytes, readTranscript, JudgingTimedOut, ReadingOverran, sessionFiles, sessionsSince, skippedLine, unreadableReason, type Unjudged } from "../src/sessions.ts";
import type { Source } from "../src/sources.ts";
import { assistant, jsonl, user } from "./fixtures.ts";

let home: string;
before(() => {
  home = mkdtempSync(join(tmpdir(), "digestif-sessions-"));
});
after(() => rmSync(home, { recursive: true, force: true }));

const MB = 1024 * 1024;
const NOW = Date.UTC(2026, 10, 4, 12);
const SINCE = NOW - 36 * 3_600_000;
const iso = (ms: number) => new Date(ms).toISOString();

/** One project directory holding one transcript of `filler` megabytes of tool output between its first and last prompts. */
function bigTranscript(name: string, fillerMb: number): { dir: string; file: string } {
  const dir = join(home, ".claude", "projects", name);
  mkdirSync(dir, { recursive: true });
  const file = join(dir, "c0000000-0000-4000-8000-000000000001.jsonl");
  const fd = openSync(file, "w");
  writeSync(fd, jsonl([{ type: "ai-title", aiTitle: "Keep the build farm running", sessionId: "c" }, user("The first prompt, a week ago", iso(NOW - 7 * 86_400_000))]));
  // Tool results recorded as the user, as Claude Code records them: the bulk of a long session.
  const result = JSON.stringify(user([{ type: "tool_result", tool_use_id: "toolu_x", content: "x".repeat(64 * 1024) }], iso(NOW - 6 * 86_400_000))) + "\n";
  const reply = JSON.stringify(assistant("y".repeat(64 * 1024), iso(NOW - 6 * 86_400_000))) + "\n";
  const chunk = (result + reply).repeat(8);
  for (let n = 0; n < fillerMb * MB; n += Buffer.byteLength(chunk)) writeSync(fd, chunk);
  writeSync(fd, jsonl([user("Restart the stuck runner", iso(NOW - 3 * 3_600_000)), assistant("Restarted.", iso(NOW - 3 * 3_600_000 + 1000)), user("Now drain the queue", iso(NOW - 3_600_000))]));
  closeSync(fd);
  utimesSync(file, new Date(NOW), new Date(NOW));
  return { dir, file };
}

const claude = (paths: string[], extra: Partial<Source> = {}): Source => ({
  id: "claude-code",
  kind: "claude_code",
  label: "Claude Code sessions",
  paths,
  yields: [],
  selected: true,
  start: SINCE,
  recorded: true,
  ...extra,
});

test("a 100 MB transcript is read from its tail in seconds, and the note gets its last prompts and its title", async () => {
  const { dir } = bigTranscript("-fixture-member-code-farm", 100);
  const logged: string[] = [];
  const began = Date.now();
  const record = await readRecord([claude([dir])], { firstNote: false, now: () => NOW, home, log: (l) => logged.push(l) });
  const took = Date.now() - began;
  assert.ok(took < 5_000, `read in ${took} ms`);
  assert.deepEqual(record.lines, ["session: Keep the build farm running", "prompt: Restart the stuck runner", "prompt: Now drain the queue"]);
  assert.deepEqual(record.failedSources, []);
  assert.equal(logged.length, 1);
  assert.match(logged[0]!, /^skipped 6[89] MB of session .*c0000000-0000-4000-8000-000000000001\.jsonl: read its last 32 MB$/);
});

test("the cap is DIGESTIF_MAX_TRANSCRIPT_BYTES when it is a positive whole number", () => {
  assert.equal(maxTranscriptBytes({}), DEFAULT_MAX_TRANSCRIPT_BYTES);
  assert.equal(DEFAULT_MAX_TRANSCRIPT_BYTES, 32 * MB);
  assert.equal(maxTranscriptBytes({ DIGESTIF_MAX_TRANSCRIPT_BYTES: "1048576" }), MB);
  for (const v of ["", "0", "-5", "32MB", "1.5"]) assert.equal(maxTranscriptBytes({ DIGESTIF_MAX_TRANSCRIPT_BYTES: v }), DEFAULT_MAX_TRANSCRIPT_BYTES, v);
});

test("a capped read keeps a line its tail begins on and drops the one it begins inside", async () => {
  const dir = join(home, "cap");
  mkdirSync(dir, { recursive: true });
  const file = join(dir, "s.jsonl");
  const last = JSON.stringify(user("The last prompt", iso(NOW))) + "\n";
  const middle = JSON.stringify(user("The middle prompt", iso(NOW - 1000))) + "\n";
  writeFileSync(file, JSON.stringify(user("The first prompt", iso(NOW - 2000))) + "\n" + middle + last);
  const exact = await readTranscript(file, { maxBytes: Buffer.byteLength(middle + last) });
  assert.deepEqual(exact.prompts.map((p) => p.text), ["The middle prompt", "The last prompt"]);
  const inside = await readTranscript(file, { maxBytes: Buffer.byteLength(middle + last) - 3 });
  assert.deepEqual(inside.prompts.map((p) => p.text), ["The last prompt"]);
  assert.equal(inside.skippedBytes > 0, true);
  const whole = await readTranscript(file, { maxBytes: MB });
  assert.equal(whole.prompts.length, 3);
  assert.equal(whole.skippedBytes, 0);
});

test("a spent budget stops the read with the file it was in", async () => {
  const dir = join(home, "budget");
  mkdirSync(dir, { recursive: true });
  const file = join(dir, "s.jsonl");
  writeFileSync(file, jsonl([user("One", iso(NOW - 1000)), user("Two", iso(NOW))]));
  let lines = 0;
  await assert.rejects(
    sessionsSince(dir, SINCE, Infinity, { budget: { spent: () => ++lines > 1 } }),
    (e: unknown) => e instanceof ReadingOverran && e.file === file,
  );
});

test("a source past its share is abandoned naming the file, and the other sources are read", async () => {
  const { dir } = bigTranscript("-fixture-member-code-slow", 2);
  const repo = join(home, "code", "fetcher");
  mkdirSync(repo, { recursive: true });
  const env = { ...process.env, GIT_AUTHOR_NAME: "M", GIT_AUTHOR_EMAIL: "m@example.com", GIT_COMMITTER_NAME: "M", GIT_COMMITTER_EMAIL: "m@example.com", GIT_AUTHOR_DATE: iso(NOW - 3_600_000), GIT_COMMITTER_DATE: iso(NOW - 3_600_000), GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null" };
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd: repo, env });
  writeFileSync(join(repo, "f.txt"), "x");
  execFileSync("git", ["add", "."], { cwd: repo, env });
  execFileSync("git", ["commit", "-q", "-m", "Add a retry to the fetcher"], { cwd: repo, env });
  const git: Source = { id: "git", kind: "git", label: "Git repositories", paths: ["~/code/fetcher"], yields: [], selected: true, start: SINCE, recorded: true };
  // Every reading of the clock is a second: the transcripts' lines spend the share, git does not.
  let t = 0;
  const progress: SourceProgress[] = [];
  const record = await readRecord([claude([dir]), git], {
    firstNote: false,
    now: () => NOW,
    home,
    sourceBudgetMs: 10_000,
    elapsed: () => (t += 1000),
    onProgress: (p) => progress.push(p),
  });
  assert.deepEqual(record.failedSources, ["Claude Code sessions"]);
  assert.deepEqual(record.readSources, ["Git repositories"]);
  assert.deepEqual(record.overran, [{ source: "Claude Code sessions", file: "~/.claude/projects/-fixture-member-code-slow/c0000000-0000-4000-8000-000000000001.jsonl" }]);
  assert.match(record.failures[0]!, /^Claude Code sessions: past its share of the deadline while reading ~\/\.claude\/projects\//);
  assert.deepEqual(
    record.lines.map((l) => l.replace(/ [0-9a-f]{12}: /, " <sha>: ")),
    ["commit: fetcher <sha>: Add a retry to the fetcher"],
  );
  assert.equal(record.ends["source:claude-code"], undefined, "an abandoned source does not move");
  assert.ok(progress.some((p) => p.source === "Claude Code sessions" && p.file?.endsWith(".jsonl") === true));
  assert.ok(progress.some((p) => p.source === "Git repositories"));
});

// Judging a project's paths (DIG-295): the reader once listed every enclosing folder of a project
// started inside a system temp root, and every child of each, and sat in that for the night.
// Every judging test but the slow-log one passes the fixture's `home` (an ancestor of its folder),
// which bounds the walk, so none lists the real temp folder above it. The slow-log test goes through
// sessionsSince, which reads the real disk, and so names a project that decodes to nothing.

const CAP = 50;

/** A folder to build a projects directory in, with one transcript in the project directory `name`. */
function judged(label: string, name: string): { root: string; projects: string; file: string; dir: string } {
  const root = join(home, label);
  const projects = join(root, "projects");
  const dir = join(projects, name);
  mkdirSync(dir, { recursive: true });
  const file = join(dir, "s.jsonl");
  writeFileSync(file, jsonl([user("A prompt", iso(NOW))]));
  return { root, projects, file, dir };
}

const touch = (p: string) => {
  mkdirSync(join(p, ".."), { recursive: true });
  writeFileSync(p, "");
};

test("a project under a temp root is judged by itself and its repository, and the folders above the root are never read (DIG-295)", async () => {
  const { root, projects, file, dir } = judged("temp-root", "-above-tmp-work-app");
  touch(join(root, "above", "main.beancount"));
  mkdirSync(join(root, "above", "tmp", "work", "app"), { recursive: true });
  const off: { tempRoots: string[] } = { tempRoots: [] };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, off), [], "without the root, the books above mark it");
  rmSync(join(dir, FINANCIAL_MARK));
  const on = { tempRoots: [join(root, "above", "tmp")] };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, on), [file]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

/** A folder with more entries than the cap, each a directory, named `<prefix>NNNNN`. */
const crowd = (dir: string, prefix = "d"): void => {
  for (let n = 0; n <= CAP; n++) mkdirSync(join(dir, `${prefix}${String(n).padStart(5, "0")}`), { recursive: true });
};

/** More directories than the cap whose encoded name is `<head>-<tail>`, each spelled differently. */
const lookAlikes = (dir: string, head: string, tail: string): void => {
  for (let n = 0; n <= CAP; n++) mkdirSync(join(dir, `${head}${String.fromCharCode(0x4e00 + n)}${tail}`), { recursive: true });
};

test("a folder past the listing cap cannot be judged, so the project is skipped unjudged with no verdict kept, and the reading finishes (DIG-413)", async () => {
  // Decoding -work-app lists only root and work, both small. The cap is met by the one-level-down
  // check of work, which lists its child big, and the books in zz, after big, are never reached.
  const { root, projects, dir } = judged("cap-judged", "-work-app");
  mkdirSync(join(root, "work", "app"), { recursive: true });
  crowd(join(root, "work", "big"));
  const capped: Array<[string, string, number]> = [];
  const off = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (d: string, f: string, m: number) => capped.push([d, f, m]) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, off), [], "past the cap, the skip fails closed");
  assert.deepEqual(capped, [[dir, join(root, "work", "big"), CAP]], "the folder that gave up is reported with the cap");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false, "an unjudged project keeps no verdict");
  capped.length = 0;
  touch(join(root, "work", "zz", "main.beancount"));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, { tempRoots: [], maxJudgedEntries: CAP + 10 }), [], "under the cap the books below are seen");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true, "and that verdict is kept");
  assert.equal(capped.length, 0);
});

test("a sibling past the cap does not hide books in another sibling: the verdict is financial and kept (DIG-413)", async () => {
  const { root, projects, dir } = judged("cap-sibling", "-work-app");
  mkdirSync(join(root, "work", "app"), { recursive: true });
  crowd(join(root, "work", "big"));
  touch(join(root, "work", "zz", "main.beancount"));
  const capped: string[] = [];
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d, f) => capped.push(f) }), []);
  assert.equal(capped.length, 0, "books seen on another child are a verdict, not a cap");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
});

test("a project whose existing verdict meets a capped folder keeps the mark and is still skipped (DIG-413)", async () => {
  const { root, projects, dir } = judged("cap-mark", "-proj");
  crowd(join(root, "proj"), "y");
  writeFileSync(join(dir, FINANCIAL_MARK), "kept\n");
  const capped: string[] = [];
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d, f) => capped.push(f) }), []);
  assert.equal(readFileSync(join(dir, FINANCIAL_MARK), "utf8"), "kept\n", "the mark is left alone, not forgotten");
  assert.deepEqual(capped, [join(root, "proj")], "every path is there, so the mark could not be told stale: the cap is reported");
});

test("a stale mark with its path gone skips the project on the mark, whatever the cap, and is not reported as capped (DIG-413)", async () => {
  // The name decodes to nothing and the one path a transcript names is gone, under a folder past the cap.
  const { root, projects, dir } = judged("cap-stale", "-nowhere");
  crowd(join(root, "proj"), "y");
  writeFileSync(join(dir, "t.jsonl"), jsonl([{ ...user("A prompt", iso(NOW)), cwd: join(root, "proj", "gone") }]));
  writeFileSync(join(dir, FINANCIAL_MARK), "kept\n");
  const told: Array<[string, string]> = [];
  const capped: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d: string, f: string) => capped.push(f), onSkipped: (d: string, r: string) => told.push([d, r]) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), []);
  assert.equal(readFileSync(join(dir, FINANCIAL_MARK), "utf8"), "kept\n");
  assert.equal(capped.length, 0, "skipped on its mark, not for the cap");
  assert.equal(told.length, 0);
  // With no mark the same project cannot be judged, and is skipped for the cap.
  rmSync(join(dir, FINANCIAL_MARK));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), []);
  assert.deepEqual(capped, [join(root, "proj")]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("a project path with more entries than the cap at its own top level is skipped unjudged, with the books at the top unseen (DIG-413)", async () => {
  // The name decodes against the root alone, so the cap is met judging the path itself, not decoding it.
  const { root, projects, dir } = judged("cap-top", "-proj");
  touch(join(root, "proj", "main.beancount"));
  crowd(join(root, "proj"), "y");
  const capped: string[] = [];
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d, f) => capped.push(f) }), [], "the ledger above the cap is never leaked");
  assert.deepEqual(capped, [join(root, "proj")]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("a folder past the cap beside a project's enclosing folder caps the one-level-down check, and books on another path are still a verdict (DIG-413)", async () => {
  // Decoding -g-a-app lists root, g and g/a, all small; g/big is listed only one level down from g.
  const { root, projects, dir } = judged("cap-beside", "-g-a-app");
  mkdirSync(join(root, "g", "a", "app"), { recursive: true });
  crowd(join(root, "g", "big"), "z");
  const capped: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), []);
  assert.deepEqual(capped, [join(root, "g", "big")], "the sibling whose listing gave up");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
  // A second path of the same project, from a transcript's cwd, holds books: the verdict is real and kept.
  writeFileSync(join(dir, "t.jsonl"), jsonl([{ ...user("Another prompt", iso(NOW)), cwd: join(root, "books") }]));
  touch(join(root, "books", "main.beancount"));
  capped.length = 0;
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), []);
  assert.equal(capped.length, 0, "books seen on another path are a verdict, not a cap");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
});

test("a level of the root with more entries than the cap still decodes, streamed for the children that can match (DIG-413)", async () => {
  const { root, projects, dir } = judged("cap-decode", "-home-books");
  touch(join(root, "home", "books", "main.beancount"));
  crowd(root, "x");
  const capped: string[] = [];
  // home itself is the boundary: only its own top level is listed, so the root is listed by the decoding alone.
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, join(root, "home"), undefined, opts), [], "decoded past the cap, the books mark it");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
  assert.equal(capped.length, 0);
});

test("a level whose matching children pass the cap cannot be decoded, but a transcript's own path still is judged (DIG-413)", async () => {
  const { root, projects, dir } = judged("cap-matches", "-a-b-c");
  lookAlikes(join(root, "a"), "b", "c");
  const capped: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "no branch resolved");
  assert.deepEqual(capped, [join(root, "a")]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
  writeFileSync(join(dir, "t.jsonl"), jsonl([{ ...user("Another prompt", iso(NOW)), cwd: join(root, "books") }]));
  touch(join(root, "books", "main.beancount"));
  capped.length = 0;
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), []);
  assert.equal(capped.length, 0, "the decoding gave up, the cwd path held books");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
  // A project with no transcript in the window is noted, not read; past the cap it is left unnoted, and not reported either.
  const quiet = judged("cap-matches-quiet", "-a-b-c");
  lookAlikes(join(quiet.root, "a"), "b", "c");
  capped.length = 0;
  assert.deepEqual(await sessionFiles(quiet.projects, quiet.root, Date.now() + 60_000, home, undefined, opts), []);
  assert.equal(capped.length, 0);
  assert.equal(existsSync(join(quiet.dir, FINANCIAL_MARK)), false);
});

test("one decoding branch past the cap does not end the others, but their holding no books is no verdict (DIG-413, ISS-80253)", async () => {
  // -a-b-c is a/b/c or a-b/c: the first branch gives up, the second is a real project directory.
  const { root, projects, file, dir } = judged("cap-branch", "-a-b-c");
  lookAlikes(join(root, "a"), "b", "c");
  mkdirSync(join(root, "a-b", "c"), { recursive: true });
  const capped: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "with no cwd the branch given up may be the project");
  assert.deepEqual(capped, [join(root, "a")]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
  // A transcript naming where it was started covers the branch given up: the project is read.
  writeFileSync(file, jsonl([{ ...user("A prompt", iso(NOW)), cwd: join(root, "a-b", "c") }]));
  capped.length = 0;
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [file], "the sibling branch resolved, and holds no books");
  assert.equal(capped.length, 0);
  touch(join(root, "a-b", "c", "main.beancount"));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "and its books are seen");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
  // With the books gone the mark is kept, since the branch given up may hold the books it was written for.
  rmSync(join(root, "a-b", "c", "main.beancount"));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "the mark still skips it");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true, "and is not forgotten");
});

test("books on a branch past the streaming ceiling beside a clean look-alike keep the mark and the skip (ISS-80253)", async () => {
  // -a-b-c is a/b/c, which holds a ledger under a/b past the ceiling, or the clean look-alike a-b/c.
  const { root, projects, dir } = judged("cap-ceiling-books", "-a-b-c");
  touch(join(root, "a", "b", "c", "main.ledger"));
  for (let n = 0; n < 25; n++) mkdirSync(join(root, "a", "b", `d${n}`), { recursive: true });
  mkdirSync(join(root, "a-b", "c"), { recursive: true });
  writeFileSync(join(dir, FINANCIAL_MARK), "kept\n");
  const capped: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: 5, maxStreamedEntries: 20, onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "the project is not read");
  assert.equal(readFileSync(join(dir, FINANCIAL_MARK), "utf8"), "kept\n", "and its mark is left as it is");
  assert.deepEqual(capped, [join(root, "a", "b")], "the branch given up is reported");
  rmSync(join(dir, FINANCIAL_MARK));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "unmarked, it is still not read");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false, "and no verdict is kept");
});

test("a folder past the cap is streamed once per reading, whatever names reach it (ISS-80253)", async () => {
  const { root, projects } = judged("stream-once", "-big-one");
  for (const n of ["-big-two", "-big-three-four"]) {
    mkdirSync(join(projects, n), { recursive: true });
    writeFileSync(join(projects, n, "s.jsonl"), jsonl([user("Another prompt", iso(NOW))]));
  }
  crowd(join(root, "big"), "x");
  for (const c of ["one", "two", "three"]) mkdirSync(join(root, "big", c, "four"), { recursive: true });
  const lists: string[] = [];
  const opts = { tempRoots: [], maxJudgedEntries: CAP, onListing: (d: string) => void lists.push(d) };
  assert.equal((await sessionFiles(projects, root, 0, join(root, "big"), undefined, opts)).length, 3, "every project decodes, and is read");
  assert.equal(lists.filter((d) => d === join(root, "big")).length, 2, "listed to the cap once and streamed once, for all three");
});

test("one reading of several paths tells of a capped folder once (ISS-80253)", async () => {
  const a = judged("told-once-a", "-etc");
  const b = judged("told-once-b", "-etc");
  const logged: string[] = [];
  await sessionsSince([a.projects, b.projects], 0, Infinity, { log: (l) => logged.push(l), maxJudgedEntries: 0 });
  assert.deepEqual(logged, [`judging ${a.dir} gave up: / has more than 0 entries, the project is not read this run`, "skipped 2 transcripts before reading, 2 left unjudged past the listing cap"]);
});

test("decoding never lists a temp root, and a look-alike branch beside it still resolves (DIG-413)", async () => {
  // The name -tmp-scratch-x reads as tmp/scratch/x or tmp-scratch/x. tmp is the temp root, past the cap.
  const { root, projects, file, dir } = judged("cap-rival", "-tmp-scratch-x");
  crowd(join(root, "tmp"), "t");
  mkdirSync(join(root, "tmp-scratch", "x"), { recursive: true });
  const lists: string[] = [];
  const capped: string[] = [];
  const opts = { tempRoots: [join(root, "tmp")], maxJudgedEntries: CAP, onListing: (d: string) => void lists.push(d), onCappedJudgement: (_d: string, f: string) => capped.push(f) };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [file]);
  assert.equal(lists.includes(join(root, "tmp")), false, "the temp root was never listed");
  assert.ok(lists.includes(root));
  assert.equal(capped.length, 0);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("a folder past the streaming ceiling cannot be decoded, is streamed once, and counts every project that reaches it (DIG-413)", async () => {
  const { root, projects, dir } = judged("cap-ceiling", "-home-books");
  const other = join(projects, "-home-other");
  mkdirSync(other, { recursive: true });
  writeFileSync(join(other, "s.jsonl"), jsonl([user("Another prompt", iso(NOW))]));
  touch(join(root, "home", "books", "main.beancount"));
  crowd(root, "x");
  crowd(root, "y");
  const lists: string[] = [];
  const told: string[] = [];
  const capped: string[] = [];
  const opts = {
    tempRoots: [],
    maxJudgedEntries: CAP,
    maxStreamedEntries: CAP + 20,
    onListing: (d: string) => void lists.push(d),
    onSkipped: (d: string, r: string) => void told.push(`${d} ${r}`),
    onCappedJudgement: (_d: string, f: string) => void capped.push(f),
  };
  assert.deepEqual(await sessionFiles(projects, root, 0, join(root, "home"), undefined, opts), [], "neither project is read");
  assert.equal(lists.filter((d) => d === root).length, 2, "the root is listed to the cap once and streamed once, for both projects");
  assert.equal(told.length, 2, "both are counted");
  assert.deepEqual(capped, [root], "the folder is reported once");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

/** A folder for tests that decode under it, as the root the caller gives the reader, outside the system temp folder, which may be huge. */
function realRoot(label: string): { base: string; done: () => void } {
  const base = mkdtempSync(join(import.meta.dirname, `.tmp-${label}-`));
  return { base, done: () => rmSync(base, { recursive: true, force: true }) };
}

/** A projects directory under `home` holding one transcript, named for the encoded path of `project`. */
function projectFor(home: string, project: string): { projects: string; dir: string } {
  const projects = join(home, ".claude", "projects");
  const dir = join(projects, project.replace(/[^a-zA-Z0-9]/g, "-"));
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "s.jsonl"), jsonl([user("A prompt", iso(NOW))]));
  return { projects, dir };
}

test("a temp folder that is the home directory or encloses it is no temp root for decoding: the project under it is judged (DIG-413)", async () => {
  const { base, done } = realRoot("guard");
  const old = process.env.TMPDIR;
  try {
    const h = join(base, "h");
    touch(join(h, "proj", "main.beancount"));
    const { projects, dir } = projectFor(h, join(h, "proj"));
    for (const tmp of [h, base]) {
      process.env.TMPDIR = tmp;
      rmSync(join(dir, FINANCIAL_MARK), { force: true });
      const sessions = await sessionsSince(projects, 0, Infinity, { home: h, root: base, log: () => undefined });
      assert.equal(sessions.length, 0, `with TMPDIR ${tmp === h ? "the home" : "above it"} the ledger in the project's own folder is seen`);
      assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
    }
  } finally {
    if (old === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = old;
    done();
  }
});

test("decoding never lists the system temp folder (from TMPDIR by default), whatever temp roots were chosen (DIG-413)", async () => {
  const { base, done } = realRoot("sysprune");
  const old = process.env.TMPDIR;
  try {
    const h = join(base, "h");
    const t = join(base, "t");
    touch(join(t, "proj", "main.beancount"));
    mkdirSync(h, { recursive: true });
    const { projects, dir } = projectFor(h, join(t, "proj"));
    process.env.TMPDIR = t;
    // The caller's own roots are none, yet the project under the system temp folder is not decoded, so not judged and read.
    // The system temp roots are left to their default, derived from TMPDIR, as in the product.
    const sessions = await sessionsSince(projects, 0, Infinity, { home: h, root: base, tempRoots: [], log: () => undefined });
    assert.equal(sessions.length, 1);
    assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
    // Away from the system temp folder the same layout decodes and its ledger is seen.
    process.env.TMPDIR = join(base, "elsewhere");
    const away = { home: h, root: base, tempRoots: [], log: () => undefined };
    assert.equal((await sessionsSince(projects, 0, Infinity, away)).length, 0);
    assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
  } finally {
    if (old === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = old;
    done();
  }
});

test("two projects reaching one capped folder list it once, are both skipped, and the folder is reported once (DIG-413)", async () => {
  // Both decode to g/a and g/b, small. Judging each lists g's children one level down, and g/big is past the cap.
  const { root, projects, dir } = judged("cap-memo", "-g-a");
  const other = join(projects, "-g-b");
  mkdirSync(other, { recursive: true });
  writeFileSync(join(other, "s.jsonl"), jsonl([user("Another prompt", iso(NOW))]));
  mkdirSync(join(root, "g", "a"), { recursive: true });
  mkdirSync(join(root, "g", "b"), { recursive: true });
  crowd(join(root, "g", "big"), "z");
  const lists = new Map<string, number>();
  const capped: Array<[string, string]> = [];
  const told: Array<[string, string, number]> = [];
  const opts = {
    tempRoots: [],
    maxJudgedEntries: CAP,
    onListing: (d: string) => void lists.set(d, (lists.get(d) ?? 0) + 1),
    onCappedJudgement: (d: string, f: string) => capped.push([d, f]),
    onSkipped: (d: string, r: string, n: number) => told.push([d, r, n]),
  };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, opts), [], "both projects are skipped");
  assert.equal(lists.get(join(root, "g", "big")), 1, "the capped folder is not listed again");
  assert.equal(lists.get(join(root, "g")), 1);
  assert.equal(capped.length, 1, "and is reported once, with the first project judged");
  assert.equal(capped[0]![1], join(root, "g", "big"));
  assert.deepEqual(told.map((t) => t.slice(1)), [["capped", 1], ["capped", 1]], "every project dropped is counted");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)) || existsSync(join(other, FINANCIAL_MARK)), false, "no verdict of any kind came out of the memo");
});

test("the skipped line counts projects left unjudged past the cap (DIG-413)", () => {
  assert.equal(skippedLine({ factory: 0, temp: 0, capped: 0, unreadable: 0, slow: 0, protected: 0 }), undefined);
  assert.equal(skippedLine({ factory: 0, temp: 0, capped: 2, unreadable: 0, slow: 0, protected: 0 }), "skipped 2 transcripts before reading, 2 left unjudged past the listing cap");
  assert.equal(skippedLine({ factory: 1, temp: 2, capped: 1, unreadable: 0, slow: 0, protected: 0 }), "skipped 4 transcripts before reading, 1 under the factory's directory, 2 under a temp root, 1 left unjudged past the listing cap");
});

test("a capped judgement goes to the log option with the skipped count, and to stderr only without one (DIG-413)", async () => {
  // /etc is a real folder in the root: a cap of none makes the decoding of -etc give up listing the real root.
  const { projects, dir } = judged("cap-log", "-etc");
  const old = console.error;
  const errors: string[] = [];
  console.error = (...a: unknown[]) => void errors.push(a.join(" "));
  try {
    const logged: string[] = [];
    await sessionsSince(projects, 0, Infinity, { log: (l) => logged.push(l), maxJudgedEntries: 0 });
    assert.equal(errors.length, 0);
    assert.deepEqual(logged, [`judging ${dir} gave up: / has more than 0 entries, the project is not read this run`, "skipped 1 transcript before reading, 1 left unjudged past the listing cap"]);
    await sessionsSince(projects, 0, Infinity, { maxJudgedEntries: 0 });
    assert.ok(errors.some((l) => l.startsWith("digestif: judging ") && l.includes("gave up")), errors.join("|"));
  } finally {
    console.error = old;
  }
});

test("only a project started under a chosen folder is read: one elsewhere is never listed, judged or counted (DIG-512)", async () => {
  const { root, projects, file } = judged("folders", "-code-app");
  mkdirSync(join(root, "code", "app"), { recursive: true });
  const desktop = join(root, "Desktop");
  mkdirSync(join(desktop, "projects", "cards"), { recursive: true });
  const elsewhere = join(projects, "-Desktop-projects-cards");
  mkdirSync(elsewhere, { recursive: true });
  writeFileSync(join(elsewhere, "s.jsonl"), jsonl([user("Pay the card", iso(NOW))]));
  const listed: string[] = [];
  const skipped: string[] = [];
  const watch = { tempRoots: [], onListing: (d: string) => void listed.push(d), onSkipped: (d: string) => void skipped.push(d) };
  const locked = process.getuid?.() !== 0;
  if (locked) chmodSync(desktop, 0o000);
  try {
    if (locked) {
      await sessionFiles(projects, root, 0, home, undefined, watch);
      assert.deepEqual(skipped, [elsewhere], "with every folder read, the locked Desktop leaves its project unjudged");
    }
    listed.length = 0;
    skipped.length = 0;
    const chosen = { ...watch, folders: ["/code"] };
    assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, chosen), [file]);
    assert.deepEqual(skipped, [], "a project outside the chosen folders is not counted as skipped");
    assert.equal(listed.some((d) => d === desktop || d.startsWith(desktop + "/")), false, "nothing under the Desktop is listed");
  } finally {
    chmodSync(desktop, 0o700);
  }
});

test("a project under a chosen folder whose transcript was started in an unchosen protected folder is left unjudged, the folder never opened (DIG-629)", async () => {
  const root = join(home, "cwd-protected");
  const projects = join(root, "projects");
  const dir = join(projects, "-code-app");
  mkdirSync(dir, { recursive: true });
  mkdirSync(join(root, "code", "app"), { recursive: true });
  // The member's home is the root here, so a chosen folder names the same path a cwd does.
  const desktop = join(root, "Desktop");
  const inside = join(desktop, "projects", "app");
  mkdirSync(inside, { recursive: true });
  const file = join(dir, "s.jsonl");
  writeFileSync(file, jsonl([{ ...user("A prompt", iso(NOW)), cwd: inside }]));
  const listed: string[] = [];
  const skipped: [string, string][] = [];
  const watch = { tempRoots: [], onListing: (d: string) => void listed.push(d), onSkipped: (d: string, r: string) => void skipped.push([d, r]) };
  const onDesktop = (): boolean => listed.some((d) => d === desktop || d.startsWith(desktop + "/"));
  assert.deepEqual(await sessionFiles(projects, root, 0, root, undefined, { ...watch, folders: ["/code"] }), [], "the project is not read");
  assert.deepEqual(skipped, [[dir, "protected"]], "it is skipped unjudged");
  assert.equal(onDesktop(), false, "nothing under the Desktop is listed");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false, "and no verdict is kept");
  listed.length = 0;
  skipped.length = 0;
  assert.deepEqual(await sessionFiles(projects, root, 0, root, undefined, { ...watch, folders: ["/code", "/Desktop/projects"] }), [file], "a chosen folder inside the Desktop judges and reads it");
  assert.deepEqual(skipped, []);
  assert.equal(skippedLine({ factory: 0, temp: 0, capped: 0, unreadable: 0, slow: 0, protected: 1 }), "skipped 1 transcript before reading, 1 left unjudged for a start folder inside a protected folder no chosen folder is in");
});

test("a folder beside a chosen one whose encoded path begins with it keeps its own projects (DIG-512)", async () => {
  const parent = join(home, "rivals");
  for (const d of ["code", "code-review", "ai"]) mkdirSync(join(parent, d), { recursive: true });
  const enc = (p: string): string => join(parent, p).replace(/[^a-zA-Z0-9]/g, "-");
  const reads = await folderFilter([join(parent, "code"), join(parent, "ai") + "/"], async (d) => (await import("node:fs/promises")).readdir(d));
  assert.equal(reads(enc("code")), true);
  assert.equal(reads(enc("code/app")), true);
  assert.equal(reads(enc("ai")), true);
  assert.equal(reads(enc("code-review")), false, "the look-alike beside it is not chosen");
  assert.equal(reads(enc("aim")), false);
  assert.equal(reads(enc("Desktop/projects")), false);
  const both = await folderFilter([join(parent, "code"), join(parent, "code-review")], async (d) => (await import("node:fs/promises")).readdir(d));
  assert.equal(both(enc("code-review/x")), true, "a look-alike chosen too is read");
});

test("a look-alike above a chosen folder is a rival, and one folder's rival never vetoes another chosen folder (DIG-674)", async () => {
  const parent = join(home, "rivals-deep");
  for (const d of ["work/code", "work-code", "code/alpha", "code-review/client", "plain/x-y", "plain-x/y", "locked"]) mkdirSync(join(parent, d), { recursive: true });
  const enc = (p: string): string => join(parent, p).replace(/[^a-zA-Z0-9]/g, "-");
  const list = async (d: string): Promise<string[]> => (await import("node:fs/promises")).readdir(d);
  const work = await folderFilter([join(parent, "work/code")], list);
  assert.equal(work(enc("work/code")), false, "work-code encodes the same");
  assert.equal(work(enc("work-code/app")), false, "a session in work-code is not read through work/code");
  const plain = await folderFilter([join(parent, "plain-x/y")], list);
  assert.equal(plain(enc("plain-x/y")), false, "plain/x-y encodes the same");
  const clear = await folderFilter([join(parent, "code/alpha")], list);
  assert.equal(clear(enc("code/alpha/sub")), true, "a chosen folder with no look-alike is read");
  const nested = await folderFilter([join(parent, "code"), join(parent, "code-review/client")], list);
  assert.equal(nested(enc("code-review/client")), true, "a chosen folder beneath code's rival is read");
  assert.equal(nested(enc("code-review/client/app")), true);
  assert.equal(nested(enc("code-review")), false, "the rival itself is not chosen");
  assert.equal(nested(enc("code/alpha")), true);
  const kept = await folderFilter([join(parent, "locked-x")], list, (d) => d === join(parent, "locked"));
  assert.equal(kept(enc("locked-x")), false, "a folder that must not be listed may hold the name, so it is not read");
});

test("a project named exactly for a temp root is skipped without listing it (DIG-295)", async () => {
  const { root, projects, file, dir } = judged("named-root", "-private-tmp-claude-503");
  touch(join(root, "private", "tmp", "claude-503", "main.beancount"));
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, { tempRoots: [] }), [], "listed, the books in it mark the project");
  rmSync(join(dir, FINANCIAL_MARK));
  const on = { tempRoots: [join(root, "private", "tmp", "claude-503")] };
  assert.deepEqual(await sessionFiles(projects, root, 0, home, undefined, on), [file], "named for the root, it is not listed");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("idle projects side by side are judged off one listing of each folder, and the idle one with books is still marked (ISS-65357)", async () => {
  const { root, projects, file } = judged("idle-many", "-ai-live-app");
  mkdirSync(join(root, "ai", "live", "app"), { recursive: true });
  const idle = (n: number) => join(projects, `-ai-i${n}-repo`);
  for (let n = 0; n < 40; n++) {
    mkdirSync(join(root, "ai", `i${n}`, "repo", ".git"), { recursive: true });
    mkdirSync(idle(n), { recursive: true });
    const old = join(idle(n), "s.jsonl");
    writeFileSync(old, jsonl([user("An old prompt", iso(NOW - 30 * 86_400_000))]));
    utimesSync(old, new Date(NOW - 30 * 86_400_000), new Date(NOW - 30 * 86_400_000));
  }
  touch(join(root, "ai", "i7", "repo", "main.beancount"));
  const lists = new Map<string, number>();
  const options = { tempRoots: [], onListing: (d: string) => void lists.set(d, (lists.get(d) ?? 0) + 1) };
  assert.deepEqual(await sessionFiles(projects, root, SINCE, root, undefined, options), [file]);
  assert.deepEqual([...lists].filter(([, n]) => n > 1), [], "no folder is listed twice in one reading");
  assert.equal(lists.get(join(root, "ai")), 1);
  assert.equal(existsSync(join(idle(7), FINANCIAL_MARK)), true, "the idle project with books keeps its verdict");
  assert.equal(existsSync(join(idle(8), FINANCIAL_MARK)), false);
});

test("a budget spent while judging stops it naming the project directory (DIG-295)", async () => {
  const { root, projects, dir } = judged("budget-judged", "-code-app");
  mkdirSync(join(root, "code", "app"), { recursive: true });
  let calls = 0;
  await assert.rejects(
    sessionFiles(projects, root, 0, home, { spent: () => ++calls > 1 }, { tempRoots: [] }),
    (e: unknown) => e instanceof ReadingOverran && e.file === dir,
  );
});

test("a judgement slower than the threshold is reported with its directory and time (DIG-295)", async () => {
  const { root, projects, dir } = judged("slow-judged", "-code-app");
  mkdirSync(join(root, "code", "app"), { recursive: true });
  const told: Array<[string, number]> = [];
  let t = 0;
  const options = { tempRoots: [], clock: () => (t += 5000), onSlowJudgement: (d: string, ms: number) => told.push([d, ms]) };
  await sessionFiles(projects, root, 0, home, undefined, options);
  // The listings judging makes read the same clock, so the time is a whole number of its steps.
  assert.equal(told.length, 1);
  const [d, ms] = told[0]!;
  assert.equal(d, dir);
  assert.ok(ms >= 5000 && ms % 5000 === 0, `${ms}`);
  told.length = 0;
  await sessionFiles(projects, root, 0, home, undefined, { ...options, slowJudgementMs: ms });
  assert.deepEqual(told, [], "a judgement no slower than the threshold is not reported");
});

test("a slow judgement goes to the log option, and to stderr only without one (DIG-295)", async () => {
  const nowhere = `digestif-test-${randomBytes(6).toString("hex")}-nowhere`;
  const { projects } = judged("slow-log", `-${nowhere}`);
  const old = [Date.now, console.error] as const;
  const errors: string[] = [];
  console.error = (...a: unknown[]) => void errors.push(a.join(" "));
  let t = 0;
  Date.now = () => (t += 5000);
  try {
    const logged: string[] = [];
    // sessionsSince judges the projects directory with the real home; its project directory holds a transcript, so the judging runs.
    await sessionsSince(projects, 0, Infinity, { log: (l) => logged.push(l), clock: () => 0 });
    assert.equal(errors.length, 0);
    assert.ok(logged.some((l) => /^judging .*-nowhere took \d+ ms$/.test(l)), logged.join("|"));
    await sessionsSince(projects, 0, Infinity, {});
    assert.ok(errors.some((l) => l.startsWith("digestif: judging ")), errors.join("|"));
  } finally {
    Date.now = old[0];
    console.error = old[1];
  }
});

test("a transcript last modified before the window is never opened (ISS-65288)", { timeout: 20_000 }, async () => {
  // Every transcript outside the window is a named pipe. A reader that opened one, for its prompts or
  // its cwd, would block on it: a watcher sees the reader waiting there, records it, and lets the read
  // go on (an open for writing that does not wait succeeds only while a reader holds the pipe). One
  // pipe inside the window must be seen opened, so a listing that dropped every pipe could not pass
  // this vacuously (ISS-66124).
  const nowhere = `digestif-test-${randomBytes(6).toString("hex")}-factory`;
  const projects = join(home, "factory", ".claude", "projects");
  const before = new Date(SINCE - 86_400_000);
  const all: string[] = [];
  const pipes = (dir: string, n: number): void => {
    mkdirSync(dir, { recursive: true });
    for (let i = 0; i < n; i++) {
      const p = join(dir, `old-${i}.jsonl`);
      execFileSync("mkfifo", [p]);
      utimesSync(p, before, before);
      all.push(p);
    }
  };
  const active = join(projects, `-${nowhere}-active`);
  pipes(active, 20);
  for (let n = 0; n < 5; n++) pipes(join(projects, `-${nowhere}-idle-${n}`), 4);
  // The filter is mtimeMs >= since: a millisecond before it is outside the window, since itself is inside.
  const justBefore = join(active, "since-1.jsonl");
  execFileSync("mkfifo", [justBefore]);
  utimesSync(justBefore, new Date(SINCE - 1), new Date(SINCE - 1));
  all.push(justBefore);
  const atSince = join(active, "since.jsonl");
  writeFileSync(atSince, jsonl([user("A prompt before the window", iso(SINCE - 3_600_000))]));
  utimesSync(atSince, new Date(SINCE), new Date(SINCE));
  const live = join(active, "live.jsonl");
  execFileSync("mkfifo", [live]);
  utimesSync(live, new Date(NOW), new Date(NOW));
  const file = join(active, "new.jsonl");
  writeFileSync(file, jsonl([user("Ship the agent factory", iso(NOW - 3_600_000))]));
  utimesSync(file, new Date(NOW), new Date(NOW));
  // A live transcript over the cap: only its last maxBytes and its first megabyte, for the title, are read.
  const big = join(active, "big.jsonl");
  const fd = openSync(big, "w");
  writeSync(fd, jsonl([{ type: "ai-title", aiTitle: "Keep the factory running", sessionId: "b" }]));
  const filler = JSON.stringify(assistant("y".repeat(64 * 1024), iso(NOW - 6 * 86_400_000))) + "\n";
  for (let n = 0; n < 8 * MB; n += Buffer.byteLength(filler)) writeSync(fd, filler);
  writeSync(fd, jsonl([user("Drain the factory queue", iso(NOW - 3_600_000))]));
  closeSync(fd);
  utimesSync(big, new Date(NOW), new Date(NOW));
  const maxBytes = 256 * 1024;
  const opened = new Set<string>();
  const watcher = setInterval(() => {
    for (const p of [...all, live]) {
      try {
        closeSync(openSync(p, constants.O_WRONLY | constants.O_NONBLOCK));
        opened.add(p);
      } catch {
        continue;
      }
    }
  }, 10);
  let bigBytes = 0;
  // Progress counts the source's bytes; the transcripts read before the big one (oldest first) are subtracted.
  let bigFrom: number | undefined;
  try {
    assert.deepEqual(await sessionFiles(projects, "/", SINCE, home, undefined, { tempRoots: [] }), [big, live, file, atSince]);
    const sessions = await sessionsSince(projects, SINCE, NOW, {
      maxBytes,
      onProgress: (p) => {
        if (p.file !== big) return;
        bigFrom ??= p.bytes;
        bigBytes = Math.max(bigBytes, p.bytes - bigFrom);
      },
    });
    assert.deepEqual(
      sessions.map((s) => [s.file, s.title]),
      [
        [big, "Keep the factory running"],
        [file, "Ship the agent factory"],
      ],
    );
    let read = 0;
    const transcript = await readTranscript(big, { maxBytes, onBytes: (n) => (read = Math.max(read, n)) });
    // The tail is read from the byte before it, so a tail that begins on a line's first byte keeps that line.
    assert.ok(transcript.bytesRead <= maxBytes + 1, `${transcript.bytesRead}`);
    assert.ok(read <= maxBytes + 1 + MB, `${read}`);
    assert.ok(bigBytes <= maxBytes + 1 + MB, `${bigBytes}`);
  } finally {
    clearInterval(watcher);
  }
  assert.deepEqual([...opened], [live]);
});

/** A folder the member cannot open, restored afterwards so the fixtures can be removed. */
async function locked<T>(dir: string, run: () => Promise<T>): Promise<T> {
  chmodSync(dir, 0o000);
  try {
    return await run();
  } finally {
    chmodSync(dir, 0o755);
  }
}

const asRoot = process.getuid?.() === 0;

interface Told {
  skipped: string[];
  unread: Array<[string, string]>;
}

const unreadable = (): { opts: Record<string, unknown>; told: Told } => {
  const told: Told = { skipped: [], unread: [] };
  return {
    told,
    opts: {
      tempRoots: [],
      onSkipped: (_d: string, r: string) => void told.skipped.push(r),
      onUnreadableJudgement: (_d: string, f: string, why: string) => void told.unread.push([f, why]),
    },
  };
};

test("a project folder that cannot be opened cannot be judged: skipped, no mark, an existing mark kept (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects, dir } = judged("unreadable-judging", "-work-app");
  const app = join(root, "work", "app");
  mkdirSync(app, { recursive: true });
  const { opts, told } = unreadable();
  await locked(app, async () => {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0, "not read");
    assert.deepEqual(told.skipped, ["unreadable"]);
    assert.equal(told.unread.length, 1);
    assert.equal(told.unread[0]![0], app);
    assert.equal(told.unread[0]![1], "EACCES");
    assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false, "no verdict kept");
    writeFileSync(join(dir, FINANCIAL_MARK), "x\n");
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
    assert.equal(readFileSync(join(dir, FINANCIAL_MARK), "utf8"), "x\n", "the mark is left as it is");
  });
  rmSync(join(dir, FINANCIAL_MARK));
  assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 1, "readable again, no books: read");
});

test("a folder that cannot be opened while decoding a project's name cannot be judged either (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects, dir } = judged("unreadable-decode", "-work-app");
  mkdirSync(join(root, "work", "app"), { recursive: true });
  const { opts, told } = unreadable();
  const lists: string[] = [];
  opts.onListing = (d: string) => void lists.push(d);
  await locked(join(root, "work"), async () => {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
  });
  assert.deepEqual(told.skipped, ["unreadable"]);
  assert.equal(lists.filter((d) => d === join(root, "work")).length, 1, "the folder is opened once, not again to stream it");
  assert.equal(told.unread[0]![0], join(root, "work"));
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("a sibling that cannot be opened does not hide books in another: financial, marked (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects, dir } = judged("unreadable-sibling", "-work-app");
  mkdirSync(join(root, "work", "app"), { recursive: true });
  mkdirSync(join(root, "work", "locked"), { recursive: true });
  touch(join(root, "work", "zz", "main.beancount"));
  const { opts, told } = unreadable();
  await locked(join(root, "work", "locked"), async () => {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
  });
  assert.deepEqual(told, { skipped: [], unread: [] }, "books are a verdict, not a failure");
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), true);
});

test("a transcript's cwd that cannot be looked at is not gone: skipped, and the mark stays (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects, dir } = judged("unreadable-stat", "-nowhere");
  const vault = join(root, "vault");
  mkdirSync(join(vault, "proj"), { recursive: true });
  writeFileSync(join(dir, "s.jsonl"), jsonl([{ ...user("A prompt", iso(NOW)), cwd: join(vault, "proj") }]));
  writeFileSync(join(dir, FINANCIAL_MARK), "x\n");
  const { opts, told } = unreadable();
  await locked(vault, async () => {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
  });
  assert.deepEqual(told.skipped, ["unreadable"], "a path that is gone would have kept the skip quietly, with nothing told");
  assert.deepEqual(told.unread, [[join(vault, "proj"), "EACCES"]], "the path that could not be looked at is named");
  assert.equal(readFileSync(join(dir, FINANCIAL_MARK), "utf8"), "x\n", "the mark reads byte for byte as it did");
  // Without a mark a path that is gone would have been read as holding no books.
  rmSync(join(dir, FINANCIAL_MARK));
  const again = unreadable();
  await locked(vault, async () => {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, again.opts)).length, 0, "not read");
  });
  assert.deepEqual(again.told.skipped, ["unreadable"]);
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false, "and no verdict is kept");
});

test("the skipped line and the log say which folder could not be read and why (DIG-413)", async () => {
  assert.equal(skippedLine({ factory: 0, temp: 0, capped: 0, unreadable: 2, slow: 0, protected: 0 }), "skipped 2 transcripts before reading, 2 left unjudged for a folder that could not be read");
  assert.equal(skippedLine({ factory: 0, temp: 0, capped: 0, unreadable: 0, slow: 1, protected: 0 }), "skipped 1 transcript before reading, 1 left unjudged for a folder too slow to list");
});

test("an unreadable branch of the decode ends it even when a sibling branch resolves (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects, dir } = judged("unreadable-branch", "-a-b-c");
  mkdirSync(join(root, "a", "b", "c"), { recursive: true });
  mkdirSync(join(root, "a-b", "c"), { recursive: true });
  const control = unreadable();
  assert.equal((await sessionFiles(projects, root, 0, home, undefined, control.opts)).length, 1, "unlocked, both paths decode and hold no books: read");
  assert.deepEqual(control.told, { skipped: [], unread: [] });
  // Traversable but not listable: /a cannot be listed to decode, though /a/b/c is there.
  const { opts, told } = unreadable();
  chmodSync(join(root, "a"), 0o311);
  try {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0, "not judged on /a-b/c alone");
  } finally {
    chmodSync(join(root, "a"), 0o755);
  }
  assert.deepEqual(told.skipped, ["unreadable"]);
  assert.equal(told.unread[0]![0], join(root, "a"));
  assert.equal(existsSync(join(dir, FINANCIAL_MARK)), false);
});

test("a mark that cannot be looked at is not no mark: a project whose path is gone is not read (DIG-413)", async () => {
  const { root, projects, dir } = judged("unreadable-mark", "-nowhere");
  writeFileSync(join(dir, "s.jsonl"), jsonl([{ ...user("A prompt", iso(NOW)), cwd: join(root, "gone") }]));
  const control = unreadable();
  assert.equal((await sessionFiles(projects, root, 0, home, undefined, control.opts)).length, 1, "no mark and the path gone: read");
  // A link to itself cannot be followed: ELOOP, neither absent nor present.
  symlinkSync(FINANCIAL_MARK, join(dir, FINANCIAL_MARK));
  const { opts, told } = unreadable();
  assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
  assert.deepEqual(told.skipped, ["unreadable"]);
  assert.deepEqual(told.unread, [[join(dir, FINANCIAL_MARK), "ELOOP"]]);
  assert.equal(readlinkSync(join(dir, FINANCIAL_MARK)), FINANCIAL_MARK, "the mark is left as it is");
});

test("a cap on one branch does not hide an unreadable one: with a clean branch resolved the project is still unread as unreadable (DIG-413)", { skip: asRoot }, async () => {
  const { root, projects } = judged("unreadable-and-capped", "-a-b-c");
  // Branch "a" is capped, "a-b" cannot be listed, "a-b-c" resolves clean.
  mkdirSync(join(root, "a"), { recursive: true });
  crowd(join(root, "a"));
  mkdirSync(join(root, "a-b", "c"), { recursive: true });
  mkdirSync(join(root, "a-b-c"), { recursive: true });
  const { opts, told } = unreadable();
  opts.maxJudgedEntries = CAP;
  chmodSync(join(root, "a-b"), 0o311);
  try {
    assert.equal((await sessionFiles(projects, root, 0, home, undefined, opts)).length, 0);
  } finally {
    chmodSync(join(root, "a-b"), 0o755);
  }
  assert.deepEqual(told.skipped, ["unreadable"], "unreadable, not capped, and not read on the clean branch");
  assert.equal(told.unread[0]![0], join(root, "a-b"));
});

test("a reading tells the node what it left unjudged: every project, each folder once (ISS-81609)", async () => {
  const a = judged("unjudged-a", "-etc");
  const b = judged("unjudged-b", "-etc");
  const told: Unjudged[] = [];
  await sessionsSince([a.projects, b.projects], 0, Infinity, { log: () => undefined, maxJudgedEntries: 0, onUnjudged: (u) => void told.push(u) });
  assert.deepEqual(told, [{ projects: 2, folders: [{ folder: "/", reason: "too_many" }] }], "both projects, the folder once");
});

test("a folder that refuses to open is told as no access, any other failure as could not be read (ISS-81609)", () => {
  assert.equal(unreadableReason("EACCES"), "no_access");
  assert.equal(unreadableReason("EPERM"), "no_access");
  assert.equal(unreadableReason("EIO"), "could_not_read");
  assert.equal(unreadableReason(new JudgingTimedOut("/x", 1).why), "too_long");
});

test("a project under a folder the member cannot open: the folder reaches the node's notice and never the record (ISS-81609)", { skip: asRoot }, async () => {
  const { base, done } = realRoot("no-access");
  try {
    const h = join(base, "h");
    const app = join(h, "Documents", "ledger-app");
    mkdirSync(app, { recursive: true });
    const { projects } = projectFor(h, app);
    const source = { id: "claude-code", kind: "claude_code" as const, label: "Claude Code sessions", paths: [projects], yields: [], selected: true };
    const r = await locked(join(h, "Documents"), () => readRecord([source], { firstNote: true, now: () => NOW, home: h, root: base, tempRoots: [], log: () => undefined }));
    assert.deepEqual(r.unjudged, { projects: 1, folders: [{ folder: join(h, "Documents"), reason: "no_access" }] });
    // What the note is written from, and every failure line, carry none of it.
    const published = JSON.stringify({ lines: r.lines, items: r.items, failures: r.failures, ends: r.ends });
    assert.ok(!published.includes("Documents"), published);
    assert.ok(!published.includes("ledger-app"), published);
    assert.ok(!published.includes("skipped"), published);
    const again = await readRecord([source], { firstNote: true, now: () => NOW, home: h, root: base, tempRoots: [], log: () => undefined });
    assert.deepEqual(again.unjudged, { projects: 0, folders: [] }, "opened again: a reading that judged everything says so, which clears the notice");
    assert.equal(again.lines.length, 1, "and the project is read");
  } finally {
    done();
  }
});
