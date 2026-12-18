// The phone web app's one read and its writes: what the relay holds for this phone, and a decision
// or an answer signed on the phone's own chain (docs/protocol.md, The phone, Items, Picks, Answers).
import { ItemKind } from '#generated/ai-digestif-digestif-node.ts';
import { Kind } from '#generated/ai-digestif-digestif-relay.ts';
import { denyCheck } from '#lib/deny.ts';
import { pickBody, published, sealPublished, signEnvelope, type Published } from '#lib/mail.ts';
import { chainEnd, findEnrollment, TO_CIRCLE, view, type DenyLayer, type PhoneItem } from './circle.ts';
import { enrollment, phoneKeys, saveEnrollment, type Enrollment, type PhoneKeys } from './keystore.ts';
import { sync } from './log.ts';
import { append, circle, type Stored } from './relay.ts';

export type Phone =
  | { stage: 'pairing'; keys: PhoneKeys }
  | {
      stage: 'paired';
      keys: PhoneKeys;
      enrollment: Enrollment;
      envelopes: Stored[];
      items: PhoneItem[];
      pausedSince?: string;
      /** The deny layer the member's node shared, once it has: what every answer is checked against. */
      deny?: DenyLayer;
      /** Its writers name each X-Wing recipient by its key's digest, as the member's node last did (circle.ts, namesByDigest). */
      byDigest?: true;
      /** The member's card names a hybrid key this phone was never handed: it pairs again (DIG-616). */
      repair?: true;
    }
  | { stage: 'error'; keys: PhoneKeys; message: string };

/**
 * Until the laptop appends the phone's device body the relay answers 401, which means "pairing".
 * The log is read past what the phone holds, and each envelope verified once, when it arrives.
 */
export async function read(): Promise<Phone> {
  const keys = await phoneKeys();
  const r = await sync(keys);
  const held = await enrollment();
  if (!r.ok) {
    if (r.status === 401 && held === undefined) return { stage: 'pairing', keys };
    return { stage: 'error', keys, message: r.message };
  }
  const verified = r.data.filter((h) => h.verified).map((h) => h.stored);
  let e = held;
  if (e === undefined) {
    e = await findEnrollment(keys, verified);
    if (e === undefined) return { stage: 'pairing', keys };
    await saveEnrollment(e);
  }
  return { stage: 'paired', keys, enrollment: e, envelopes: r.data.map((h) => h.stored), ...(await view(e, verified)) };
}

/** How the phone's writers name each X-Wing recipient they seal to: by its key's digest once the member's node does (circle.ts, namesByDigest). */
export interface Naming {
  byDigest?: boolean;
}

/**
 * The decision body for one answer: a pick on a choice names it under `item`, sealed to the member and, on another member's choice, its author; an Acknowledge on a
 * notice is sealed to the member alone.
 */
export async function answerBody(e: Enrollment, item: PhoneItem, option: string, naming: Naming = {}): Promise<object | string> {
  const me = own(e);
  if (me === undefined) return REPAIR_WORDS;
  if (item.kind === ItemKind.Notice || item.author === e.identity) return pickBody([me], item.hash, option, naming);
  if (item.authorCard === undefined) return 'The member who wrote this choice has no card to seal a pick to.';
  const author = published(item.authorHybridCard);
  if (author === undefined) return noHybridWords('The member who wrote this choice');
  return pickBody([me, author], item.hash, option, naming);
}

/**
 * The member as a recipient of what this phone seals: by the hybrid key the enrollment handed over,
 * so the phone reads back what it wrote. A new body is sealed to X-Wing keys alone (docs/protocol.md,
 * Sealing), so a phone paired with a p1 code, which holds none, seals nothing and pairs again.
 * Another reader is sealed to by the hybrid key their card names.
 */
function own(e: Enrollment): Published | undefined {
  return e.hybrid === undefined ? undefined : { xwing: e.hybrid.public };
}

/** Why nothing is sealed to a reader whose newest card names no hybrid key: they upgrade first. */
function noHybridWords(who: string): string {
  return who + "'s card names no hybrid key yet, so nothing can be sealed to them until they update Digestif.";
}

/** Why a phone paired with a p1 code pairs again: it holds no hybrid key, so it opens and seals nothing new (DIG-616, DIG-617). */
export const REPAIR_WORDS =
  "Your machine now seals to a newer key this phone does not hold, so new items will not open here and this phone cannot answer. Pair again, then on your laptop open Settings, then Phones: add the new code and remove this phone's old entry.";

/** Why the phone cannot answer a circle question yet: its answer is plaintext, and the machine has not shared its deny list. */
export const CIRCLE_ANSWER_ON_MACHINE =
  'Your machine has not shared your deny list with this phone yet, so answer a circle question on your machine.';

/**
 * The item_answer body for the member's words on a question (docs/protocol.md, Items, Answers),
 * through the deny layer the member's node shared, as the machine checks every answer before it
 * signs one: on a circle question the signed plaintext, which needs that layer; on a question
 * addressed to them by name the question's own `to` and the words sealed to every reader of it,
 * each by the hybrid key their newest card names and the member by their own. A trip names the rule
 * that tripped, never the words. ISS-52907
 */
export async function itemAnswerBody(
  e: Enrollment,
  item: PhoneItem,
  text: string,
  deny?: DenyLayer,
  naming: Naming = {}
): Promise<object | string> {
  const words = text.trim();
  if (item.kind !== ItemKind.Question) return 'Only a question takes an answer.';
  if (item.to === TO_CIRCLE && deny === undefined) return CIRCLE_ANSWER_ON_MACHINE;
  if (words === '') return 'Write an answer first.';
  if (deny !== undefined) {
    const rule = await denyCheck(words, deny.entries, deny.allowed);
    if (rule !== undefined) return 'Refused before signing: ' + rule + '.';
  }
  if (item.to === TO_CIRCLE) return { item: item.hash, text: words, voice: 'person' };
  const me = own(e);
  if (me === undefined) return REPAIR_WORDS;
  const keys: Published[] = [];
  for (const r of item.readers) {
    if (r.identity === e.identity) keys.push(me);
    else if (r.card === undefined) return (r.name ?? 'A member it is addressed to') + ' has no card to seal an answer to.';
    else {
      const k = published(r.hybridCard);
      if (k === undefined) return noHybridWords(r.name ?? 'A member it is addressed to');
      keys.push(k);
    }
  }
  return { item: item.hash, to: item.to, sealed: await sealPublished(keys, { text: words, voice: 'person' }, naming) };
}

/**
 * Sign [body] as the next envelope on the phone's own chain and append it to the relay. The chain's
 * end is read from the relay as it stands now, not from the page's snapshot, so a write after one
 * whose answer never arrived signs the seq after it rather than a fork of it; and an append that
 * fails is looked for on the relay, since a lost response is a write that took.
 */
async function write(p: Extract<Phone, { stage: 'paired' }>, kind: string, body: object | string): Promise<string | undefined> {
  if (typeof body === 'string') return body;
  const c = await circle(p.keys);
  if (!c.ok) return c.message;
  const now = await sync(p.keys);
  const { seq, prev } = chainEnd(p.keys, now.ok ? now.data.map((h) => h.stored) : p.envelopes);
  const { signed, hash } = await signEnvelope(p.keys.signing, p.keys.ed25519, { seq, prev, epoch: c.data.epoch, kind }, body);
  const tooLarge = overAppendLimit(signed);
  if (tooLarge !== undefined) return tooLarge;
  const r = await append(p.keys, signed);
  if (r.ok) return undefined;
  const after = await sync(p.keys);
  return after.ok && after.data.some((h) => h.stored.hash === hash) ? undefined : r.message;
}

/** The largest append a relay takes by default, envelope and body (spec/digestif-relay.json, max_envelope_bytes). */
export const MAX_ENVELOPE_BYTES = 65_536;

/**
 * Why [signed] is not appended: a relay refuses an append over [MAX_ENVELOPE_BYTES] as too_large,
 * which a named answer to many readers with long words reaches, since each reader's hybrid entry is
 * about 3.2 KB. The node refuses the same before it signs (Node.write).
 */
export function overAppendLimit(signed: unknown): string | undefined {
  const bytes = new TextEncoder().encode(JSON.stringify(signed)).length;
  return bytes <= MAX_ENVELOPE_BYTES
    ? undefined
    : 'Signed, this answer would be ' +
        String(bytes) +
        ' bytes, over the ' +
        String(MAX_ENVELOPE_BYTES) +
        ' bytes a relay takes: shorten it.';
}

/** Write the member's pick on one choice, or their Acknowledge on one notice, from this phone. */
export async function decide(p: Extract<Phone, { stage: 'paired' }>, item: PhoneItem, option: string): Promise<string | undefined> {
  return write(p, Kind.Decision, await answerBody(p.enrollment, item, option, { byDigest: p.byDigest === true }));
}

/** Write the member's answer to one question from this phone. */
export async function answer(p: Extract<Phone, { stage: 'paired' }>, item: PhoneItem, text: string): Promise<string | undefined> {
  return write(p, Kind.ItemAnswer, await itemAnswerBody(p.enrollment, item, text, p.deny, { byDigest: p.byDigest === true }));
}
