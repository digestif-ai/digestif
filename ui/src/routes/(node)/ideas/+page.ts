import { createClient, IDEAS_PAGE } from '#lib/api/client.ts';
import { unwrap } from '#lib/load.ts';
import { pageOf, pageQuery } from '#lib/paging.ts';
import type { PageLoad } from './$types';

/** The first 25 ideas, newest first (DIG-815); More reads the rest through the same read. */
export const load: PageLoad = async ({ fetch }) => {
  const client = createClient(fetch);
  const ideas = await client.ideas({}, pageQuery(undefined, IDEAS_PAGE));
  return { ideas: pageOf(unwrap(ideas), IDEAS_PAGE) };
};
