import type { IdeaRow, MemberRef } from '#generated/ai-digestif-digestif-node.ts';
import { IdeaSort, MemberStatus, MessageStatus } from '#generated/ai-digestif-digestif-node.ts';
import type { IdeaFilter } from './api/client.ts';
import { messageStatus, relativeTime, type StatusLabel } from './format.ts';
import { revokedLast } from './questions.ts';

/** The Ideas list as the address names it (DIG-816): a sort other than the default newest, and who wrote or adopted. */
export interface IdeaView {
  sort: IdeaSort | undefined;
  author: string | undefined;
  adopter: string | undefined;
}

/** The sorts the menu offers, newest (the default) first. */
export const IDEA_SORTS: { sort: IdeaSort; label: string }[] = [
  { sort: IdeaSort.Newest, label: 'Newest' },
  { sort: IdeaSort.MostAdopted, label: 'Most adopted' }
];

/** The view an address names; an unknown sort, the default newest and an empty value read as not set. */
export function ideaView(params: URLSearchParams): IdeaView {
  const one = (name: string): string | undefined => {
    const v = params.get(name) ?? '';
    return v === '' ? undefined : v;
  };
  const named = params.get('sort');
  return {
    sort: named === IdeaSort.MostAdopted ? IdeaSort.MostAdopted : undefined,
    author: one('author'),
    adopter: one('adopter')
  };
}

/** The query an address writes for [view]; [ideaView] reads it back. */
export function ideaParams(view: Partial<IdeaView>): URLSearchParams {
  const params = new URLSearchParams();
  if (view.sort !== undefined && view.sort !== IdeaSort.Newest) params.set('sort', view.sort);
  if (view.author !== undefined) params.set('author', view.author);
  if (view.adopter !== undefined) params.set('adopter', view.adopter);
  return params;
}

/** What the node is asked for [view]. */
export const ideaFilter = (view: IdeaView): IdeaFilter => ({ sort: view.sort, author: view.author, adopter: view.adopter });

/** Whether anything but the default list is asked for: the menu then reads "Filters (on)". */
export const ideaFiltersOn = (view: IdeaView): boolean =>
  view.sort !== undefined || view.author !== undefined || view.adopter !== undefined;

/** One name a picker lists: Anyone (no identity), Me, a member, or a departed author. */
export interface IdeaPerson {
  label: string;
  identity: string | undefined;
}

/**
 * The choices of the Author and Adopter pickers: Anyone, Me (when the member has joined), then every member by name, revoked last,
 * then the author of any loaded row who is not a member (a departed author). Me is never repeated.
 */
export function ideaPeople(
  members: { identity: string; name: string; status: MemberStatus }[],
  self: string | undefined,
  authors: { identity: string; name: string }[]
): IdeaPerson[] {
  const people: IdeaPerson[] = [{ label: 'Anyone', identity: undefined }];
  if (self !== undefined) people.push({ label: 'Me', identity: self });
  const seen = new Set<string>(self === undefined ? [] : [self]);
  for (const m of revokedLast(members)) {
    if (seen.has(m.identity)) continue;
    seen.add(m.identity);
    people.push({ label: m.status === MemberStatus.Revoked ? m.name + ' (revoked)' : m.name, identity: m.identity });
  }
  const known = new Set(members.map((m) => m.identity));
  for (const a of authors) {
    if (known.has(a.identity) || seen.has(a.identity)) continue;
    seen.add(a.identity);
    people.push({ label: a.name, identity: a.identity });
  }
  return people;
}

// The Ideas list's words for one row (DIG-815): who wrote the source and when, how many adopted it, and whether the member did.

/** "Ben Ortiz · 3h ago": the author of the source and when the source appeared. [now] is for tests. */
export function ideaMeta(row: Pick<IdeaRow, 'author' | 'appeared_at'>, now: Date = new Date()): string {
  return row.author.name + ' · ' + relativeTime(row.appeared_at, now);
}

/** The count pill: "0 adopted", "1 adopted", "3 adopted". */
export const ideaCount = (n: number): string => String(n) + ' adopted';

/** "You adopted" on a row the member adopted; nothing otherwise. */
export const ideaYouAdopted = (row: Pick<IdeaRow, 'you_adopted'>): string | undefined => (row.you_adopted ? 'You adopted' : undefined);

// One idea as GET /ideas/:key answers it (DIG-812; node/web/api.ml Idea_list.get). The generated client does not carry it yet.

/** The paragraph of the source that holds the idea's quote: the text before it, the quote, the text after it (node/web/source.ml). */
export interface IdeaSource {
  before: string;
  quote: string;
  after: string;
}

/** What one adoption record says: how, when, and the credit the viewer can open. The link is the idea's author's alone. */
export interface IdeaRecord {
  how: string;
  link?: string;
  at: string;
  credit_item_id?: string;
}

/** One member's adoption of the idea. */
export interface IdeaAdoption extends IdeaRecord {
  member: MemberRef;
}

/** The idea with its source, who adopted it, the viewer's own agent record and the other ideas of the same source (their keys). */
export interface IdeaDetail extends Omit<IdeaRow, 'adoptions' | 'cursor'> {
  quote?: string;
  source?: IdeaSource;
  adoptions: IdeaAdoption[];
  your_agent?: IdeaRecord;
  related: string[];
}

/** The "how" words of an adoption: as work it was filed on the adopter's tracker, as how the agent works it was taken into the agent. */
export function ideaHow(how: string): string {
  if (how === 'as_work') return 'Filed on their tracker';
  if (how === 'as_how_agent_works') return 'Took it into how their agent works';
  return how;
}

/** The "Adopted by (n)" heading. */
export const ideaAdoptedBy = (n: number): string => 'Adopted by (' + String(n) + ')';

/** What the page says when no adoption counted. */
export const IDEA_NO_ADOPTION = 'No one has adopted this idea yet.';

/**
 * Whether the note can be opened: the source was not retracted. The node answers an idea only when the viewer holds and reads its
 * source (a 200 means the note is held), so the link does not wait on the source paragraph: an adoption with no quote, or a quote not
 * found in the note's text, still opens the note.
 */
export const ideaNoteHeld = (d: Pick<IdeaDetail, 'source_retracted'>): boolean => !d.source_retracted;

const TRACKER_SCHEMES = new Set(['http:', 'https:']);

/**
 * The tracker link of an adoption as an href, or undefined when it is not an http or https URL. The link is whatever the adopter's
 * credit says, so a javascript: or data: URL would run on the node's own origin when clicked.
 */
export function ideaTrackerHref(link: string | undefined): string | undefined {
  if (link === undefined) return undefined;
  try {
    return TRACKER_SCHEMES.has(new URL(link).protocol) ? link : undefined;
  } catch {
    return undefined;
  }
}

/** The badge of a row whose source was retracted, in the words a retracted message has; nothing otherwise. */
export const ideaRetracted = (row: Pick<IdeaRow, 'source_retracted'>): StatusLabel | undefined =>
  row.source_retracted ? messageStatus(MessageStatus.Retracted) : undefined;
