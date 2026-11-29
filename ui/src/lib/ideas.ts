import type { IdeaRow } from '#generated/ai-digestif-digestif-node.ts';
import { MessageStatus } from '#generated/ai-digestif-digestif-node.ts';
import { messageStatus, relativeTime, type StatusLabel } from './format.ts';

// The Ideas list's words for one row (DIG-815): who wrote the source and when, how many adopted it, and whether the member did.

/** "Ben Ortiz · 3h ago": the author of the source and when the source appeared. [now] is for tests. */
export function ideaMeta(row: Pick<IdeaRow, 'author' | 'appeared_at'>, now: Date = new Date()): string {
  return row.author.name + ' · ' + relativeTime(row.appeared_at, now);
}

/** The count pill: "0 adopted", "1 adopted", "3 adopted". */
export const ideaCount = (n: number): string => String(n) + ' adopted';

/** "You adopted" on a row the member adopted; nothing otherwise. */
export const ideaYouAdopted = (row: Pick<IdeaRow, 'you_adopted'>): string | undefined => (row.you_adopted ? 'You adopted' : undefined);

/** The badge of a row whose source was retracted, in the words a retracted message has; nothing otherwise. */
export const ideaRetracted = (row: Pick<IdeaRow, 'source_retracted'>): StatusLabel | undefined =>
  row.source_retracted ? messageStatus(MessageStatus.Retracted) : undefined;
