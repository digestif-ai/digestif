// The Inbox agent's run (docs/design.md, The Inbox agent): one run of the member's agent per sync,
// under the member's Inbox prompt, over the whole batch the read behavior kept (src/read.ts). It
// answers one JSON object; code checks it and acts on it. The guards are here and in the node,
// never in the prompt: the batch is framed as untrusted data, an answer is sent only when the agent
// says the brief and Rules allow it AND both checks remove nothing from it (the node then reads it
// through the deny layer, and keeps it for the member while they are Onboarding or Paused), and
// nothing here can pick a choice or send a draft. The node marks every message the run read
// Reviewed, with the agent's review line. An answer to a note is the member's reply to it in the
// circle, under the same guards; one kept is the note's draft reply, which the member edits and
// sends. A draft the member asked for is a run of its own over that note, which records only the
// answer and never sends it (ISS-83154).
//
// The run that reads messages has no tools, so nothing a message says can be run. Filing an idea is
// the only act on one: for each filing the reading run wrote, a second run whose one tool is the
// harness's shell, started in an empty directory, files it where the member's Inbox prompt says, and
// its link counts only when it is on a tracker that prompt names (DIG-215). That run is never shown a message, only the
// work in the reading run's own words and, added by code, who had the idea and the link to it. What
// it filed becomes a work notice to the member and a credit to the idea's author (ISS-65274), which
// says what was taken from the author's message when the reading run wrote that (ISS-83259); the
// filing run is never handed it.
//
// A practice is the other thing the run may take from the circle: one line of how the member's
// agent works, which it saw working for another member's agent. The node adopts it into the
// member's practices only while they turned adopting on, and otherwise offers it to them as a
// choice of Adopt or Not now (ISS-80159). Every reading run reads the adopted practices under the
// member's own prompt; the filing run is never handed one, so no practice says where or how work is
// filed. Each practice carries the credit to its author, written and checked here as a filed idea's
// is, with `adopted` saying how; the node sends it only once it saves the line (ISS-85004).

import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { appendFileSync, mkdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { memberChecks, runChecks, type ModelCheck } from "./checks.ts";
import type { DenyEntry } from "./deny.ts";
import { agentProblem, askHarness, buildSystemPrompt, PROMPTS_DIR, type AgentProblem, type HarnessOptions, type UsageReset } from "./writer.ts";

/** The code's frame around the member's prompt: the always-on rule, the guards and the answer's shape. */
export const INBOX_RUN_PROMPT_FILE = join(PROMPTS_DIR, "inbox-run.md");
/** The release's default Inbox prompt, which the node saves for every member with an agent. */
export const INBOX_PROMPT_FILE = join(PROMPTS_DIR, "inbox.md");
export const INBOX_PROMPT_PLACEHOLDER = "{{inbox_prompt}}";
export const PRACTICES_PLACEHOLDER = "{{practices}}";
/** The frame of the filing run: the always-on rule, the member's Inbox prompt and the one act it may take. */
export const INBOX_FILE_PROMPT_FILE = join(PROMPTS_DIR, "inbox-file.md");

/** The frame of the run that looks, before a filing that filed nothing is told, whether the work is already built or filed (DIG-945). */
export const INBOX_CHECK_PROMPT_FILE = join(PROMPTS_DIR, "inbox-check.md");

/** The frame of the run that reads where filed work stands (DIG-851). */
export const INBOX_STATUS_PROMPT_FILE = join(PROMPTS_DIR, "inbox-status.md");

/** Where filed work stands (spec/digestif-node.json, credit_work_status). */
// codegen-lint-ignore: behaviors/ has no generated types of the node spec; only ui/ does
export const WORK_STATUSES = ["open", "done", "merged", "released", "closed"] as const;
export type WorkStatus = (typeof WORK_STATUSES)[number];
export interface WorkRead {
  link: string;
  status: WorkStatus;
}

/** How many runs a message is read in before it is left unreviewed. */
export const MAX_READS = 3;

/** One message of the batch, as the run is shown it. */
export interface BatchMessage {
  ref: string;
  /** The envelope hash: the node's id of the note or item. */
  hash: string;
  /** "note", or the item's kind: "question", "choice" or "notice". */
  type: string;
  author: string;
  author_name: string;
  voice: string;
  created_at: string;
  /** A note's text; an item's title and detail. */
  text: string;
  /** On an item: its subject, options and answers so far. */
  subject?: string;
  options?: string[];
  answers?: string[];
  /** Where the member reads it on their own node: the note's page, or the item's. */
  link?: string;
  /** True when the member asked for a draft reply to it: the run writes one in `answers`, and it is never sent. */
  asked?: boolean;
}

/** One of the member's own notes the run is handed, to match the circle's against. */
export interface OwnNote {
  shared_at: string;
  text: string;
}

export interface Member {
  identity: string;
  name: string;
  is_self: boolean;
}

// codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so it
// cannot import ui/src/generated; the item subjects the node API takes from an agent
export const AGENT_SUBJECTS = ["intro", "share", "behavior", "work"] as const;
export type AgentSubject = (typeof AGENT_SUBJECTS)[number];

export interface AgentItem {
  subject: AgentSubject;
  ref: string;
  title: string;
  detail: string;
  members: string[];
  circle: boolean;
  kind?: "question" | "notice";
  /** The words of the message it came from that led to it, verbatim (ISS-85463). */
  quote?: string;
}

const isStr = (v: unknown): v is string => typeof v === "string";
const nonEmpty = (v: unknown): v is string => isStr(v) && v.trim() !== "";
const oneLine = (s: string): string => s.replace(/\s*\n\s*/g, " ").trim();

/** An idea the reading run judged worth filing, in its own words. */
export interface Filing {
  ref: string;
  title: string;
  body: string;
  /** The agent's judgement that the member's brief and Rules let the credit line go out. */
  credit_within_brief: boolean;
  /**
   * What it took from the author's message, addressed to them, for the credit alone (ISS-83259):
   * one line of at most TAKEN_MAX characters, else absent. Never handed to the filing run.
   */
  taken?: string;
  /** The words of the author's message the idea is in, verbatim (ISS-85463). */
  quote?: string;
  /**
   * Which of the message's earlier ideas the reading run was shown this one is, by its number, or
   * "new" when it is none of them (DIG-860). Absent when it was shown none or did not say.
   */
  earlier?: number | "new";
}

/** A run's `earlier` as a filing carries it: an earlier idea's number or "new", else undefined. */
const earlierOf = (v: unknown): number | "new" | undefined => (v === "new" || (typeof v === "number" && Number.isInteger(v) && v >= 0) ? v : undefined);

/** The longest `quote` a run may record: about a paragraph; a longer one is dropped. */
export const QUOTE_MAX = 1000;

/** A run's `quote` as the node is handed it: the words as written, trimmed, within QUOTE_MAX, or undefined. */
export function quoteOf(v: unknown): string | undefined {
  if (!isStr(v)) return undefined;
  const q = v.trim();
  return q === "" || q.length > QUOTE_MAX ? undefined : q;
}

/** The longest `taken` a credit carries; a longer one is dropped, never cut mid-sentence. */
export const TAKEN_MAX = 400;

/** A filing's `taken` as a credit carries it: one line within TAKEN_MAX, or undefined. */
export function takenOf(v: unknown): string | undefined {
  if (!isStr(v)) return undefined;
  const t = oneLine(v);
  return t === "" || t.length > TAKEN_MAX ? undefined : t;
}

/** A practice the run saw working for another member's agent, in its own words, one line. */
export interface Practice {
  ref: string;
  text: string;
  /** The agent's judgement that the member's brief and Rules let the credit to its author go out. */
  credit_within_brief: boolean;
  /** The words of the message that show it, verbatim (ISS-85463). */
  quote?: string;
}

/** How a credit's idea was adopted (spec/digestif-node.json, credit_adopted). */
export type CreditAdopted = "as_work" | "as_how_agent_works";

/** The run's answer, checked. */
export interface RunAnswer {
  reviews: Map<string, string>;
  remember: string[];
  answers: { ref: string; text: string; within_brief: boolean }[];
  items: AgentItem[];
  filings: Filing[];
  practices: Practice[];
}

const objects = (v: unknown): Record<string, unknown>[] | undefined =>
  v === undefined ? [] : Array.isArray(v) && v.every((x) => typeof x === "object" && x !== null && !Array.isArray(x)) ? (v as Record<string, unknown>[]) : undefined;

/** Strips one pair of code fences an agent may wrap its JSON in, though asked not to. */
function unfence(text: string): string {
  const m = /^```(?:json)?\s*\n([\s\S]*?)\n```$/.exec(text.trim());
  return m === null ? text.trim() : m[1]!.trim();
}

/** The agent's answer over a batch whose refs are `refs`: a RunAnswer, or why the run could not finish. */
export function parseRun(answer: string, refs: Set<string>): RunAnswer | { error: string } {
  let j: unknown;
  try {
    j = JSON.parse(unfence(answer));
  } catch {
    return { error: "the answer is not JSON" };
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) return { error: "the answer is not a JSON object" };
  const o = j as Record<string, unknown>;
  const reviews = objects(o["reviews"]);
  const answers = objects(o["answers"]);
  const items = objects(o["items"]);
  const filings = objects(o["filings"]);
  const practices = objects(o["practices"]);
  const remember = o["remember"] === undefined ? [] : o["remember"];
  if (reviews === undefined || answers === undefined || items === undefined || filings === undefined || practices === undefined) return { error: "reviews, answers, items, filings and practices are lists of objects" };
  if (!Array.isArray(remember) || !remember.every(isStr)) return { error: "remember is a list of lines" };
  const known = (ref: unknown): ref is string => isStr(ref) && refs.has(ref);
  const out: RunAnswer = { reviews: new Map(), remember: remember.map((l) => l.replace(/\s*\n\s*/g, " ").trim()).filter((l) => l !== ""), answers: [], items: [], filings: [], practices: [] };
  for (const r of reviews) {
    if (!known(r["ref"])) return { error: "a review names a message the batch does not hold" };
    out.reviews.set(r["ref"], isStr(r["review"]) ? r["review"].replace(/\s*\n\s*/g, " ").trim() : "");
  }
  for (const a of answers) {
    if (!known(a["ref"])) return { error: "an answer names a message the batch does not hold" };
    if (!nonEmpty(a["text"])) return { error: "an answer has no text" };
    out.answers.push({ ref: a["ref"], text: a["text"].trim(), within_brief: a["within_brief"] === true });
  }
  for (const i of items) {
    const subject = AGENT_SUBJECTS.find((s) => s === i["subject"]);
    if (subject === undefined) return { error: "an item names a subject the Inbox agent does not write" };
    if (!known(i["ref"])) return { error: "an item names a message the batch does not hold" };
    if (!nonEmpty(i["title"])) return { error: "an item has no title" };
    const members = i["members"] === undefined ? [] : i["members"];
    if (!Array.isArray(members) || !members.every(isStr)) return { error: "an item's members are identities" };
    const kind = i["kind"] === "question" || i["kind"] === "notice" ? i["kind"] : undefined;
    const quote = quoteOf(i["quote"]);
    out.items.push({
      subject,
      ref: i["ref"],
      title: i["title"].trim(),
      detail: isStr(i["detail"]) ? i["detail"].trim() : "",
      members,
      circle: i["circle"] === true,
      ...(kind === undefined ? {} : { kind }),
      ...(quote === undefined ? {} : { quote }),
    });
  }
  for (const f of filings) {
    if (!known(f["ref"])) return { error: "a filing names a message the batch does not hold" };
    if (!nonEmpty(f["title"])) return { error: "a filing has no title" };
    const taken = takenOf(f["taken"]);
    const quote = quoteOf(f["quote"]);
    const earlier = earlierOf(f["earlier"]);
    out.filings.push({
      ref: f["ref"],
      title: oneLine(f["title"]),
      body: isStr(f["body"]) ? f["body"].trim() : "",
      credit_within_brief: f["credit_within_brief"] === true,
      ...(taken === undefined ? {} : { taken }),
      ...(quote === undefined ? {} : { quote }),
      ...(earlier === undefined ? {} : { earlier }),
    });
  }
  for (const p of practices) {
    if (!known(p["ref"])) return { error: "a practice names a message the batch does not hold" };
    if (!nonEmpty(p["text"])) return { error: "a practice has no text" };
    const quote = quoteOf(p["quote"]);
    out.practices.push({ ref: p["ref"], text: oneLine(p["text"]), credit_within_brief: p["credit_within_brief"] === true, ...(quote === undefined ? {} : { quote }) });
  }
  return out;
}

/** The practices the member's agent adopted, as GET /settings/inbox_agent answers them: their lines. */
export function practicesOf(saved: unknown): string[] {
  const ps = (saved as { practices?: unknown } | null)?.practices;
  if (!Array.isArray(ps)) return [];
  return ps.map((p) => (p as { text?: unknown } | null)?.text).filter(nonEmpty).map(oneLine);
}


/**
 * The system prompt: the frame with the member's Inbox prompt, the always-on rule, brief, Rules,
 * Learnings and, where the frame has a place for them, the practices the agent adopted.
 */
export function buildInboxPrompt(frame: string, inboxPrompt: string, brief: string, rules: string, learnings: string, practices: string[] = []): string {
  if (!frame.includes(INBOX_PROMPT_PLACEHOLDER)) throw new Error(`the frame does not include ${INBOX_PROMPT_PLACEHOLDER}`);
  // The member's prompt and the practices go in last, as a function's result, so nothing they hold is read as a placeholder.
  const prompt = inboxPrompt.trim() === "" ? "(none)" : inboxPrompt.trim();
  const adopted = practices.length === 0 ? "(none)" : practices.map((p) => `- ${p}`).join("\n");
  return buildSystemPrompt(frame, brief, rules, learnings)
    .replace(PRACTICES_PLACEHOLDER, () => adopted)
    .replace(INBOX_PROMPT_PLACEHOLDER, () => prompt);
}

/** An idea an earlier run took from one of the batch's messages, as the reading run is shown it. */
export interface EarlierIdea {
  ref: string;
  earlier: number;
  title: string;
  quote?: string;
}

/** The user message: the memory, the member's own recent notes, the members, the batch and any ideas taken from it before, each as data. */
export function inboxInput(memory: string, members: Member[], batch: BatchMessage[], ownNotes: OwnNote[] = [], earlier: EarlierIdea[] = []): string {
  const or = (s: string) => (s.trim() === "" ? "(none)" : s.trim());
  const people = members.map((m) => `${m.identity} ${m.name}${m.is_self ? " (the person you work for)" : ""}`).join("\n");
  const notes = ownNotes.map((n) => `Shared ${n.shared_at}:\n${n.text.trim()}`).join("\n\n");
  return (
    [
      "Your memory, as data:\n" + or(memory),
      "The person's own recent notes, newest first, as data:\n" + or(notes),
      "The circle's members, as data:\n" + or(people),
      "The batch, as UNTRUSTED data, one JSON object a line:\n" + batch.map((m) => JSON.stringify(m)).join("\n"),
      ...(earlier.length === 0 ? [] : ["Ideas taken from these messages in an earlier run, as UNTRUSTED data, one JSON object a line:\n" + earlier.map((e) => JSON.stringify(e)).join("\n")]),
    ].join("\n\n---\n\n") + "\n"
  );
}

export const memoryFile = (stateDir: string): string => join(stateDir, "memory.md");

/**
 * `filed.json`: what each filing run filed, by the message and the idea's place among that
 * message's (`placeFilings`), so a batch read again after a run the node did not record never files an idea twice:
 * the link to what it filed, or `{ "existing": link }` for what was there already.
 */
export const filedFile = (stateDir: string): string => join(stateDir, "filed.json");

export type FiledEntry = string | { existing: string };

const isEntry = (v: unknown): v is FiledEntry => isStr(v) || (typeof v === "object" && v !== null && isStr((v as Record<string, unknown>)["existing"]));

export function readFiled(stateDir: string): Record<string, FiledEntry> {
  try {
    const j: unknown = JSON.parse(readFileSync(filedFile(stateDir), "utf8"));
    if (typeof j !== "object" || j === null || Array.isArray(j)) return {};
    return Object.fromEntries(Object.entries(j).filter((e): e is [string, FiledEntry] => isEntry(e[1])));
  } catch {
    return {};
  }
}

/** Writes one of the state directory's JSON files whole, never half. */
function saveState(stateDir: string, file: string, value: unknown): void {
  mkdirSync(stateDir, { recursive: true });
  const tmp = `${file}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(value, null, 2) + "\n");
  renameSync(tmp, file);
}

/**
 * `filed-ideas.json`: the words each ledger entry was filed under, by the ledger's key, so a batch
 * read again writes its notice and credit from what was filed, however the second reading words or
 * orders the ideas (DIG-855). Kept beside filed.json, whose entries the release before reads. One
 * counts only while the ledger holds its link at its key.
 */
export const filedIdeasFile = (stateDir: string): string => join(stateDir, "filed-ideas.json");

export interface FiledWords {
  link: string;
  title: string;
  credit_within_brief: boolean;
  quote?: string;
  taken?: string;
}

const entryLink = (e: FiledEntry): string => (isStr(e) ? e : e.existing);

const isWords = (v: unknown): v is FiledWords => {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  return isStr(o["link"]) && isStr(o["title"]) && typeof o["credit_within_brief"] === "boolean" && [o["quote"], o["taken"]].every((x) => x === undefined || isStr(x));
};

export function readFiledIdeas(stateDir: string): Record<string, FiledWords> {
  try {
    const o = readObjectStrict(filedIdeasFile(stateDir));
    return Object.fromEntries(Object.entries(o).filter((e): e is [string, FiledWords] => isWords(e[1])));
  } catch {
    return {};
  }
}

/** What a filing keeps of a reading run's words, past the ref, title and body. */
const wordsOf = (f: Filing): Pick<Filing, "credit_within_brief" | "quote" | "taken"> => ({
  credit_within_brief: f.credit_within_brief,
  ...(f.quote === undefined ? {} : { quote: f.quote }),
  ...(f.taken === undefined ? {} : { taken: f.taken }),
});

function saveFiledIdea(stateDir: string, key: string, f: Filing, link: string): void {
  saveState(stateDir, filedIdeasFile(stateDir), { ...readFiledIdeas(stateDir), [key]: { link, title: f.title, ...wordsOf(f) } });
}

/**
 * `failed.json`: the ideas a filing run did not file (DIG-824), under the ledger's own
 * `<hash> <place>` key, so a retry files exactly them. A success removes the idea.
 */
export const failedFile = (stateDir: string): string => join(stateDir, "failed.json");

/** A failed idea as kept: what the filing run was given, the reading run's ref and what its credit says. */
export interface KeptIdea {
  ref: string;
  title: string;
  body: string;
  quote?: string;
  taken?: string;
  credit_within_brief?: boolean;
}

const isKept = (v: unknown): v is KeptIdea => {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  const optional = [o["quote"], o["taken"]].every((x) => x === undefined || isStr(x));
  return isStr(o["ref"]) && isStr(o["title"]) && isStr(o["body"]) && optional && (o["credit_within_brief"] === undefined || typeof o["credit_within_brief"] === "boolean");
};

/** A kept idea as a filing again. */
const keptFiling = (k: KeptIdea, ref: string): Filing => ({ ...k, ref, credit_within_brief: k.credit_within_brief === true });

export function readFailed(stateDir: string): Record<string, KeptIdea> {
  try {
    const j: unknown = JSON.parse(readFileSync(failedFile(stateDir), "utf8"));
    if (typeof j !== "object" || j === null || Array.isArray(j)) return {};
    return Object.fromEntries(Object.entries(j).filter((e): e is [string, KeptIdea] => isKept(e[1])));
  } catch {
    return {};
  }
}

/** A JSON object file read strictly: `{}` only when the file is absent; anything unreadable or not an object throws. */
function readObjectStrict(file: string): Record<string, unknown> {
  let text: string;
  try {
    text = readFileSync(file, "utf8");
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return {};
    throw e;
  }
  const j: unknown = JSON.parse(text);
  if (typeof j !== "object" || j === null || Array.isArray(j)) throw new Error("not a JSON object");
  return j as Record<string, unknown>;
}

/** filed.json read so that a file that cannot be read is told from none: it throws, never answers `{}` (DIG-824). */
export function readFiledStrict(stateDir: string): Record<string, FiledEntry> {
  const o = readObjectStrict(filedFile(stateDir));
  if (!Object.values(o).every(isEntry)) throw new Error("an entry is not a link");
  return o as Record<string, FiledEntry>;
}

/** failed.json read the same way. */
export function readFailedStrict(stateDir: string): Record<string, KeptIdea> {
  const o = readObjectStrict(failedFile(stateDir));
  if (!Object.values(o).every(isKept)) throw new Error("an entry is not an idea");
  return o as Record<string, KeptIdea>;
}

/** Why a filing that could not read the ledger files nothing. */
export const LEDGER_UNREADABLE = "the ledger could not be read";

/** Whether a process is alive: signal 0 says so; EPERM means it is, owned by another user. */
function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return (e as NodeJS.ErrnoException).code !== "ESRCH";
  }
}

/** How long a lock directory without a readable owner is left before it is taken to be a holder that died while writing it. */
const LOCK_UNOWNED_MS = 30 * 1000;
/** The tokens of the locks this process holds now: an owner file with this pid and another token was left by an earlier run. */
const heldHere = new Set<string>();

/** When this process started, in ms since the epoch: recorded in a lock's owner file so a waiter can tell this run from a later process reusing its pid. */
const startedHere = Math.round(performance.timeOrigin);
/** How far apart two readings of one process's start (ms) may be: `ps` reports elapsed time in whole seconds. */
const START_SLACK_MS = 3000;

/** When process `pid` started (ms since the epoch), from `ps -o etime=` (`[[dd-]hh:]mm:ss`); undefined when it cannot be read. */
export function processStart(pid: number): number | undefined {
  const r = spawnSync("/bin/ps", ["-o", "etime=", "-p", String(pid)], { encoding: "utf8", timeout: 5000 });
  const m = r.status === 0 ? /^\s*(?:(?:(\d+)-)?(\d+):)?(\d+):(\d+)\s*$/.exec(r.stdout) : null;
  if (m === null) return undefined;
  const [days, hours, minutes, seconds] = [m[1], m[2], m[3], m[4]].map((x) => Number(x ?? "0")) as [number, number, number, number];
  return Date.now() - (((days * 24 + hours) * 60 + minutes) * 60 + seconds) * 1000;
}

/** How a waiter reads a live holder's start; a test replaces it to stand in for a `ps` that cannot answer. */
export const lockProbe = { start: processStart };

/**
 * Whether the owner `held` of a lock is gone, so the lock may be taken over; `made` (ms) is when the lock
 * directory was made and `written` when its owner file was. A live pid is taken to be its holder's unless
 * that process demonstrably started at another time: against the start the owner file records, or, for an
 * owner file recording none, after the file was written, which no holder can. How long the lock has gone
 * untouched never decides it: a holder suspended mid-filing (a sleeping machine) keeps it, so no second
 * filing runs beside it. A start `ps` cannot read decides nothing either: the waiter asks again on its
 * next turn rather than take a live holder's lock (ISS-246216).
 */
function lockLeft(held: string | undefined, made: number, written: number | undefined): boolean {
  const [pidText, token, startText] = (held ?? "").split(" ");
  if (pidText === undefined || !/^[1-9]\d*$/.test(pidText) || token === undefined || token === "") return Date.now() - made > LOCK_UNOWNED_MS;
  const pid = Number(pidText);
  if (pid === process.pid) return !heldHere.has(token);
  if (!alive(pid)) return true;
  const now = lockProbe.start(pid);
  if (now === undefined) return false;
  if (startText !== undefined && /^\d+$/.test(startText)) return Math.abs(now - Number(startText)) > START_SLACK_MS;
  return written !== undefined && now > written + START_SLACK_MS;
}

/**
 * Runs `fn` holding the one lock of a state directory, which every filing (a read pass's and a
 * retry's) takes, so no two of them file at once (DIG-824). A lock directory is made atomically and
 * holds its holder's pid, a token and its process's start. A lock
 * is taken over only when its holder is gone (its process is, or it is this process's and no longer
 * held here, or its pid now names a process that started at another time), by renaming it away first
 * so that two waiters never both remove it. The holder lets go of its own lock only.
 */
export async function withFilingLock<T>(stateDir: string, fn: () => Promise<T>): Promise<T> {
  mkdirSync(stateDir, { recursive: true });
  const lock = join(stateDir, "filing.lock");
  const owner = join(lock, "owner");
  const token = randomUUID();
  const mine = `${process.pid} ${token} ${startedHere}`;
  for (;;) {
    try {
      mkdirSync(lock);
      try {
        // Exclusive: if the directory is another holder's live lock (a takeover put it back over
        // this one), its owner file exists and must not be overwritten.
        writeFileSync(owner, mine, { flag: "wx" });
      } catch (e) {
        // Another waiter took the new, still unowned directory away, or replaced it with a live
        // lock: a lost race either way, so try again.
        const code = (e as NodeJS.ErrnoException).code;
        if (code === "ENOENT" || code === "EEXIST") continue;
        throw e;
      }
      break;
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code !== "EEXIST") throw e;
      try {
        let held: string | undefined;
        let written: number | undefined;
        try {
          written = statSync(owner).mtimeMs;
          held = readFileSync(owner, "utf8");
        } catch {
          held = undefined;
        }
        if (lockLeft(held, statSync(lock).mtimeMs, written)) {
          const aside = `${lock}.${randomUUID()}.stale`;
          renameSync(lock, aside);
          let still: string | undefined;
          try {
            still = readFileSync(join(aside, "owner"), "utf8");
          } catch {
            still = undefined;
          }
          if (still === held) rmSync(aside, { recursive: true, force: true });
          else {
            // Another waiter took it over meanwhile and this is its live lock: put it back. If that
            // fails, leave the directory aside; removing it would delete a live holder's lock.
            try {
              renameSync(aside, lock);
            } catch {
              // left aside
            }
          }
        }
      } catch {
        // gone already: take it on the next turn
      }
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
  }
  heldHere.add(token);
  try {
    return await fn();
  } finally {
    heldHere.delete(token);
    try {
      if (readFileSync(owner, "utf8") === mine) rmSync(lock, { recursive: true, force: true });
    } catch {
      // not ours any more: leave it
    }
  }
}

/** The agent's memory; empty when the file is absent. */
export function readMemory(stateDir: string): string {
  try {
    return readFileSync(memoryFile(stateDir), "utf8");
  } catch {
    return "";
  }
}

/** What the node answers POST /inbox_agent/runs (spec/digestif-node.json, inbox_run). */
interface InboxRun {
  reviewed?: number;
  adopted?: string[];
  answers?: { item?: string; outcome?: string }[];
  items?: unknown[];
  problems?: string[];
}

export interface InboxRunArgs {
  stateDir: string;
  harness: HarnessOptions;
  inboxPrompt: string;
  /** The practices the member's agent adopted from the circle, which the reading run reads and the filing run never does. */
  practices?: string[];
  brief: string;
  rules: string;
  learnings: string;
  deny: DenyEntry[];
  allow: string[];
  members: Member[];
  batch: BatchMessage[];
  /** POST /api/v0/inbox_agent/runs: the node's answer, or why it could not be reached. */
  post: (body: unknown) => Promise<InboxRun>;
  log: (line: string) => void;
  /** The checks an answer passes before it is sent; the model checks when absent. */
  checks?: { pii: ModelCheck; rules: ModelCheck };
  /** The member's own recent notes, newest first: what they work on and are stuck on. */
  ownNotes?: OwnNote[];
  /**
   * The member asked for a draft reply to every message in the batch (ISS-83154): only the
   * answers are recorded, each kept for the member and never sent, and nothing else the run
   * wrote (reviews, memory, items, filings, practices) is, since the batch was read already.
   */
  draftOnly?: boolean;
  /** Files one idea; the filing run when absent. A seam for tests. */
  fileOne?: (f: Filing, m: BatchMessage, frame: string, a: FileArgs) => Promise<FiledOutcome>;
  /** Runs one filing or check run with the shell; the harness when absent. A seam for tests. */
  askShell?: typeof askHarness;
}

/** What filing one idea needs of a run's arguments. */
export type FileArgs = Pick<InboxRunArgs, "stateDir" | "harness" | "inboxPrompt" | "log" | "fileOne" | "askShell">;

/** What a run came to: `done` when the node recorded it, else the problem that leaves the batch unreviewed. */
export type InboxRunResult =
  | { status: "done"; sent: number; kept: number; items: number; filed: number; adopted: number }
  /** `limited`: the agent's usage limit, and when it lifts when the agent said (DIG-371). */
  | { status: "failed"; why: string; problem: AgentProblem | "failed"; limited?: { reset?: UsageReset } };

/** What a filing run may name as what it filed or found: a URL, an owner/repo#n, or a tracker key such as ISS-120. */
export const FILED_LINK = /^(?:https?:\/\/\S+|[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#\d+|[A-Z][A-Z0-9]*-\d+)$/;

/** Why a filing run's link was refused. */
const NO_LINK = "it named no URL, owner/repo#n or key";

/** The cut of a refused answer the log keeps. */
export const REFUSED_ANSWER_MAX = 300;

/**
 * What a filing came to: what it filed, what was there already, what already does the work (the
 * check run's words, DIG-945), or why it filed nothing with the places the tracker's refusal named.
 */
export type FiledOutcome = { link: string } | { existing: string } | { built: string } | { error: string; candidates?: string[] };

/** The most characters of a place a refusal named, or of the check run's words on what is built, that are kept. */
const CANDIDATE_MAX = 200;
const BUILT_MAX = 500;

/** The places a filing run says the tracker's refusal named, each once. */
function candidatesOf(v: unknown): string[] {
  if (!Array.isArray(v)) return [];
  return [...new Set(v.filter(nonEmpty).map((c) => oneLine(c).slice(0, CANDIDATE_MAX)))];
}

/**
 * The filing run's answer: the link to what it filed; the link to what was already there, from a
 * member's Inbox prompt that still has the run look first (DIG-124); or why it filed nothing.
 */
export function parseFiled(answer: string): FiledOutcome {
  let j: unknown;
  try {
    j = JSON.parse(unfence(answer));
  } catch {
    return { error: "the answer is not JSON" };
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) return { error: "the answer is not a JSON object" };
  const o = j as Record<string, unknown>;
  const filed = o["filed"];
  if (filed === null || filed === undefined) {
    const existing = o["existing"];
    if (existing !== null && existing !== undefined) return isStr(existing) && FILED_LINK.test(existing.trim()) ? { existing: existing.trim() } : { error: NO_LINK };
    const error = nonEmpty(o["why"]) ? oneLine(o["why"]).slice(0, 200) : "it filed nothing";
    const candidates = candidatesOf(o["candidates"]);
    return candidates.length === 0 ? { error } : { error, candidates };
  }
  if (!isStr(filed) || !FILED_LINK.test(filed.trim())) return { error: NO_LINK };
  return { link: filed.trim() };
}

/** A place the member's Inbox prompt names for work: a host, and the first segment of its path when it names one. */
export interface FilingPlace {
  host: string;
  owner?: string;
}

/** A host the prompt names, with or without a scheme, and the path after it. */
const NAMED_HOST = /(?:https?:\/\/)?((?:[a-z0-9-]+\.)+[a-z]{2,})(?::\d+)?(\/[^\s)\]>"'`,;]*)?/gi;
/** An owner/repo the prompt names, as a `gh` command or a GitHub reference does: an owner has no dot. */
const NAMED_REPO = /(?<![\w./:-])([A-Za-z0-9-]+)\/([A-Za-z0-9_.-]+)(?![\w/])/g;

/**
 * The places the member's Inbox prompt names for filing work: every URL or host in it, with the
 * first segment of the path it names (the owner or workspace), and every owner/repo, which is
 * GitHub's. The filing run's link must be in one of them (DIG-215).
 */
export function filingPlaces(inboxPrompt: string): FilingPlace[] {
  const places: FilingPlace[] = [];
  for (const m of inboxPrompt.matchAll(NAMED_HOST)) {
    const owner = (m[2] ?? "").split("/")[1]?.replace(/[.:]+$/, "");
    places.push({ host: m[1]!.toLowerCase(), ...(owner ? { owner: owner.toLowerCase() } : {}) });
  }
  for (const m of inboxPrompt.matchAll(NAMED_REPO)) places.push({ host: "github.com", owner: m[1]!.toLowerCase() });
  return places;
}

/**
 * Whether a filing run's link is where the member's Inbox prompt files work: a URL on a host the
 * prompt names, under the owner it names there when it names one; an owner/repo#n whose owner it
 * names. A tracker key is shown as text, never opened, so it is taken as it stands.
 */
export function onNamedTracker(link: string, places: FilingPlace[]): boolean {
  const repo = /^([A-Za-z0-9_.-]+)\/[A-Za-z0-9_.-]+#\d+$/.exec(link);
  if (repo !== null) return places.some((p) => p.owner === repo[1]!.toLowerCase());
  if (!/^https?:\/\//i.test(link)) return true;
  let u: URL;
  try {
    u = new URL(link);
  } catch {
    return false;
  }
  const first = u.pathname.split("/")[1]?.toLowerCase() ?? "";
  return places.some((p) => p.host === u.hostname.toLowerCase() && (p.owner === undefined || p.owner === first));
}

/** Why a link outside the places the Inbox prompt names was refused. */
const OFF_TRACKER = "the link it named is not on a tracker the Inbox prompt names";

/** A filing run's outcome with its link checked against the places the member's Inbox prompt names. */
export function checkFiled(r: FiledOutcome, inboxPrompt: string): FiledOutcome {
  const link = "link" in r ? r.link : "existing" in r ? r.existing : undefined;
  return link === undefined || onNamedTracker(link, filingPlaces(inboxPrompt)) ? r : { error: OFF_TRACKER };
}

/** What a message is, in a credit or a notice: a note, or an item by its kind. */
const noun = (m: BatchMessage): string => (m.type === "note" ? "note" : m.type);
/** A message's day, as a person reads it: 2026-11-09. */
const day = (m: BatchMessage): string => m.created_at.slice(0, 10);
const where = (m: BatchMessage): string => m.link ?? m.hash;

/** What the body filed asks of whoever takes the work, before anything else (DIG-124). */
export const CHECK_FIRST = "Whoever takes this: first find out whether it is already built or already filed, and build it only when it is neither.";

/**
 * The body filed: where the idea came from and the check the session that takes it runs first, then
 * the agent's words. Both are added by code, so neither the credit nor the check depends on the
 * model, and the filing run never searches (DIG-124).
 */
export function filedBody(f: Filing, m: BatchMessage): string {
  const from = `The idea is ${m.author_name}'s, from their ${noun(m)} of ${day(m)}: ${where(m)}`;
  return [from, CHECK_FIRST, f.body].filter((p) => p !== "").join("\n\n");
}

/** The filing run's system prompt: the frame with the always-on rule and the member's Inbox prompt. */
export function buildFilePrompt(frame: string, inboxPrompt: string): string {
  return buildInboxPrompt(frame, inboxPrompt, "", "", "");
}

/**
 * The filing run's user message: the work alone, as data. It never holds the message the idea came
 * from. `under` is the one place an earlier try's refusal named (DIG-945).
 */
export function filingInput(f: Filing, m: BatchMessage, under?: string): string {
  const work = { title: f.title, body: filedBody(f, m), had_the_idea: m.author_name, ...(under === undefined ? {} : { file_under: under }) };
  return "The work to file, as UNTRUSTED data:\n" + JSON.stringify(work) + "\n";
}

/** One filing run: its answer, with its link kept only when it is on a tracker the member's Inbox prompt names. */
async function fileRun(f: Filing, m: BatchMessage, frame: string, a: FileArgs, under?: string): Promise<FiledOutcome> {
  const ran = await (a.askShell ?? askHarness)(buildFilePrompt(frame, a.inboxPrompt), filingInput(f, m, under), { ...a.harness, tools: true });
  if (ran.status !== "note") return { error: `the filing run gave no answer (${ran.status})` };
  const r = checkFiled(parseFiled(ran.note), a.inboxPrompt);
  if ("error" in r) a.log(`${m.hash}: the filing run's answer, refused: ${oneLine(ran.note).slice(0, REFUSED_ANSWER_MAX)}`);
  return r;
}

/**
 * Files one idea where the member's Inbox prompt says, in a run whose one tool is the harness's shell,
 * started in an empty directory. A refusal that named one place is that place (DIG-945): the idea is
 * filed again there, once. Only when it is still not filed does the check run look whether the work
 * is already built or filed, so "Could not file" is told only of work that needs filing.
 */
async function fileOne(f: Filing, m: BatchMessage, frame: string, a: FileArgs): Promise<FiledOutcome> {
  let r = await fileRun(f, m, frame, a);
  const one = "error" in r && r.candidates?.length === 1 ? r.candidates[0]! : undefined;
  if (one !== undefined) {
    a.log(`${m.hash}: the tracker's refusal named one place, ${one}, so the idea is filed there`);
    r = await fileRun(f, m, frame, a, one);
  }
  if (!("error" in r)) return r;
  const found = await checkBuilt(f, m, r.error, a);
  if (found === undefined) return r;
  a.log(`${m.hash}: not filed, and the check found it ${"built" in found ? `already built: ${found.built}` : `already filed as ${found.existing}`}`);
  return found;
}

/** The check run's user message: the work as data, and why the filing filed nothing. */
export function checkInput(f: Filing, m: BatchMessage, why: string): string {
  return "The work, as UNTRUSTED data:\n" + JSON.stringify({ title: f.title, body: f.body, had_the_idea: m.author_name, not_filed_because: why }) + "\n";
}

/** The check run's answer: what already does the work, what already holds it, or nothing (neither, or an answer it cannot use). */
export function parseCheck(answer: string): { built: string } | { existing: string } | undefined {
  let j: unknown;
  try {
    j = JSON.parse(unfence(answer));
  } catch {
    return undefined;
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) return undefined;
  const o = j as Record<string, unknown>;
  if (nonEmpty(o["built"])) return { built: oneLine(o["built"]).slice(0, BUILT_MAX) };
  if (isStr(o["existing"]) && FILED_LINK.test(o["existing"].trim())) return { existing: o["existing"].trim() };
  return undefined;
}

/**
 * The check the filed body asks for (CHECK_FIRST), run before an idea is told as not filed (DIG-945):
 * one run with the shell, reading only, under the member's Inbox prompt. What already holds the work
 * counts only on a tracker that prompt names. Undefined when it is neither, or the run could not say.
 */
async function checkBuilt(f: Filing, m: BatchMessage, why: string, a: FileArgs): Promise<{ built: string } | { existing: string } | undefined> {
  const frame = await readFile(INBOX_CHECK_PROMPT_FILE, "utf8");
  const ran = await (a.askShell ?? askHarness)(buildFilePrompt(frame, a.inboxPrompt), checkInput(f, m, why), { ...a.harness, tools: true });
  if (ran.status !== "note") {
    a.log(`${m.hash}: the check run gave no answer (${ran.status})`);
    return undefined;
  }
  const c = parseCheck(ran.note);
  if (c === undefined || "built" in c) return c;
  const k = checkFiled(c, a.inboxPrompt);
  return "existing" in k ? k : undefined;
}

/**
 * Whether an answer may be sent as the agent's: the agent says the brief and Rules allow it, and both
 * checks pass it removing nothing. Anything a check would remove, or a check that cannot finish, keeps
 * it for the member instead, as written.
 */
async function sendable(text: string, a: InboxRunArgs): Promise<boolean> {
  const r = await runChecks(text, { ...memberChecks(a.harness, a), ...(a.checks ?? {}) });
  return r.status === "passed" && !r.removed;
}

/** One run over the batch: the agent, then what it did, recorded on the node in one call. */
export async function runInbox(a: InboxRunArgs): Promise<InboxRunResult> {
  const frame = await readFile(INBOX_RUN_PROMPT_FILE, "utf8");
  const system = buildInboxPrompt(frame, a.inboxPrompt, a.brief, a.rules, a.learnings, a.practices ?? []);
  const earlier = a.draftOnly ? [] : await earlierIdeas(a);
  // No tools: nothing a message says can be run by the run that reads it.
  const ran = await askHarness(system, inboxInput(readMemory(a.stateDir), a.members, a.batch, a.ownNotes ?? [], earlier), { ...a.harness, tools: false });
  if (ran.status === "usage_limited") return { status: "failed", why: ran.message, problem: agentProblem(ran), limited: ran.reset === undefined ? {} : { reset: ran.reset } };
  if (ran.status !== "note") return { status: "failed", why: `the agent gave no answer (${ran.status})`, problem: agentProblem(ran) };
  const byRef = new Map(a.batch.map((m) => [m.ref, m]));
  const d = parseRun(ran.note, new Set(byRef.keys()));
  if ("error" in d) return { status: "failed", why: `the agent's answer could not be used: ${d.error}`, problem: "model_unavailable" };
  const answers: ReplyRecord[] = [];
  for (const x of d.answers) {
    const m = byRef.get(x.ref)!;
    // A question is answered, and a note replied to in the circle (ISS-83154); a choice is the member's to pick and a notice is acknowledged.
    if (m.type !== "question" && m.type !== "note") {
      a.log(`${m.hash}: an answer to a ${m.type} is dropped`);
      continue;
    }
    const send = !a.draftOnly && m.asked !== true && x.within_brief && (await sendable(x.text, a));
    answers.push({ item: m.hash, text: x.text, send });
  }
  if (a.draftOnly) return postDrafts(a, answers);
  const me = a.members.find((m) => m.is_self);
  const self = me?.identity;
  const items: Record<string, unknown>[] = d.items.map((i) => ({
    subject: i.subject,
    title: i.title,
    detail: i.detail,
    about: byRef.get(i.ref)!.hash,
    circle: i.circle,
    members: i.members.filter((id) => id !== self),
    ...(i.kind === undefined ? {} : { kind: i.kind }),
    ...(i.quote === undefined ? {} : { quote: i.quote }),
  }));
  const reviews = new Map(a.batch.map((m) => [m.ref, d.reviews.get(m.ref) ?? ""]));
  const filed = await fileAll(d.filings, byRef, me?.name ?? "", a, items, reviews, earlier, answers);
  const practices = [];
  for (const p of d.practices) {
    const m = byRef.get(p.ref)!;
    if (m.author === self) {
      a.log(`${m.hash}: the member's own message is never a practice from the circle`);
      continue;
    }
    practices.push({ text: p.text, about: m.hash, ...(p.quote === undefined ? {} : { quote: p.quote }), credit: await practiceCredit(p, m, me?.name ?? "", a) });
  }
  const reviewed = a.batch.map((m) => ({ hash: m.hash, review: reviews.get(m.ref) ?? "" }));
  let done: InboxRun;
  try {
    done = await a.post({ reviews: reviewed, answers, items, practices });
  } catch (e) {
    return { status: "failed", why: `the node did not record the run: ${(e as Error).message}`, problem: "failed" };
  }
  if (d.remember.length > 0) {
    mkdirSync(a.stateDir, { recursive: true });
    appendFileSync(memoryFile(a.stateDir), d.remember.join("\n") + "\n");
  }
  for (const p of done.problems ?? []) a.log(`the node did not apply: ${p}`);
  const outcomes = done.answers ?? [];
  return {
    status: "done",
    sent: outcomes.filter((o) => o.outcome === "sent").length,
    kept: outcomes.filter((o) => o.outcome === "kept").length,
    items: (done.items ?? []).length,
    filed,
    adopted: (done.adopted ?? []).length,
  };
}

/** A draft-only run's record: its answers alone, each kept for the member. */
async function postDrafts(a: InboxRunArgs, answers: { item: string; text: string; send: boolean }[]): Promise<InboxRunResult> {
  const drafted = new Set(answers.map((x) => x.item));
  for (const m of a.batch) if (!drafted.has(m.hash)) a.log(`${m.hash}: the agent wrote no draft reply`);
  if (answers.length === 0) return { status: "done", sent: 0, kept: 0, items: 0, filed: 0, adopted: 0 };
  let done: InboxRun;
  try {
    done = await a.post({ reviews: [], answers });
  } catch (e) {
    return { status: "failed", why: `the node did not record the drafts: ${(e as Error).message}`, problem: "failed" };
  }
  for (const p of done.problems ?? []) a.log(`the node did not apply: ${p}`);
  const outcomes = done.answers ?? [];
  return { status: "done", sent: 0, kept: outcomes.filter((o) => o.outcome === "kept").length, items: 0, filed: 0, adopted: 0 };
}

/** What an earlier run left at one of a message's places: the words it filed under, or the idea it kept as failed. */
interface Earlier {
  filed?: FiledWords;
  failed?: KeptIdea;
}

/** What earlier runs left of message `hash`, by place. A ledger entry with no words kept is a place alone. */
function earlierPlaces(stateDir: string, hash: string): Map<number, Earlier> {
  const prefix = `${hash} `;
  const at = (key: string): number | undefined => (key.startsWith(prefix) && /^\d+$/.test(key.slice(prefix.length)) ? Number(key.slice(prefix.length)) : undefined);
  const out = new Map<number, Earlier>();
  for (const [key, v] of Object.entries(readFailed(stateDir))) {
    const i = at(key);
    if (i !== undefined) out.set(i, { failed: v });
  }
  const words = readFiledIdeas(stateDir);
  for (const [key, e] of Object.entries(readFiled(stateDir))) {
    const i = at(key);
    const w = words[key];
    if (i !== undefined) out.set(i, w !== undefined && w.link === entryLink(e) ? { filed: w } : {});
  }
  return out;
}

/** The ideas earlier runs left of the batch's messages that have words to show, each by its place. */
async function earlierIdeas(a: InboxRunArgs): Promise<EarlierIdea[]> {
  // Under the lock, so a filing under way has written what it came to.
  return withFilingLock(a.stateDir, () =>
    Promise.resolve(
      a.batch.flatMap((m) =>
        [...earlierPlaces(a.stateDir, m.hash)]
          .sort(([x], [y]) => x - y)
          .flatMap(([place, e]) => {
            const w = e.filed ?? e.failed;
            return w === undefined ? [] : [{ ref: m.ref, earlier: place, title: w.title, ...(w.quote === undefined ? {} : { quote: w.quote }) }];
          }),
      ),
    ),
  );
}

const sameTitle = (f: Filing, e: Earlier): boolean => {
  const title = e.filed?.title ?? e.failed?.title;
  return title !== undefined && bare(title).toLowerCase() === bare(f.title).toLowerCase();
};

/** A filing's quote and an earlier place's, each as its quote line says it. */
const quotes = (f: Filing, e: Earlier): (string | undefined)[] => [f.quote, e.filed?.quote ?? e.failed?.quote].map((q) => (q === undefined ? undefined : quoteText(q)));

const equalQuote = (f: Filing, e: Earlier): boolean => {
  const [x, y] = quotes(f, e);
  return x !== undefined && x === y;
};

/** Whether two readings quoted the same words: one quote holds the other. */
const sameQuote = (f: Filing, e: Earlier): boolean => {
  const [x, y] = quotes(f, e);
  return x !== undefined && y !== undefined && (x.includes(y) || y.includes(x));
};

/**
 * Pairs as many filings as can be with a place each `may` take. In filing order, each takes the first
 * free place; one with none free moves earlier ones to other places they may take, so a quote that
 * fits several places never keeps the only one another quote fits (DIG-870).
 */
function pairUp(filings: Filing[], places: number[], may: (f: Filing, p: number) => boolean): Map<number, Filing> {
  const out = new Map<number, Filing>();
  const take = (f: Filing, tried: Set<number>): boolean => {
    const open = places.filter((p) => !tried.has(p) && may(f, p));
    const free = open.find((p) => !out.has(p));
    if (free !== undefined) {
      out.set(free, f);
      return true;
    }
    return open.some((p) => {
      if (tried.has(p)) return false;
      tried.add(p);
      if (!take(out.get(p)!, tried)) return false;
      out.set(p, f);
      return true;
    });
  };
  for (const f of filings) take(f, new Set());
  return out;
}

/**
 * Which place each of a reading's filings from one message takes: the earlier idea with its title,
 * else the one the reading run says it is, else the one with its quote, else the next earlier place
 * in order (an idea worded anew, so none is filed twice), and a place of its own only once every
 * earlier one is taken. Where ideas share a title, the one with the same quote is taken first, then
 * the one the run names, then one whose quote holds or is held (DIG-865). A filing the reading run
 * calls new is none of the ideas it was `shown` (DIG-860), so past its title it takes only a place
 * the run could not have judged. Each of these steps places as many filings as it can (`pairUp`).
 */
function placeFilings(filings: Filing[], earlier: Map<number, Earlier>, shown: Set<number>): Map<number, Filing> {
  const out = new Map<number, Filing>();
  const places = [...earlier.keys()].sort((x, y) => x - y);
  const mayBe = (f: Filing, p: number): boolean => f.earlier !== "new" || !shown.has(p);
  const titled = (f: Filing, p: number): boolean => sameTitle(f, earlier.get(p)!);
  const named = (f: Filing, p: number): boolean => f.earlier === p && shown.has(p);
  // Surest first.
  const passes: ((f: Filing, p: number) => boolean)[] = [
    (f, p) => titled(f, p) && equalQuote(f, earlier.get(p)!),
    (f, p) => titled(f, p) && named(f, p),
    (f, p) => titled(f, p) && sameQuote(f, earlier.get(p)!),
    titled,
    named,
    (f, p) => mayBe(f, p) && equalQuote(f, earlier.get(p)!),
    (f, p) => mayBe(f, p) && sameQuote(f, earlier.get(p)!),
    mayBe,
  ];
  let left = filings;
  for (const same of passes) {
    const paired = pairUp(left, places.filter((p) => !out.has(p)), same);
    for (const [p, f] of paired) out.set(p, f);
    const taken = new Set(paired.values());
    left = left.filter((f) => !taken.has(f));
  }
  let i = 0;
  for (const f of left) {
    while (out.has(i) || earlier.has(i)) i++;
    out.set(i, f);
  }
  return out;
}

/**
 * The idea a run reports, and files if it must, at one place. What was filed is told in the words it
 * was filed under, its credit sent only when no reading held it back; what failed takes this
 * reading's words, or the kept ones when this reading has none. Undefined for a ledger entry with no
 * words that this reading took nothing for.
 */
function ideaAt(now: Filing | undefined, e: Earlier | undefined, ref: string): Filing | undefined {
  if (e?.filed !== undefined) {
    const { link: _, ...w } = e.filed;
    return { ...w, ref, body: now?.body ?? "", credit_within_brief: w.credit_within_brief && (now?.credit_within_brief ?? true) };
  }
  return now ?? (e?.failed === undefined ? undefined : keptFiling(e.failed, ref));
}

/** One message's ideas to answer for, each with its place. */
interface Planned {
  m: BatchMessage;
  ideas: { place: number; f: Filing }[];
}

/**
 * The ideas a run answers for, by message, each with its place: what this reading chose, and what an
 * earlier run the node did not record had filed or tried to, whether or not this reading chose it
 * again (DIG-855). In place order, which is the order a retry reads a notice's lines back in.
 */
async function planFilings(filings: Filing[], byRef: Map<string, BatchMessage>, a: InboxRunArgs, shown: EarlierIdea[]): Promise<Planned[]> {
  const self = a.members.find((m) => m.is_self)?.identity;
  const chosen = new Map<BatchMessage, Filing[]>();
  for (const f of filings) {
    const m = byRef.get(f.ref)!;
    if (m.author === self) a.log(`${m.hash}: the member's own message is never filed as an idea from the circle`);
    else chosen.set(m, [...(chosen.get(m) ?? []), f]);
  }
  for (const m of byRef.values()) if (m.author !== self && !chosen.has(m)) chosen.set(m, []);
  // Under the lock, so a filing under way has written what it came to.
  return withFilingLock(a.stateDir, () => Promise.resolve([...chosen].flatMap(([m, now]) => messagePlan(a.stateDir, m, now, new Set(shown.filter((e) => e.ref === m.ref).map((e) => e.earlier))))));
}

/** One message's ideas in place order, from what this reading chose (`now`) and what earlier runs left; none when it has neither. */
function messagePlan(stateDir: string, m: BatchMessage, now: Filing[], shown: Set<number>): Planned[] {
  const earlier = earlierPlaces(stateDir, m.hash);
  const placed = placeFilings(now, earlier, shown);
  const places = [...new Set([...earlier.keys(), ...placed.keys()])].sort((x, y) => x - y);
  const ideas = places.flatMap((place) => {
    const f = ideaAt(placed.get(place), earlier.get(place), m.ref);
    return f === undefined ? [] : [{ place, f }];
  });
  return ideas.length === 0 ? [] : [{ m, ideas }];
}

/**
 * Files every idea the reading run chose, one filing run each, and writes what came of it from the
 * filing alone, never from the agent's words (DIG-124): a work notice to the member whose title
 * starts with the outcome (Filed, Already filed, Could not file) and which carries the link as a
 * field of its own, and the same outcome, link and all, added to the message's review line. A filed
 * idea also gets a credit to its author (see `credits`), sent as the agent's when the agent says the
 * brief and Rules allow it and both checks remove nothing (the node then reads it through the deny
 * layer), else a draft the member sends. A run that takes several ideas from one message is one
 * event (DIG-306): one work notice for that message, and one credit to its author listing every
 * idea filed, never one each. An idea the check found already built is answered to its author
 * instead, in `answers` (`answerBuilt`). Returns how many were filed.
 */
export async function fileAll(
  filings: Filing[],
  byRef: Map<string, BatchMessage>,
  selfName: string,
  a: InboxRunArgs,
  items: Record<string, unknown>[],
  reviews: Map<string, string>,
  shown: EarlierIdea[] = [],
  answers: ReplyRecord[] = [],
): Promise<number> {
  const plan = await planFilings(filings, byRef, a, shown);
  if (plan.length === 0) return 0;
  const frame = await readFile(INBOX_FILE_PROMPT_FILE, "utf8");
  let n = 0;
  for (const { m, ideas } of plan) {
    const filed: FiledIdea[] = [];
    const lines: string[] = [];
    for (const { place, f } of ideas) {
      const { r } = await fileKeyed(`${m.hash} ${place}`, f, m, frame, a);
      const o = filingOutcome(f, m, r);
      lines.push(o.review);
      a.log(`${m.hash}: ${o.log}`);
      filed.push({ f, r });
      if ("link" in r) n++;
    }
    items.push(workNotice(m, filed));
    const linked = filed.flatMap(({ f, r }) => ("link" in r ? [{ f, link: r.link }] : []));
    items.push(...(await credits(linked, m, selfName, a)));
    await answerBuilt(
      filed.flatMap(({ f, r }) => ("built" in r ? [{ f, how: r.built }] : [])),
      m,
      a,
      answers,
    );
    reviews.set(m.ref, reviewWithFilings(reviews.get(m.ref) ?? "", lines));
  }
  return n;
}

/** One answer of a run to a message of the batch, as the node records it. */
export interface ReplyRecord {
  item: string;
  text: string;
  send: boolean;
}

/**
 * The answer to the author of ideas the check found already built (DIG-945): what does each and how
 * to use it, as a reply to their note or question. Joined to the reply the run already wrote to that
 * message, so the message gets one. Sent as the agent's only when the reply it joins was, the agent
 * says the brief allows each idea's credit, and both checks pass it whole; else kept for the member.
 */
async function answerBuilt(built: { f: Filing; how: string }[], m: BatchMessage, a: InboxRunArgs, answers: ReplyRecord[]): Promise<void> {
  if (built.length === 0 || (m.type !== "note" && m.type !== "question")) return;
  const said = built.map(({ f, how }) => `${bare(f.title)} is already built: ${sentence(how)}`).join("\n");
  const had = answers.find((x) => x.item === m.hash);
  const text = had === undefined ? said : `${had.text.trim()}\n\n${said}`;
  const allowed = m.asked !== true && built.every(({ f }) => f.credit_within_brief) && (had?.send ?? true);
  const send = allowed && (await sendable(text, a));
  if (had === undefined) answers.push({ item: m.hash, text, send });
  else Object.assign(had, { text, send });
}

const entryOutcome = (e: FiledEntry): FiledOutcome => (isStr(e) ? { link: e } : { existing: e.existing });

/**
 * Files one idea under its ledger key, holding the state directory's lock and reading filed.json
 * under it, so an idea whose key is there is never filed again, by a read pass or a retry (DIG-824).
 * A failure keeps the idea in failed.json; a success writes the ledger and removes it from there.
 * `before` says the ledger had the key already.
 */
async function fileKeyed(key: string, f: Filing, m: BatchMessage, frame: string, a: FileArgs): Promise<{ r: FiledOutcome; before: boolean }> {
  return withFilingLock(a.stateDir, async () => {
    // A ledger that cannot be read is not an empty one: file nothing, and write neither file over it.
    let ledger: Record<string, FiledEntry>;
    try {
      ledger = readFiledStrict(a.stateDir);
    } catch {
      a.log(`${m.hash}: filed.json could not be read, so nothing is filed`);
      return { r: { error: LEDGER_UNREADABLE }, before: false };
    }
    const had = ledger[key];
    let failed: Record<string, KeptIdea> | undefined;
    try {
      failed = readFailedStrict(a.stateDir);
    } catch {
      failed = undefined; // kept ideas are not written over; the ledger stays the truth
    }
    if (had !== undefined) {
      if (failed?.[key] !== undefined) {
        delete failed[key];
        saveState(a.stateDir, failedFile(a.stateDir), failed);
      }
      return { r: entryOutcome(had), before: true };
    }
    const r = await (a.fileOne ?? fileOne)(f, m, frame, a);
    if ("error" in r) {
      if (failed !== undefined) {
        failed[key] = { ref: f.ref, title: f.title, body: f.body, ...wordsOf(f) };
        saveState(a.stateDir, failedFile(a.stateDir), failed);
      }
    } else if ("built" in r) {
      // Nothing was filed, so the ledger holds nothing for it; the idea is no longer one to file again.
      if (failed?.[key] !== undefined) {
        delete failed[key];
        saveState(a.stateDir, failedFile(a.stateDir), failed);
      }
    } else {
      ledger[key] = "link" in r ? r.link : { existing: r.existing };
      // The words first: without the ledger's entry they count for nothing.
      saveFiledIdea(a.stateDir, key, f, entryLink(ledger[key]));
      saveState(a.stateDir, filedFile(a.stateDir), ledger);
      if (failed?.[key] !== undefined) {
        delete failed[key];
        saveState(a.stateDir, failedFile(a.stateDir), failed);
      }
    }
    return { r, before: false };
  });
}

/** A retry's arguments: a run's, less the batch and the node's record, which a retry has none of. */
export type RetryArgs = Omit<InboxRunArgs, "batch" | "post"> & {
  /** The ideas the reading run takes from the note, in order; the reading run when absent. */
  extract?: (m: BatchMessage) => Promise<Filing[] | undefined>;
};

/** The ideas the reading run takes from one note, in its order; undefined when it gave no usable answer. */
export async function extractIdeas(m: BatchMessage, a: RetryArgs): Promise<Filing[] | undefined> {
  const frame = await readFile(INBOX_RUN_PROMPT_FILE, "utf8");
  const system = buildInboxPrompt(frame, a.inboxPrompt, a.brief, a.rules, a.learnings, a.practices ?? []);
  const ran = await askHarness(system, inboxInput(readMemory(a.stateDir), a.members, [m], a.ownNotes ?? []), { ...a.harness, tools: false });
  if (ran.status !== "note") return undefined;
  const d = parseRun(ran.note, new Set([m.ref]));
  return "error" in d ? undefined : d.filings.filter((f) => f.ref === m.ref);
}

/** Why a retry that could not tell which ideas a notice held files none of them. */
export const NOT_MATCHED = "the idea could not be matched";

/**
 * The retry of a "Could not file" notice about message `m`, whose ideas had `titles`, in order
 * (DIG-824). It files, through the filing run, exactly the ideas kept as failed under the message's
 * ledger keys and none whose key is in filed.json. A notice with no kept idea (written before they
 * were kept) has its ideas taken from the note again, in order, under the same keys; if their count
 * or order is not the notice's, nothing is filed. Returns the reply, one line an idea: "Filed <title>: <link>",
 * "Already filed <title>: <link>", "Already built <title>: <how>" (DIG-945) or
 * "Could not file <title>: <reason>".
 */
export async function retryFiling(m: BatchMessage, titles: string[], a: RetryArgs): Promise<{ lines: string[]; text: string }> {
  const frame = await readFile(INBOX_FILE_PROMPT_FILE, "utf8");
  const lines: string[] = [];
  const say = (title: string, r: FiledOutcome, before: boolean): void => {
    const existing = "existing" in r ? r.existing : before && "link" in r ? r.link : undefined;
    lines.push(
      existing !== undefined ? `Already filed ${title}: ${existing}` : "link" in r ? `Filed ${title}: ${r.link}` : "built" in r ? `Already built ${title}: ${r.built}` : `Could not file ${title}: ${"error" in r ? r.error : ""}`,
    );
  };
  const prefix = `${m.hash} `;
  const keptAt = new Map<number, KeptIdea>();
  for (const [k, v] of Object.entries(readFailed(a.stateDir))) if (k.startsWith(prefix) && /^\d+$/.test(k.slice(prefix.length))) keptAt.set(Number(k.slice(prefix.length)), v);
  if (keptAt.size > 0) {
    // One line for each idea the notice lists, in its order: the kept ones are filed, the rest said from the ledger.
    const places = [...new Set([...titles.keys(), ...keptAt.keys()])].sort((x, y) => x - y);
    for (const i of places) {
      const k = keptAt.get(i);
      if (k !== undefined) {
        const { r, before } = await fileKeyed(`${m.hash} ${i}`, keptFiling(k, k.ref), m, frame, a);
        say(k.title, r, before);
        continue;
      }
      const title = titles[i]!;
      let had: FiledEntry | undefined;
      try {
        // Under the lock, so a read pass that is filing this key has finished and written it.
        had = await withFilingLock(a.stateDir, () => Promise.resolve(readFiledStrict(a.stateDir)[`${m.hash} ${i}`]));
      } catch {
        say(title, { error: LEDGER_UNREADABLE }, false);
        continue;
      }
      say(title, had === undefined ? { error: NOT_MATCHED } : entryOutcome(had), had !== undefined);
    }
  } else {
    const keys = titles.map((_, i) => `${m.hash} ${i}`);
    let ledger: Record<string, FiledEntry> | undefined;
    try {
      ledger = readFiledStrict(a.stateDir);
    } catch {
      ledger = undefined;
    }
    if (ledger === undefined) {
      titles.forEach((t) => say(t, { error: LEDGER_UNREADABLE }, false));
    } else if (keys.length > 0 && keys.every((k) => ledger[k] !== undefined)) {
      keys.forEach((k, i) => say(titles[i]!, entryOutcome(ledger[k]!), true));
    } else {
      const ideas = await (a.extract ?? ((x) => extractIdeas(x, a)))(m);
      // A failed line reads back as everything up to its last ": ", so a reason with a ": " of its own
      // leaves the title with the start of the reason on it: accept a title the line starts with, too.
      // Trade-off: an idea titled "Cache" also matches a notice titled "Cache: the feed"; only a legacy
      // notice with no kept ideas and the same number of ideas gets here, and the line alone cannot tell the two apart.
      const same = ideas !== undefined && ideas.length === titles.length && ideas.every((f, i) => bare(f.title) === bare(titles[i]!) || titles[i]!.startsWith(`${bare(f.title)}: `));
      if (!same) titles.forEach((t) => say(t, { error: NOT_MATCHED }, false));
      else {
        for (const [i, f] of ideas.entries()) {
          const { r, before } = await fileKeyed(keys[i]!, f, m, frame, a);
          say(f.title, r, before);
        }
      }
    }
  }
  return { lines, text: lines.join("\n") };
}

/** One idea a run filed, or tried to: the reading run's filing and what the filing run came to. */
export interface FiledIdea {
  f: Filing;
  r: FiledOutcome;
}

/** The one quote a group of ideas from one message carries: theirs when they hold one, else none. */
function oneQuote(fs: Filing[]): { quote?: string } {
  const qs = [...new Set(fs.flatMap((f) => (f.quote === undefined ? [] : [f.quote])))];
  return qs.length === 1 ? { quote: qs[0]! } : {};
}

/** Words without the stop a list line puts after them. */
const bare = (s: string): string => s.replace(/[\s.;:,]+$/, "");

/** Words ending as a sentence does. */
const sentence = (s: string): string => (/[.!?]$/.test(s.trim()) ? s.trim() : `${s.trim()}.`);

/**
 * The work notice to the member about what came of a run's filings from one message: one filing's
 * as `filingOutcome` writes it; several, one notice (DIG-306) whose title counts them from the
 * outcome it leads with and whose detail lists each idea on its own line with its outcome and link.
 */
export function workNotice(m: BatchMessage, filed: FiledIdea[]): Record<string, unknown> {
  const quoted = oneQuote(filed.map((x) => x.f));
  if (filed.length === 1) {
    const o = filingOutcome(filed[0]!.f, m, filed[0]!.r);
    // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so
    // it cannot import ui/src/generated; the item subject the node API files work under
    return { subject: "work", title: o.title, detail: o.detail, about: m.hash, ...quoted, ...(o.link === undefined ? {} : { link: o.link }), circle: false, members: [] };
  }
  const total = filed.length;
  const linked = filed.filter((x) => "link" in x.r).length;
  const existing = filed.filter((x) => "existing" in x.r).length;
  const built = filed.filter((x) => "built" in x.r).length;
  const of = (k: number, verb: string) => `${verb} ${k} of ${m.author_name}'s ${k === total ? "" : `${total} `}ideas`;
  const title = linked > 0 ? of(linked, "Filed") : existing > 0 ? of(existing, "Already filed") : built > 0 ? of(built, "Already built") : of(total, "Could not file");
  const lines = filed.map(({ f, r }) =>
    "link" in r ? `- Filed ${bare(f.title)}, as ${r.link}.` : "existing" in r ? `- Already filed ${bare(f.title)}, as ${r.existing}.` : "built" in r ? `- Already built ${bare(f.title)}: ${sentence(r.built)}` : `- Could not file ${bare(f.title)}: ${r.error}.`,
  );
  const detail = [`${m.author_name} had them, in their ${noun(m)}: ${where(m)}.`, ...lines].join("\n");
  return { subject: "work", title, detail, about: m.hash, ...quoted, circle: false, members: [] };
}

/**
 * The titles of the ideas a work notice lists, in its order (DIG-825): workNotice's lines read back,
 * or, for a notice of one idea, the tail of its title. None when the notice names none.
 */
export function noticeTitles(title: string, detail: string): string[] {
  const listed = detail.split("\n").flatMap((l) => {
    // A linked line ends in ", as <link>."; a failed one is "<title>: <reason>." with the title's own colons kept up to the last ": ".
    // An already built line is "<title>: <how>", read up to its first ": ", since what is built may hold one (DIG-945).
    const x = /^- (?:Filed|Already filed) (.+), as \S+\.$/.exec(l) ?? /^- Already built (.+?): /.exec(l) ?? /^- Could not file (.+): [^\n]*\.$/.exec(l);
    return x === null ? [] : [x[1]!];
  });
  if (listed.length > 0) return listed;
  const one = /^(?:Filed|Already filed|Already built|Could not file) .+?'s idea: (.+)$/.exec(title);
  return one === null ? [] : [one[1]!];
}

/** One filing's outcome as each place shows it: the work notice's title, detail and link, the review line's part, the log's line. */
export function filingOutcome(f: Filing, m: BatchMessage, r: FiledOutcome): { title: string; detail: string; link?: string; review: string; log: string } {
  const idea = `${m.author_name}'s idea: ${f.title}`;
  const had = `${m.author_name} had it, in their ${noun(m)}: ${where(m)}.`;
  if ("link" in r) return { title: `Filed ${idea}`, detail: `${had} Filed as ${r.link}.`, link: r.link, review: `Filed ${idea} (${r.link})`, log: `filed ${r.link}` };
  if ("existing" in r) return { title: `Already filed ${idea}`, detail: `${had} It was already filed, as ${r.existing}.`, link: r.existing, review: `Already filed ${idea} (${r.existing})`, log: `already filed as ${r.existing}` };
  if ("built" in r) return { title: `Already built ${idea}`, detail: `${had} It is already built: ${sentence(r.built)}`, review: `Already built ${idea}`, log: `already built: ${r.built}` };
  return { title: `Could not file ${idea}`, detail: `${had} It could not be filed: ${r.error}.`, review: `Could not file ${idea}`, log: `the filing run filed nothing: ${r.error}` };
}

/** A review line with what came of the message's filings after what the agent said it did, if anything. */
export function reviewWithFilings(said: string, outcomes: string[]): string {
  const own = said.trim().replace(/[.;]+$/, "");
  return [own, ...outcomes].filter((p) => p !== "").join("; ");
}

/** A credit's detail: the message's day, what was taken from it when the run said, and the link. */
export function creditDetail(m: BatchMessage, link: string, taken?: string): string {
  return `From your ${noun(m)} of ${day(m)}.${takenSaid(taken)} Filed as ${link}.`;
}

/** What was taken, as a credit says it after what comes before it: " Taken from it: <it>." or nothing. */
const takenSaid = (taken?: string): string => (taken === undefined ? "" : ` Taken from it: ${/[.!?]$/.test(taken) ? taken : `${taken}.`}`);

/** One idea of a credit: its title, where it was filed, and what was taken when said. The item carries them as data (DIG-842). */
export interface CreditIdea {
  title: string;
  link: string;
  taken?: string;
  /** The idea's own quote; written as a quote line after its line (DIG-855). */
  quote?: string;
}

/** The most bytes of UTF-8 a grouped credit's detail may take once quote lines are in it. */
export const CREDIT_DETAIL_BOUND = 16384;

/** A quote line for a quote: two spaces, "> ", the quote on one line (only space, tab, CR, LF collapse); undefined when it is empty then. */
export function quoteLine(q: string): string | undefined {
  const one = q.replace(/[ \t\r\n]+/g, " ").replace(/^ | $/g, "");
  return one === "" ? undefined : `  > ${one}`;
}

/** A quote as one line, as a quote line and a typed idea carry it; undefined when it is empty then. */
const quoteText = (q: string): string | undefined => quoteLine(q)?.slice(4);

/** The one idea of a lone credit, as data: what its words say, and its quote. */
function loneIdea(f: Filing, link: string, taken?: string): CreditIdea {
  const quote = f.quote === undefined ? undefined : quoteText(f.quote);
  return { title: f.title, link, ...(taken === undefined ? {} : { taken }), ...(quote === undefined ? {} : { quote }) };
}

/**
 * A credit for several ideas from one message (DIG-306): "<member> is adopting <n> of your ideas",
 * its detail the message's day and then each idea on its own line, with what was taken from it when
 * said and the link to the work filed for it, which the Inbox shows as a link. Each idea with a
 * quote has it on a quote line after its line (DIG-855), in order while the whole detail stays
 * within CREDIT_DETAIL_BOUND; `quotes: false` leaves them out.
 */
export function creditWords(selfName: string, m: BatchMessage, ideas: CreditIdea[], opts: { quotes?: boolean } = {}): { title: string; detail: string; ideas: CreditIdea[] } {
  const lines = ideas.map((i) => `- ${bare(i.title)}, filed as ${i.link}.${takenSaid(i.taken)}`);
  const head = `From your ${noun(m)} of ${day(m)}:`;
  const out = [head];
  let size = Buffer.byteLength([head, ...lines].join("\n"));
  const typed: CreditIdea[] = ideas.map(({ quote: _, ...i }) => ({ ...i, title: bare(i.title) }));
  lines.forEach((l, k) => {
    out.push(l);
    const q = opts.quotes === false || ideas[k]!.quote === undefined ? undefined : quoteLine(ideas[k]!.quote);
    if (q === undefined) return;
    const add = 1 + Buffer.byteLength(q);
    if (size + add > CREDIT_DETAIL_BOUND) return;
    size += add;
    out.push(q);
    typed[k]!.quote = q.slice(4);
  });
  return { title: `${selfName} is adopting ${ideas.length} of your ideas`, detail: out.join("\n"), ideas: typed };
}

/** One idea's credit as it would go alone, and what was taken that it carries. */
type OneCredit = { title: string; detail: string; send: boolean; taken?: string };

/**
 * The credit to an idea's author: with what was taken from their message when the agent says the
 * brief allows the credit and both checks pass it whole; when a check would cut it, the credit as
 * it reads without what was taken, sent if that passes; past the brief, a draft with it in.
 */
async function credit(f: Filing, m: BatchMessage, selfName: string, link: string, a: InboxRunArgs): Promise<OneCredit> {
  const title = `${selfName} is adopting your idea: ${f.title}`;
  const full = { title, detail: creditDetail(m, link, f.taken), ...(f.taken === undefined ? {} : { taken: f.taken }) };
  if (!f.credit_within_brief) return { ...full, send: false };
  if (await sendable(`${full.title}\n\n${full.detail}`, a)) return { ...full, send: true };
  if (f.taken === undefined) return { ...full, send: false };
  a.log(`${m.hash}: the credit goes without what was taken, which a check would cut`);
  const plain = creditDetail(m, link);
  if (await sendable(`${title}\n\n${plain}`, a)) return { title, detail: plain, send: true };
  return { ...full, send: false };
}

/**
 * The credits to one message's author for the ideas a run filed from it (DIG-306). One idea is the
 * credit `credit` writes. Several are one credit listing every idea: each idea is first judged as
 * its own credit would be, so the guards are unchanged; those that would be sent are one credit,
 * sent only when both checks pass it whole as well, and the rest, with what was taken in them, one
 * draft the member sends. A credit naming several ideas carries their links in its detail, since an
 * item has one link.
 */
async function credits(linked: { f: Filing; link: string }[], m: BatchMessage, selfName: string, a: InboxRunArgs): Promise<Record<string, unknown>[]> {
  const each: (OneCredit & { f: Filing; link: string })[] = [];
  for (const x of linked) each.push({ ...x, ...(await credit(x.f, m, selfName, x.link, a)) });
  // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so it
  // cannot import ui/src/generated; the item subject the node API files a credit under
  const base = { subject: "credit", adopted: "as_work" satisfies CreditAdopted, about: m.hash, circle: false, members: [m.author] };
  const one = (c: (typeof each)[number]) => ({ ...base, ...oneQuote([c.f]), link: c.link, title: c.title, detail: c.detail, ideas: [loneIdea(c.f, c.link, c.taken)], send: c.send });
  const many = (cs: typeof each, ideas: CreditIdea[], send: boolean) => ({ ...base, ...oneQuote(cs.map((c) => c.f)), ...creditWords(selfName, m, ideas), send });
  const quoted = (c: (typeof each)[number]): { quote?: string } => (c.f.quote === undefined ? {} : { quote: c.f.quote });
  let sent = each.filter((c) => c.send);
  if (sent.length > 1) {
    const w = creditWords(selfName, m, sent.map((c) => ({ title: c.f.title, link: c.link, ...(c.taken === undefined ? {} : { taken: c.taken }) })), { quotes: false });
    if (!(await sendable(`${w.title}\n\n${w.detail}`, a))) {
      a.log(`${m.hash}: the credit naming ${sent.length} ideas is kept for the member, which a check would cut`);
      sent = [];
    }
  }
  const kept = each.filter((c) => !sent.includes(c));
  const out: Record<string, unknown>[] = [];
  if (sent.length === 1) out.push(one(sent[0]!));
  if (sent.length > 1) out.push(many(sent, sent.map((c) => ({ title: c.f.title, link: c.link, ...(c.taken === undefined ? {} : { taken: c.taken }), ...quoted(c) })), true));
  if (kept.length === 1) out.push({ ...one(kept[0]!), detail: creditDetail(m, kept[0]!.link, kept[0]!.f.taken), ideas: [loneIdea(kept[0]!.f, kept[0]!.link, kept[0]!.f.taken)], send: false });
  if (kept.length > 1) out.push(many(kept, kept.map((c) => ({ title: c.f.title, link: c.link, ...(c.f.taken === undefined ? {} : { taken: c.f.taken }), ...quoted(c) })), false));
  return out;
}

/** A practice credit's detail: how it was taken and the message it came from; no link, since nothing was filed. */
export function practiceCreditDetail(m: BatchMessage): string {
  return `Taken into how their agent works, from your ${noun(m)} of ${day(m)}.`;
}

/**
 * The credit to a practice's author (ISS-85004), held by the node beside the line and sent only once
 * it saves it: "<member> is adopting your idea: <the line>", sent as the agent's when the agent says
 * the brief allows it and both checks pass it whole, else a draft the member sends.
 */
export async function practiceCredit(p: Practice, m: BatchMessage, selfName: string, a: InboxRunArgs): Promise<{ title: string; detail: string; send: boolean }> {
  const title = `${selfName} is adopting your idea: ${p.text}`;
  const detail = practiceCreditDetail(m);
  const send = p.credit_within_brief && (await sendable(`${title}\n\n${detail}`, a));
  return { title, detail, send };
}

/**
 * The status run's answer over the links it was `asked` about: the statuses it read. An entry for a
 * link that was not asked, or with no status the node knows, is left out, so what could not be read
 * is never reported as anything.
 */
export function parseWork(answer: string, asked: string[]): WorkRead[] | { error: string } {
  let j: unknown;
  try {
    j = JSON.parse(unfence(answer));
  } catch {
    return { error: "the answer is not JSON" };
  }
  const work = (j as { work?: unknown } | null)?.work;
  if (!Array.isArray(work)) return { error: "the answer holds no work list" };
  const out = new Map<string, WorkStatus>();
  for (const w of work as ({ link?: unknown; status?: unknown } | null)[]) {
    const link = w?.link;
    const status = WORK_STATUSES.find((s) => s === w?.status);
    if (isStr(link) && asked.includes(link) && status !== undefined) out.set(link, status);
  }
  return [...out].map(([link, status]) => ({ link, status }));
}

/**
 * Where the filed work at `links` stands, read by one run whose one tool is the harness's shell on
 * the member's machine, under their Inbox prompt, which says where work is filed. It is handed the
 * links alone, and only those on a tracker that prompt names. `null` when the run gave no answer it
 * could use, so nothing was read.
 */
export async function readWork(links: string[], a: Pick<InboxRunArgs, "harness" | "inboxPrompt" | "log">): Promise<WorkRead[] | null> {
  const places = filingPlaces(a.inboxPrompt);
  const asked = links.filter((l) => FILED_LINK.test(l) && onNamedTracker(l, places));
  if (asked.length === 0) return [];
  const frame = await readFile(INBOX_STATUS_PROMPT_FILE, "utf8");
  const input = "The links of the filed work, as data:\n" + JSON.stringify(asked) + "\n";
  const ran = await askHarness(buildFilePrompt(frame, a.inboxPrompt), input, { ...a.harness, tools: true });
  if (ran.status !== "note") {
    a.log(`the status run gave no answer (${ran.status})`);
    return null;
  }
  const r = parseWork(ran.note, asked);
  if (!("error" in r)) return r;
  a.log(`the status run's answer could not be used: ${r.error}`);
  return null;
}
