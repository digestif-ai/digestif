import { createClient, isApiError } from '#lib/api/client.ts';
import { allMembers, selfOf, unwrap } from '#lib/load.ts';
import { pageOf, pageQuery } from '#lib/paging.ts';
import { QUESTIONS_PAGE, questionFilter, questionView, readQuestions, revokedLast } from '#lib/questions.ts';
import type { PageLoad } from './$types';

/**
 * The first 25 questions the member can read through the filters the URL names, newest first (DIG-800, DIG-802); More reads
 * the rest through the same read. The members the pickers list come from every page of Members, revoked ones last. A 422
 * (a hand-edited date, say) is not an error page: the list comes back empty with the node's message for the banner.
 */
export const load: PageLoad = async ({ fetch, url }) => {
  const client = createClient(fetch);
  const view = questionView(url.searchParams);
  const [member, members, answered] = await Promise.all([
    selfOf(client),
    // A failed read of Members only loses the pickers' names: the list and its filters still work, names fall back to identities.
    allMembers(client).catch(() => []),
    readQuestions(client, questionFilter(view), pageQuery(undefined, QUESTIONS_PAGE))
  ]);
  const refused = isApiError(answered) && answered.status === 422 ? answered.errors : [];
  return {
    self: member?.identity,
    view,
    members: revokedLast(members),
    errors: refused,
    questions: pageOf(refused.length > 0 ? [] : unwrap(answered), QUESTIONS_PAGE)
  };
};
