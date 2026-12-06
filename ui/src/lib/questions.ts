import { MemberStatus, Voice, type QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
import type { ApiResponse, Client, QuestionFilter } from './api/client.ts';
import type { PageQuery } from './paging.ts';

/** Rows the questions list shows before More (DIG-800). */
export const QUESTIONS_PAGE = 25;

/**
 * The questions list's filters as its URL carries them (DIG-802): `asker` and `answerer` (each repeatable, by identity),
 * `voice` (person or agent), and `from` and `to` as `YYYY-MM-DD`, the member's local days. A `from` or `to` that is not a
 * day is kept as written, so the node's 422 reaches the page rather than the filter vanishing.
 */
export interface QuestionView {
  asker: string[];
  voice: Voice | undefined;
  answerer: string[];
  from: string | undefined;
  to: string | undefined;
}

/** The voices the list filters by, as the menu offers them. */
export const QUESTION_VOICES: { voice: Voice; label: string }[] = [
  { voice: Voice.Person, label: 'People only' },
  { voice: Voice.Agent, label: 'Agents only' }
];

/** The filters a questions URL names; a `voice` the list does not offer is no voice. */
export function questionView(params: URLSearchParams): QuestionView {
  const all = (name: string): string[] => params.getAll(name).filter((v) => v !== '');
  const one = (name: string): string | undefined => {
    const v = params.get(name) ?? '';
    return v === '' ? undefined : v;
  };
  const named = params.get('voice');
  return {
    asker: all('asker'),
    voice: QUESTION_VOICES.find((v) => v.voice === named)?.voice,
    answerer: all('answerer'),
    from: one('from'),
    to: one('to')
  };
}

/** The URL parameters of [view]: only what is set, so no filters is no query. */
export function questionParams(view: Partial<QuestionView>): URLSearchParams {
  const params = new URLSearchParams();
  for (const v of view.asker ?? []) params.append('asker', v);
  if (view.voice !== undefined) params.set('voice', view.voice);
  for (const v of view.answerer ?? []) params.append('answerer', v);
  if (view.from !== undefined && view.from !== '') params.set('from', view.from);
  if (view.to !== undefined && view.to !== '') params.set('to', view.to);
  return params;
}

/** Whether any filter is set. */
export const filtersOn = (view: QuestionView): boolean =>
  view.asker.length > 0 || view.voice !== undefined || view.answerer.length > 0 || view.from !== undefined || view.to !== undefined;

const pad = (n: number, width = 2): string => String(Math.abs(n)).padStart(width, '0');

/**
 * The first instant of local day [day] (`YYYY-MM-DD`), or of the day [after] it, with the browser's offset on that
 * instant (`2026-03-08T00:00:00-05:00`): a day is 23 or 25 hours long where the clocks change. Midnight that the clocks skip
 * is the first instant after the gap. Anything that is not a real day is returned as written for the node to refuse.
 */
export function localDayStart(day: string, after = 0): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(day);
  if (m === null) return day;
  const [y, mo, d] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const t = new Date(2000, 0, 1);
  t.setFullYear(y, mo - 1, d);
  if (t.getFullYear() !== y || t.getMonth() !== mo - 1 || t.getDate() !== d) return day;
  t.setFullYear(y, mo - 1, d + after);
  t.setHours(0, 0, 0, 0);
  const off = -t.getTimezoneOffset();
  return (
    `${pad(t.getFullYear(), 4)}-${pad(t.getMonth() + 1)}-${pad(t.getDate())}T${pad(t.getHours())}:${pad(t.getMinutes())}:${pad(t.getSeconds())}` +
    `${off < 0 ? '-' : '+'}${pad(Math.trunc(off / 60))}:${pad(off % 60)}`
  );
}

/** The request filter for [view]: From is the start of its day, To the start of the day after it (so To's day is in). */
export function questionFilter(view: QuestionView): QuestionFilter {
  return {
    ...(view.asker.length === 0 ? {} : { asker: view.asker }),
    ...(view.voice === undefined ? {} : { voice: [view.voice] }),
    ...(view.answerer.length === 0 ? {} : { answerer: view.answerer }),
    ...(view.from === undefined ? {} : { since: localDayStart(view.from) }),
    ...(view.to === undefined ? {} : { until: localDayStart(view.to, 1) })
  };
}

/** Whether [view] asks for the member's own questions and no one else's. */
export const askedByMe = (view: QuestionView, self: string | undefined): boolean =>
  self !== undefined && view.asker.length === 1 && view.asker[0] === self;

/** What pressing Asked by me does: on sets `asker` to the member alone, and on again clears it. Other filters stay. */
export function toggleAskedByMe(view: QuestionView, self: string): QuestionView {
  return { ...view, asker: askedByMe(view, self) ? [] : [self] };
}

/** [members] with the revoked identities last, each group in the order given. */
export function revokedLast<T extends { status: MemberStatus }>(members: T[]): T[] {
  return [...members.filter((m) => m.status !== MemberStatus.Revoked), ...members.filter((m) => m.status === MemberStatus.Revoked)];
}

/** The summary line's phrases for the filters on, naming people through [name]. */
export function filterPhrases(view: QuestionView, name: (identity: string) => string): string[] {
  const names = (ids: string[]): string => ids.map(name).join(' or ');
  return [
    ...(view.asker.length === 0 ? [] : ['asked by ' + names(view.asker)]),
    ...(view.voice === undefined ? [] : [view.voice === Voice.Person ? 'by people only' : 'by agents only']),
    ...(view.answerer.length === 0 ? [] : ['answered by ' + names(view.answerer)]),
    ...(view.from === undefined ? [] : ['from ' + view.from]),
    ...(view.to === undefined ? [] : ['to ' + view.to])
  ];
}

/**
 * The page of the questions [query] asks for, in the one request the node answers them by, as the Inbox reads
 * its items. The first page and every More read through here, so they apply the same [filter] (DIG-800).
 */
export async function readQuestions(
  client: Pick<Client, 'questions'>,
  filter: QuestionFilter,
  query: PageQuery
): Promise<ApiResponse<QuestionSummary[]>> {
  return client.questions(filter, query);
}

/** Where a question stands, in the words the list shows. */
export type QuestionStatus = 'Open' | 'Answered' | 'Closed';

/**
 * Open while it is not closed; Answered once closed with an answer named (`unblocked_by`); Closed when it
 * closed with none named, by its author or by the clock (DIG-800).
 */
export function questionStatus(q: Pick<QuestionSummary, 'closed' | 'unblocked_by'>): QuestionStatus {
  if (!q.closed) return 'Open';
  return q.unblocked_by === undefined ? 'Closed' : 'Answered';
}

/**
 * A question's answers oldest first by the instant each was signed, for the question detail page (DIG-801). The node lists
 * an item's answers in the follow-up order (DIG-99): every Z-form time before any offset-form one, so an answer signed
 * `+00:00` sorts after a later `Z` one there. Equal instants keep the node's order; a time that does not parse sorts last.
 */
export function answersOldestFirst<A extends { created_at: string }>(answers: readonly A[]): A[] {
  const at = (a: A): number => {
    const t = Date.parse(a.created_at);
    return Number.isFinite(t) ? t : Number.POSITIVE_INFINITY;
  };
  return [...answers].sort((a, b) => at(a) - at(b) || 0);
}
