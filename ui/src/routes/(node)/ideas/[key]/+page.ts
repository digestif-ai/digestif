import { createClient, isApiError } from '#lib/api/client.ts';
import { unwrap } from '#lib/load.ts';
import type { PageLoad } from './$types';

/**
 * The idea with its source and adopters (DIG-817), and the title of each related idea, which the node gives only as keys. An unknown key,
 * or an idea the member may not see, is the node's one 404 and reaches the not-found page through unwrap. A related idea whose read
 * fails is listed by its key.
 */
export const load: PageLoad = async ({ fetch, params }) => {
  const client = createClient(fetch);
  const idea = unwrap(await client.idea(params.key));
  const related = await Promise.all(
    idea.related.map(async (key) => {
      const other = await client.idea(key);
      return { key, title: isApiError(other) || other.data.title === '' ? key : other.data.title };
    })
  );
  return { idea, related };
};
