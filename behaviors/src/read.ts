// The read behavior (docs/behaviors.md, the `read` hook): the node runs it when a message arrives.
// Code reads the feed up to the cursor and the Inbox items no run has reviewed, drops what was
// already seen, what a muted member sent and what is over budget, and hands the rest to one run of
// the member's Inbox agent (src/inbox.ts, docs/design.md, The Inbox agent). A run hands the agent at
// most MAX_BATCH messages, oldest first, and the cursor moves only past what it took, so the rest is
// read by the next run. A run that fails leaves its batch unreviewed, and those messages are read
// again with a later sync's, at most MAX_READS times in all and READ_RETRY_DELAYS_MS apart. What
// arrives over the day's budget waits for a day with budget left, rather than being dropped.

import { spawn, type ChildProcess, type SpawnOptions } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { AwakeClock } from "./awake.ts";
import { readMembers, resolveContext } from "./context.ts";
import { endNow } from "./end.ts";
import { harnessOf, readConfig } from "./hook.ts";
import { INBOX_PROMPT_FILE, MAX_READS, noticeTitles, practicesOf, readWork, retryFiling, runInbox, type BatchMessage, type Member, type OwnNote } from "./inbox.ts";
import { hookStateDir, reportProblem, resolveProblem, USAGE_LIMIT_MARGIN_MS, usageLimitNext } from "./nightly.ts";
import { agentOf, ALWAYS_ON_FILE, ALWAYS_ON_PLACEHOLDER, nodeApi, usageLimitDetail, type ApiAccess } from "./writer.ts";

/** The context the node hands the read hook on stdin, checked. */
export interface ReadContext {
  dataDir: string;
  digestif: string;
  api: ApiAccess;
  deadline: Date;
  /** The notes the member asked a draft reply to (ISS-83154): drafted first, in a run of their own. */
  draftReplies: string[];
  /** The retries the member pressed on "Could not file" notices (DIG-825): each filed again, and its reply written back. */
  filingRetries: FilingRetry[];
  /** The filed links whose work the node asks where it stands, once a day (DIG-851). */
  workLinks: string[];
  /** False when the node ran this only for the draft replies: the circle is not read. */
  readCircle: boolean;
}

/** One press of Try again on a notice: the request's number, the notice's item id and the note it is about. */
export interface FilingRetry {
  request: number;
  item: string;
  hash: string;
}

/** Thrown for a context this behavior refuses; the exit status is 2. */
export class ReadContextError extends Error {}

const isStr = (v: unknown): v is string => typeof v === "string";

export function parseReadContext(text: string): ReadContext {
  let j: unknown;
  try {
    j = JSON.parse(text);
  } catch {
    throw new ReadContextError("stdin is not a JSON object");
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) throw new ReadContextError("stdin is not a JSON object");
  const o = j as Record<string, unknown>;
  if (o["hook"] !== "read") throw new ReadContextError(`hook ${JSON.stringify(o["hook"])} is not "read"`);
  if (!isStr(o["data_dir"]) || o["data_dir"] === "") throw new ReadContextError("data_dir must be a path");
  if (!isStr(o["digestif"]) || o["digestif"] === "") throw new ReadContextError("digestif must be a path");
  const a = o["api"] as Record<string, unknown> | null | undefined;
  const h = a?.["headers"];
  if (typeof a !== "object" || a === null || !isStr(a["url"]) || typeof h !== "object" || h === null || !Object.values(h).every(isStr)) {
    throw new ReadContextError("api must be { url, headers }");
  }
  const deadline = new Date(isStr(o["deadline"]) ? o["deadline"] : NaN);
  if (Number.isNaN(deadline.getTime())) throw new ReadContextError("deadline must be a time");
  const drafts = o["draft_replies"] ?? [];
  if (!Array.isArray(drafts) || !drafts.every(isStr)) throw new ReadContextError("draft_replies must be a list of hashes");
  const retries = o["filing_retries"] ?? [];
  const isRetry = (v: unknown): v is FilingRetry => {
    const r = v as Record<string, unknown> | null;
    return typeof r === "object" && r !== null && Number.isInteger(r["request"]) && isStr(r["item"]) && r["item"] !== "" && isStr(r["hash"]) && r["hash"] !== "";
  };
  if (!Array.isArray(retries) || !retries.every(isRetry)) throw new ReadContextError("filing_retries must be a list of { request, item, hash }");
  const workLinks = o["work_links"] ?? [];
  if (!Array.isArray(workLinks) || !workLinks.every(isStr)) throw new ReadContextError("work_links must be a list of links");
  const readCircle = o["read_circle"] !== false;
  return {
    dataDir: o["data_dir"],
    digestif: o["digestif"],
    api: { url: a["url"], headers: h as Record<string, string> },
    deadline,
    draftReplies: drafts,
    filingRetries: retries.map((r) => ({ request: r.request, item: r.item, hash: r.hash })),
    workLinks,
    readCircle,
  };
}

/** A message handed to a run: a note or an item, decided once. */
export interface Seen {
  hash: string;
  created_at: string;
}

/** A kept item's author and folded text, for the dedupe window. */
export interface Recent {
  author: string;
  text: string;
  created_at: string;
}

/** The out_of_budget problem: reported once a local day, resolved when a day starts under budget. */
export interface BudgetProblem {
  open: boolean;
  reported_day: string | null;
}

/**
 * A message still to be read: one whose run failed, read again with a later batch until it has been
 * read MAX_READS times, or one that arrived over budget (`reads` 0), read on a day with budget left.
 */
export interface Pending {
  hash: string;
  type: "note" | "item";
  created_at: string;
  reads: number;
  /** Not read again before this time: a failed run's messages wait READ_RETRY_DELAYS_MS. */
  after?: string;
}

/**
 * How long a failed run's messages wait before each later read, by how often they were read: a run
 * that failed (the model down, the machine offline) is not retried on every sync, so MAX_READS tries
 * span hours rather than minutes. DIG-239
 */
export const READ_RETRY_DELAYS_MS = [30 * 60_000, 2 * 60 * 60_000];

/** `state.json`: the behavior's own state. */
export interface ReadState {
  /** The hash of the newest feed item handled; null before the first run. */
  cursor: string | null;
  /** The local date the counters are for. */
  day: string;
  /** Per-day counters: `outbound` (answers and work notices sent) and `agent_runs`. Reset when `day` changes. */
  counters: Record<string, number>;
  /** The messages of failed runs, read again with a later batch, and those deferred over budget. */
  pending: Pending[];
  /** Every message decided (kept, deferred over budget, or dropped), so it is decided once. */
  seen: Seen[];
  /** Kept items of the last 24 hours, for the dedupe of near-identical notes. */
  recent: Recent[];
  out_of_budget: BudgetProblem;
}

/** The per-day limits; `<data_dir>/behaviors/read/config.json` may set any of them. */
export interface ReadConfig {
  max_outbound: number;
  max_agent_runs: number;
}

export const DEFAULT_CONFIG: ReadConfig = { max_outbound: 10, max_agent_runs: 30 };

/** A missing file, or a missing or non-count key, takes the default. */
export function loadConfig(stateDir: string): ReadConfig {
  let j: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(readFileSync(join(stateDir, "config.json"), "utf8"));
    if (typeof parsed === "object" && parsed !== null && !Array.isArray(parsed)) j = parsed as Record<string, unknown>;
  } catch {
    /* absent or unreadable: the defaults */
  }
  const n = (k: keyof ReadConfig): number => {
    const v = j[k];
    return typeof v === "number" && Number.isInteger(v) && v >= 0 ? v : DEFAULT_CONFIG[k];
  };
  return { max_outbound: n("max_outbound"), max_agent_runs: n("max_agent_runs") };
}

/** True when a counter is at its limit: nothing that needs an agent run or a message may run. */
export function overBudget(state: ReadState, config: ReadConfig): boolean {
  return (state.counters["outbound"] ?? 0) >= config.max_outbound || (state.counters["agent_runs"] ?? 0) >= config.max_agent_runs;
}

/** Counts text the way the dedupe compares it: whitespace folded to single spaces. */
export const foldText = (s: string): string => s.replace(/\s+/g, " ").trim();

export const DEDUPE_WINDOW_MS = 24 * 3_600_000;
/** A chain of this many messages with no `person` voice in it is dropped. */
export const MAX_CHAIN = 3;
/** How many Inbox items one sync reads: a page of GET /items. */
export const ITEMS_LIMIT = 200;

/** How many of the member's own shared notes a run is handed, and how far back. */
export const OWN_NOTES = 3;
export const OWN_NOTES_WINDOW_MS = 14 * 86_400_000;

export const readStateDir = (dataDir: string): string => join(dataDir, "behaviors", "read");

export function localDay(now: Date): string {
  const p = (n: number) => String(n).padStart(2, "0");
  return `${now.getFullYear()}-${p(now.getMonth() + 1)}-${p(now.getDate())}`;
}

export function emptyState(day: string): ReadState {
  return { cursor: null, day, counters: {}, pending: [], seen: [], recent: [], out_of_budget: { open: false, reported_day: null } };
}

const isRecord = (v: unknown): v is Record<string, number> => typeof v === "object" && v !== null && !Array.isArray(v);

/** A missing file is the empty state; the counters of an earlier day are dropped. */
export function loadState(stateDir: string, day: string): ReadState {
  let raw: string;
  try {
    raw = readFileSync(join(stateDir, "state.json"), "utf8");
  } catch {
    return emptyState(day);
  }
  let j: Record<string, unknown>;
  try {
    j = JSON.parse(raw) as Record<string, unknown>;
  } catch {
    throw new Error(`${join(stateDir, "state.json")} is not JSON`);
  }
  const seen = Array.isArray(j["seen"]) ? (j["seen"] as Seen[]).filter((s) => isStr(s?.hash) && isStr(s?.created_at)) : [];
  const sameDay = j["day"] === day;
  const counters = sameDay && isRecord(j["counters"]) ? j["counters"] : {};
  const pending = Array.isArray(j["pending"])
    ? (j["pending"] as Pending[]).filter((x) => isStr(x?.hash) && (x.type === "note" || x.type === "item") && isStr(x.created_at) && typeof x.reads === "number" && (x.after === undefined || isStr(x.after)))
    : [];
  const recent = Array.isArray(j["recent"])
    ? (j["recent"] as Recent[]).filter((r) => isStr(r?.author) && isStr(r?.text) && isStr(r?.created_at))
    : [];
  const b = j["out_of_budget"] as Partial<BudgetProblem> | null | undefined;
  const out_of_budget: BudgetProblem = { open: b?.open === true, reported_day: isStr(b?.reported_day) ? b.reported_day : null };
  return { cursor: isStr(j["cursor"]) ? j["cursor"] : null, day, counters, pending, seen, recent, out_of_budget };
}

/** Writes the whole file through a temp file and a rename. */
export function saveState(stateDir: string, state: ReadState): void {
  mkdirSync(stateDir, { recursive: true });
  const file = join(stateDir, "state.json");
  const tmp = `${file}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(state, null, 2) + "\n");
  renameSync(tmp, file);
}

/** A feed item, as far as this behavior reads it. */
interface FeedItem {
  hash: string;
  kind?: string;
  created_at: string;
  author: { identity: string; name?: string };
  voice?: string;
  preview?: string;
  status_note?: unknown;
}

/** An Inbox item, as far as this behavior reads it (spec/digestif-node.json, item_summary and item). */
interface InboxItem {
  id: string;
  hash?: string;
  kind: string;
  subject?: string;
  voice?: string;
  author: { identity: string; name?: string };
  status: string;
  title: string;
  detail?: string;
  created_at: string;
  reviewed_at?: string;
  options?: { id: string; label: string }[];
  answers?: { text: string; author?: { name?: string } }[];
}

export const FEED_LIMIT = 200;

/**
 * The most messages one run hands the Inbox agent, the failed ones read again included: a member back
 * after weeks would otherwise hand it the whole backlog in one prompt, which fails every time and is
 * dropped unread after MAX_READS. What is past the cap waits for the next run, oldest first.
 */
export const MAX_BATCH = 40;

/** Why a message was dropped, or `kept`. */
export type Reason = "kept" | "status_note" | "own" | "not_a_note" | "seen" | "muted" | "duplicate" | "over_budget" | "chain_depth";

export interface ReadOptions {
  ctx: ReadContext;
  /** `--plan`: print what would run and why; call no model; write no state, cursor or problem record. */
  plan?: boolean;
  now?: Date;
  /** Where `--plan` prints its lines. */
  out?: (line: string) => void;
  /** The wall clock, in milliseconds; tests move it to stand in for a sleep. */
  wall?: () => number;
  log?: (line: string) => void;
  /** How long one call to the node may go unanswered, in milliseconds; tests shorten it. */
  requestTimeout?: number;
  /** The most messages one run hands the agent; MAX_BATCH unless a test sets it. */
  maxBatch?: number;
}

/** How long one call to the node may go unanswered before the run fails naming it. */
export const REQUEST_TIMEOUT_MS = 30_000;

/**
 * The exit status of a run that read and recorded its batch and left messages past it, which the node
 * takes as a success that makes the read due again on its next pass (docs/behaviors.md). DIG-294
 */
export const LEFT_MORE = 3;

/**
 * One run. Returns the exit status: 0 once what was read is recorded (or nothing was new), LEFT_MORE
 * when it was and messages past the batch are left for the next run while the day's budget has runs
 * left, 1 when the feed or the state file could not be read or the deadline passed first (the cursor
 * stays, so the next run reads it again), 2 when the api is not the node's loopback address.
 */
export async function runRead(options: ReadOptions): Promise<number> {
  const { ctx } = options;
  const now = options.now ?? new Date();
  const log = options.log ?? ((l: string) => console.log(`${new Date().toISOString()} ${l}`));
  const stateDir = readStateDir(ctx.dataDir);
  const cap = options.maxBatch ?? MAX_BATCH;
  // The node measures the deadline in time the machine is awake: a sleep moves it later by as long.
  const clock = new AwakeClock(options.wall).start();
  const wall = options.wall ?? Date.now;
  const left = (): number => ctx.deadline.getTime() + clock.slept() - wall();

  const request = async (method: string, path: string, params: Record<string, string> = {}, body?: unknown, allow404 = false): Promise<unknown> => {
    if (left() <= 0) throw new DeadlinePassed();
    const url = new URL(`/api/v0/${path}`, base);
    for (const [k, v] of Object.entries(params)) url.searchParams.set(k, v);
    const limit = options.requestTimeout ?? REQUEST_TIMEOUT_MS;
    const wait = Math.min(left(), limit);
    // The body is read under the same signal as the headers, so both sit inside the catch: a node that
    // sends its headers and then stalls the body is a call that went unanswered too. DIG-132
    try {
      const res = await fetch(url, {
        method,
        headers: body === undefined ? headers : { ...headers, "content-type": "application/json" },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        signal: AbortSignal.timeout(wait),
      });
      if (allow404 && res.status === 404) return null;
      if (!res.ok) throw new Error(`${path}: HTTP ${res.status}`);
      return (await res.json()) as unknown;
    } catch (e) {
      // A bare abort says only "The operation was aborted due to timeout": name the call that went unanswered.
      if ((e as Error).name !== "TimeoutError") throw e;
      if (wait < limit) throw new DeadlinePassed();
      throw new Error(`${method} ${path}: the node did not answer in ${Math.round(limit / 1000)}s`, { cause: e });
    }
  };
  const get = (path: string, params: Record<string, string> = {}, allow404 = false) => request("GET", path, params, undefined, allow404);
  type Msg = { voice?: string; reply_to?: string; text?: string; kind?: string };
  const message = async (hash: string): Promise<Msg | null> => {
    const m = await get(`messages/${encodeURIComponent(hash)}`, {}, true);
    return typeof m === "object" && m !== null ? m : null;
  };
  /** True when the item's reply chain has MAX_CHAIN messages or more and none is a person's; `first` is the item's own message. */
  const chainTooDeep = async (item: FeedItem, first: Msg | null): Promise<boolean> => {
    if (item.voice === "person") return false;
    let count = 1;
    let m = first;
    for (;;) {
      const parent = m?.reply_to;
      if (!isStr(parent) || parent === "") return false;
      m = await message(parent);
      if (m === null) return false;
      count++;
      if (m.voice === "person") return false;
      if (count >= MAX_CHAIN) return true;
    }
  };
  const say = (l: string): void => {
    if (!options.plan) log(l);
  };

  let base: URL;
  let headers: Record<string, string>;
  try {
    ({ base, headers } = nodeApi(ctx.api));
  } catch (e) {
    clock.stop();
    log(`refused: ${(e as Error).message}`);
    return 2;
  }
  const page = async (before: string | undefined): Promise<FeedItem[]> => {
    const body = await get("feed", { limit: String(FEED_LIMIT), ...(before === undefined ? {} : { before }) });
    if (!Array.isArray(body)) throw new Error("feed: not a list");
    return body as FeedItem[];
  };
  /** The Inbox items that reached the member and no run has reviewed: from anyone but the member and their node. */
  const unreviewedItems = async (self: string): Promise<InboxItem[]> => {
    const body = await get("items", { limit: String(ITEMS_LIMIT) }, true);
    if (body === null) return [];
    if (!Array.isArray(body)) throw new Error("items: not a list");
    // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so
    // it cannot import ui/src/generated; draft is the node API's item status for an item not yet sent
    return (body as InboxItem[]).filter((i) => i.author.identity !== self && i.voice !== "node" && i.status !== "draft" && i.reviewed_at === undefined);
  };

  try {
    const state = loadState(stateDir, localDay(now));
    const config = loadConfig(stateDir);
    const over = overBudget(state, config);
    let overDrop = false;
    let runProblem = false;
    // A day that starts under budget closes the problem an earlier day opened, unless this run dropped something over budget
    // or reported a run problem: resolving the job without a source would close that one too.
    const settle = async (): Promise<void> => {
      if (options.plan || over || overDrop || runProblem || !state.out_of_budget.open) return;
      const err = await resolveProblem(ctx.digestif, "read_circle");
      if (err !== undefined) {
        log(`could not resolve the out_of_budget problem: ${err}`);
        return;
      }
      state.out_of_budget.open = false;
      saveState(stateDir, state);
    };
    const fresh: FeedItem[] = [];
    let newest: string | undefined;
    let before: string | undefined;
    for (;;) {
      const items = await page(before);
      if (items.length === 0) break;
      newest ??= items[0]!.hash;
      const at = items.findIndex((i) => i.hash === state.cursor);
      fresh.push(...(at < 0 ? items : items.slice(0, at)));
      if (at >= 0) break;
      const oldest = items[items.length - 1]!.created_at;
      if (oldest === before) break;
      before = oldest;
    }
    const rows = (await readMembers((path, params) => get(path, params))) as { identity?: string; name?: string; is_self?: boolean; muted?: boolean; status?: string }[];
    const self = rows.find((m) => m.is_self === true)?.identity;
    if (self === undefined) throw new Error("members: no entry is the member's own");
    const muted = new Set(rows.filter((m) => m.muted === true).map((m) => m.identity));
    const known = new Set(state.seen.map((s) => s.hash));
    const pendingHashes = new Set(state.pending.map((p) => p.hash));
    const items = (await unreviewedItems(self)).filter((i) => i.hash !== undefined && !pendingHashes.has(i.hash));
    if (ctx.draftReplies.length === 0 && ctx.filingRetries.length === 0 && ctx.workLinks.length === 0 && fresh.length === 0 && items.every((i) => known.has(i.hash!)) && state.pending.length === 0) {
      await settle();
      say("nothing new");
      return 0;
    }
    state.recent = state.recent.filter((r) => now.getTime() - Date.parse(r.created_at) < DEDUPE_WINDOW_MS);
    const nameOf = (identity: string) => rows.find((m) => m.identity === identity)?.name ?? identity;
    const batch: BatchMessage[] = [];
    const add = (m: Omit<BatchMessage, "ref">) => batch.push({ ref: `m${batch.length + 1}`, ...m });
    const kept: Pending[] = [];
    const keep = (hash: string, type: Pending["type"], created_at: string) => {
      known.add(hash);
      state.seen.push({ hash, created_at });
      kept.push({ hash, type, created_at, reads: 0 });
    };
    // Over budget, a message waits in pending, unread, for a day with budget left: the cursor moves
    // past a note, so pending is the only place it is still held.
    const defer = (hash: string, type: Pending["type"], created_at: string) => {
      known.add(hash);
      state.seen.push({ hash, created_at });
      state.pending.push({ hash, type, created_at, reads: 0 });
    };
    /** An item in the batch's shape, read in full. */
    const itemMessage = async (id: string): Promise<Omit<BatchMessage, "ref"> | null> => {
      const i = (await get(`items/${encodeURIComponent(id)}`, {}, true)) as InboxItem | null;
      if (i === null || i.hash === undefined) return null;
      return {
        hash: i.hash,
        type: i.kind,
        author: i.author.identity,
        author_name: i.author.name ?? nameOf(i.author.identity),
        voice: i.voice ?? "agent",
        created_at: i.created_at,
        text: [i.title, i.detail ?? ""].filter((t) => t.trim() !== "").join("\n\n"),
        link: new URL(`/inbox/${encodeURIComponent(id)}`, base).href,
        ...(i.subject === undefined ? {} : { subject: i.subject }),
        ...(i.options === undefined || i.options.length === 0 ? {} : { options: i.options.map((o) => o.label) }),
        ...(i.answers === undefined || i.answers.length === 0 ? {} : { answers: i.answers.map((a) => `${a.author?.name ?? "someone"}: ${a.text}`) }),
      };
    };
    const noteMessage = (hash: string, author: string, voice: string, created_at: string, text: string): Omit<BatchMessage, "ref"> => ({
      hash,
      type: "note",
      author,
      author_name: nameOf(author),
      voice,
      created_at,
      text,
      link: new URL(`/feed/${encodeURIComponent(hash)}`, base).href,
    });
    /** The member's own notes that went out in the window, newest first: what they work on and are stuck on. */
    const ownNotes = async (): Promise<OwnNote[]> => {
      const body = (await get("notes", { limit: "10" }, true)) as { notes?: { id?: string; status?: string; shared_at?: string }[] } | null;
      const shared = (body?.notes ?? []).filter(
        // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping,
        // so it cannot import ui/src/generated; approved and auto_approved are the node API's note statuses of a note that went out
        (n) => isStr(n.id) && isStr(n.shared_at) && (n.status === "approved" || n.status === "auto_approved") && now.getTime() - Date.parse(n.shared_at) < OWN_NOTES_WINDOW_MS,
      );
      const out: OwnNote[] = [];
      for (const n of shared.slice(0, OWN_NOTES)) {
        const note = (await get(`notes/${encodeURIComponent(n.id!)}`, {}, true)) as { version?: { text?: unknown } } | null;
        const text = note?.version?.text;
        if (isStr(text) && text.trim() !== "") out.push({ shared_at: n.shared_at!, text });
      }
      return out;
    };

    /** Everything a run of the Inbox agent is handed besides its batch, read from the node now. */
    const agentArgs = async (): Promise<Omit<Parameters<typeof runInbox>[0], "batch">> => {
      const hookConfig = await readConfig(hookStateDir(ctx.dataDir));
      const textOf = (body: unknown): string => {
        const t = (body as { text?: unknown } | null)?.text;
        return isStr(t) ? t : "";
      };
      const saved = await get("settings/inbox_agent", {}, true);
      // Read strictly, through this run's own reader so the deadline holds: an answer is never
      // checked against an empty deny list because a read failed (DIG-204).
      const context = await resolveContext((path, params) => get(path, params), hookConfig);
      return {
        stateDir,
        harness: harnessOf(hookConfig),
        inboxPrompt: saved === null ? await readFile(INBOX_PROMPT_FILE, "utf8") : textOf(saved),
        practices: practicesOf(saved),
        brief: context.brief,
        rules: context.rules,
        learnings: context.learnings,
        deny: context.deny,
        allow: context.allow,
        // A revoked identity is a row of Members (DES-376) but no one the agent can address.
        members: rows.filter((m) => isStr(m.identity) && m.status !== "revoked").map((m): Member => ({ identity: m.identity!, name: m.name ?? m.identity!, is_self: m.is_self === true })),
        ownNotes: await ownNotes(),
        post: async (body) => (await request("POST", "inbox_agent/runs", {}, body)) as Awaited<ReturnType<Parameters<typeof runInbox>[0]["post"]>>,
        log,
      };
    };

    // ISS-83154: the draft replies the member asked for, first and in a run of their own, which records nothing but the drafts.
    // The member asked, so the day's budget does not hold them back; the run still counts against it.
    // `--plan` names the drafts and retries the context asks for and runs none of them: each runs a model
    // and writes (the agent counter, the filing ledger, the node's replies).
    if (options.plan) {
      for (const hash of ctx.draftReplies) (options.out ?? console.log)(`${hash} draft reply asked for`);
      for (const press of ctx.filingRetries) (options.out ?? console.log)(`${press.item} retry filing (request ${press.request})`);
    }
    if (ctx.draftReplies.length > 0 && !options.plan) {
      const asked: BatchMessage[] = [];
      for (const hash of ctx.draftReplies) {
        const m = await message(hash);
        const author = (m as { author?: { identity?: string } } | null)?.author?.identity;
        if (m === null || !isStr(author) || author === self || !isStr(m.text) || m.text.trim() === "") {
          log(`${hash}: no note of another member's to draft a reply to`);
          continue;
        }
        const created = (m as { created_at?: unknown }).created_at;
        asked.push({ ref: `m${asked.length + 1}`, ...noteMessage(hash, author, m.voice ?? "agent", isStr(created) ? created : "", m.text), asked: true });
      }
      if (asked.length > 0) {
        state.counters["agent_runs"] = (state.counters["agent_runs"] ?? 0) + 1;
        saveState(stateDir, state);
        const drafted = await runInbox({ ...(await agentArgs()), batch: asked, draftOnly: true });
        if (drafted.status === "done") log(`the Inbox agent drafted ${drafted.kept} of ${asked.length} replies the member asked for`);
        else log(`the Inbox agent's draft of ${asked.length} replies failed: ${drafted.why}`);
      }
    }
    // DIG-825: each press of Try again on a "Could not file" notice files the notice's failed ideas again
    // (retryFiling, under the same lock a read pass files under) and writes one reply back for the press.
    // A press that cannot be answered writes nothing: the node settles it failed when this run exits.
    // The agent's arguments are read once for all of them, and each press that runs the harness counts
    // as one agent run against the day's budget, as a draft run does.
    let retryArgs: Awaited<ReturnType<typeof agentArgs>> | undefined;
    if (ctx.filingRetries.length > 0 && !options.plan) {
      try {
        retryArgs = await agentArgs();
      } catch (e) {
        if (e instanceof DeadlinePassed) throw e;
        log(`the filing retries are skipped, the agent's arguments could not be read: ${(e as Error).message}`);
      }
    }
    for (const press of retryArgs === undefined ? [] : ctx.filingRetries) {
      try {
        const notice = (await get(`items/${encodeURIComponent(press.item)}`, {}, true)) as { title?: unknown; detail?: unknown } | null;
        const m = await message(press.hash);
        const author = (m as { author?: { identity?: string } } | null)?.author?.identity;
        if (notice === null || m === null || !isStr(author) || !isStr(m.text) || m.text.trim() === "") {
          log(`${press.item}: the notice or the note it is about is gone, so nothing is retried`);
          continue;
        }
        const created = (m as { created_at?: unknown }).created_at;
        const note: BatchMessage = { ref: "m1", ...noteMessage(press.hash, author, m.voice ?? "agent", isStr(created) ? created : "", m.text) };
        const titles = noticeTitles(isStr(notice.title) ? notice.title : "", isStr(notice.detail) ? notice.detail : "");
        state.counters["agent_runs"] = (state.counters["agent_runs"] ?? 0) + 1;
        saveState(stateDir, state);
        const { text } = await retryFiling(note, titles, retryArgs!);
        if (text.trim() === "") {
          log(`${press.item}: the retry came to no reply`);
          continue;
        }
        try {
          await request("POST", "inbox_agent/retries", {}, { request: press.request, text });
        } catch (e) {
          if (e instanceof DeadlinePassed) throw e;
          // The idea may be filed already: try the write once more, and keep the reply in the log if it fails again.
          try {
            await request("POST", "inbox_agent/retries", {}, { request: press.request, text });
          } catch (e2) {
            if (e2 instanceof DeadlinePassed) throw e2;
            // 422 is the node's not_handed: the first POST was recorded and only its response was lost.
            if (!/: HTTP 422$/.test((e2 as Error).message)) {
              log(`${press.item}: the retry's reply could not be recorded (${(e2 as Error).message}); it read: ${text.replace(/\n/g, " | ")}`);
              continue;
            }
          }
        }
        log(`${press.item}: retried the filing, one reply`);
      } catch (e) {
        if (e instanceof DeadlinePassed) throw e;
        log(`${press.item}: the retry failed: ${(e as Error).message}`);
      }
    }
    // DIG-851: where the work filed for the circle's ideas stands, once a day when the node asks: one
    // run reads every link and the node tells each credit's reader what changed. It counts against the
    // day's budget and waits for a day with budget left; what cannot be read is reported as nothing.
    // The post tells the node the links were read: a run skipped or failed posts none, and the node asks again.
    if (ctx.workLinks.length > 0 && options.plan) (options.out ?? console.log)(`${ctx.workLinks.length} filed links to read where they stand`);
    else if (ctx.workLinks.length > 0 && !over) {
      try {
        state.counters["agent_runs"] = (state.counters["agent_runs"] ?? 0) + 1;
        saveState(stateDir, state);
        const work = await readWork(ctx.workLinks, await agentArgs());
        if (work !== null) {
          const told = (await request("POST", "inbox_agent/work", {}, { work })) as { problems?: string[] };
          for (const p of told.problems ?? []) log(`the node did not report: ${p}`);
          log(`read where ${work.length} of ${ctx.workLinks.length} filed links stand`);
        }
      } catch (e) {
        if (e instanceof DeadlinePassed) throw e;
        log(`the filed work could not be read: ${(e as Error).message}`);
      }
    }
    if (!ctx.readCircle) {
      if (!options.plan) saveState(stateDir, state);
      return 0;
    }

    // The failed messages read again come first in the batch; what is past the cap, and a failed
    // run's messages not yet due again (READ_RETRY_DELAYS_MS), stay pending as they are.
    const due = (p: Pending) => p.after === undefined || Date.parse(p.after) <= now.getTime();
    const retried = over ? [] : state.pending.filter(due).slice(0, cap);
    const waiting = state.pending.filter((p) => !retried.includes(p));
    // Notes: oldest first, so of two near-identical notes the earlier is the one kept. Once the batch
    // is full the rest are not looked at: the cursor stays on the last note looked at (`through`), and
    // the next run reads on from there.
    const notes: { i: FeedItem; text: string }[] = [];
    let through = newest;
    let carried = 0;
    const oldestFirst = [...fresh].reverse();
    for (const [n, i] of oldestFirst.entries()) {
      if (retried.length + notes.length >= cap) {
        carried = oldestFirst.length - n;
        through = oldestFirst[n - 1]?.hash ?? state.cursor ?? undefined;
        if (options.plan) (options.out ?? console.log)(`${carried} feed items left for the next run: the batch holds ${cap}`);
        break;
      }
      let reason: Reason = "kept";
      let text = "";
      let own: Msg | null = null;
      const at = Date.parse(i.created_at);
      if (i.status_note !== undefined && i.status_note !== null) reason = "status_note";
      else if (i.author.identity === self) reason = "own";
      // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping,
      // so it cannot import ui/src/generated; summary is the relay envelope kind a note travels as
      else if (i.kind !== undefined && i.kind !== "summary") reason = "not_a_note";
      else if (known.has(i.hash)) reason = "seen";
      else if (muted.has(i.author.identity)) {
        reason = "muted";
        // The node filters muted members before any agent run; seeing one here means it no longer does.
        say(`a muted member's item ${i.hash} is in the feed; the node should have filtered it`);
      } else if (over) reason = "over_budget";
      else {
        // The feed's preview is only the first line; the dedupe compares the message's full text, fetched once.
        own = await message(i.hash);
        text = isStr(own?.text) ? own.text : (i.preview ?? "");
      }
      const folded = foldText(text);
      if (reason !== "kept") {
        /* decided above */
      } else if (folded !== "" && state.recent.some((r) => r.author === i.author.identity && r.text === folded && Math.abs(at - Date.parse(r.created_at)) < DEDUPE_WINDOW_MS)) {
        reason = "duplicate";
      } else if (await chainTooDeep(i, own)) reason = "chain_depth";
      if (options.plan) {
        (options.out ?? console.log)(`${i.hash} ${reason === "kept" ? "keep" : "drop"} ${reason}`);
        if (reason === "kept") state.recent.push({ author: i.author.identity, text: folded, created_at: i.created_at });
        continue;
      }
      if (reason === "status_note" || reason === "own" || reason === "seen" || reason === "not_a_note") continue;
      if (reason === "over_budget") {
        overDrop = true;
        defer(i.hash, "note", i.created_at);
        continue;
      }
      if (reason !== "kept") {
        known.add(i.hash);
        state.seen.push({ hash: i.hash, created_at: i.created_at });
        continue;
      }
      state.recent.push({ author: i.author.identity, text: folded, created_at: i.created_at });
      keep(i.hash, "note", i.created_at);
      notes.push({ i, text });
    }
    // Items: every one that reached the member and no run has reviewed, oldest first.
    const newItems: InboxItem[] = [];
    for (const i of [...items].sort((a, b) => a.created_at.localeCompare(b.created_at))) {
      const reason: Reason = known.has(i.hash!) ? "seen" : muted.has(i.author.identity) ? "muted" : over ? "over_budget" : "kept";
      if (options.plan) {
        (options.out ?? console.log)(`${i.hash} ${reason === "kept" ? "keep" : "drop"} ${reason}`);
        continue;
      }
      if (reason === "seen") continue;
      if (reason === "over_budget") {
        overDrop = true;
        defer(i.hash!, "item", i.created_at);
        continue;
      }
      if (reason !== "kept") {
        known.add(i.hash!);
        state.seen.push({ hash: i.hash!, created_at: i.created_at });
        continue;
      }
      newItems.push(i);
    }
    if (options.plan) {
      for (const p of state.pending) (options.out ?? console.log)(`${p.hash} keep again (read ${p.reads} of ${MAX_READS})`);
      return 0;
    }

    // The batch: what failed before and is due again, or was deferred, then what is new, `cap` in all.
    const again: Pending[] = [];
    for (const p of retried) {
      if (p.type === "item") {
        const m = await itemMessage(p.hash);
        if (m !== null) {
          add(m);
          again.push(p);
        }
      } else {
        const m = await message(p.hash);
        if (m !== null) {
          add(noteMessage(p.hash, (m as { author?: { identity?: string } }).author?.identity ?? "", m.voice ?? "agent", p.created_at, m.text ?? ""));
          again.push(p);
        }
      }
    }
    for (const { i, text } of notes) {
      add(noteMessage(i.hash, i.author.identity, i.voice ?? "agent", i.created_at, text));
    }
    for (const i of newItems) {
      // An item past the cap is neither seen nor reviewed, so the next run reads it from the node again.
      if (batch.length >= cap) {
        carried++;
        continue;
      }
      const m = await itemMessage(i.id);
      if (m === null) continue;
      add(m);
      keep(i.hash!, "item", i.created_at);
    }
    if (batch.length > 0) {
      state.counters["agent_runs"] = (state.counters["agent_runs"] ?? 0) + 1;
      // The batch is decided once: the state is saved before the run, with every message pending.
      const read = [...again, ...kept].map(({ after: _after, ...p }) => ({ ...p, reads: p.reads + 1 }));
      state.pending = [...read, ...waiting];
      saveState(stateDir, state);
      const args = await agentArgs();
      const done = await runInbox({ ...args, batch });
      if (done.status === "failed" && done.limited !== undefined) {
        // A usage limit is no read of the batch and no run of the day's budget: it waits, unread,
        // until the limit's reset (or a backoff past its window) and is read then (DIG-371).
        runProblem = true;
        state.counters["agent_runs"] = Math.max(0, (state.counters["agent_runs"] ?? 1) - 1);
        const next = usageLimitNext(done.limited.reset, 1, now.getTime());
        const after = new Date(next.at).toISOString();
        state.pending = [...[...again, ...kept].map(({ after: _after, ...p }) => ({ ...p, after })), ...waiting];
        log(`the Inbox agent's run over ${batch.length} met the usage limit, read again after ${after}: ${done.why}`);
        const agent = args.harness.agent ?? agentOf(args.harness.harness ?? "claude");
        const detail = usageLimitDetail(agent, "the Inbox agent", next.named ? next.at - USAGE_LIMIT_MARGIN_MS : next.at, next.named, now.getTime());
        const err = await reportProblem(ctx.digestif, "read_circle", done.problem, undefined, sentence(detail));
        if (err !== undefined) log(`could not report the problem: ${err}`);
      } else if (done.status === "done") {
        state.pending = waiting;
        const sent = done.sent + done.items;
        if (sent > 0) state.counters["outbound"] = (state.counters["outbound"] ?? 0) + sent;
        log(`the Inbox agent read ${batch.length}: ${done.sent} answered, ${done.kept} answers kept for the member, ${done.filed} ideas filed, ${done.adopted} practices adopted, ${done.items} items written`);
      } else {
        runProblem = true;
        const dropped = read.filter((p) => p.reads >= MAX_READS);
        const retryAt = (reads: number) => new Date(now.getTime() + (READ_RETRY_DELAYS_MS[reads - 1] ?? READ_RETRY_DELAYS_MS.at(-1)!)).toISOString();
        state.pending = [...read.filter((p) => p.reads < MAX_READS).map((p) => ({ ...p, after: retryAt(p.reads) })), ...waiting];
        log(`the Inbox agent's run over ${batch.length} failed: ${done.why}`);
        if (dropped.length > 0) log(`read ${MAX_READS} times without a run finishing, left unreviewed: ${dropped.map((p) => p.hash).join(", ")}`);
        const err = await reportProblem(ctx.digestif, "read_circle", done.problem, undefined, sentence(done.why));
        if (err !== undefined) log(`could not report the problem: ${err}`);
      }
    }
    if (overDrop && state.out_of_budget.reported_day !== state.day) {
      const err = await reportProblem(ctx.digestif, "read_circle", "out_of_budget");
      if (err === undefined) state.out_of_budget = { open: true, reported_day: state.day };
      else log(`could not report the out_of_budget problem: ${err}`);
    }
    state.cursor = through ?? state.cursor;
    saveState(stateDir, state);
    await settle();
    log(`read ${fresh.length} new feed items and ${items.length} unreviewed items, ran over ${batch.length}`);
    if (carried > 0) log(`${carried} past the batch of ${cap} are left for the next run`);
    // The node runs the next read on its next pass only for a run that left due messages behind and
    // whose agent run finished, while the day's budget still allows one: a failed run's batch waits
    // for its retry delay, and a spent budget defers what is left to a day with budget.
    const leftDue = carried > 0 || (!over && waiting.some(due));
    if (leftDue && !runProblem && !overBudget(state, config)) {
      log("more is left past the batch: the node runs the next read on its next pass");
      return LEFT_MORE;
    }
    return 0;
  } catch (e) {
    const why = e instanceof DeadlinePassed ? "the deadline passed before the feed was read" : `the run failed: ${(e as Error).message}`;
    log(e instanceof DeadlinePassed ? `${why}; the cursor stays` : `failed: ${(e as Error).message}`);
    // The run says why it failed itself, so the node's notice carries it (ISS-85467); the plan writes no problem record.
    if (!options.plan) {
      const err = await reportProblem(ctx.digestif, "read_circle", "failed", undefined, sentence(why));
      if (err !== undefined) log(`could not report the problem: ${err}`);
    }
    return 1;
  } finally {
    clock.stop();
  }
}

class DeadlinePassed extends Error {}

/** What a run's failure says to the member, as the problem's detail: one sentence, at most 300 characters. */
export function sentence(why: string): string {
  const t = why.replace(/\s+/g, " ").trim();
  const s = t.charAt(0).toUpperCase() + t.slice(1);
  const cut = s.length > 300 ? `${s.slice(0, 299)}…` : s;
  return /[.!?…]$/.test(cut) ? cut : `${cut}.`;
}

/** Child processes this run started (a harness, in the later stories), so a SIGTERM can end them. */
const children = new Set<ChildProcess>();

/** Starts a child in its own process group and tracks it until it exits. */
export function startChild(command: string, args: string[], options: SpawnOptions = {}): ChildProcess {
  const child = spawn(command, args, { ...options, detached: true });
  children.add(child);
  child.once("exit", () => children.delete(child));
  return child;
}

/** Kills every tracked child's whole process group. Synchronous: it runs in a signal handler. */
export function killChildren(): number {
  let n = 0;
  for (const c of children) {
    try {
      if (c.pid !== undefined) process.kill(-c.pid, "SIGKILL");
      n++;
    } catch {
      /* already gone */
    }
  }
  children.clear();
  return n;
}

/** The node's deadline is a SIGTERM: end the children, then the process. */
export function endOnSigterm(): void {
  process.once("SIGTERM", () => {
    killChildren();
    endNow(143);
  });
}

/**
 * The system prompt for a later story's model call: the template with the always-on rules, read from
 * prompts/always-on.md (ALWAYS_ON_FILE) and not copied here. A template without the placeholder is
 * refused rather than run without the rules.
 */
export function buildReadPrompt(template: string, alwaysOnFile: string = ALWAYS_ON_FILE): string {
  if (!template.includes(ALWAYS_ON_PLACEHOLDER)) {
    throw new Error(`the prompt does not include ${ALWAYS_ON_PLACEHOLDER}; every prompt that acts for a member does`);
  }
  const rules = readFileSync(alwaysOnFile, "utf8").trim();
  return template.split(ALWAYS_ON_PLACEHOLDER).join(rules);
}
