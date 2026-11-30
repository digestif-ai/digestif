import { describe, expect, it } from 'vitest';
import type { IdeaSort } from '#generated/ai-digestif-digestif-node.ts';
import { MockNode } from '#mock/node.ts';
import { createClient, isApiError } from './client.ts';
import { createRepositoriesClient } from './repositories.ts';

/** A fetch answered by the mock node, recording every request it saw. */
function mockFetch(node: MockNode): { fetch: typeof fetch; seen: Request[] } {
  const seen: Request[] = [];
  const f = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const req = new Request(new URL(String(input), 'http://node.local'), init);
    seen.push(req);
    const text = await req.text();
    const out = node.handle(req.method, req.url, text === '' ? undefined : (JSON.parse(text) as unknown));
    return new Response(out.body === undefined ? null : JSON.stringify(out.body), { status: out.status });
  };
  return { fetch: f as typeof fetch, seen };
}

describe('client', () => {
  it('sends the Digestif-Local header on every request', async () => {
    const { fetch, seen } = mockFetch(new MockNode());
    await createClient(fetch).status();
    expect(seen[0]?.headers.get('Digestif-Local')).toBe('1');
  });

  it('encodes keys and hashes as one path segment', async () => {
    const node = new MockNode();
    const { fetch, seen } = mockFetch(node);
    const identity = node.store.members[1]?.identity ?? '';
    const response = await createClient(fetch).member(identity);
    expect(isApiError(response)).toBe(false);
    expect(new URL(seen[0]?.url ?? '').pathname).toBe('/api/v0/members/' + encodeURIComponent(identity));
  });

  it('reads ideas 25 at a time from GET /ideas, with the sort, filters and cursor', async () => {
    const seen: URL[] = [];
    const f = (async (input: RequestInfo | URL) => {
      seen.push(new URL(String(input), 'http://node.local'));
      return new Response('[]', { status: 200 });
    }) as typeof fetch;
    const client = createClient(f);
    await client.ideas();
    await client.ideas({ sort: 'most_adopted' as IdeaSort, author: 'ed25519:ben' }, { cursor: 'c1' });
    expect(seen[0]?.pathname).toBe('/api/v0/ideas');
    expect(seen[0]?.search).toBe('?limit=25');
    expect(seen[1]?.searchParams.get('sort')).toBe('most_adopted');
    expect(seen[1]?.searchParams.get('author')).toBe('ed25519:ben');
    expect(seen[1]?.searchParams.get('limit')).toBe('25');
    expect(seen[1]?.searchParams.get('cursor')).toBe('c1');
  });

  it('reads one idea from GET /ideas/:key, the key as one path segment', async () => {
    const node = new MockNode();
    const { fetch, seen } = mockFetch(node);
    // An idea nobody adopted is the node's 404, so read one with an adoption.
    const key = node.ideas.find((x) => x.adopters.length > 0)?.key ?? '';
    const response = await createClient(fetch).idea(key);
    expect(isApiError(response)).toBe(false);
    expect(new URL(seen[0]?.url ?? '').pathname).toBe('/api/v0/ideas/' + key);
  });

  it('answers errors rather than throwing', async () => {
    const { fetch } = mockFetch(new MockNode());
    const response = await createClient(fetch).message('sha256:nope');
    expect(response.status).toBe(404);
    expect(isApiError(response) && response.errors[0]?.code).toBe('not_found');
  });

  it('reports a node that is not running', async () => {
    const down = (async () => {
      throw new TypeError('fetch failed');
    }) as typeof fetch;
    const response = await createClient(down).status();
    expect(response.status).toBe(0);
    expect(isApiError(response) && response.errors[0]?.code).toBe('unreachable');
  });

  it('answers 204 with no body', async () => {
    const { fetch } = mockFetch(new MockNode());
    const response = await createClient(fetch).removeDeny('deny-1');
    expect(response).toEqual({ data: undefined, status: 204 });
  });

  it('counts repositories by status under the search, every status present', async () => {
    const { fetch, seen } = mockFetch(new MockNode());
    const response = await createRepositoriesClient(fetch).repositoryCounts({ q: ' example ' });
    expect(new URL(seen[0]?.url ?? '').pathname).toBe('/api/v0/repositories/counts');
    expect(new URL(seen[0]?.url ?? '').searchParams.get('q')).toBe('example');
    expect(isApiError(response) ? [] : response.data).toEqual([
      { status: 'approved', count: 2 },
      { status: 'declined', count: 1 },
      { status: 'undecided', count: 0 }
    ]);
  });
});
