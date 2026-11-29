import { createClient } from '#lib/api/client.ts';
import { selfOf, unwrap } from '#lib/load.ts';
import { pageOf, pageQuery } from '#lib/paging.ts';
import { QUESTIONS_PAGE, readQuestions } from '#lib/questions.ts';
import type { PageLoad } from './$types';

/** The first 25 questions the member can read, newest first (DIG-800); More reads the rest through the same read. */
export const load: PageLoad = async ({ fetch }) => {
  const client = createClient(fetch);
  const [member, questions] = await Promise.all([selfOf(client), readQuestions(client, {}, pageQuery(undefined, QUESTIONS_PAGE))]);
  return { self: member?.identity, questions: pageOf(unwrap(questions), QUESTIONS_PAGE) };
};
