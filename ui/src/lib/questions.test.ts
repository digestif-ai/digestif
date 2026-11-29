import type { QuestionSummary } from '#generated/ai-digestif-digestif-node.ts';
import { describe, expect, it, vi } from 'vitest';
import { QUESTIONS_PAGE, questionStatus, readQuestions } from './questions.ts';

const ben = { identity: 'ed25519:ben', name: 'Ben Ortiz', agent_name: 'Juno' };

describe('questionStatus words', () => {
  it('is Open while the question is not closed, whoever answered', () => {
    expect(questionStatus({ closed: false })).toBe('Open');
    expect(questionStatus({ closed: false, unblocked_by: ben })).toBe('Open');
  });

  it('is Answered when it closed with an answer named', () => {
    expect(questionStatus({ closed: true, unblocked_by: ben })).toBe('Answered');
  });

  it('is Closed when it closed with no answer named, a clock close included', () => {
    // A clock close is closed:true from the deadline with no close that names an answer (ui/mock/items.ts, itm-q-clock).
    expect(questionStatus({ closed: true })).toBe('Closed');
  });
});

describe('readQuestions', () => {
  it('reads one page through the client with the filter and the page asked for', async () => {
    const rows: QuestionSummary[] = [];
    const questions = vi.fn().mockResolvedValue({ data: rows, status: 200 });
    const out = await readQuestions({ questions }, {}, { limit: QUESTIONS_PAGE + 1, cursor: 'itm-1' });
    expect(questions).toHaveBeenCalledWith({}, { limit: 26, cursor: 'itm-1' });
    expect(out).toEqual({ data: rows, status: 200 });
  });
});
