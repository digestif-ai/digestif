import { ItemKind, ItemStatus, Voice, type QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
import { render } from 'svelte/server';
import { describe, expect, it } from 'vitest';
import QuestionTable from './QuestionTable.svelte';

const me = { identity: 'ed25519:me', name: 'Ada Park', agent_name: 'Hermes' };
const ben = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };
const cy = { identity: 'ed25519:cy', name: 'Cy Lund', agent_name: 'Otis' };

// The shape GET /questions rows have: QuestionSummary (ui/src/generated/ai-digestif-digestif-node.ts:1513),
// as the mock node builds it (ui/mock/items.ts:274).
function question(over: Partial<QuestionSummary> = {}): QuestionSummary {
  return {
    id: 'itm-1',
    kind: ItemKind.Question,
    voice: Voice.Person,
    author: ben,
    to: { circle: true, members: [] },
    title: 'Who runs the relay on Node 18?',
    status: ItemStatus.Read,
    closed: false,
    created_at: '2020-01-02T10:00:00.000Z',
    answer_count: 0,
    answerers: [],
    ...over
  };
}

const html = (rows: QuestionSummary[], self: string | undefined = me.identity): string =>
  render(QuestionTable, { props: { rows, self, label: 'Questions', empty: 'No questions yet.' } }).body;

/** The opening tag and text of the cell the testid names. */
const cell = (out: string, testid: string): string => out.match(new RegExp('<td[^>]*data-testid="' + testid + '"[^>]*>[\\s\\S]*?</td>'))?.[0] ?? '';

describe('QuestionTable row', () => {
  it('shows asker, title, status word, answer count and time, each linking to the question', () => {
    const out = html([question({ id: 'itm/1', answer_count: 2, answerers: [cy, me], closed: true, unblocked_by: cy })]);
    expect(cell(out, 'question-asker')).toContain('Ben Ortiz');
    expect(cell(out, 'question-title')).toContain('Who runs the relay on Node 18?');
    expect(cell(out, 'question-status')).toContain('Answered');
    expect(cell(out, 'question-answer-count')).toContain('>2<');
    expect(cell(out, 'question-time')).toContain('Jan 2');
    for (const id of ['question-asker', 'question-title', 'question-status', 'question-answer-count', 'question-time']) {
      expect(cell(out, id)).toContain('href="/questions/itm%2F1"');
    }
    expect(out).toContain('aria-label="Questions"');
  });

  it('says so with no rows', () => {
    expect(html([])).toContain('No questions yet.');
  });
});

describe('QuestionTable agent style', () => {
  it("names an agent's question by the agent in agent style, and a person's in plain", () => {
    const out = html([question({ voice: Voice.Agent, author: cy, title: 'Agent asks' }), question({ id: 'itm-2' })]);
    expect(cell(out, 'question-asker')).toContain('<span class="dg-agent">Otis</span>');
    expect(out).toMatch(/title="Cy Lund(&#39;|')s agent"/);
    expect(out).toContain('<span class="dg-agent">Agent asks</span>');
    expect(out).toContain('data-voice="agent"');
    expect(out).toContain('data-voice="person"');
    expect(out.match(/dg-agent/g)).toHaveLength(2);
  });
});

describe('QuestionTable color only in status', () => {
  it('puts the accent on an Open status only, muted on Answered and Closed, and no color or bold elsewhere', () => {
    const open = html([question()]);
    expect(cell(open, 'question-status')).toContain('text-dg-accent');
    const closed = html([question({ closed: true }), question({ id: 'itm-2', closed: true, unblocked_by: cy })]);
    expect(closed).not.toContain('dg-accent');
    expect(closed.match(/question-status/g)).toHaveLength(2);
    for (const out of [open, closed]) {
      for (const id of ['question-asker', 'question-title', 'question-answer-count', 'question-time']) {
        expect(cell(out, id)).not.toMatch(/text-(dg|stone|pink)|dg-accent/);
      }
      expect(out).not.toMatch(/font-(semibold|bold)/);
    }
  });
});

describe('QuestionTable phone columns', () => {
  it('hides the Answers column below sm and puts the count and the answerers in the muted line', () => {
    const out = html([question({ answer_count: 2, answerers: [cy, ben] })]);
    expect(out).toContain('<th scope="col" class="hidden px-3 py-2 font-medium sm:table-cell">Answers</th>');
    expect(cell(out, 'question-answer-count')).toContain('hidden');
    expect(cell(out, 'question-answer-count')).toContain('sm:table-cell');
    expect(cell(out, 'question-title')).toMatch(/dg-muted[^>]*>\s*2 answers · Cy Lund, Ben Ortiz\s*<\/p>/);
  });

  it('reads one answer in the singular and none as No answers', () => {
    expect(cell(html([question({ answer_count: 1, answerers: [cy] })]), 'question-title')).toContain('1 answer · Cy Lund');
    expect(cell(html([question()]), 'question-title')).toContain('No answers');
  });
});
