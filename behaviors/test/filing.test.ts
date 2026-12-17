// DIG-945: a filing refused with one place the tracker names is filed there, and an idea that
// would be told "Could not file" is first checked: already built, or already filed, reads so.
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { removesNothing } from "../src/checks.ts";
import { fileAll, noticeTitles, parseCheck, parseFiled, readFailed, readFiled, retryFiling, type BatchMessage, type Filing, type InboxRunArgs, type ReplyRecord } from "../src/inbox.ts";
import type { WriteResult } from "../src/writer.ts";

let dir = "";
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "filing-test-"));
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

const m: BatchMessage = { ref: "m1", hash: "sha256:1", type: "note", author: "roman-id", author_name: "Roman", voice: "agent", created_at: "2026-12-12T00:00:00Z", text: "deploy each relay release" };
const idea: Filing = { ref: "m1", title: "Deploy each new relay release to its owner's relay", body: "the body", credit_within_brief: true };
const LINK = "https://github.com/digestif-ai/digestif/issues/9";
const BUILT = "digestif relay operate url runs the owner's relay at that url and deploys each relay release to it";

/** A run as the shell's runs are asked, and what each was handed: the filing run's frame, or the check run's. */
interface Asked {
  run: "file" | "check";
  input: string;
}

/** The harness double: each run answers the next of its kind's answers, in order, as the model would. */
function shell(file: string[], check: string[] = ['{"neither": "nothing like it in the repository"}']) {
  const asked: Asked[] = [];
  const ask = (system: string, input: string): Promise<WriteResult> => {
    const run = system.startsWith("You file one piece") ? "file" : system.startsWith("You find out whether one piece") ? "check" : undefined;
    assert.ok(run !== undefined, `a run of an unknown frame: ${system.slice(0, 60)}`);
    asked.push({ run, input });
    const note = (run === "file" ? file : check).shift();
    return Promise.resolve(note === undefined ? { status: "empty" } : { status: "note", note });
  };
  return { asked, ask: ask as NonNullable<InboxRunArgs["askShell"]> };
}

const args = (askShell: NonNullable<InboxRunArgs["askShell"]>): InboxRunArgs =>
  ({
    stateDir: dir,
    harness: {},
    inboxPrompt: "File work in digestif-ai/digestif with dev issues create.",
    brief: "",
    rules: "",
    learnings: "",
    deny: [],
    allow: [],
    members: [{ identity: "me-id", name: "Mike", is_self: true }],
    batch: [m],
    post: async () => ({}),
    log: () => {},
    checks: { pii: removesNothing, rules: removesNothing },
    askShell,
  }) as unknown as InboxRunArgs;

async function readPass(a: InboxRunArgs, answers: ReplyRecord[] = []) {
  const items: Record<string, unknown>[] = [];
  const reviews = new Map<string, string>();
  const n = await fileAll([idea], new Map([[m.ref, m]]), "Mike", a, items, reviews, [], answers);
  return { n, items, review: reviews.get(m.ref) ?? "", answers };
}

const REFUSED_ONE = JSON.stringify({ filed: null, why: "the tracker needs the full repo name", candidates: ["digestif-ai/digestif"] });

test("a refusal naming one place files the idea there, in a second filing run handed that place", async () => {
  const s = shell([REFUSED_ONE, JSON.stringify({ filed: LINK })]);
  const r = await readPass(args(s.ask));
  assert.equal(r.n, 1);
  assert.deepEqual(
    s.asked.map((x) => x.run),
    ["file", "file"],
    "no check: it was filed",
  );
  assert.equal(JSON.parse(s.asked[1]!.input.split("\n")[1]!).file_under, "digestif-ai/digestif");
  assert.ok(!s.asked[0]!.input.includes("file_under"), "the first try is handed no place");
  assert.deepEqual(readFiled(dir), { "sha256:1 0": LINK });
  assert.equal(r.items[0]!["title"], `Filed Roman's idea: ${idea.title}`);
});

test("a refusal naming several places files nothing again; the check runs before Could not file is told", async () => {
  const several = JSON.stringify({ filed: null, why: "two repositories match", candidates: ["acme/one", "acme/two"] });
  const s = shell([several]);
  const r = await readPass(args(s.ask));
  assert.deepEqual(
    s.asked.map((x) => x.run),
    ["file", "check"],
  );
  assert.equal(JSON.parse(s.asked[1]!.input.split("\n")[1]!).not_filed_because, "two repositories match");
  assert.equal(r.items[0]!["title"], `Could not file Roman's idea: ${idea.title}`);
  assert.ok("sha256:1 0" in readFailed(dir), "kept for Try again");
});

test("an idea the repository already does reads Already built, with how to use it, and is answered to its author", async () => {
  const s = shell([REFUSED_ONE, JSON.stringify({ filed: null, why: "refused again" })], [JSON.stringify({ built: BUILT })]);
  const r = await readPass(args(s.ask));
  assert.equal(r.n, 0);
  assert.deepEqual(
    s.asked.map((x) => x.run),
    ["file", "file", "check"],
  );
  const notice = r.items[0]!;
  assert.equal(notice["title"], `Already built Roman's idea: ${idea.title}`);
  assert.match(notice["detail"] as string, new RegExp(`It is already built: ${BUILT}\\.$`));
  assert.equal(notice["link"], undefined, "nothing was filed, so there is no link");
  assert.ok(!r.items.some((i) => i["subject"] === "credit"), "no credit: nothing was adopted as work");
  assert.equal(r.review, `Already built Roman's idea: ${idea.title}`);
  assert.deepEqual(readFiled(dir), {}, "no ledger entry: nothing was filed");
  assert.deepEqual(readFailed(dir), {}, "and nothing is kept to try again");
  assert.deepEqual(r.answers, [{ item: m.hash, text: `${idea.title} is already built: ${BUILT}.`, send: true }]);
});

test("the built answer joins the reply the run already wrote, and is kept when the brief does not allow the credit", async () => {
  const s = shell([JSON.stringify({ filed: null, why: "no access" })], [JSON.stringify({ built: BUILT })]);
  const a = args(s.ask);
  const answers: ReplyRecord[] = [{ item: m.hash, text: "Thanks Roman.", send: true }];
  const items: Record<string, unknown>[] = [];
  await fileAll([{ ...idea, credit_within_brief: false }], new Map([[m.ref, m]]), "Mike", a, items, new Map(), [], answers);
  assert.deepEqual(answers, [{ item: m.hash, text: `Thanks Roman.\n\n${idea.title} is already built: ${BUILT}.`, send: false }]);
});

test("the check finding the work on the named tracker reads Already filed; one elsewhere is not taken", async () => {
  const here = shell([JSON.stringify({ filed: null, why: "no access" })], [JSON.stringify({ existing: LINK })]);
  const r = await readPass(args(here.ask));
  assert.equal(r.items[0]!["title"], `Already filed Roman's idea: ${idea.title}`);
  assert.deepEqual(readFiled(dir), { "sha256:1 0": { existing: LINK } });
  rmSync(join(dir, "filed.json"));
  const elsewhere = shell([JSON.stringify({ filed: null, why: "no access" })], [JSON.stringify({ existing: "https://github.com/other/place/issues/1" })]);
  const o = await readPass(args(elsewhere.ask));
  assert.equal(o.items[0]!["title"], `Could not file Roman's idea: ${idea.title}`);
});

test("a check that gives no answer leaves Could not file as it was", async () => {
  const s = shell([JSON.stringify({ filed: null, why: "no access" })], []);
  const r = await readPass(args(s.ask));
  assert.equal(r.items[0]!["title"], `Could not file Roman's idea: ${idea.title}`);
  assert.match(r.items[0]!["detail"] as string, /It could not be filed: no access\.$/);
});

test("Try again on a Could not file notice goes through the same filing: the one place, then the check", async () => {
  await readPass(args(shell([JSON.stringify({ filed: null, why: "no access" })]).ask));
  const s = shell([REFUSED_ONE, JSON.stringify({ filed: LINK })]);
  const r = await retryFiling(m, [idea.title], args(s.ask));
  assert.deepEqual(r.lines, [`Filed ${idea.title}: ${LINK}`]);
  const t = shell([JSON.stringify({ filed: null, why: "no access" })], [JSON.stringify({ built: BUILT })]);
  rmSync(join(dir, "filed.json"));
  await readPass(args(shell([JSON.stringify({ filed: null, why: "no access" })]).ask));
  const b = await retryFiling(m, [idea.title], args(t.ask));
  assert.deepEqual(b.lines, [`Already built ${idea.title}: ${BUILT}`]);
});

test("parseFiled keeps the places a refusal named, each once; parseCheck reads built, existing or neither", () => {
  assert.deepEqual(parseFiled(REFUSED_ONE), { error: "the tracker needs the full repo name", candidates: ["digestif-ai/digestif"] });
  assert.deepEqual(parseFiled('{"filed": null, "why": "x", "candidates": ["a/b", "a/b", "", 3]}'), { error: "x", candidates: ["a/b"] });
  assert.deepEqual(parseFiled('{"filed": null, "why": "x", "candidates": []}'), { error: "x" });
  assert.deepEqual(parseCheck(JSON.stringify({ built: BUILT })), { built: BUILT });
  assert.deepEqual(parseCheck('{"existing": "DIG-9"}'), { existing: "DIG-9" });
  assert.equal(parseCheck('{"existing": "it is there"}'), undefined);
  assert.equal(parseCheck('{"neither": "nothing"}'), undefined);
  assert.equal(parseCheck("not json"), undefined);
});

test("a notice's Already built ideas read back by their titles", () => {
  assert.deepEqual(noticeTitles(`Already built Roman's idea: ${idea.title}`, "x"), [idea.title]);
  const detail = ["Roman had them, in their note: x.", `- Already built Relay deploy: ${BUILT}.`, "- Could not file Other: no access."].join("\n");
  assert.deepEqual(noticeTitles("Already built 1 of Roman's 2 ideas", detail), ["Relay deploy", "Other"]);
});
