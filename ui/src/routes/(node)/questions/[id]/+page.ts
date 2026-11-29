import { createClient } from '#lib/api/client.ts';
import { selfOf, unwrap } from '#lib/load.ts';
import type { PageLoad } from './$types';

/** The question, and which member is this node's (DIG-801). An unknown or retracted id reaches the error page through unwrap. */
export const load: PageLoad = async ({ fetch, params }) => {
  const client = createClient(fetch);
  const [item, self] = await Promise.all([client.item(params.id), selfOf(client)]);
  return { item: unwrap(item), self: self?.identity };
};
