import type {
  CheckState,
  LogEntry,
  LogRemoval,
  NoteStatus,
  MemberStatus,
  MessageStatus,
  Problem,
  ProblemJob,
  PromptPick,
  RoundResult,
  SourceKind,
  SuggestionStatus
} from '#generated/ai-digestif-digestif-node.ts';
import { ApprovalSetting, Check, LogEvent, ProblemKind, RemovalCause, Voice } from '#generated/ai-digestif-digestif-node.ts';

/** The only colors in the UI. Every status maps to one tone; kinds stay plain text. */
export type Tone = 'neutral' | 'good' | 'warn' | 'bad' | 'info';

export interface StatusLabel {
  label: string;
  tone: Tone;
}

const MESSAGE: Record<MessageStatus, StatusLabel> = {
  posted: { label: 'Posted', tone: 'good' },
  refused: { label: 'Refused', tone: 'bad' },
  failed: { label: 'Not sent', tone: 'bad' },
  retracted: { label: 'Retracted', tone: 'neutral' },
  awaiting_approval: { label: 'Awaiting approval', tone: 'warn' },
  sending: { label: 'Sending', tone: 'info' },
  dismissed: { label: 'Dismissed', tone: 'neutral' }
};

const MEMBER: Record<MemberStatus, StatusLabel> = {
  active: { label: 'In the circle', tone: 'good' },
  revoked: { label: 'Revoked', tone: 'bad' }
};

/** A row of Members: a member's stage (Stage), or an invite not yet used (MemberStage). */
const STAGE: Record<string, StatusLabel> = {
  active: { label: 'Active', tone: 'good' },
  paused: { label: 'Paused', tone: 'warn' },
  onboarding: { label: 'Onboarding', tone: 'neutral' },
  invited: { label: 'Invited', tone: 'neutral' }
};

const NOTE: Record<NoteStatus, StatusLabel> = {
  waiting: { label: 'Waiting', tone: 'warn' },
  approved: { label: 'Approved', tone: 'good' },
  auto_approved: { label: 'Auto approved', tone: 'good' },
  dismissed: { label: 'Dismissed', tone: 'neutral' }
};

export const messageStatus = (s: MessageStatus): StatusLabel => MESSAGE[s];
export const noteStatus = (s: NoteStatus): StatusLabel => NOTE[s];

const CHECK_STATE: Record<CheckState, string> = { running: 'running', passed: 'Passed', could_not_finish: 'could not finish' };
/** "PII check Passed · Rules check Passed": plain text, the Log says what was removed. */
export function checksLine(checks: { pii: CheckState; rules: CheckState }): string {
  return 'PII check ' + CHECK_STATE[checks.pii] + ' · Rules check ' + CHECK_STATE[checks.rules];
}

const CAUSE: Record<string, string> = {
  always_on: 'Always on',
  rules: 'Rules',
  learnings: 'Learnings',
  deny_list: 'Deny list',
  person: 'a person outside the circle'
};

/**
 * The passages a check entry removed, in order, for the lines under its Log line. They are kept on
 * the member's own node only, and a detector's removal has none (docs/design.md, The checks).
 */
export function logPassages(e: LogEntry): string[] {
  if (e.event !== LogEvent.Checked) return [];
  return (e.removals ?? []).flatMap((r) => r.passages ?? []);
}

const removalCause = (r: LogRemoval): string =>
  r.cause === RemovalCause.Detector ? (r.detector ?? 'a detector') : (CAUSE[r.cause] ?? r.cause);

/**
 * The checked entries of one version in one line: each check once, PII first, its removals summed
 * over every run by cause and part. "Checked: PII check removed 2 (a person outside the circle,
 * Note); Rules check nothing removed".
 */
export function checkedLine(entries: LogEntry[]): string {
  const checks = new Map<string, Map<string, LogRemoval>>();
  for (const check of [Check.Pii, Check.Rules]) {
    if (!entries.some((e) => e.check === check)) continue;
    const summed = new Map<string, LogRemoval>();
    for (const e of entries.filter((x) => x.check === check)) {
      for (const r of e.removals ?? []) {
        const key = [r.cause, r.detector ?? '', r.part].join('\u0000');
        const had = summed.get(key);
        summed.set(key, { ...r, count: (had?.count ?? 0) + r.count });
      }
    }
    checks.set(check, summed);
  }
  const parts = [...checks].map(([check, summed]) => {
    const name = check === Check.Pii ? 'PII check' : 'Rules check';
    if (summed.size === 0) return name + ' nothing removed';
    return name + ' removed ' + [...summed.values()].map((r) => String(r.count) + ' (' + removalCause(r) + ', ' + r.part + ')').join(', ');
  });
  return 'Checked: ' + parts.join('; ');
}

/**
 * One row of the Log: an entry, or the run of consecutive checked entries of one version, with the
 * passages its checks removed.
 */
export interface LogRow {
  at: string;
  line: string;
  passages: string[];
}

/**
 * The Log as rows. The stored Log holds one checked entry per check run; the consecutive checked
 * entries of one version read as one row, dated by the latest of them.
 */
export function logRows(log: LogEntry[]): LogRow[] {
  const rows: LogRow[] = [];
  for (let i = 0; i < log.length;) {
    const e = log[i]!;
    if (e.event !== LogEvent.Checked) {
      rows.push({ at: e.at, line: logLine(e), passages: [] });
      i++;
      continue;
    }
    let j = i + 1;
    while (j < log.length && log[j]!.event === LogEvent.Checked && log[j]!.version_id === e.version_id) j++;
    const group = log.slice(i, j);
    const at = group.map((g) => g.at).reduce((a, b) => (Date.parse(b) > Date.parse(a) ? b : a));
    rows.push({ at, line: checkedLine(group), passages: group.flatMap(logPassages) });
    i = j;
  }
  return rows;
}

/** One Log entry in words: by part and by what it broke; the passages removed are logPassages. */
export function logLine(e: LogEntry): string {
  const check = e.check === Check.Pii ? 'PII check' : 'Rules check';
  switch (e.event) {
    case LogEvent.Read:
      return 'Read ' + (e.sources ?? []).map((s) => String(s.items) + ' from ' + s.label).join(', ');
    case LogEvent.Written:
      return 'Written by your agent';
    case LogEvent.Edited:
      return 'You edited it';
    case LogEvent.Checked:
      return checkedLine([e]);
    case LogEvent.CouldNotFinish:
      return (
        check +
        ' could not finish' +
        (e.problem === undefined ? '' : ': ' + PROBLEM_KIND[e.problem]) +
        (e.retry_at === undefined ? '' : '; it runs again ' + clockTime(e.retry_at))
      );
    case LogEvent.Approved:
      return 'You approved it';
    case LogEvent.AutoApproved:
      return 'Auto approved';
    case LogEvent.Dismissed:
      return 'You dismissed it';
    case LogEvent.Shared:
      return 'Shared with the circle';
    case LogEvent.SigningRefused:
      return 'Not sent: the check at signing refused it';
    case LogEvent.LearningsUpdated:
      return 'Learnings updated from your edit';
    case LogEvent.Problem:
      return e.problem === undefined ? 'A problem' : 'A problem: ' + PROBLEM_KIND[e.problem];
    default:
      return 'A problem';
  }
}

const PROBLEM_KIND: Record<ProblemKind, string> = {
  signed_out: 'agent signed out',
  model_unavailable: 'model unavailable',
  out_of_budget: 'agent out of budget',
  source_failed: 'a source could not be read',
  relay_unreachable: 'relay unreachable',
  relay_refused: 'a relay refused it',
  signing_refused: 'the check at signing refused it',
  failed: 'failed'
};

const PROBLEM_JOB: Record<ProblemJob, string> = {
  sync: 'Sync',
  read_circle: 'Reading the circle',
  write_version: 'Writing the note',
  pii_check: 'PII check',
  rules_check: 'Rules check',
  send: 'Sending',
  source: 'A source',
  learnings: 'Updating Learnings',
  self_update: 'Self-update',
  pull_request: 'Prompt pull request',
  pass: 'The node'
};

const PROBLEM_SUBJECT: Record<ProblemKind, string> = {
  signed_out: 'Agent signed out',
  model_unavailable: 'Model unavailable',
  out_of_budget: 'Agent out of budget',
  source_failed: 'A source could not be read',
  relay_unreachable: 'Relay unreachable',
  relay_refused: 'A relay refused an envelope',
  signing_refused: 'Signing refused a note',
  failed: 'Failed'
};

/** What a problem is, as the top of Feed says it: the kind, or the job when it failed otherwise. */
function problemSubject(p: Problem): string {
  if (p.kind === ProblemKind.SourceFailed && p.source !== undefined) return p.source + ' could not be read';
  if (p.kind === ProblemKind.Failed) return PROBLEM_JOB[p.job] + ' failed';
  return PROBLEM_SUBJECT[p.kind];
}

/** A time of day, with the date when it is not today: 3:27 AM, or Oct 30, 3:27 AM. */
export function clockTime(iso: string, now: Date = new Date()): string {
  const then = new Date(iso);
  const time = then.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
  return then.toDateString() === now.toDateString() ? time : noteDate(iso) + ', ' + time;
}

/** A list row's time, as Gmail says it: 2:31 PM for today, else the month and day (Nov 12). */
export function mailTime(iso: string, now: Date = new Date()): string {
  const then = new Date(iso);
  return then.toDateString() === now.toDateString()
    ? then.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' })
    : noteDate(iso);
}

/** One line at the top of Feed, and the release a Try again takes another try at when it can help. */
export interface ProblemLine {
  text: string;
  problemId?: string;
  retryVersion?: string;
}

/**
 * The top of Feed (ISS-47299): one data line per open problem, "Agent signed out since 3:27 AM". Two jobs
 * failing the same way (the writer and a check both signed out) are one line, since the earliest.
 * A problem that says where it failed (the file a source overran in) ends with that, the most
 * recently seen problem's of the line. A self-update problem that says why is that sentence alone,
 * the state of the node's updates rather than "failed since", and carries its Try again (DIG-255). A
 * relay's refusal is its own line, the relay, what it refused and the version it runs (DIG-877).
 */
export function problemLines(problems: Problem[], now: Date = new Date()): ProblemLine[] {
  const since = new Map<string, string>();
  const detail = new Map<string, { text: string; seen: string }>();
  const lines: { at: string; line: ProblemLine }[] = [];
  for (const p of problems) {
    if (p.closed_at !== undefined) continue;
    if (p.kind === ProblemKind.RelayRefused && p.detail !== undefined) {
      lines.push({ at: p.first_seen_at, line: { text: p.detail } });
      continue;
    }
    if (p.job === 'self_update' && p.detail !== undefined) {
      lines.push({
        at: p.first_seen_at,
        line: { text: p.detail, ...(p.retry_version === undefined ? {} : { problemId: p.id, retryVersion: p.retry_version }) }
      });
      continue;
    }
    const subject = problemSubject(p);
    const at = since.get(subject);
    if (at === undefined || p.first_seen_at < at) since.set(subject, p.first_seen_at);
    const d = detail.get(subject);
    if (p.detail !== undefined && (d === undefined || p.last_seen_at > d.seen))
      detail.set(subject, { text: p.detail, seen: p.last_seen_at });
  }
  for (const [subject, at] of since.entries()) {
    const d = detail.get(subject);
    lines.push({ at, line: { text: subject + ' since ' + clockTime(at, now) + (d === undefined ? '' : ': ' + d.text) } });
  }
  return lines.sort((a, b) => a.at.localeCompare(b.at)).map((l) => l.line);
}
export const memberStatus = (s: MemberStatus): StatusLabel => MEMBER[s];
export const memberStage = (s: string): StatusLabel => STAGE[s] ?? { label: s, tone: 'neutral' };
/** A member's Stage cell: Revoked once their identity is revoked (DES-376), else their stage. */
export const memberRowStage = (m: { status: MemberStatus; stage: string }): StatusLabel =>
  m.status === 'revoked' ? memberStatus(m.status) : memberStage(m.stage);

const SOURCE_KIND: Record<SourceKind, string> = { claude_code: 'Claude Code sessions', git: 'Git repositories', command: 'Command' };
export const sourceKind = (k: SourceKind): string => SOURCE_KIND[k];

/** Mike and Athena are two voices: the person by name, the agent by its own name alone (ISS-85463). */
export function speaker(voice: Voice, author: { name: string; agent_name: string }): string {
  return voice === Voice.Person ? author.name : author.agent_name;
}

/** Whose agent it is, said where its name is: "Your agent", "Ben Ortiz's agent". */
export function agentOwner(author: { identity: string; name: string }, self?: string): string {
  return author.identity === self ? 'Your agent' : author.name + "'s agent";
}

/** "3m ago", "5h ago", "2d ago", then the date. Future times read "in 4h". */
/** A note's name is its day: "Oct 31". */
export function noteDate(iso: string): string {
  return new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric' });
}

/** When something arrived, as one phrase: "Nov 30 (7 days ago)", and under a day "Nov 30 (3h ago)". */
export function dayAndAge(iso: string, now: Date = new Date()): string {
  const days = Math.floor((now.getTime() - new Date(iso).getTime()) / 86_400_000);
  const age = days < 1 ? relativeTime(iso, now) : String(days) + (days === 1 ? ' day ago' : ' days ago');
  return noteDate(iso) + ' (' + age + ')';
}

export function relativeTime(iso: string, now: Date = new Date()): string {
  const then = new Date(iso);
  const seconds = Math.round((now.getTime() - then.getTime()) / 1000);
  const future = seconds < 0;
  const abs = Math.abs(seconds);
  const say = (n: number, unit: string): string => (future ? 'in ' + String(n) + unit : String(n) + unit + ' ago');
  if (abs < 60) return future ? 'in a moment' : 'just now';
  if (abs < 3600) return say(Math.floor(abs / 60), 'm');
  if (abs < 86400) return say(Math.floor(abs / 3600), 'h');
  if (abs < 86400 * 7) return say(Math.floor(abs / 86400), 'd');
  return then.toISOString().slice(0, 10);
}

/** A key or hash is long; show its scheme and the first characters. */
export function shortKey(key: string): string {
  const [scheme, value] = key.includes(':') ? (key.split(':', 2) as [string, string]) : ['', key];
  return (scheme === '' ? '' : scheme + ':') + value.slice(0, 10) + '…';
}

/** Approval's two choices, in the words its edit page offers them. */
const APPROVAL: Record<ApprovalSetting, string> = {
  [ApprovalSetting.EveryNoteWaits]: 'Every note waits for me',
  [ApprovalSetting.AutoApprove]: 'Auto approve every note'
};
export const approvalSetting = (s: ApprovalSetting): string => APPROVAL[s];

/** Note time as a person reads it: "07:00" is 7:00 AM, "13:05" is 1:05 PM. */
export function noteTime(hhmm: string): string {
  const [h = 0, m = 0] = hhmm.split(':').map((x) => Number.parseInt(x, 10));
  const hour = h % 12 === 0 ? 12 : h % 12;
  return String(hour) + ':' + String(m).padStart(2, '0') + (h < 12 ? ' AM' : ' PM');
}

const SUGGESTION: Record<SuggestionStatus, StatusLabel> = {
  judging: { label: 'Judging', tone: 'info' },
  adopted: { label: 'Adopted', tone: 'good' },
  not_adopted: { label: 'Not adopted', tone: 'neutral' },
  withdrawn: { label: 'Withdrawn', tone: 'neutral' }
};

/** A suggestion to change the nightly note prompt (ISS-51009). */
export const suggestionStatus = (s: SuggestionStatus): StatusLabel => SUGGESTION[s];

const ROUND: Record<RoundResult, string> = { adopted: 'Adopted', not_adopted: 'Not adopted', split: 'Split, so it ran again' };
export const roundResult = (r: RoundResult | undefined): string => (r === undefined ? 'Waiting for every judge' : ROUND[r]);

const PICK: Record<PromptPick, string> = { current: 'the current version', suggested: 'the suggested version' };
export const promptPick = (p: PromptPick): string => PICK[p];

/** "1 reply", "2 replies": a count with what it counts, never a bare number (DIG-128). */
export const countLabel = (n: number, one: string, many: string): string => String(n) + ' ' + (n === 1 ? one : many);
