import { createClient, IDEAS_PAGE, isApiError } from '#lib/api/client.ts';
import { ideaFilter, ideaView } from '#lib/ideas.ts';
import { allMembers, selfOf, unwrap } from '#lib/load.ts';
import { pageOf, pageQuery } from '#lib/paging.ts';
import type { PageLoad } from './$types';

/**
 * The first 25 ideas through the sort and filters the URL names, newest first by default (DIG-815, DIG-816); More reads the
 * rest through the same read. The pickers list every page of Members. A 422 (a hand-edited author, say) is not an error page:
 * the list comes back empty with the node's message for the banner.
 */
export const load: PageLoad = async ({ fetch, url }) => {
  const client = createClient(fetch);
  const view = ideaView(url.searchParams);
  const [member, members, answered] = await Promise.all([
    // A failed read of self only loses the Me choice.
    selfOf(client).catch(() => undefined),
    // A failed read of Members only loses the pickers' names: the list still works.
    allMembers(client).catch(() => []),
    client.ideas(ideaFilter(view), pageQuery(undefined, IDEAS_PAGE))
  ]);
  const refused = isApiError(answered) && answered.status === 422 ? answered.errors : [];
  return {
    self: member?.identity,
    view,
    members,
    errors: refused,
    ideas: pageOf(refused.length > 0 ? [] : unwrap(answered), IDEAS_PAGE)
  };
};
