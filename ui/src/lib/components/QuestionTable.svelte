<script lang="ts">
  import { Voice, type QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
  import type { Snippet } from 'svelte';
  import { agentOwner, mailTime } from '../format.ts';
  import { byPerson, itemSender } from '../items.ts';
  import { href } from '../href.ts';
  import { questionStatus } from '../questions.ts';
  import Empty from './Empty.svelte';

  // The questions list's table (DIG-800), modelled on the Inbox's: one row per question, each cell a link
  // to it. Rows are never bold. Only Status carries color: Open in the accent, Answered and Closed muted.
  // Under the title a muted line gives the answer count and the answerers' names; the Answers column
  // repeats the count and is hidden on a phone. What an agent wrote is set in monospace, as in the Inbox.
  interface Props {
    rows: QuestionSummary[];
    self: string | undefined;
    empty: string;
    label: string;
    /** A link under the empty text (DIG-802): Clear filters, or the way to ask a first question. */
    action?: Snippet | undefined;
  }

  let { rows, self, empty, label, action }: Props = $props();

  const answersLine = (q: QuestionSummary): string =>
    q.answer_count === 0
      ? 'No answers'
      : (q.answer_count === 1 ? '1 answer' : q.answer_count + ' answers') +
        (q.answerers.length === 0 ? '' : ' · ' + q.answerers.map((a) => a.name).join(', '));
</script>

<div class="dg-card overflow-hidden">
  <table class="w-full text-left text-sm" aria-label={label}>
    <thead class="dg-muted text-xs">
      <tr>
        <th scope="col" class="px-3 py-2 font-medium">Asked by</th>
        <th scope="col" class="px-3 py-2 font-medium">Question</th>
        <th scope="col" class="px-3 py-2 font-medium">Status</th>
        <th scope="col" class="hidden px-3 py-2 font-medium sm:table-cell">Answers</th>
        <th scope="col" class="px-3 py-2 font-medium">Asked</th>
      </tr>
    </thead>
    <tbody>
      {#each rows as q (q.id)}
        {@const link = href.question(q.id)}
        {@const agent = !byPerson(q)}
        {@const status = questionStatus(q)}
        <tr class="border-t border-stone-200 hover:bg-stone-50 dark:border-stone-800 dark:hover:bg-stone-900" data-testid="question-row" data-voice={agent ? 'agent' : 'person'}>
          <td class="px-3 py-2 text-xs" data-testid="question-asker">
            <a href={link} tabindex="-1" title={q.voice === Voice.Agent ? agentOwner(q.author, self) : undefined}
              ><span class={agent ? 'dg-agent' : ''}>{itemSender(q, self)}</span></a
            >
          </td>
          <td class="px-3 py-2" data-testid="question-title"
            ><a class="block min-h-11 py-1" href={link}><span class={agent ? 'dg-agent' : ''}>{q.title}</span></a><p
              class="dg-muted -mt-1 pb-1 text-xs"
              data-testid="question-answers-line"
            >
              {answersLine(q)}
            </p></td
          >
          <td
            class="w-px px-3 py-2 text-xs whitespace-nowrap {status === 'Open' ? 'text-dg-accent dark:text-pink-300' : 'dg-muted'}"
            data-testid="question-status"
          >
            <a href={link} tabindex="-1">{status}</a>
          </td>
          <td class="hidden w-px px-3 py-2 text-xs whitespace-nowrap sm:table-cell" data-testid="question-answer-count">
            <a href={link} tabindex="-1">{q.answer_count}</a>
          </td>
          <td class="w-px px-3 py-2 text-xs whitespace-nowrap" data-testid="question-time">
            <a href={link} tabindex="-1">{mailTime(q.created_at)}</a>
          </td>
        </tr>
      {:else}
        <tr><td colspan="5"><Empty text={empty} children={action} /></td></tr>
      {/each}
    </tbody>
  </table>
</div>
