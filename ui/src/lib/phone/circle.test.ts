import { describe, expect, it } from 'vitest';
import { ItemKind } from '#generated/ai-digestif-digestif-node.ts';
import {
  b64url,
  generatePhoneKeys,
  importEncryptionKey,
  importHybridKey,
  jcs,
  keyTextEd25519,
  keyTextX25519,
  keyTextXwing,
  openSealed,
  sealAnyKeyType,
  signEnvelope,
  type HybridKey,
  type Json
} from '#lib/mail.ts';
import { denyLayer, findEnrollment, items, itemClosed, itemDone, NAMING_EVIDENCE_MS, pausedSince, view, type PhoneItem } from './circle.ts';
import { extend } from './log.ts';
import type { Enrollment } from './keystore.ts';
import { answerBody, CIRCLE_ANSWER_ON_MACHINE, itemAnswerBody, MAX_ENVELOPE_BYTES, overAppendLimit, REPAIR_WORDS } from './phone.ts';
import type { Stored } from './relay.ts';

// The phone's Inbox read straight off envelopes (docs/protocol.md, Items, Picks): the member's
// node's own choices and notices, another member's choice addressed to them, the items addressed
// to the circle and the questions addressed to the member, with their answers.

const subtle = globalThis.crypto.subtle;
const raw = async (k: CryptoKey): Promise<Uint8Array<ArrayBuffer>> => new Uint8Array(await subtle.exportKey('raw', k));
const ed = async (): Promise<CryptoKeyPair> => (await subtle.generateKey({ name: 'Ed25519' }, true, ['sign', 'verify'])) as CryptoKeyPair;

interface Person {
  identity: string;
  identityPair: CryptoKeyPair;
  device: CryptoKeyPair;
  deviceRaw: Uint8Array<ArrayBuffer>;
  enc: { privateKey: CryptoKey; publicRaw: Uint8Array<ArrayBuffer> };
  hybrid: HybridKey;
  seq: number;
  prev?: string;
}

async function person(): Promise<Person> {
  const device = await ed();
  const identityPair = await ed();
  return {
    identity: keyTextEd25519(await raw(identityPair.publicKey)),
    identityPair,
    device,
    deviceRaw: await raw(device.publicKey),
    enc: await importEncryptionKey(globalThis.crypto.getRandomValues(new Uint8Array(32))),
    hybrid: await importHybridKey(globalThis.crypto.getRandomValues(new Uint8Array(32))),
    seq: 0
  };
}

class Log {
  all: Stored[] = [];
  async write(p: Person, kind: string, body: Json, created_at?: string): Promise<string> {
    p.seq += 1;
    const { signed, hash } = await signEnvelope(
      p.device.privateKey,
      p.deviceRaw,
      { seq: p.seq, prev: p.prev, epoch: 1, kind, ...(created_at === undefined ? {} : { created_at }) },
      body
    );
    p.prev = hash;
    this.all.push({ relay_id: this.all.length + 1, hash, envelope: signed.envelope, body: signed.body as Json });
    return hash;
  }
}

// A body as any writer sealed it, by each recipient's key type: one a release before the hybrid key
// was required sealed to X25519 keys still opens.
const sealed = async (to: Uint8Array<ArrayBuffer>[], p: unknown): Promise<Json> => (await sealAnyKeyType(to, p)) as unknown as Json;
const choice = (title: string, extra: Record<string, unknown> = {}) => ({
  kind: 'choice',
  title,
  detail: '',
  options: [
    { id: 'yes', label: 'Yes', recommended: true },
    { id: 'no', label: 'No' }
  ],
  default: 'no',
  ...extra
});

async function circle() {
  const me = await person();
  const ada = await person();
  const log = new Log();
  await log.write(me, 'dinner', { host: me.identity, dinner: { date: '2026-10-27', label: 'x' }, guests: [], relays: [] });
  const invite = await ed();
  const { signed, hash } = await signEnvelope(
    invite.privateKey,
    await raw(invite.publicKey),
    { seq: 1, epoch: 0, kind: 'join' },
    { dinner: log.all[0]?.hash ?? '', identity_key: ada.identity, device_key: keyTextEd25519(ada.deviceRaw) }
  );
  log.all.push({ relay_id: log.all.length + 1, hash, envelope: signed.envelope, body: signed.body as Json });
  await log.write(ada, 'card', {
    name: 'Ada',
    agent_name: 'Juno',
    encryption_key: keyTextX25519(ada.enc.publicRaw),
    hybrid_key: keyTextXwing(ada.hybrid.public)
  });
  const e: Enrollment = {
    encryption: me.enc.privateKey,
    encryptionPublic: me.enc.publicRaw,
    hybrid: me.hybrid,
    identity: me.identity,
    relays: []
  };
  return { me, ada, log, e };
}

const find = (all: PhoneItem[], title: string): PhoneItem => {
  const i = all.find((x) => x.title === title);
  if (i === undefined) throw new Error('no ' + title);
  return i;
};

describe("the member's hybrid key (docs/protocol.md, Sealing)", () => {
  it('opens an item sealed to the member under the hybrid alg once the enrollment handed the phone the hybrid key', async () => {
    const { me, log, e } = await circle();
    const hybrid = await importHybridKey(globalThis.crypto.getRandomValues(new Uint8Array(32)));
    const body = await sealed([hybrid.public], choice('After quantum?', { subject: 'join' }));
    expect((body as { alg: string }).alg).toBe('xwing-hkdf-sha256-a256gcm');
    await log.write(me, 'item', { to: [me.identity], sealed: body });
    expect((await items(e, log.all)).find((i) => i.title === 'After quantum?')).toBeUndefined();
    expect(find(await items({ ...e, hybrid }, log.all), 'After quantum?')).toMatchObject({ kind: 'choice' });
  });

  it("takes the member's hybrid key from a p2 enrollment sealed to the phone's X-Wing key", async () => {
    const { me, log } = await circle();
    const k = await generatePhoneKeys();
    expect(k.code.startsWith('p2.')).toBe(true);
    const member = globalThis.crypto.getRandomValues(new Uint8Array(32));
    const memberHybrid = globalThis.crypto.getRandomValues(new Uint8Array(32));
    const triple = { identity_key: me.identity, key: keyTextEd25519(k.ed25519), role: 'device' };
    const signature = new Uint8Array(
      await subtle.sign({ name: 'Ed25519' }, me.identityPair.privateKey, new TextEncoder().encode(jcs(triple)))
    );
    const enrollment = await sealed([k.hybrid.public], {
      encryption_key: b64url(member),
      hybrid_key: b64url(memberHybrid),
      identity_key: me.identity,
      relays: ['https://relay-1.example']
    });
    await log.write(me, 'device', { ...triple, signature: b64url(signature), enrollment });
    const keys = {
      signing: k.signing.privateKey,
      sealing: k.sealing.privateKey,
      hybrid: k.hybrid,
      ed25519: k.ed25519,
      x25519: k.x25519,
      code: k.code
    };
    const got = await findEnrollment(keys, log.all);
    expect(got?.identity).toBe(me.identity);
    expect(got?.hybrid?.secret).toEqual(memberHybrid);
    expect(got?.hybrid?.public).toEqual((await importHybridKey(memberHybrid)).public);
    // A phone without its X-Wing key cannot open it.
    const { hybrid: _, ...withoutHybrid } = keys;
    expect(await findEnrollment(withoutHybrid, log.all)).toBeUndefined();
  });
});

// DIG-617: the phone seals to each reader by the hybrid key their card names, refuses a reader whose
// card names none, and a phone with no hybrid key pairs again and seals nothing.
describe("the phone's writers seal hybrid alone (docs/protocol.md, Sealing)", () => {
  it("seals a pick hybrid to the member and the author's card", async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.hybrid.public, ada.hybrid.public], choice('Hybrid pick?', { subject: 'behavior' }))
    });
    const read = find(await items(e, log.all), 'Hybrid pick?');
    expect(read.authorHybridCard).toBe(keyTextXwing(ada.hybrid.public));
    const body = (await answerBody(e, read, 'yes')) as { sealed: Parameters<typeof openSealed>[2] };
    expect(body.sealed.alg).toBe('xwing-hkdf-sha256-a256gcm');
    expect(await openSealed(ada.enc.privateKey, ada.enc.publicRaw, body.sealed, ada.hybrid)).toEqual({ option: 'yes' });
    expect(await openSealed(me.enc.privateKey, me.enc.publicRaw, body.sealed, me.hybrid)).toEqual({ option: 'yes' });
    await expect(openSealed(ada.enc.privateKey, ada.enc.publicRaw, body.sealed)).rejects.toThrow();
  });

  it('refuses to seal to a reader whose card names no hybrid key, naming them', async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'card', { name: 'Ada', agent_name: 'Juno', encryption_key: keyTextX25519(ada.enc.publicRaw) });
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { kind: 'question', title: 'Old reader?', detail: '' })
    });
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], choice('Old author?', { subject: 'behavior' }))
    });
    const read = await items(e, log.all);
    expect(await itemAnswerBody(e, find(read, 'Old reader?'), 'Yes.')).toBe(
      "Ada's card names no hybrid key yet, so nothing can be sealed to them until they update Digestif."
    );
    expect(await answerBody(e, find(read, 'Old author?'), 'yes')).toBe(
      "The member who wrote this choice's card names no hybrid key yet, so nothing can be sealed to them until they update Digestif."
    );
  });

  it('asks a phone with no hybrid key to pair again, and seals nothing from it', async () => {
    const { me, log, e } = await circle();
    expect((await view(e, log.all)).repair).toBeUndefined();
    const { hybrid: _, ...old } = e;
    expect((await view(old, log.all)).repair).toBe(true);
    await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('Mine?', { subject: 'join' })) });
    expect(await answerBody(old, find(await items(old, log.all), 'Mine?'), 'yes')).toBe(REPAIR_WORDS);
  });
});

// DIG-745: the phone names each X-Wing recipient by its key's digest once every relay of the circle
// finds one, which the member's node decides (node/daily/seal_naming.ml) and its newest sealed write
// shows: a node whose relays all report 0.2.8 or later names by digest, one with an older relay by key.
describe("the phone's writers name recipients as the member's node does (docs/protocol.md, Naming a recipient by its digest)", () => {
  // The member's node's item sealed to them, its entries named by digest or by key.
  const nodeItem = async (c: Awaited<ReturnType<typeof circle>>, title: string, byDigest: boolean, created_at?: string) => {
    const body = (await sealAnyKeyType([c.me.hybrid.public], choice(title, { subject: 'join' }), { byDigest })) as unknown as Json;
    return c.log.write(c.me, 'item', { to: [c.me.identity], sealed: body }, created_at);
  };
  const entryKeys = (body: object | string): string[] =>
    (body as { sealed: { recipients: { key: string }[] } }).sealed.recipients.map((r) => r.key);

  it('names by digest once the node, every relay of it at 0.2.8 or later, named its newest sealed item by digest', async () => {
    const c = await circle();
    const { log, e } = c;
    await nodeItem(c, 'Digest named?', true);
    const v = await view(e, log.all);
    expect(v.byDigest).toBe(true);
    const read = find(v.items, 'Digest named?');
    const body = await answerBody(e, read, 'yes', { byDigest: v.byDigest === true });
    expect(entryKeys(body).every((k) => k.startsWith('xwing-sha256:'))).toBe(true);
    expect(
      await openSealed(e.encryption, e.encryptionPublic, (body as { sealed: Parameters<typeof openSealed>[2] }).sealed, e.hybrid)
    ).toEqual({
      option: 'yes'
    });
  });

  it('names by key while the node, one relay of it older than 0.2.8, names its newest sealed item by key', async () => {
    const c = await circle();
    const { log, e } = c;
    await nodeItem(c, 'Key named?', false);
    const v = await view(e, log.all);
    expect(v.byDigest).toBeUndefined();
    const body = await answerBody(e, find(v.items, 'Key named?'), 'yes', { byDigest: v.byDigest === true });
    expect(entryKeys(body).every((k) => k.startsWith('xwing:'))).toBe(true);
  });

  it('follows the newest node write, so a relay that falls behind turns the phone back to keys', async () => {
    const c = await circle();
    const { log, e } = c;
    const now = Date.parse('2026-10-27T12:00:03Z');
    await nodeItem(c, 'Then', true, '2026-10-27T12:00:00Z');
    expect((await view(e, log.all, now)).byDigest).toBe(true);
    await nodeItem(c, 'Now', false, '2026-10-27T12:00:01Z');
    expect((await view(e, log.all, now)).byDigest).toBeUndefined();
    await nodeItem(c, 'Later', true, '2026-10-27T12:00:02Z');
    expect((await view(e, log.all, now)).byDigest).toBe(true);
  });

  it("reads the node's daily digest too, so a relay that falls behind turns the phone back to keys with no new item", async () => {
    const c = await circle();
    const { log, e } = c;
    const now = Date.parse('2026-10-28T12:00:00Z');
    await nodeItem(c, 'Then', true, '2026-10-27T12:00:00Z');
    expect((await view(e, log.all, now)).byDigest).toBe(true);
    const digest = (await sealAnyKeyType([c.me.hybrid.public], { subject: 'Today' }, { byDigest: false })) as unknown as Json;
    await log.write(c.me, 'digest', { sealed: digest }, '2026-10-28T07:00:00Z');
    expect((await view(e, log.all, now)).byDigest).toBeUndefined();
  });

  it('names by key from a relay joining until the node writes again, and not on a known relay written again', async () => {
    const c = await circle();
    const { me, log, e } = c;
    const now = Date.parse('2026-10-27T12:00:05Z');
    const relay = (url: string, created_at: string) => log.write(me, 'relay', { url, mailer: false }, created_at);
    await relay('https://a.test', '2026-10-27T12:00:00Z');
    await nodeItem(c, 'Then', true, '2026-10-27T12:00:01Z');
    await relay('https://a.test', '2026-10-27T12:00:02Z');
    expect((await view(e, log.all, now)).byDigest).toBe(true);
    await relay('https://b.test', '2026-10-27T12:00:03Z');
    expect((await view(e, log.all, now)).byDigest).toBeUndefined();
    await nodeItem(c, 'Since', true, '2026-10-27T12:00:04Z');
    expect((await view(e, log.all, now)).byDigest).toBe(true);
  });

  it("names by key once the node's newest sealed write is too old to stand for its relays now", async () => {
    const c = await circle();
    const { log, e } = c;
    const at = '2026-10-27T12:00:00Z';
    await nodeItem(c, 'Long ago', true, at);
    expect((await view(e, log.all, Date.parse(at) + NAMING_EVIDENCE_MS - 1)).byDigest).toBe(true);
    expect((await view(e, log.all, Date.parse(at) + NAMING_EVIDENCE_MS)).byDigest).toBeUndefined();
  });

  it("names by key with no sealed node write, and counts neither another member's item, a phone's decision nor an X25519-only body", async () => {
    const { me, ada, log, e } = await circle();
    expect((await view(e, log.all)).byDigest).toBeUndefined();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: (await sealAnyKeyType([me.hybrid.public, ada.hybrid.public], choice('From Ada'), { byDigest: true })) as unknown as Json
    });
    await log.write(me, 'decision', {
      item: 'sha256:1',
      sealed: (await sealAnyKeyType([me.hybrid.public], { option: 'yes' }, { byDigest: true })) as unknown as Json
    });
    await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('Old key')) });
    expect((await view(e, log.all)).byDigest).toBeUndefined();
  });

  it('seals a named answer by digest when told to', async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.hybrid.public, ada.hybrid.public], { kind: 'question', title: 'Who has one?', detail: '' })
    });
    const read = find(await items(e, log.all), 'Who has one?');
    expect(entryKeys(await itemAnswerBody(e, read, 'Me.', undefined, { byDigest: true })).every((k) => k.startsWith('xwing-sha256:'))).toBe(
      true
    );
    expect(entryKeys(await itemAnswerBody(e, read, 'Me.')).every((k) => k.startsWith('xwing:'))).toBe(true);
  });
});

describe('the phone reads the choices and notices sealed to the member', () => {
  it("reads the node's own choice and the member's first pick on it", async () => {
    const { me, log, e } = await circle();
    const h = await log.write(me, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], choice('Keep Roman in?', { subject: 'join' }))
    });
    let read = find(await items(e, log.all), 'Keep Roman in?');
    expect(read).toMatchObject({ kind: 'choice', subject: 'join', default: 'no', author: me.identity, closed: false });
    expect(itemDone(read)).toBe(false);

    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'yes' }) }, '2026-10-27T12:00:00Z');
    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'no' }) }, '2026-10-27T12:00:01Z');
    read = find(await items(e, log.all), 'Keep Roman in?');
    expect(read.picked).toBe('yes');
    expect(itemDone(read)).toBe(true);
  });

  it("takes the member's first pick by signed time, not by the order the relay holds them", async () => {
    const { me, log, e } = await circle();
    const h = await log.write(me, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], choice('Order of picks?', { subject: 'join' }))
    });
    // `no` arrives first but was signed later; `yes` arrives second and was signed earlier.
    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'no' }) }, '2026-10-27T12:00:00.5Z');
    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'yes' }) }, '2026-10-27T12:00:00Z');
    expect(find(await items(e, log.all), 'Order of picks?').picked).toBe('yes');
  });

  it("reads another member's choice with the card key a pick is sealed to, and seals the pick to both", async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], choice('Install it?', { subject: 'behavior' }))
    });
    const read = find(await items(e, log.all), 'Install it?');
    expect(read.author).toBe(ada.identity);
    expect(read.authorCard).toBe(keyTextX25519(ada.enc.publicRaw));

    const body = (await answerBody(e, read, 'yes')) as { item: string; sealed: Parameters<typeof openSealed>[2] };
    expect(body.item).toBe(read.hash);
    expect(await openSealed(ada.enc.privateKey, ada.enc.publicRaw, body.sealed, ada.hybrid)).toEqual({ option: 'yes' });
    expect(await openSealed(me.enc.privateKey, me.enc.publicRaw, body.sealed, me.hybrid)).toEqual({ option: 'yes' });
  });

  it('refuses to write a pick on a choice whose author has no card', async () => {
    const { e } = await circle();
    const orphan: PhoneItem = {
      ...choice('x'),
      hash: 'sha256:1',
      kind: ItemKind.Choice,
      to: [e.identity],
      readers: [],
      options: [],
      created_at: '',
      author: 'ed25519:z',
      answers: [],
      answered: false,
      closed: false
    };
    expect(typeof (await answerBody(e, orphan, 'yes'))).toBe('string');
  });

  it('reads a notice as New until the member acknowledges it, sealed to them alone', async () => {
    const { me, log, e } = await circle();
    const h = await log.write(me, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], { kind: 'notice', subject: 'note_ready', title: 'Note ready', detail: '' })
    });
    let read = find(await items(e, log.all), 'Note ready');
    expect(itemDone(read)).toBe(false);
    const body = (await answerBody(e, read, 'acknowledge')) as { sealed: { recipients: unknown[] } };
    expect(body.sealed.recipients).toHaveLength(1);
    await log.write(me, 'decision', body as unknown as Json);
    read = find(await items(e, log.all), 'Note ready');
    expect(read.picked).toBe('acknowledge');
    expect(log.all.at(-1)?.body).toMatchObject({ item: h });
  });

  it("leaves out an item addressed to someone else, a malformed choice, an unknown kind and the member's own circle item", async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', { to: [ada.identity], sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], choice('Not mine')) });
    await log.write(me, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], choice('No default', { default: 'maybe' }))
    });
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'poll', title: 'Unknown kind', detail: '' } });
    await log.write(me, 'item', { to: 'circle', item: { kind: 'question', title: 'My own', detail: '' } });
    await log.write(ada, 'item', { to: [], sealed: await sealed([me.enc.publicRaw], choice('Empty to')) });
    expect(await items(e, log.all)).toEqual([]);
  });

  it("reads its author's close, the person's over the agent's, and ignores anyone else's", async () => {
    const { me, ada, log, e } = await circle();
    const h = await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], choice('Closable'))
    });
    const close = async (by: Person, closed: boolean, voice: string, at: string): Promise<void> => {
      await log.write(
        by,
        'item_close',
        { item: h, to: [me.identity], sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { closed, voice }) },
        at
      );
    };
    await close(me, true, 'person', '2026-11-01T00:00:00.000Z');
    expect(find(await items(e, log.all), 'Closable').closed).toBe(false);
    await close(ada, true, 'person', '2026-11-02T00:00:00.000Z');
    await close(ada, false, 'agent', '2026-11-03T00:00:00.000Z');
    expect(find(await items(e, log.all), 'Closable').closed).toBe(true);
  });

  it('ignores a pick after the deadline, and reads a deadline passed as Done', async () => {
    const { me, log, e } = await circle();
    const deadline = '2026-11-01T00:00:00.000Z';
    const h = await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('Late', { deadline })) });
    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'yes' }) }, '2026-11-02T00:00:00.000Z');
    const read = find(await items(e, log.all), 'Late');
    expect(read.picked).toBeUndefined();
    expect(itemDone(read, Date.parse('2026-11-03T00:00:00.000Z'))).toBe(true);
  });
});

describe("the asker's reopen and the clock, and times with fractions (DIG-544, DIG-555)", () => {
  const after = Date.parse('2026-11-12T00:00:00.000Z');
  const ask = async (log: Log, ada: Person, title: string) =>
    log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title, detail: '' } }, '2026-11-01T00:00:00.000Z');

  it('opens a lapsed question when its asker reopens it, after a late answer or none', async () => {
    const { me, ada, log, e } = await circle();
    const late = await ask(log, ada, 'Late then reopened');
    const none = await ask(log, ada, 'None then reopened');
    await log.write(me, 'item_answer', { item: late, text: 'Too late', voice: 'person' }, '2026-11-09T00:00:00.000Z');
    expect(itemClosed(find(await items(e, log.all), 'Late then reopened'), after)).toBe(true);
    await log.write(ada, 'item_close', { item: late, closed: false, voice: 'person' }, '2026-11-10T00:00:00.000Z');
    await log.write(ada, 'item_close', { item: none, closed: false, voice: 'person' }, '2026-11-10T00:00:00.000Z');
    const read = await items(e, log.all);
    expect(itemClosed(find(read, 'Late then reopened'), after)).toBe(false);
    expect(itemClosed(find(read, 'None then reopened'), after)).toBe(false);
  });

  it('closes a reopened question by itself a week after the reopen, unless someone else answers inside it (DIG-88)', async () => {
    const { me, ada, log, e } = await circle();
    const quiet = await ask(log, ada, 'Reopened, quiet');
    const answered = await ask(log, ada, 'Reopened, answered');
    for (const item of [quiet, answered])
      await log.write(ada, 'item_close', { item, closed: false, voice: 'person' }, '2026-11-10T00:00:00.000Z');
    await log.write(ada, 'item_answer', { item: quiet, text: 'Mine', voice: 'person' }, '2026-11-11T00:00:00.000Z');
    await log.write(me, 'item_answer', { item: answered, text: 'Thursday', voice: 'person' }, '2026-11-16T23:59:59.999Z');
    const read = await items(e, log.all);
    expect(find(read, 'Reopened, quiet').lapses).toBe('2026-11-17T00:00:00.000Z');
    expect(itemClosed(find(read, 'Reopened, quiet'), Date.parse('2026-11-16T23:59:59.999Z'))).toBe(false);
    expect(itemClosed(find(read, 'Reopened, quiet'), Date.parse('2026-11-17T00:00:00.000Z'))).toBe(true);
    expect(find(read, 'Reopened, answered').lapses).toBeUndefined();
  });

  it('closes a reopened choice at the earlier of its deadline and a week after the reopen (DIG-88)', async () => {
    const { ada, log, e } = await circle();
    const choiceOf = (title: string, deadline?: string) =>
      log.write(ada, 'item', { to: 'circle', item: choice(title, deadline === undefined ? {} : { deadline }) }, '2026-11-01T00:00:00.000Z');
    const soon = await choiceOf('Deadline first', '2026-11-12T00:00:00.000Z');
    const late = await choiceOf('Week first', '2026-12-01T00:00:00.000Z');
    const none = await choiceOf('No deadline');
    for (const item of [soon, late, none]) {
      await log.write(ada, 'item_close', { item, closed: true, voice: 'person' }, '2026-11-02T00:00:00.000Z');
      await log.write(ada, 'item_close', { item, closed: false, voice: 'person' }, '2026-11-10T00:00:00.000Z');
    }
    const read = await items(e, log.all);
    expect(find(read, 'Deadline first').lapses).toBe('2026-11-12T00:00:00.000Z');
    expect(find(read, 'Week first').lapses).toBe('2026-11-17T00:00:00.000Z');
    expect(find(read, 'No deadline').lapses).toBe('2026-11-17T00:00:00.000Z');
    expect(itemClosed(find(read, 'Week first'), Date.parse('2026-11-17T00:00:00.000Z'))).toBe(true);
    expect(itemClosed(find(read, 'Week first'), Date.parse('2026-11-16T00:00:00.000Z'))).toBe(false);
  });

  it('counts a pick 500 ms after a whole-second deadline as late', async () => {
    const { me, log, e } = await circle();
    const deadline = '2026-11-01T10:00:00Z';
    const h = await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('Whole', { deadline })) });
    await log.write(me, 'decision', { item: h, sealed: await sealed([me.enc.publicRaw], { option: 'yes' }) }, '2026-11-01T10:00:00.500Z');
    expect(find(await items(e, log.all), 'Whole').picked).toBeUndefined();
  });

  it('orders a close and a reopen by their signed time, not the bytes of it, as the node does (DIG-106)', async () => {
    const { ada, log, e } = await circle();
    const h = await ask(log, ada, 'Mixed');
    await log.write(ada, 'item_close', { item: h, closed: true, voice: 'person' }, '2026-11-02T10:00:00Z');
    await log.write(ada, 'item_close', { item: h, closed: false, voice: 'person' }, '2026-11-02T10:00:00.5Z');
    // As bytes '.' sorts before 'Z', but the reopen is half a second later, so it stands.
    expect(find(await items(e, log.all), 'Mixed').closed).toBe(false);
  });

  it('refuses seconds of 60 and a fraction of more than three digits', async () => {
    const { me, log, e } = await circle();
    const one = async (deadline: string) => {
      await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('T' + deadline, { deadline })) });
      return (await items(e, log.all)).some((i) => i.title === 'T' + deadline);
    };
    expect(await one('2026-12-01T10:00:00.5Z')).toBe(true);
    expect(await one('2026-12-01T10:00:00.123Z')).toBe(true);
    expect(await one('2026-12-01T10:00:60Z')).toBe(false);
    expect(await one('2026-12-01T10:00:00.1234Z')).toBe(false);
  });
});

describe('a choice whose deadline is not in the Z form (DIG-555)', () => {
  const titles = async (deadline: unknown, extra: Record<string, unknown> = {}): Promise<string[]> => {
    const { me, log, e } = await circle();
    await log.write(me, 'item', { to: [me.identity], sealed: await sealed([me.enc.publicRaw], choice('Timed', { deadline, ...extra })) });
    return (await items(e, log.all)).map((i) => i.title);
  };

  it('reads the Z form, with and without a fraction', async () => {
    expect(await titles('2026-12-01T10:00:00Z')).toEqual(['Timed']);
    expect(await titles('2026-12-01T10:00:00.250Z')).toEqual(['Timed']);
  });

  it('leaves out an item with an offset, no zone, a bare date, an empty string or a number', async () => {
    for (const d of ['2026-12-01T10:00:00+01:00', '2026-12-01T10:00:00', '2026-12-01', '', 5]) {
      expect(await titles(d), String(d)).toEqual([]);
    }
  });

  it('reads a choice with no deadline, and a notice that carries a stray one', async () => {
    expect(await titles(undefined)).toEqual(['Timed']);
    expect(await titles('2026-12-01', { kind: 'notice' })).toEqual(['Timed']);
  });
});

describe('the phone reads circle items and questions, and answers a question', () => {
  it('reads a circle question in the clear with its answers by readers, and leaves answering it to the machine until it shares its deny list', async () => {
    const { me, ada, log, e } = await circle();
    const h = await log.write(ada, 'item', {
      to: 'circle',
      item: { kind: 'question', title: 'Who has an eval set?', detail: 'For agents' }
    });
    let read = find(await items(e, log.all), 'Who has an eval set?');
    expect(read).toMatchObject({
      kind: 'question',
      to: 'circle',
      author: ada.identity,
      authorName: 'Ada',
      detail: 'For agents',
      answered: false
    });
    expect(itemDone(read)).toBe(false);

    expect(await itemAnswerBody(e, read, 'I do.')).toBe(CIRCLE_ANSWER_ON_MACHINE);

    // The member's machine answered it, through its deny layer.
    await log.write(me, 'item_answer', { item: h, text: 'I do.', voice: 'person' }, '2026-11-06T10:00:00.000Z');
    await log.write(ada, 'item_answer', { item: h, text: 'Thanks', voice: 'agent' }, '2026-11-06T10:00:01.000Z');
    read = find(await items(e, log.all), 'Who has an eval set?');
    expect(read.answers.map((a) => [a.author, a.text, a.voice])).toEqual([
      [me.identity, 'I do.', 'person'],
      [ada.identity, 'Thanks', 'agent']
    ]);
    expect(read.answers[1]).toMatchObject({ name: 'Ada', agentName: 'Juno' });
    expect(read.answered).toBe(true);
    expect(read.lapses).toBeUndefined();
    expect(itemDone(read)).toBe(true);
  });

  it("answers a circle question in the clear through the deny list the member's node shared", async () => {
    const { me, ada, log, e } = await circle();
    const h = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Who has an eval set?', detail: '' } });
    const question = async () => find(await items(e, log.all), 'Who has an eval set?');
    const layer = async () => denyLayer(e, log.all);

    // Another member's deny list is not the member's, and opens for nobody here.
    await log.write(ada, 'deny_list', { sealed: await sealed([ada.enc.publicRaw], { entries: [] }) });
    expect(await layer()).toBeUndefined();

    await log.write(
      me,
      'deny_list',
      { sealed: await sealed([me.enc.publicRaw], { entries: [{ kind: 'name', value: 'Acme Corp' }] }) },
      '2026-11-01T00:00:00.000Z'
    );
    await log.write(
      me,
      'deny_list',
      {
        sealed: await sealed([me.enc.publicRaw], {
          entries: [
            { kind: 'name', value: 'Zed Corp' },
            { kind: 'name', value: 'Ada' }
          ]
        })
      },
      '2026-11-02T00:00:00.000Z'
    );
    const deny = await layer();
    expect(deny?.entries).toEqual([
      { kind: 'name', value: 'Zed Corp' },
      { kind: 'name', value: 'Ada' }
    ]);
    expect(deny?.allowed.sort()).toEqual(['Ada', 'Juno']);

    const read = await question();
    expect(await itemAnswerBody(e, read, 'We shipped it for zed corp.', deny)).toBe('Refused before signing: deny: name.');
    expect(await itemAnswerBody(e, read, 'Key AKIAABCDEFGHIJKLMNOP', deny)).toBe('Refused before signing: detector: Key and token shapes.');
    expect(await itemAnswerBody(e, read, 'Ask Acme Corp, they have one.', deny)).toEqual({
      item: h,
      text: 'Ask Acme Corp, they have one.',
      voice: 'person'
    });
    // A circle member's name never trips a name entry, as on the machine.
    const body = await itemAnswerBody(e, read, '  Ada has one.  ', deny);
    expect(body).toEqual({ item: h, text: 'Ada has one.', voice: 'person' });

    await log.write(me, 'item_answer', body as Json);
    const answered = await question();
    expect(answered.answers.map((a) => [a.author, a.text])).toEqual([[me.identity, 'Ada has one.']]);
    expect(itemDone(answered)).toBe(true);
  });

  it('checks a named answer against the shared deny list too, as the machine does', async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { kind: 'question', title: 'Card?', detail: '' })
    });
    await log.write(me, 'deny_list', { sealed: await sealed([me.enc.publicRaw], { entries: [] }) });
    const deny = await denyLayer(e, log.all);
    const read = find(await items(e, log.all), 'Card?');
    expect(await itemAnswerBody(e, read, 'Mine is 4111 1111 1111 1111', deny)).toBe(
      'Refused before signing: detector: Payment card numbers.'
    );
    expect(await itemAnswerBody(e, read, 'No card here', deny)).toMatchObject({ to: [me.identity] });
  });

  it('reads a named question and seals the answer to every reader, its own to beside it', async () => {
    const { me, ada, log, e } = await circle();
    const h = await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { kind: 'question', title: 'Intro me?', detail: '' })
    });
    const read = find(await items(e, log.all), 'Intro me?');
    expect(read.to).toEqual([me.identity]);
    expect(read.readers.map((r) => r.identity).sort()).toEqual([ada.identity, me.identity].sort());

    const body = (await itemAnswerBody(e, read, 'Sure')) as { item: string; to: string[]; sealed: Parameters<typeof openSealed>[2] };
    expect(body.item).toBe(h);
    expect(body.to).toEqual([me.identity]);
    expect(await openSealed(ada.enc.privateKey, ada.enc.publicRaw, body.sealed, ada.hybrid)).toEqual({ text: 'Sure', voice: 'person' });
    expect(await openSealed(me.enc.privateKey, me.enc.publicRaw, body.sealed, me.hybrid)).toEqual({ text: 'Sure', voice: 'person' });

    await log.write(me, 'item_answer', body as unknown as Json);
    const again = find(await items(e, log.all), 'Intro me?');
    expect(again.answers).toHaveLength(1);
    expect(again.answers[0]).toMatchObject({ author: me.identity, text: 'Sure', voice: 'person' });
    expect(itemDone(again)).toBe(true);
  });

  it('refuses to append a signed answer a relay would refuse as too_large, and passes one within the limit (DIG-732)', async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { kind: 'question', title: 'Long?', detail: '' })
    });
    const read = find(await items(e, log.all), 'Long?');
    const short = await itemAnswerBody(e, read, 'Sure');
    expect(overAppendLimit({ envelope: {}, body: short })).toBeUndefined();
    const long = await itemAnswerBody(e, read, 'x'.repeat(MAX_ENVELOPE_BYTES));
    expect(overAppendLimit({ envelope: {}, body: long })).toMatch(/over the 65536 bytes a relay takes/);
  });

  it('refuses an empty answer, an answer to anything but a question, and a reader with no card', async () => {
    const { me, ada, log, e } = await circle();
    const stranger = await person();
    await log.write(ada, 'item', {
      to: [me.identity, stranger.identity],
      sealed: await sealed([me.enc.publicRaw, ada.enc.publicRaw], { kind: 'question', title: 'To two', detail: '' })
    });
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'notice', title: 'A circle notice', detail: '' } });
    const all = await items(e, log.all);
    expect(await itemAnswerBody(e, find(all, 'To two'), 'Yes')).toBe('A member it is addressed to has no card to seal an answer to.');
    expect(typeof (await itemAnswerBody(e, find(all, 'A circle notice'), 'Yes'))).toBe('string');
    expect(typeof (await itemAnswerBody(e, find(all, 'To two'), '   '))).toBe('string');
  });

  it("ignores an answer by someone the question does not name, and reads its author's plaintext close on a circle item", async () => {
    const { me, ada, log, e } = await circle();
    const named = await log.write(me, 'item', {
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], { kind: 'question', title: 'Just me', detail: '' })
    });
    await log.write(ada, 'item_answer', {
      item: named,
      to: [me.identity],
      sealed: await sealed([me.enc.publicRaw], { text: 'Butting in' })
    });
    expect(find(await items(e, log.all), 'Just me').answers).toEqual([]);

    const c = await log.write(ada, 'item', { to: 'circle', item: choice('Circle pick') });
    const read = find(await items(e, log.all), 'Circle pick');
    expect(read).toMatchObject({ kind: 'choice', to: 'circle', closed: false });
    await log.write(me, 'item_close', { item: c, closed: true, voice: 'person' });
    expect(find(await items(e, log.all), 'Circle pick').closed).toBe(false);
    await log.write(ada, 'item_close', { item: c, closed: true, voice: 'person' });
    expect(find(await items(e, log.all), 'Circle pick').closed).toBe(true);
  });

  it('closes a question nobody else answered a week after it was sent', async () => {
    const { ada, log, e } = await circle();
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Quiet', detail: '' } }, '2026-11-01T00:00:00.000Z');
    const read = find(await items(e, log.all), 'Quiet');
    expect(read.lapses).toBe('2026-11-08T00:00:00.000Z');
    expect(itemClosed(read, Date.parse('2026-11-07T00:00:00.000Z'))).toBe(false);
    expect(itemClosed(read, Date.parse('2026-11-09T00:00:00.000Z'))).toBe(true);
  });

  it('counts only an answer signed inside the week (DIG-544)', async () => {
    const { me, ada, log, e } = await circle();
    const asked = '2026-11-01T00:00:00.000Z';
    const late = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Late', detail: '' } }, asked);
    const early = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Early', detail: '' } }, asked);
    const edge = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Edge', detail: '' } }, asked);
    // Day 8, before anything else arrives: it is listed and the question stays closed by the clock.
    await log.write(me, 'item_answer', { item: late, text: 'Too late', voice: 'person' }, '2026-11-09T00:00:00.000Z');
    // Signed on day 6 but written to the log after the day 8 one: the signed time decides.
    await log.write(me, 'item_answer', { item: early, text: 'In time', voice: 'person' }, '2026-11-07T00:00:00.000Z');
    // Signed at the lapse itself: not before it, so it does not count.
    await log.write(me, 'item_answer', { item: edge, text: 'At the line', voice: 'person' }, '2026-11-08T00:00:00.000Z');
    const read = await items(e, log.all);
    expect(find(read, 'Late').answers.map((a) => a.text)).toEqual(['Too late']);
    expect(find(read, 'Late').lapses).toBe('2026-11-08T00:00:00.000Z');
    expect(itemClosed(find(read, 'Late'), Date.parse('2026-11-12T00:00:00.000Z'))).toBe(true);
    expect(find(read, 'Early').lapses).toBeUndefined();
    expect(itemClosed(find(read, 'Early'), Date.parse('2026-11-12T00:00:00.000Z'))).toBe(false);
    expect(find(read, 'Edge').lapses).toBe('2026-11-08T00:00:00.000Z');
  });

  it('counts no answer whose signed time is not in the Z form, as the node (DIG-91)', async () => {
    const { me, ada, log, e } = await circle();
    const asked = '2026-11-01T00:00:00.000Z';
    const times: [string, string][] = [
      ['an offset', '2026-11-03T00:00:00+00:00'],
      ['no zone', '2026-11-03T00:00:00'],
      ['garbage', 'not a time'],
      ['the 31st of February', '2026-02-31T10:00:00Z']
    ];
    for (const [title, at] of times) {
      const q = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title, detail: '' } }, asked);
      await log.write(me, 'item_answer', { item: q, text: 'Thursday', voice: 'person' }, at);
    }
    const read = await items(e, log.all);
    for (const [title] of times) {
      expect(find(read, title).answers.map((a) => a.text)).toEqual(['Thursday']);
      expect(find(read, title).lapses).toBe('2026-11-08T00:00:00.000Z');
    }
  });
});

// A revoked key is read by its cutoff, as the node's fold reads it (docs/protocol.md, revoke;
// node/core/fold.ml, within_cutoff, author_in_force): a device key at or below after_seq and none
// above, a mail key the envelopes mail_read lists and no other.
describe('a revoked key is read by its cutoff (DIG-92)', () => {
  const sign = async (k: CryptoKey, claim: unknown): Promise<string> =>
    b64url(new Uint8Array(await subtle.sign({ name: 'Ed25519' }, k, new TextEncoder().encode(jcs(claim)))));

  /** A key that writes envelopes: a device's chain, or a chainless mail key's seq of choice. */
  interface Writer {
    pair: CryptoKeyPair;
    raw: Uint8Array<ArrayBuffer>;
    text: string;
    seq: number;
    prev?: string;
  }
  const writer = async (): Promise<Writer> => {
    const pair = await ed();
    const r = await raw(pair.publicKey);
    return { pair, raw: r, text: keyTextEd25519(r), seq: 0 };
  };
  async function write(log: Log, w: Writer, kind: string, body: Json, seq?: number): Promise<string> {
    w.seq = seq ?? w.seq + 1;
    const { signed, hash } = await signEnvelope(
      w.pair.privateKey,
      w.raw,
      { seq: w.seq, prev: seq === undefined ? w.prev : undefined, epoch: 1, kind },
      body
    );
    if (seq === undefined) w.prev = hash;
    log.all.push({ relay_id: log.all.length + 1, hash, envelope: signed.envelope, body: signed.body as Json });
    return hash;
  }

  /** Bo, a guest of the founding dinner: an identity whose phrase signs, and the device its join admitted. */
  async function withBo() {
    const c = await circle();
    const identity = await writer();
    const device = await writer();
    const invite = await writer();
    await write(c.log, invite, 'join', { dinner: c.log.all[0]?.hash ?? '', identity_key: identity.text, device_key: device.text });
    const bo = { identity, device };
    const question = await c.log.write(c.ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Anyone?', detail: '' } });
    return { ...c, bo, question };
  }
  async function admit(log: Log, author: Writer, identity: Writer, role: 'device' | 'mail'): Promise<Writer> {
    const k = await writer();
    const claim = { identity_key: identity.text, key: k.text, role };
    await write(log, author, 'device', { ...claim, signature: await sign(identity.pair.privateKey, claim) });
    return k;
  }
  async function revoke(
    log: Log,
    author: Writer | Person,
    by: CryptoKey,
    claim: { target: string; by: string; after_seq: Json; mail_read: Json }
  ) {
    const body = { ...claim, signature: await sign(by, claim) };
    return 'pair' in author ? write(log, author, 'revoke', body) : log.write(author, 'revoke', body);
  }
  const answer = (log: Log, w: Writer, item: string, text: string, seq?: number) =>
    write(log, w, 'item_answer', { item, text, voice: 'person' }, seq);
  const said = async (e: Enrollment, log: Log) => find(await items(e, log.all), 'Anyone?');

  it("counts a device key's answer at its after_seq and drops the one past it", async () => {
    const { me, log, e, bo, question } = await withBo();
    await answer(log, bo.device, question, 'At the cutoff'); // seq 1
    await answer(log, bo.device, question, 'Past it'); // seq 2
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: { [bo.device.text]: 1 },
      mail_read: {}
    });
    const read = await said(e, log);
    expect(read.answers.map((a) => [a.author, a.text])).toEqual([[bo.identity.text, 'At the cutoff']]);
    expect(read.lapses).toBeUndefined();
  });

  it('drops every answer of a device key the revoke stops and does not list: a cutoff of 0', async () => {
    const { me, log, e, bo, question } = await withBo();
    await answer(log, bo.device, question, 'Unlisted');
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: {},
      mail_read: {}
    });
    const read = await said(e, log);
    expect(read.answers).toEqual([]);
    expect(read.lapses).toBeDefined();
  });

  it("counts a mail key's answer mail_read lists and drops one it does not, whatever its seq", async () => {
    const { me, log, e, bo, question } = await withBo();
    const mail = await admit(log, bo.device, bo.identity, 'mail');
    const listed = await answer(log, mail, question, 'Listed', 900);
    await answer(log, mail, question, 'Not listed', 1);
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: { [bo.device.text]: 1 },
      mail_read: { [mail.text]: [listed] }
    });
    expect((await said(e, log)).answers.map((a) => a.text)).toEqual(['Listed']);
  });

  it('keeps the lower after_seq and the hashes both revokes list', async () => {
    const { me, log, e, bo, question } = await withBo();
    const mail = await admit(log, bo.device, bo.identity, 'mail'); // device seq 1
    await answer(log, bo.device, question, 'Seq 2'); // seq 2
    await answer(log, bo.device, question, 'Seq 3'); // seq 3
    await answer(log, bo.device, question, 'Seq 4'); // seq 4, past both cutoffs
    const m1 = await answer(log, mail, question, 'Mail one', 5);
    const m2 = await answer(log, mail, question, 'Mail two', 6);
    await answer(log, mail, question, 'Mail three', 7);
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: { [bo.device.text]: 3 },
      mail_read: { [mail.text]: [m1, m2] }
    });
    expect((await said(e, log)).answers.map((a) => a.text).sort()).toEqual(['Mail one', 'Mail two', 'Seq 2', 'Seq 3']);
    // A second revoke of Bo, with a lower cutoff and fewer hashes: the stricter of the two stands.
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: { [bo.device.text]: 2 },
      mail_read: { [mail.text]: [m2] }
    });
    expect((await said(e, log)).answers.map((a) => a.text).sort()).toEqual(['Mail two', 'Seq 2']);
  });

  it('leaves out a key a revoked device admitted past its cutoff, and keeps one it admitted inside it, as the fold reruns', async () => {
    const { log, e, bo, question } = await withBo();
    const kept = await admit(log, bo.device, bo.identity, 'device'); // bo.device seq 1
    await revoke(log, kept, bo.identity.pair.privateKey, {
      target: bo.device.text,
      by: bo.identity.text,
      after_seq: { [bo.device.text]: 1 },
      mail_read: {}
    });
    const late = await admit(log, bo.device, bo.identity, 'device'); // bo.device seq 2, past the cutoff
    await answer(log, kept, question, 'Kept');
    await answer(log, late, question, 'Late');
    expect((await said(e, log)).answers.map((a) => a.text)).toEqual(['Kept']);
  });

  it('ignores a revoke no node applies: not signed by its by, naming a key it does not stop, or by someone with no say', async () => {
    const { me, ada, log, e, bo, question } = await withBo();
    await answer(log, bo.device, question, 'Still here');
    const stranger = await ed();
    await revoke(log, me, stranger.privateKey, { target: bo.identity.text, by: me.identity, after_seq: {}, mail_read: {} });
    await revoke(log, me, me.identityPair.privateKey, {
      target: bo.identity.text,
      by: me.identity,
      after_seq: { [keyTextEd25519(ada.deviceRaw)]: 0 },
      mail_read: {}
    });
    // Ada did not host the dinner that admitted Bo.
    await revoke(log, ada, ada.identityPair.privateKey, { target: bo.identity.text, by: ada.identity, after_seq: {}, mail_read: {} });
    expect((await said(e, log)).answers.map((a) => a.text)).toEqual(['Still here']);
  });
});

describe('the phone verifies the log once and keeps it', () => {
  it('reads one fold of the verified log as items, pausedSince and denyLayer each read it', async () => {
    const { me, ada, log, e } = await circle();
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Once?', detail: '' } });
    await log.write(me, 'summary', { stage: 'paused', status: 'paused' });
    const { log: held } = await extend([], log.all);
    const v = await view(
      e,
      held.filter((h) => h.verified).map((h) => h.stored)
    );
    expect(v.items).toEqual(await items(e, log.all));
    expect(v.pausedSince).toEqual(await pausedSince(e, log.all));
    expect(v.deny).toEqual(await denyLayer(e, log.all));
  });

  it('marks what verifies, takes an envelope once, and extends a held log to what one read of the whole would hold', async () => {
    const { ada, log } = await circle();
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'A', detail: '' } });
    const first = await extend([], log.all);
    expect(first.log.every((h) => h.verified)).toBe(true);
    expect(first.changed).toHaveLength(log.all.length);
    await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'B', detail: '' } });
    const forged = { ...log.all.at(-1)!, relay_id: log.all.length + 1, hash: 'sha256:00', body: { to: 'circle' } };
    const next = await extend(first.log, [...log.all.slice(-1), log.all[0]!, forged]);
    expect(next.changed.map((h) => h.stored.relay_id)).toEqual([log.all.length, forged.relay_id]);
    expect(next.log.map((h) => h.verified)).toEqual([...log.all.map(() => true), false]);
    expect(next.log.slice(0, -1)).toEqual((await extend([], log.all)).log);
  });

  it('drops the body of a held envelope a verified retract names, as the relay does', async () => {
    const { ada, log } = await circle();
    const target = await log.write(ada, 'item', { to: 'circle', item: { kind: 'question', title: 'Gone', detail: '' } });
    const first = await extend([], log.all);
    await log.write(ada, 'retract', { target });
    const next = await extend(first.log, log.all.slice(-1));
    const emptied = next.log.find((h) => h.stored.hash === target);
    expect(emptied?.verified).toBe(false);
    expect(emptied?.stored.body).toBeUndefined();
    expect(next.changed.map((h) => h.stored.hash)).toEqual([log.all.at(-1)?.hash, target]);
  });
});
