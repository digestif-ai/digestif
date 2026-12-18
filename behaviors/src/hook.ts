// Hook mode: the nightly run as the node's behavior (docs/behaviors.md). The node spawns it with
// DIGESTIF_HOOK set and one JSON object on stdin, owns Note time, the once-per-date logic and where
// each source starts, and ends the run at the deadline (SIGTERM, then SIGKILL 30 seconds later). The exit status tells
// the node whether the date is over: 0 it is (posted, quiet, refused, signed out, or the tries are
// spent), 1 the run failed and the node's next pass tries again, NIGHTLY_WAITING the agent's usage
// limit holds the date, which the node's next pass tries again without counting this run (DIG-371).

import { renameSync, writeFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { holdAwake } from "./awake.ts";
import { checkEdits, type Edit } from "./edits.ts";
import { endNow } from "./end.ts";
import type { SourceProgress } from "./extract.ts";
import { countFailureSync, failedDetail, hookStateDir, logLineSync, MAX_ATTEMPTS, nightly, nodeQuestions, reportProblemSync, type NightlyOptions } from "./nightly.ts";
import { recordFields, type Source, type SourceKind } from "./sources.ts";
import { fetchNotePrompt, openPullRequest, owedPullRequests, recordPullRequest } from "./prompts.ts";
import { resolveContext } from "./context.ts";
import { AGENT_KINDS, fetchAutoApprove, killHarnesses, type AgentKind, type ApiAccess, type HarnessOptions, type WriterOptions } from "./writer.ts";

/**
 * The nightly's exit while its agent's usage limit holds the date (DIG-371): not over, and no try of
 * it. The node runs it again on its next pass, and the run returns at once until the reset.
 */
export const NIGHTLY_WAITING = 4;

/** The handoff's `interface` this code understands. */
export const INTERFACE = 0;

/**
 * The hooks this program is: the nightly note, the checks over a member's edits, and the revise
 * run that gives a waiting note a revised version once a source it could not read reads (DIG-133).
 */
export type HookName = "nightly" | "check" | "revise";
const HOOKS: HookName[] = ["nightly", "check", "revise"];

/** The handoff, as docs/behaviors.md describes it, checked. */
export interface Handoff {
  hook: HookName;
  /** The check hook's edited versions; empty for the nightly. */
  edits: Edit[];
  localDate: string;
  dataDir: string;
  digestif: string;
  api: ApiAccess | null;
  /** Every source handed over is chosen, with where each starts. Kinds this suite cannot read are left out. */
  sources: Source[];
  /** No note has been approved yet. Absent from a node that hands over no starts. */
  firstNote?: boolean;
  /** The revise hook's waiting note and the command sources whose failure it waits on. */
  revise?: { noteId: string; sources: string[] };
  deadline: Date;
}

/** Thrown for a handoff this behavior refuses; the exit status is 2. */
export class HandoffError extends Error {}

const isStr = (v: unknown): v is string => typeof v === "string";
const isStrArray = (v: unknown): v is string[] => Array.isArray(v) && v.every(isStr);
// codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so it
// cannot import ui/src/generated; the source kinds the node API's sources carry
const KINDS: SourceKind[] = ["claude_code", "git", "command"];

export function parseHandoff(text: string): Handoff {
  let j: unknown;
  try {
    j = JSON.parse(text);
  } catch {
    throw new HandoffError("stdin is not a JSON object");
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) throw new HandoffError("stdin is not a JSON object");
  const o = j as Record<string, unknown>;
  if (o["interface"] !== INTERFACE) throw new HandoffError(`interface ${JSON.stringify(o["interface"])} is not one this behavior speaks (${INTERFACE})`);
  const hook = o["hook"] as HookName;
  if (!HOOKS.includes(hook)) throw new HandoffError(`hook ${JSON.stringify(o["hook"])} is not "nightly", "check" or "revise"`);
  const edits: Edit[] = [];
  if (hook === "check") {
    if (!Array.isArray(o["edits"])) throw new HandoffError("edits must be a list");
    for (const e of o["edits"] as Record<string, unknown>[]) {
      if (typeof e !== "object" || e === null || !isStr(e["id"]) || !isStr(e["note_id"]) || !isStr(e["text"]) || typeof e["checked"] !== "boolean") {
        throw new HandoffError("every edit needs an id, a note_id, a text and checked");
      }
      edits.push({
        id: e["id"],
        noteId: e["note_id"],
        voice: e["voice"] === "agent" ? "agent" : "person",
        text: e["text"],
        checked: e["checked"],
        editedText: isStr(e["edited_text"]) ? e["edited_text"] : "",
      });
    }
  }
  const localDate = o["local_date"];
  if (!isStr(localDate) || !/^\d{4}-\d{2}-\d{2}$/.test(localDate)) throw new HandoffError("local_date must be YYYY-MM-DD");
  if (!isStr(o["data_dir"]) || o["data_dir"] === "") throw new HandoffError("data_dir must be a path");
  if (!isStr(o["digestif"]) || o["digestif"] === "") throw new HandoffError("digestif must be a path");
  let api: ApiAccess | null = null;
  if (o["api"] !== null && o["api"] !== undefined) {
    const a = o["api"] as Record<string, unknown>;
    const h = a["headers"];
    if (typeof a !== "object" || !isStr(a["url"]) || typeof h !== "object" || h === null || !Object.values(h).every(isStr)) {
      throw new HandoffError("api must be null or { url, headers }");
    }
    api = { url: a["url"], headers: h as Record<string, string> };
  }
  if (!Array.isArray(o["sources"])) throw new HandoffError("sources must be a list");
  const sources: Source[] = [];
  for (const s of o["sources"] as Record<string, unknown>[]) {
    if (typeof s !== "object" || s === null || !isStr(s["id"]) || !isStr(s["kind"]) || !isStrArray(s["paths"])) {
      throw new HandoffError("every source needs an id, a kind and paths");
    }
    if (!KINDS.includes(s["kind"] as SourceKind)) continue;
    sources.push({
      id: s["id"],
      kind: s["kind"] as SourceKind,
      label: isStr(s["label"]) ? s["label"] : s["id"],
      paths: s["paths"],
      yields: isStrArray(s["yields"]) ? s["yields"] : [],
      selected: true,
      ...recordFields(s),
    });
  }
  const deadline = new Date(isStr(o["deadline"]) ? o["deadline"] : NaN);
  if (Number.isNaN(deadline.getTime())) throw new HandoffError("deadline must be a time");
  const firstNote = typeof o["first_note"] === "boolean" ? o["first_note"] : undefined;
  let revise: Handoff["revise"];
  if (hook === "revise") {
    const r = o["revise"] as Record<string, unknown> | null | undefined;
    if (typeof r !== "object" || r === null || !isStr(r["note_id"]) || r["note_id"] === "" || !isStrArray(r["sources"])) {
      throw new HandoffError("revise must be { note_id, sources }");
    }
    revise = { noteId: r["note_id"], sources: r["sources"] };
  }
  return {
    hook,
    edits,
    localDate,
    dataDir: o["data_dir"],
    digestif: o["digestif"],
    api,
    sources,
    deadline,
    ...(firstNote === undefined ? {} : { firstNote }),
    ...(revise === undefined ? {} : { revise }),
  };
}

/** What `config.json` may carry: the names are the flags'. */
export interface HookConfig {
  harness?: string;
  /** The harness's kind, which picks its flags: `digestif setup` records the agent it checked. */
  agent?: AgentKind;
  /** A file, as `--brief`. Overrides the brief the API serves. */
  brief?: string;
  /** A file, as `--rules`. */
  rules?: string;
  allow?: string[];
}

/** `<data_dir>/behaviors/nightly/config.json`; absent means defaults. */
export async function readConfig(stateDir: string): Promise<HookConfig> {
  const file = `${stateDir}/config.json`;
  let raw: string;
  try {
    raw = await readFile(file, "utf8");
  } catch {
    return {};
  }
  let j: unknown;
  try {
    j = JSON.parse(raw);
  } catch {
    throw new HandoffError(`${file} is not JSON`);
  }
  const c = j as Record<string, unknown>;
  if (typeof j !== "object" || j === null || Array.isArray(j)) throw new HandoffError(`${file} must be a JSON object`);
  for (const k of ["harness", "brief", "rules"]) if (c[k] !== undefined && !isStr(c[k])) throw new HandoffError(`${file}: ${k} must be a string`);
  if (c["agent"] !== undefined && !AGENT_KINDS.includes(c["agent"] as AgentKind)) throw new HandoffError(`${file}: agent must be one of ${AGENT_KINDS.join(", ")}`);
  if (c["allow"] !== undefined && !isStrArray(c["allow"])) throw new HandoffError(`${file}: allow must be a list of names`);
  return c;
}

/** The harness and its kind as config.json names them: the writer's, and the checks'. */
export function harnessOf(config: HookConfig): HarnessOptions {
  return { ...(config.harness === undefined ? {} : { harness: config.harness }), ...(config.agent === undefined ? {} : { agent: config.agent }) };
}

/** The note page's words for the pipeline's steps, once a run reaches them. */
// codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so it
// cannot import ui/src/generated; the note steps the node API's progress names
const NOTE_STEPS: Record<string, string> = {
  read: "reading",
  "close questions": "reading",
  write: "writing",
  check: "checking",
  "hand over": "checking",
  "pull request": "checking",
};

/**
 * What the first note's page shows while it is written (docs/design.md, The setup chat and the first
 * note): `progress.json` in the state directory, which the node reads. `run_step` is the pipeline's own
 * step, by which the node says where a run it ended at its deadline was (DIG-484). Best effort: the
 * note does not depend on it.
 */
export function writeProgress(stateDir: string, step: string, sources: Source[], reading?: SourceProgress): void {
  const noteStep = NOTE_STEPS[step];
  if (noteStep === undefined) return;
  // While reading, which source and file the step is in, how far into the file and how long the
  // source has taken: a run the node ends at its deadline leaves where it was.
  const where =
    // codegen-lint-ignore: behaviors/ ships alone in the release archive (ci/release-artifact.sh) and runs under Node's type stripping, so
    // it cannot import ui/src/generated; the note step the node API's progress names
    noteStep === "reading" && reading !== undefined
      ? {
          reading: {
            source: reading.source,
            ...(reading.file === undefined ? {} : { file: reading.file }),
            ...(reading.bytes === undefined ? {} : { bytes: reading.bytes }),
            elapsed_ms: Math.round(reading.elapsedMs),
          },
        }
      : {};
  try {
    // Written beside and renamed over, so the node never reads half of it.
    const file = join(stateDir, "progress.json");
    writeFileSync(file + ".tmp", JSON.stringify({ step: noteStep, run_step: step, sources: sources.map((s) => s.label), ...where }) + "\n");
    renameSync(file + ".tmp", file);
  } catch {
    /* the state directory is the nightly run's to report */
  }
}

/** How often the reading's progress is written at most, unless it moves to another source or file. */
export const PROGRESS_EVERY_MS = 1_000;

/**
 * The reading step's progress callback: writes progress.json when the reading moves to another
 * source or file, and otherwise at most every PROGRESS_EVERY_MS. `moved` is told of each write.
 */
export function readingWriter(stateDir: string, sources: Source[], now: () => number = Date.now, moved: (p: SourceProgress) => void = () => {}): (p: SourceProgress) => void {
  let reading: SourceProgress | undefined;
  let written = -Infinity;
  return (p) => {
    const t = now();
    const changed = p.source !== reading?.source || p.file !== reading?.file;
    if (!changed && t - written < PROGRESS_EVERY_MS) return;
    reading = p;
    written = t;
    moved(p);
    writeProgress(stateDir, "read", sources, p);
  };
}

/** readingWriter's shape for a run whose progress no page reads: it tells `moved` and writes nothing. */
function quietReading(_stateDir: string, _sources: Source[], _now: () => number, moved: (p: SourceProgress) => void): (p: SourceProgress) => void {
  return moved;
}

/** Runs one hook invocation from its stdin text. Returns the exit status: 0, 1 a failed run, 2 refused. */
export async function runHook(stdin: string, env: NodeJS.ProcessEnv = process.env): Promise<number> {
  let h: Handoff;
  let stateDir: string;
  let config: HookConfig;
  try {
    if (!HOOKS.includes(env["DIGESTIF_HOOK"] as HookName)) throw new HandoffError(`DIGESTIF_HOOK is ${JSON.stringify(env["DIGESTIF_HOOK"])}, not "nightly", "check" or "revise"`);
    h = parseHandoff(stdin);
    if (h.hook !== env["DIGESTIF_HOOK"]) throw new HandoffError(`DIGESTIF_HOOK is ${JSON.stringify(env["DIGESTIF_HOOK"])} but the handoff is for ${JSON.stringify(h.hook)}`);
    stateDir = hookStateDir(h.dataDir);
    config = await readConfig(stateDir);
  } catch (e) {
    console.error(`digestif-nightly: ${(e as Error).message}`);
    return 2;
  }

  if (h.hook === "check") return runCheckHook(h, config);

  // The node's deadline is a SIGTERM. End the harness's whole process group, count the try, say
  // where, and go.
  let step = "start";
  // The pipeline step alone, for the problem record: `step` also carries the file a reading is in.
  let stepName = "start";
  let reading: SourceProgress | undefined;
  process.once("SIGTERM", () => {
    killHarnesses();
    // A revise run is no try of the date: the note it would revise was already handed over.
    if (h.revise !== undefined) {
      try {
        logLineSync(stateDir, h.localDate, `revise: killed by SIGTERM at ${step}; the note stays as it is`);
      } catch {
        /* best effort */
      }
      endNow(143);
    }
    try {
      const count = countFailureSync(stateDir, h.localDate);
      logLineSync(stateDir, h.localDate, `killed by SIGTERM at ${step} (try ${count}/${MAX_ATTEMPTS})`);
      // The last try ending at the deadline leaves the member no note: the problem record says where,
      // so the Inbox tells them instead of leaving them to notice no note came (DIG-361).
      if (count === MAX_ATTEMPTS) {
        const err = reportProblemSync(h.digestif, "write_version", "failed", failedDetail(count, stepName, stepName === "read" ? reading?.source : undefined));
        if (err !== undefined) logLineSync(stateDir, h.localDate, `the problem was not recorded: ${err}`);
      }
    } catch {
      /* the log is best effort; the exit is not */
    }
    endNow(143);
  });
  // Idle sleep would pause the run mid-step; hold it off for the run's length.
  holdAwake();

  try {
    const writer: WriterOptions = harnessOf(config);
    const options: NightlyOptions = {
      stateDir,
      selection: { sources: h.sources },
      now: new Date(),
      hookDate: h.localDate,
      ...(h.firstNote === undefined ? {} : { firstNote: h.firstNote }),
      ...(h.revise === undefined ? {} : { revise: h.revise }),
      deadline: h.deadline,
      onStep: (s) => {
        step = s;
        stepName = s;
        // The first note's page reads the nightly's progress; a revise run's note is already written.
        if (h.revise === undefined) writeProgress(stateDir, s, h.sources);
      },
      onReading: (h.revise === undefined ? readingWriter : quietReading)(stateDir, h.sources, Date.now, (p) => {
        reading = p;
        stepName = "read";
        step = p.file === undefined ? `read (${p.source})` : `read (${p.source}, ${p.file})`;
      }),
      node: h.digestif,
      writer,
      context: () => resolveContext(h.api, config),
      autoApprove: () => fetchAutoApprove(h.api),
      notePrompt: () => fetchNotePrompt(h.api),
      questions: nodeQuestions(h.digestif),
      ...(h.api === null
        ? {}
        : {
            pullRequests: {
              owed: () => owedPullRequests(h.api),
              open: (s) => openPullRequest(s),
              record: (hash, url) => recordPullRequest(h.api!, hash, url),
            },
          }),
    };
    const r = await nightly(options);
    console.error(`digestif-nightly: ${r.status} (${r.date})${r.status === "waiting" ? ` until ${new Date(r.until).toISOString()}` : ""}`);
    return r.status === "failed" ? 1 : r.status === "waiting" ? NIGHTLY_WAITING : 0;
  } catch (e) {
    console.error(`digestif-nightly: ${(e as Error).message}`);
    return 1;
  }
}

/** The check hook: both checks over each edit, then Learnings from each checked one (src/edits.ts). */
async function runCheckHook(h: Handoff, config: HookConfig): Promise<number> {
  process.once("SIGTERM", () => endNow(143));
  holdAwake();
  try {
    const context = await resolveContext(h.api, config);
    const failed = await checkEdits({
      edits: h.edits,
      node: h.digestif,
      allow: context.allow,
      deny: context.deny,
      rules: context.rules,
      learnings: context.learnings,
      writer: harnessOf(config),
      autoApprove: () => fetchAutoApprove(h.api),
    });
    console.error(`digestif-check: ${h.edits.length - failed} of ${h.edits.length} done`);
    return failed > 0 ? 1 : 0;
  } catch (e) {
    console.error(`digestif-check: ${(e as Error).message}`);
    return 1;
  }
}
