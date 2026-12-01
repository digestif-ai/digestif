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

/** Words that carry no topic; left out before two questions are compared (DIG-949). */
const STOP_WORDS = new Set(
  ("a an the and or but of to in on at by for with without within from into as is are was were be been being do does did " +
    "can could should would will shall may might must has have had how what which who whom whose why when where that this " +
    "these those it its you your we our they their i me my he she his her not no there here then than so if any anyone " +
    "someone about over under up out").split(" "),
);

/** The words of a question that carry its topic: normalised, stop words removed. */
export function topicWords(text: string): Set<string> {
  return new Set(normaliseQuestion(text).split(" ").filter((w) => w !== "" && !STOP_WORDS.has(w)));
}

/** The least number of shared topic words that makes two questions one (a single shared word is not a repeat). */
const MIN_SHARED_WORDS = 2;
/** The share of the shorter question's topic words another question must hold to count as a paraphrase of it. */
const PARAPHRASE_SHARE = 0.6;

/** Whether two questions ask the same thing in other words: at least 60% of the shorter's topic words are in the other. */
export function isParaphrase(a: string, b: string): boolean {
  const wa = topicWords(a);
  const wb = topicWords(b);
  const [short, long] = wa.size <= wb.size ? [wa, wb] : [wb, wa];
  if (short.size === 0) return false;
  let shared = 0;
  for (const w of short) if (long.has(w)) shared++;
  return shared >= MIN_SHARED_WORDS && shared / short.size >= PARAPHRASE_SHARE;
}

/** A question of the window nobody answered: no answer and no reply to the note that carried it. */
function unanswered(q: RecentQuestion): boolean {
  return q.answers.length === 0 && (q.note_replies ?? []).length === 0;
}

/**
 * Drops from the note's Questions part each line whose normalised text matches a question asked in
 * the window. A part left with no question reads "Nothing". The note is otherwise as it was.
 */
export function dropRepeatedQuestions(note: string, recent: RecentQuestion[]): { note: string; dropped: string[] } {
  const asked = new Set(recent.map((q) => normaliseQuestion(q.title)).filter((t) => t !== ""));
  const part = parseParts(note).find((p) => p.heading.toLowerCase() === "questions");
  if (part === undefined || asked.size === 0) return { note, dropped: [] };
  // The same words repeat any earlier question; a paraphrase repeats one nobody answered. An answered
  // question may be asked again in other words.
  const open = recent.filter(unanswered).map((q) => q.title);
  const repeats = (text: string) => asked.has(normaliseQuestion(text)) || open.some((t) => isParaphrase(text, t));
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
      if (text === "" || !repeats(text)) return true;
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
