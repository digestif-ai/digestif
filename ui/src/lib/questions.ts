import type { QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
import type { ApiResponse, Client, QuestionFilter } from './api/client.ts';
import type { PageQuery } from './paging.ts';

/** Rows the questions list shows before More (DIG-800). */
export const QUESTIONS_PAGE = 25;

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
