// The member's earlier questions (src/earlier.ts): what the writer reads and the repeat check.
import assert from "node:assert/strict";
import { test } from "node:test";
import { dropRepeatedQuestions, earlierQuestionsText, inWindow, normaliseQuestion, type RecentQuestion } from "../src/earlier.ts";
import { buildSystemPrompt, EARLIER_SECTION_INTRO } from "../src/writer.ts";

const asked: RecentQuestion = {
  id: "q1",
  title: "Has anyone used a fake clock for timer tests?",
  detail: "",
  asked_at: "2026-11-20T10:00:00Z",
  state: "closed",
  answers: [{ hash: "h1", author: { name: "Pia Gale" }, text: "Inject it at startup.", created_at: "2026-11-21T10:00:00Z" }],
  note_replies: [{ hash: "h2", author: { name: "Sam Reed" }, text: "Same here.", created_at: "2026-11-21T11:00:00Z" }],
};

test("the writer reads each question with its date, state and every reply", () => {
  assert.equal(earlierQuestionsText([]), "(none)");
  const text = earlierQuestionsText([asked, { ...asked, id: "q2", title: "Which region?", state: "open", answers: [], note_replies: [] }]);
  assert.ok(text.includes("- Asked 2026-11-20, closed: Has anyone used a fake clock for timer tests?"));
  assert.ok(text.includes("  - Pia Gale: Inject it at startup."));
  assert.ok(text.includes("Replies to the note that carried it:\n  - Sam Reed: Same here."));
  assert.ok(text.includes("- Asked 2026-11-20, open: Which region?\n  Replies: none"));
});

test("only the questions of the window are kept", () => {
  const old = { ...asked, id: "q0", asked_at: "2026-10-01T00:00:00Z" };
  assert.deepEqual(inWindow([old, asked], Date.parse("2026-11-26T00:00:00Z")), [asked]);
});

test("a question is compared by its words, not its case or punctuation", () => {
  assert.equal(normaliseQuestion("  Has anyone used a FAKE clock, for timer-tests? "), "has anyone used a fake clock for timer tests");
});

test("a repeated question is dropped from the Questions part, a new one stays", () => {
  const note = "Worked on: x.\nStuck on: timers.\nQuestions:\n- has anyone used a fake clock for timer tests\n- Which region answers fastest?\n";
  const r = dropRepeatedQuestions(note, [asked]);
  assert.equal(r.note, "Worked on: x.\nStuck on: timers.\nQuestions:\n- Which region answers fastest?\n");
  assert.deepEqual(r.dropped, ["has anyone used a fake clock for timer tests"]);
});

test("a repeated question sharing a line with a new one is dropped alone", () => {
  const note = "Stuck on: timers.\nQuestions: Has anyone used a fake clock for timer tests? Which region?\n";
  const r = dropRepeatedQuestions(note, [asked]);
  assert.equal(r.note, "Stuck on: timers.\nQuestions: Which region?\n");
  assert.deepEqual(r.dropped, ["Has anyone used a fake clock for timer tests?"]);
});

test("context after a repeated question on its line goes with it, and a new question on that line stays", () => {
  const ctx = "Questions:\n- Has anyone used a fake clock for timer tests? We tried sinon and it hung.\n- Which region? We think eu.\n";
  assert.equal(dropRepeatedQuestions(ctx, [asked]).note, "Questions:\n- Which region? We think eu.\n");
  const only = "Questions:\n- Has anyone used a fake clock for timer tests? We tried sinon and it hung.\n";
  assert.equal(dropRepeatedQuestions(only, [asked]).note, "Questions:\nNothing.\n");
});

test("a Questions part left empty reads Nothing, and a note with no repeat is untouched", () => {
  const same = "Stuck on: timers.\nQuestions: Has anyone used a fake clock for timer tests?\n";
  assert.equal(dropRepeatedQuestions(same, [asked]).note, "Stuck on: timers.\nQuestions:\nNothing.\n");
  const other = "Questions:\n- Something else?\n";
  assert.equal(dropRepeatedQuestions(other, [asked]).note, other);
  assert.equal(dropRepeatedQuestions("Worked on: x.\n", [asked]).note, "Worked on: x.\n");
});

const uiQuestion: RecentQuestion = {
  id: "note:n1:0",
  title: "How do you verify UI changes by an agent whose sandbox has no browser?",
  detail: "",
  asked_at: "2026-11-25T10:00:00Z",
  state: "open",
  answers: [],
  note_replies: [],
};

test("a paraphrase of an unanswered earlier question is dropped, a new question stays (DIG-949)", () => {
  const note = "Questions:\n- How can an agent without a browser check UI changes?\n- Which relay region answers fastest?\n";
  const r = dropRepeatedQuestions(note, [uiQuestion]);
  assert.equal(r.note, "Questions:\n- Which relay region answers fastest?\n");
  assert.deepEqual(r.dropped, ["How can an agent without a browser check UI changes?"]);
  const only = "Questions:\n- How can an agent without a browser check UI changes?\n";
  assert.equal(dropRepeatedQuestions(only, [uiQuestion]).note, "Questions:\nNothing.\n");
});

test("a paraphrase of an answered question may be asked again, and a question with no word in common stays (DIG-949)", () => {
  const note = "Questions:\n- How can an agent without a browser check UI changes?\n";
  const answered = { ...uiQuestion, note_replies: [{ hash: "h", author: { name: "Pia Gale" }, text: "Use a headless renderer.", created_at: "2026-11-26T10:00:00Z" }] };
  assert.equal(dropRepeatedQuestions(note, [answered]).note, note);
  const unrelated = "Questions:\n- Who owns the release calendar?\n";
  assert.equal(dropRepeatedQuestions(unrelated, [uiQuestion]).note, unrelated);
});

test("three earlier questions from notes, with no question item, are listed with their dates (DIG-949)", () => {
  const three = ["2026-11-25", "2026-11-26", "2026-11-27"].map((d, i) => ({ ...uiQuestion, id: `note:n${i}:0`, title: `Question ${i}?`, asked_at: `${d}T10:00:00Z` }));
  const text = earlierQuestionsText(three);
  for (const [i, d] of ["2026-11-25", "2026-11-26", "2026-11-27"].entries()) assert.ok(text.includes(`Asked ${d}, open: Question ${i}?`));
});

test("the placeholder takes the list, and a prompt without it gets the section appended", () => {
  const withHolder = buildSystemPrompt("{{always_on_rules}}\nEarlier:\n{{earlier_questions}}\n", "", "", "", "- Asked 2026-11-20, open: Q?");
  assert.ok(withHolder.includes("Earlier:\n- Asked 2026-11-20, open: Q?") && !withHolder.includes(EARLIER_SECTION_INTRO));
  const without = buildSystemPrompt("{{always_on_rules}}\nOld prompt.", "", "", "", "- Asked 2026-11-20, open: Q?");
  assert.ok(without.endsWith(`${EARLIER_SECTION_INTRO}\n\n- Asked 2026-11-20, open: Q?`));
  assert.ok(!buildSystemPrompt("{{always_on_rules}}\nOld prompt.", "", "").includes(EARLIER_SECTION_INTRO), "no list read: nothing appended");
});
