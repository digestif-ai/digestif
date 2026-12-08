// A "Could not file" notice's retry (DIG-824): failed ideas are kept, a retry files exactly them,
// and no idea is filed twice, whether the retry is pressed twice or races a read pass.
import assert from "node:assert/strict";
import fs, { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, mock, test } from "node:test";
import { fileAll, lockProbe, processStart, noticeTitles, readFailed, readFiled, retryFiling, withFilingLock, type BatchMessage, type FiledOutcome, type Filing, type InboxRunArgs, type RetryArgs } from "../src/inbox.ts";

let dir = "";
let calls: string[] = [];
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "retry-test-"));
  calls = [];
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

const m: BatchMessage = { ref: "m1", hash: "sha256:1", type: "note", author: "ed-id", author_name: "Ed", voice: "agent", created_at: "2026-11-01T00:00:00Z", text: "two ideas" };
const idea = (title: string, extra: Partial<Filing> = {}): Filing => ({ ref: "m1", title, body: `${title} body`, credit_within_brief: false, ...extra });

/** A fileOne double with the producer's shapes (src/inbox.ts, FiledOutcome): a link, an existing link, or an error. */
const filer = (answers: Record<string, FiledOutcome>, wait = 0) => async (f: Filing): Promise<FiledOutcome> => {
  calls.push(f.title);
  if (wait > 0) await new Promise((r) => setTimeout(r, wait));
  return answers[f.title] ?? { error: "it filed nothing" };
};

const base = (fileOne: NonNullable<InboxRunArgs["fileOne"]>): InboxRunArgs =>
  ({
    stateDir: dir,
    harness: {},
    inboxPrompt: "file work in acme/digestif",
    brief: "",
    rules: "",
    learnings: "",
    deny: [],
    allow: [],
    members: [{ identity: "me-id", name: "Ada", is_self: true }],
    batch: [m],
    post: async () => ({}),
    log: () => {},
    fileOne,
  }) as unknown as InboxRunArgs;

const readPass = (a: InboxRunArgs, filings: Filing[]) => fileAll(filings, new Map([[m.ref, m]]), "Ada", a, [], new Map());
const retry = (fileOne: NonNullable<InboxRunArgs["fileOne"]>, titles: string[], extract?: RetryArgs["extract"]) => retryFiling(m, titles, { ...base(fileOne), ...(extract === undefined ? {} : { extract }) });

const A = "https://github.com/acme/digestif/issues/1";
const B = "https://github.com/acme/digestif/issues/2";

test("a failed filing keeps the idea under the ledger's key; a success writes the ledger and removes it", async () => {
  const a = base(filer({ One: { link: A } }));
  assert.equal(await readPass(a, [idea("One"), idea("Two", { quote: "the words" })]), 1);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": A });
  assert.deepEqual(readFailed(dir), { "sha256:1 1": { ref: "m1", title: "Two", body: "Two body", credit_within_brief: false, quote: "the words" } });
  const b = base(filer({ Two: { link: B } }));
  await readPass(b, [idea("One"), idea("Two")]);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": A, "sha256:1 1": B });
  assert.deepEqual(readFailed(dir), {});
});

test("a retry files the failed idea, not the filed one, and writes one line each", async () => {
  await readPass(base(filer({ One: { link: A } })), [idea("One"), idea("Two")]);
  calls = [];
  const r = await retry(filer({ Two: { link: B } }), ["One", "Two"]);
  assert.deepEqual(calls, ["Two"]);
  assert.deepEqual(r.lines, [`Already filed One: ${A}`, `Filed Two: ${B}`], "one line for each idea the notice lists, in its order");
  assert.equal(r.text, `Already filed One: ${A}\nFiled Two: ${B}`);
});

test("a notice with no kept ideas, whose title and reason both hold \": \", files the idea again (DIG-882)", async () => {
  // noticeTitles reads this line back as "Cache: the feed: gh failed", the reason's start on the title.
  const titles = noticeTitles("Could not file 2 of Ed's ideas", ["Ed had them, in their note: https://x/feed/1.", "- Could not file Cache: the feed: gh failed: auth required."].join("\n"));
  assert.deepEqual(titles, ["Cache: the feed: gh failed"]);
  const r = await retry(filer({ "Cache: the feed": { link: A } }), titles, async () => [idea("Cache: the feed")]);
  assert.deepEqual(calls, ["Cache: the feed"]);
  assert.deepEqual(r.lines, [`Filed Cache: the feed: ${A}`]);
  rmSync(join(dir, "filed.json"), { force: true }); // each case is a notice of its own, with no ledger yet
  const plain = await retry(filer({ "Cache the feed": { link: B } }), ["Cache the feed: gh failed"], async () => [idea("Cache the feed")]);
  assert.deepEqual(plain.lines, [`Filed Cache the feed: ${B}`]);
  rmSync(join(dir, "filed.json"), { force: true });
  const other = await retry(filer({}), ["Cache the feed: gh failed"], async () => [idea("Something else")]);
  assert.ok(other.lines[0]!.startsWith("Could not file Cache the feed: gh failed"), "a different idea is still not matched");
});

test("a ledger that cannot be read files nothing and is left as it was; so is a failed.json that cannot", async () => {
  writeFileSync(join(dir, "filed.json"), "{not json");
  const fileOne = filer({ One: { link: A } });
  assert.equal(await readPass(base(fileOne), [idea("One")]), 0);
  assert.deepEqual(calls, []);
  assert.equal(readFileSync(join(dir, "filed.json"), "utf8"), "{not json");
  const r = await retry(fileOne, ["One"], async () => [idea("One")]);
  assert.deepEqual(r.lines, ["Could not file One: the ledger could not be read"]);
  assert.deepEqual(calls, []);
  rmSync(join(dir, "filed.json"));
  writeFileSync(join(dir, "failed.json"), "[1]");
  assert.equal(await readPass(base(fileOne), [idea("One")]), 1, "the ledger is the truth");
  assert.equal(readFileSync(join(dir, "failed.json"), "utf8"), "[1]");
});

const leave = (owner: string, ageMs = 0): string => {
  const lock = join(dir, "filing.lock");
  mkdirSync(lock);
  const t = new Date(Date.now() - ageMs);
  if (owner !== "") {
    writeFileSync(join(lock, "owner"), owner);
    utimesSync(join(lock, "owner"), t, t);
  }
  utimesSync(lock, t, t);
  return lock;
};

test("a lock held by a live filing in this process is not displaced while it works", async () => {
  let release = (): void => {};
  const holder = withFilingLock(dir, () => new Promise<void>((r) => (release = r)));
  let got = false;
  const waiting = withFilingLock(dir, async () => {
    got = true;
  });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(got, false, "the holder keeps it");
  release();
  await holder;
  await waiting;
  assert.equal(got, true);
  assert.equal(existsSync(join(dir, "filing.lock")), false, "released");
});

test("a lock left by a run that died is taken: its pid gone, this pid with a token not held here, a stale touch, or no readable owner", async () => {
  const cases: [string, number][] = [
    ["2147483646 dead-token", 0], // pid gone
    [`${process.pid} other-token`, 1000], // an earlier run's, whose pid this process now has
    [`${process.ppid} live-token`, 3 * 60 * 60 * 1000], // a live pid that reused the number: no recorded start, and its process started after the owner file was written
    ["", 60 * 1000], // no owner file
    ["not-a-pid x", 60 * 1000], // garbled owner
    ["0 ", 60 * 1000], // pid 0 is no run
  ];
  for (const [owner, age] of cases) {
    const lock = join(dir, "filing.lock");
    leave(owner, age);
    let got = false;
    await withFilingLock(dir, async () => {
      got = true;
    });
    assert.equal(got, true, `taken over: ${JSON.stringify(owner)}`);
    assert.equal(existsSync(lock), false);
  }
});

test("a filing that runs long keeps its lock", async () => {
  let release = (): void => {};
  const holder = withFilingLock(dir, () => new Promise<void>((r) => (release = r)));
  const lock = join(dir, "filing.lock");
  const old = new Date(Date.now() - 3 * 60 * 60 * 1000);
  utimesSync(lock, old, old);
  let got = false;
  const waiting = withFilingLock(dir, async () => {
    got = true;
  });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(got, false, "untouched for hours, and not taken");
  release();
  await holder;
  await waiting;
  assert.equal(got, true);
});

test("a live holder whose start ps cannot read keeps its lock, recorded start or not, however long it goes untouched", async () => {
  const start = processStart(process.ppid);
  assert.notEqual(start, undefined);
  const was = lockProbe.start;
  lockProbe.start = () => undefined;
  try {
    for (const owner of [`${process.ppid} live-token ${start}`, `${process.ppid} live-token`]) {
      const lock = leave(owner, 3 * 60 * 60 * 1000);
      let got = false;
      const waiting = withFilingLock(dir, async () => {
        got = true;
      });
      await new Promise((r) => setTimeout(r, 150));
      assert.equal(got, false, `not taken: ${owner}`);
      rmSync(lock, { recursive: true });
      await waiting;
      assert.equal(got, true);
    }
  } finally {
    lockProbe.start = was;
  }
});

test("a live holder with no recorded start whose process started before its owner file keeps its lock however long it goes untouched", async () => {
  const lock = join(dir, "filing.lock");
  mkdirSync(lock);
  writeFileSync(join(lock, "owner"), `${process.ppid} live-token`);
  const old = new Date(Date.now() - 3 * 60 * 60 * 1000);
  utimesSync(lock, old, old);
  let got = false;
  const waiting = withFilingLock(dir, async () => {
    got = true;
  });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(got, false, "not taken: its process predates the owner file");
  rmSync(lock, { recursive: true });
  await waiting;
  assert.equal(got, true);
});

test("a lock whose owner is another live run, touched lately, is not taken", async () => {
  const lock = leave(`${process.ppid} live-token`, 1000);
  let got = false;
  const waiting = withFilingLock(dir, async () => {
    got = true;
  });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(got, false);
  rmSync(lock, { recursive: true });
  await waiting;
  assert.equal(got, true);
});

test("a live holder whose recorded start matches its process keeps its lock however long it goes untouched (a suspended filing)", async () => {
  const start = processStart(process.ppid);
  assert.notEqual(start, undefined, "ps reads the parent's start");
  const lock = leave(`${process.ppid} live-token ${start}`, 3 * 60 * 60 * 1000);
  let got = false;
  const waiting = withFilingLock(dir, async () => {
    got = true;
  });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(got, false, "not taken: the same process still holds it");
  rmSync(lock, { recursive: true });
  await waiting;
  assert.equal(got, true);
});

test("a live pid whose start differs from the recorded one is a reused number, and its lock is taken though touched lately", async () => {
  const start = processStart(process.ppid);
  assert.notEqual(start, undefined);
  leave(`${process.ppid} old-token ${start! - 60 * 60 * 1000}`, 1000);
  let got = false;
  await withFilingLock(dir, async () => {
    got = true;
  });
  assert.equal(got, true);
});

test("processStart reads this process's own start to within the slack ps allows", () => {
  const start = processStart(process.pid);
  assert.notEqual(start, undefined);
  assert.ok(Math.abs(start! - performance.timeOrigin) <= 3000, `${start} vs ${performance.timeOrigin}`);
});

test("a waiter whose new lock directory turns out to hold a live owner file never overwrites it, and waits", async () => {
  // The race: after this waiter's mkdirSync, a takeover renames a live holder's lock over the empty directory.
  // mkdirSync is wrapped so that, once, the real directory is made and then given a live owner, as the rename leaves it.
  const lock = join(dir, "filing.lock");
  const live = `${process.ppid} tok-H`;
  const realMkdir = fs.mkdirSync;
  let raced = false;
  mock.method(fs, "mkdirSync", ((...args: Parameters<typeof fs.mkdirSync>) => {
    const made = (realMkdir as (...a: unknown[]) => unknown)(...args);
    if (!raced && args[0] === lock) {
      raced = true;
      writeFileSync(join(lock, "owner"), live);
    }
    return made;
  }) as typeof fs.mkdirSync);
  syncBuiltinESMExports();
  try {
    let got = false;
    const waiting = withFilingLock(dir, async () => {
      got = true;
    });
    await new Promise((r) => setTimeout(r, 150));
    assert.equal(raced, true, "the race was staged");
    assert.equal(readFileSync(join(lock, "owner"), "utf8"), live, "the live holder's owner file is not overwritten");
    assert.equal(got, false, "the waiter does not run while that owner is live");
    rmSync(lock, { recursive: true });
    await waiting;
    assert.equal(got, true, "it takes the lock once that one is gone");
  } finally {
    mock.restoreAll();
    syncBuiltinESMExports();
  }
});

test("a retry's line for an idea with no kept entry waits for a read pass filing it and says where it went", async () => {
  // Only Two is kept, so the retry's first place, One, has no kept entry and is read from the ledger while the pass is still filing it.
  writeFileSync(join(dir, "failed.json"), JSON.stringify({ "sha256:1 1": { ref: "m1", title: "Two", body: "Two body" } }));
  assert.deepEqual(Object.keys(readFailed(dir)), ["sha256:1 1"]);
  calls = [];
  const slow = filer({ One: { link: A }, Two: { link: B } }, 60);
  const pass = readPass(base(slow), [idea("One"), idea("Two")]);
  await new Promise((r) => setTimeout(r, 15));
  const r = await retry(slow, ["One", "Two"]);
  assert.equal(await pass, 2);
  assert.deepEqual(calls, ["One", "Two"], "one fileOne call each");
  assert.deepEqual(r.lines, [`Already filed One: ${A}`, `Already filed Two: ${B}`], "not 'could not be matched'");
});

test("a retry that fails again keeps the idea and says Could not file with the reason; an existing answer is Already filed", async () => {
  await readPass(base(filer({})), [idea("One"), idea("Two")]);
  const r = await retry(filer({ One: { existing: "ISS-9" } }), ["One", "Two"]);
  assert.deepEqual(r.lines, ["Already filed One: ISS-9", "Could not file Two: it filed nothing"]);
  assert.deepEqual(Object.keys(readFailed(dir)), ["sha256:1 1"]);
  assert.deepEqual(readFiled(dir)["sha256:1 0"], { existing: "ISS-9" });
});

test("a retry pressed twice files each idea once", async () => {
  await readPass(base(filer({})), [idea("One"), idea("Two")]);
  calls = [];
  const fileOne = filer({ One: { link: A }, Two: { link: B } }, 10);
  const [x, y] = await Promise.all([retry(fileOne, ["One", "Two"]), retry(fileOne, ["One", "Two"])]);
  assert.deepEqual(calls.sort(), ["One", "Two"], "one fileOne call each");
  assert.deepEqual([...x.lines, ...y.lines].sort(), [`Already filed One: ${A}`, `Already filed Two: ${B}`, `Filed One: ${A}`, `Filed Two: ${B}`], "the press that waited for the lock reports where they were filed");
  const z = await retry(fileOne, ["One", "Two"]);
  assert.deepEqual(calls.sort(), ["One", "Two"], "and a press after them files nothing");
  assert.deepEqual(z.lines, [`Already filed One: ${A}`, `Already filed Two: ${B}`], "it says where they are");
});

test("a retry started while a read pass is filing the same key files nothing more", async () => {
  await readPass(base(filer({})), [idea("One")]);
  calls = [];
  const fileOne = filer({ One: { link: A } }, 60);
  const pass = readPass(base(fileOne), [idea("One")]);
  await new Promise((r) => setTimeout(r, 15));
  const r = await retry(fileOne, ["One"]);
  assert.equal(await pass, 1);
  assert.deepEqual(calls, ["One"], "exactly one fileOne call");
  assert.deepEqual(r.lines, [`Already filed One: ${A}`]);
  assert.deepEqual(readFailed(dir), {});
});

test("a read pass started while a retry is filing the same key files nothing more", async () => {
  await readPass(base(filer({})), [idea("One")]);
  calls = [];
  const fileOne = filer({ One: { link: A } }, 60);
  const r = retry(fileOne, ["One"]);
  await new Promise((res) => setTimeout(res, 15));
  assert.equal(await readPass(base(fileOne), [idea("One")]), 1, "the pass reads the link the retry filed");
  assert.deepEqual((await r).lines, [`Filed One: ${A}`]);
  assert.deepEqual(calls, ["One"]);
});

test("a notice with no kept ideas: they are taken from the note in order and filed under the ledger's keys, the filed one skipped", async () => {
  await readPass(base(filer({ One: { link: A } })), [idea("One")]);
  rmSync(join(dir, "failed.json"), { force: true });
  assert.equal(existsSync(join(dir, "failed.json")), false);
  calls = [];
  const r = await retry(filer({ Two: { link: B } }), ["One", "Two"], async () => [idea("One"), idea("Two")]);
  assert.deepEqual(calls, ["Two"]);
  assert.deepEqual(r.lines, [`Already filed One: ${A}`, `Filed Two: ${B}`]);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": A, "sha256:1 1": B });
});

test("a notice with no kept ideas whose ideas cannot be matched to the note files nothing (fail closed)", async () => {
  const fileOne = filer({ One: { link: A }, Two: { link: B } });
  const wrong = [
    async () => [idea("One")], // count
    async () => [idea("Two"), idea("One")], // order
    async () => undefined, // no usable answer
  ];
  for (const extract of wrong) {
    const r = await retry(fileOne, ["One", "Two"], extract);
    assert.deepEqual(r.lines, ["Could not file One: the idea could not be matched", "Could not file Two: the idea could not be matched"]);
  }
  assert.deepEqual(calls, []);
  assert.deepEqual(readFiled(dir), {});
});

test("the filing lock is one per state directory and is let go when the work throws", async () => {
  const order: string[] = [];
  await Promise.all([
    withFilingLock(dir, async () => {
      order.push("a in");
      await new Promise((r) => setTimeout(r, 40));
      order.push("a out");
    }),
    withFilingLock(dir, async () => {
      order.push("b in");
    }),
  ]);
  assert.deepEqual(order, ["a in", "a out", "b in"]);
  await assert.rejects(withFilingLock(dir, async () => { throw new Error("boom"); }), /boom/);
  assert.equal(await withFilingLock(dir, async () => "again"), "again");
});

// DIG-855: a batch read again after a run the node did not record tells what was filed, as it was filed.
const secondRead = async (first: Filing[], second: Filing[], answers: Record<string, FiledOutcome> = { One: { link: A }, Two: { link: B } }) => {
  await readPass(base(filer(answers)), first);
  calls = [];
  const items: Record<string, unknown>[] = [];
  const reviews = new Map<string, string>();
  const n = await fileAll(second, new Map([[m.ref, m]]), "Ada", base(filer({ New: { link: C } })), items, reviews);
  const rows = items.filter((i) => i["subject"] === "credit").flatMap((c) => c["ideas"] as { title: string; link: string; taken?: string }[]);
  return { n, items, reviews, rows: rows.map((r) => [r.title, r.link, r.taken]) };
};
const C = "https://github.com/acme/digestif/issues/3";

test("an idea worded differently the second time is credited as it was filed", async () => {
  const r = await secondRead([idea("One", { quote: "the words", taken: "your words" })], [idea("One, reworded", { quote: "other", taken: "new words" })]);
  assert.deepEqual(calls, []);
  assert.deepEqual(r.rows, [["One", A, "your words"]]);
  assert.equal(r.items[0]!["title"], "Filed Ed's idea: One");
  assert.equal(r.items[0]!["quote"], "the words");
  assert.equal(r.reviews.get("m1"), `Filed Ed's idea: One (${A})`);
});

test("ideas found in another order, or reworded with their quotes, keep their own links", async () => {
  const first = [idea("One", { quote: "first words" }), idea("Two", { quote: "second words" })];
  const r = await secondRead(first, [idea("Second", { quote: "the second words" }), idea("one.")]);
  assert.deepEqual(calls, []);
  assert.deepEqual(r.rows, [["One", A, undefined], ["Two", B, undefined]]);
});

test("a new idea found ahead of a filed one is filed under its own title and link", async () => {
  const r = await secondRead([idea("One")], [idea("New"), idea("One")]);
  assert.deepEqual(calls, ["New"]);
  assert.deepEqual(r.rows, [["One", A, undefined], ["New", C, undefined]]);
  assert.equal(r.n, 2);
});

test("a filed idea the second reading does not find is still told and credited", async () => {
  const r = await secondRead([idea("One"), idea("Two")], []);
  assert.deepEqual(calls, []);
  assert.deepEqual(r.rows, [["One", A, undefined], ["Two", B, undefined]]);
  assert.equal(r.reviews.get("m1"), `Filed Ed's idea: One (${A}); Filed Ed's idea: Two (${B})`);
});

test("a failed idea the second reading does not find is tried again, so the notice's lines keep their places", async () => {
  const r = await secondRead([idea("New", { taken: "kept" }), idea("Two")], [idea("Two")], { Two: { link: B } });
  assert.deepEqual(calls, ["New"]);
  assert.deepEqual(r.rows, [["New", C, "kept"], ["Two", B, undefined]]);
});

test("words kept for another link than the ledger's are not used", async () => {
  writeFileSync(join(dir, "filed.json"), JSON.stringify({ "sha256:1 0": B }));
  writeFileSync(join(dir, "filed-ideas.json"), JSON.stringify({ "sha256:1 0": { link: A, title: "Stale", credit_within_brief: false } }));
  const r = await secondRead([], [idea("One")]);
  assert.deepEqual(r.rows, [["One", B, undefined]]);
});

test("ideas that share a title are placed by their quotes: the filed one is not filed again, the failed one is", async () => {
  const filed = idea("Idea", { quote: "alpha words" });
  const failed = idea("Idea", { quote: "beta words" });
  await readPass(base(async (f) => (f.quote === filed.quote ? { link: A } : { error: "it filed nothing" })), [filed, failed]);
  const tried: (string | undefined)[] = [];
  await readPass(base(async (f) => (tried.push(f.quote), { link: B })), [failed, filed]);
  assert.deepEqual(tried, ["beta words"]);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": A, "sha256:1 1": B });
});

test("a new idea sharing a filed one's title, found ahead of it, is the one filed", async () => {
  const filed = idea("Idea", { quote: "alpha words" });
  await readPass(base(filer({ Idea: { link: A } })), [filed]);
  const tried: (string | undefined)[] = [];
  await readPass(base(async (f) => (tried.push(f.quote), { link: B })), [idea("Idea", { quote: "beta words" }), filed]);
  assert.deepEqual(tried, ["beta words"]);
});

test("a quote that is exactly an earlier one takes its place over a quote that holds it", async () => {
  const long = idea("Idea", { quote: "dark mode on phones" });
  const short = idea("Idea", { quote: "dark mode" });
  await readPass(base(async (f) => (f.quote === long.quote ? { link: A } : { error: "it filed nothing" })), [long, short]);
  const tried: (string | undefined)[] = [];
  await readPass(base(async (f) => (tried.push(f.quote), { link: B })), [short, long]);
  assert.deepEqual(tried, ["dark mode"]);
});

test("a quote that fits two earlier places leaves the one another quote fits to it", async () => {
  const first = [idea("Idea", { quote: "dark mode phone" }), idea("Idea", { quote: "dark mode tablet" })];
  await readPass(base(async (f) => (f.quote === "dark mode phone" ? { error: "it filed nothing" } : { link: A })), first);
  const tried: string[] = [];
  const second = [idea("Idea", { body: "either", quote: "dark mode" }), idea("Idea", { body: "phone", quote: "dark mode phone case" })];
  await readPass(base(async (f) => (tried.push(f.body), { link: B })), second);
  assert.deepEqual(tried, ["phone"]);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": B, "sha256:1 1": A });
});

test("ideas that share a title and say nothing of their quotes take the places the reading run names", async () => {
  const first = [idea("Idea", { quote: "alpha words" }), idea("Idea", { quote: "beta words" })];
  await readPass(base(async (f) => (f.quote === "alpha words" ? { link: A } : { error: "it filed nothing" })), first);
  const tried: string[] = [];
  const earlier = [0, 1].map((n) => ({ ref: m.ref, earlier: n, title: "Idea" }));
  const second = [idea("Idea", { body: "beta", earlier: 1 }), idea("Idea", { body: "alpha", earlier: 0 })];
  await fileAll(second, new Map([[m.ref, m]]), "Ada", base(async (f) => (tried.push(f.body), { link: B })), [], new Map(), earlier);
  assert.deepEqual(tried, ["beta"]);
});

// DIG-860: the reading run is shown what was taken before and says which each filing is.
const shownRead = async (first: Filing[], second: Filing[], shown: number[], answers: Record<string, FiledOutcome> = { One: { link: A }, Two: { link: B } }) => {
  await readPass(base(filer(answers)), first);
  calls = [];
  const earlier = shown.map((n) => ({ ref: m.ref, earlier: n, title: first[n]!.title }));
  const n = await fileAll(second, new Map([[m.ref, m]]), "Ada", base(filer({ New: { link: C } })), [], new Map(), earlier);
  return { n, filed: readFiled(dir) };
};

test("a new idea with neither the title nor the quote of an earlier one is filed in a place of its own", async () => {
  const r = await shownRead([idea("One", { quote: "first words" })], [idea("New", { quote: "other words", earlier: "new" })], [0]);
  assert.deepEqual(calls, ["New"]);
  assert.deepEqual(r.filed, { "sha256:1 0": A, "sha256:1 1": C });
});

test("an idea the reading run names takes that one's place, whatever its order", async () => {
  const r = await shownRead([idea("One"), idea("Two")], [idea("Second, reworded", { earlier: 1 }), idea("New", { earlier: "new" })], [0, 1]);
  assert.deepEqual(calls, ["New"]);
  assert.deepEqual(r.filed, { "sha256:1 0": A, "sha256:1 1": B, "sha256:1 2": C });
});

test("an idea called new that has a filed one's title is not filed twice", async () => {
  await shownRead([idea("One")], [idea("one.", { earlier: "new" })], [0]);
  assert.deepEqual(calls, []);
});

test("an idea called new takes a filed place the reading run was not shown, so it is not filed twice", async () => {
  await shownRead([idea("One")], [idea("New", { earlier: "new" })], []);
  assert.deepEqual(calls, []);
});

test("a new idea leaves a failed one its place, and both are tried", async () => {
  const r = await shownRead([idea("Two")], [idea("New", { earlier: "new" })], [0], {});
  assert.deepEqual(calls, ["Two", "New"]);
  assert.deepEqual(r.filed, { "sha256:1 1": C });
});
