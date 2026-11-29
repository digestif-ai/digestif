// The member's earlier questions (DIG-791): what the nightly writer is shown of the questions its
// agent asked in the last 14 days and the replies they received, and the check, after the run, that
// drops a question already asked in that window. The node's `digestif question list --recent 14`
// is the source (node/web/api.ml, Questions.recent).
import { parseParts } from "./checks.ts";

/** The days of earlier questions the writer is shown and the repeat check reads. */
export const EARLIER_QUESTION_DAYS = 14;

export interface QuestionReply {
  hash: string;
  author: { name: string };
  text: string;
  created_at: string;
}

/** One question of the window, as `digestif question list --recent` prints it. */
export interface RecentQuestion {
  id: string;
  title: string;
  detail: string;
  asked_at: string;
  state: "open" | "closed";
  answers: QuestionReply[];
  /** Replies to the note that carried the question: context, never an answer of the question item. */
  note_replies?: QuestionReply[];
}

/** The questions of the window as the writer reads them, oldest first; "(none)" when there are none. */
export function earlierQuestionsText(questions: RecentQuestion[]): string {
  if (questions.length === 0) return "(none)";
  const reply = (r: QuestionReply) => `  - ${r.author.name}: ${r.text.replace(/\s+/g, " ").trim()}`;
  return questions
    .map((q) => {
      const answers = q.answers.map(reply);
      const noteReplies = (q.note_replies ?? []).map(reply);
      const lines = [`- Asked ${q.asked_at.slice(0, 10)}, ${q.state}: ${q.title.replace(/\s+/g, " ").trim()}`];
      lines.push(answers.length === 0 ? "  Replies: none" : "  Replies:", ...answers);
      if (noteReplies.length > 0) lines.push("  Replies to the note that carried it:", ...noteReplies);
      return lines.join("\n");
    })
    .join("\n");
}

/** A question's text for comparison: lower case, letters and digits only, one space between words. */
export function normaliseQuestion(text: string): string {
  return text
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim();
}

/** The questions asked within `days` days of `now`. */
export function inWindow(questions: RecentQuestion[], now: number, days = EARLIER_QUESTION_DAYS): RecentQuestion[] {
  const since = now - days * 86_400_000;
  return questions.filter((q) => {
    const at = Date.parse(q.asked_at);
    return Number.isNaN(at) || at >= since;
  });
}

const LIST_MARK = /^\s*(?:[-*•]|\d+[.)])\s+/;

/**
 * Drops from the note's Questions part each line whose normalised text matches a question asked in
 * the window. A part left with no question reads "Nothing". The note is otherwise as it was.
 */
export function dropRepeatedQuestions(note: string, recent: RecentQuestion[]): { note: string; dropped: string[] } {
  const asked = new Set(recent.map((q) => normaliseQuestion(q.title)).filter((t) => t !== ""));
  const part = parseParts(note).find((p) => p.heading.toLowerCase() === "questions");
  if (part === undefined || asked.size === 0) return { note, dropped: [] };
  const body = note.slice(part.bodyStart, part.end);
  const dropped: string[] = [];
  // Each line is cut into the questions it holds (each ends at a question mark), so two questions on
  // one line are judged one by one; a line that held repeats keeps only what is new.
  const kept: string[] = [];
  for (const line of body.split("\n")) {
    const mark = LIST_MARK.exec(line)?.[0] ?? /^\s*/.exec(line)![0];
    const pieces = line.slice(mark.length).match(/[^?]*\?|[^?]+$/g) ?? [];
    const keep = pieces.filter((p) => {
      const text = p.trim();
      if (text === "" || !asked.has(normaliseQuestion(text))) return true;
      dropped.push(text);
      return false;
    });
    if (keep.length === pieces.length) kept.push(line);
    else {
      // Text that is not a question (context for a dropped one) is not kept alone.
      const questions = keep.filter((p) => p.trim().endsWith("?"));
      if (questions.length > 0) kept.push(mark + questions.map((p) => p.trim()).join(" "));
    }
  }
  if (dropped.length === 0) return { note, dropped };
  const left = kept.some((l) => l.trim() !== "");
  const tail = /\n*$/.exec(body)![0];
  const text = left ? kept.join("\n") : "\nNothing." + tail;
  return { note: note.slice(0, part.bodyStart) + text + note.slice(part.end), dropped };
}
