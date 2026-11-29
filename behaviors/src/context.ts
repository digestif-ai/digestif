// What a behaviour run's writer and checks run against (docs/behaviors.md, The checks): the brief,
// Rules, Learnings and the deny list read from the node, the names that never match, and the
// member's config.json overrides. Every entry point (the nightly, revise and check hooks, the Inbox
// run, the standalone CLIs) resolves it here, so a read is never taken as empty in one of them and
// strict in another (DIG-204).

import { readFile } from "node:fs/promises";
import { readDenyList, type DenyEntry } from "./deny.ts";
import { nodeApi, type ApiAccess, type NodeAccess } from "./writer.ts";

/**
 * One GET of the node's local API (`/api/v0/<path>`, `params` as its query), answering the parsed
 * body. A non-2xx answer throws `<path>: HTTP <status>`; the read hook's own reader, which keeps its
 * deadline, has this shape.
 */
export type NodeGet = (path: string, params?: Record<string, string>) => Promise<unknown>;

/** What the node serves a run: the brief, Rules, Learnings, the deny list and the circle's names. */
export interface NodeContext {
  brief: string;
  rules: string;
  learnings: string;
  deny: DenyEntry[];
  /** Every member's name and agent name in the circle, as the node's signing check allows them. */
  names: string[];
}

/** What a run's writer and checks use: the node's context with the member's overrides applied. */
export interface RunContext {
  brief: string;
  rules: string;
  learnings: string;
  deny: DenyEntry[];
  /** The names the checks never remove: config.json's `allow`, then the circle's names. */
  allow: string[];
}

/** The overrides config.json (or a CLI's flags) carries: `brief` and `rules` are files. */
export interface ContextConfig {
  brief?: string;
  rules?: string;
  allow?: string[];
}

/** A NodeGet over `access`, checked to be the node's loopback address before any header is sent. */
export function nodeGet(access: NodeAccess | ApiAccess): NodeGet {
  const { base, headers } = nodeApi(access);
  return async (path, params = {}) => {
    const url = new URL(`/api/v0/${path}`, base);
    for (const [k, v] of Object.entries(params)) url.searchParams.set(k, v);
    const res = await fetch(url, { headers, signal: AbortSignal.timeout(5_000) });
    if (!res.ok) throw new Error(`${path}: HTTP ${res.status}`);
    return (await res.json()) as unknown;
  };
}

const textOf = (body: unknown): string => {
  const t = (body as { text?: unknown } | null)?.text;
  return typeof t === "string" ? t : "";
};

/** The largest page GET /members serves (node/web/api.ml limit_param). */
export const MEMBERS_PAGE = 200;

/**
 * Every row of GET /members, read page by page: each page after the first starts after the identity
 * that ended the one before (the `cursor`, node/web/api.ml member_page), until a page comes back
 * short. A body that is not a list, a full page whose last row has no identity, or a page that
 * repeats a member already read is a failed read, never fewer members.
 */
export async function readMembers(get: NodeGet): Promise<Record<string, unknown>[]> {
  const rows: Record<string, unknown>[] = [];
  const seen = new Set<string>();
  let cursor: string | undefined;
  for (;;) {
    const body = await get("members", { limit: String(MEMBERS_PAGE), ...(cursor === undefined ? {} : { cursor }) });
    if (!Array.isArray(body)) throw new Error("members: not a list");
    const page = body as Record<string, unknown>[];
    for (const m of page) {
      const id = m["identity"];
      if (typeof id !== "string") continue;
      if (seen.has(id)) throw new Error(`members: the page after ${cursor ?? "none"} repeats ${id}`);
      seen.add(id);
    }
    rows.push(...page);
    if (page.length < MEMBERS_PAGE) return rows;
    const last = page[page.length - 1]?.["identity"];
    if (typeof last !== "string" || last === "") throw new Error("members: a full page ends on a row with no identity");
    cursor = last;
  }
}

/**
 * The circle's member and agent names from every page of GET /members, the mirror of the node's
 * circle_names (node/web/api.ml).
 */
function circleNames(rows: Record<string, unknown>[]): string[] {
  const names = rows.flatMap((m) => [m["name"], m["agent_name"]]);
  return names.filter((n): n is string => typeof n === "string" && n.trim() !== "");
}

/**
 * The brief, Rules, Learnings, the deny list and the circle's names (GET /brief, /rules, /learnings,
 * /rules/deny and /members, spec/digestif-node.json). Any failed read rejects: the checks never run
 * against an empty deny list or no Rules because a read failed. Only Learnings a node does not serve
 * (404, or 501 not built) read as none (DIG-204).
 */
export async function readNodeContext(get: NodeGet): Promise<NodeContext> {
  return {
    brief: textOf(await get("brief")),
    rules: textOf(await get("rules")),
    learnings: await get("learnings").then(textOf, (e: Error) => {
      if (/: HTTP (404|501)$/.test(e.message)) return "";
      throw e;
    }),
    deny: readDenyList(await get("rules/deny")),
    names: circleNames(await readMembers(get)),
  };
}

/**
 * The node's context over its local API: either the interim `{ node, session }` or the handoff's
 * `{ url, headers }`, whose headers go as given. `null` (the node serves no web UI) is all empty.
 */
export async function fetchContext(access: NodeAccess | ApiAccess | null): Promise<NodeContext> {
  if (access === null) return { brief: "", rules: "", learnings: "", deny: [], names: [] };
  return readNodeContext(nodeGet(access));
}

/**
 * The context a run uses: the node's, read strictly, with each of config's `brief` and `rules`
 * files taking the place of that field alone, and config's `allow` beside the circle's names.
 * `source` is the node's access, a reader of its own, or null for a node with no web UI.
 */
export async function resolveContext(source: NodeGet | NodeAccess | ApiAccess | null, config: ContextConfig = {}): Promise<RunContext> {
  const node = typeof source === "function" ? await readNodeContext(source) : await fetchContext(source);
  return {
    brief: config.brief === undefined ? node.brief : await readFile(config.brief, "utf8"),
    rules: config.rules === undefined ? node.rules : await readFile(config.rules, "utf8"),
    learnings: node.learnings,
    deny: node.deny,
    allow: [...new Set([...(config.allow ?? []), ...node.names])],
  };
}
