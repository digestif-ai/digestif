// The phone's keys, in IndexedDB (docs/protocol.md, The phone). Both private halves are CryptoKeys
// generated non-extractable, and the member's encryption key is imported non-extractable from the
// enrollment, so no script on this origin can read any of them out, only use them. IndexedDB keeps
// a CryptoKey as itself; localStorage could only keep bytes. WebCrypto makes no X-Wing key, so the
// phone's own X-Wing key and the member's hybrid key are raw bytes beside them. Beside them, the relay's log as the
// phone last read it (log.ts), so a load reads only what is newer.
import { generatePhoneKeys, type HybridKey } from '#lib/mail.ts';
import type { Held } from './log.ts';

export interface PhoneKeys {
  signing: CryptoKey;
  sealing: CryptoKey;
  /** The phone's X-Wing key, which a p2 code carries; absent on a phone made before it. */
  hybrid?: HybridKey;
  ed25519: Uint8Array<ArrayBuffer>;
  x25519: Uint8Array<ArrayBuffer>;
  code: string;
}

export interface Enrollment {
  encryption: CryptoKey;
  encryptionPublic: Uint8Array<ArrayBuffer>;
  /** The member's hybrid key, when the enrollment handed one over (a p2 code's). */
  hybrid?: HybridKey;
  identity: string;
  relays: string[];
}

const DB = 'digestif-phone';
const STORE = 'keys';
/** Every envelope the phone holds, keyed by relay_id, so reading the store back is relay order. */
const LOG = 'log';
/** The relay position the held log runs through, under STORE. */
const AFTER = 'log_after';

function open(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, 2);
    req.onupgradeneeded = () => {
      for (const name of [STORE, LOG]) if (!req.result.objectStoreNames.contains(name)) req.result.createObjectStore(name);
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error ?? new Error('IndexedDB did not open'));
  });
}

function done(t: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    t.oncomplete = () => resolve();
    t.onerror = () => reject(t.error ?? new Error('IndexedDB transaction failed'));
    t.onabort = () => reject(t.error ?? new Error('IndexedDB transaction aborted'));
  });
}

async function tx<T>(mode: IDBTransactionMode, f: (s: IDBObjectStore) => IDBRequest): Promise<T> {
  const db = await open();
  try {
    return await new Promise<T>((resolve, reject) => {
      const req = f(db.transaction(STORE, mode).objectStore(STORE));
      req.onsuccess = () => resolve(req.result as T);
      req.onerror = () => reject(req.error ?? new Error('IndexedDB request failed'));
    });
  } finally {
    db.close();
  }
}

const get = <T>(name: string): Promise<T | undefined> => tx<T | undefined>('readonly', (s) => s.get(name));
const put = (name: string, value: unknown): Promise<unknown> => tx('readwrite', (s) => s.put(value, name));

/**
 * This phone's keys, made the first time they are asked for. Keys made before the X-Wing key, on a
 * phone not paired yet, are made again, so the code it shows is a p2 code.
 */
export async function phoneKeys(): Promise<PhoneKeys> {
  const held = await get<PhoneKeys>('phone');
  if (held !== undefined && (held.hybrid !== undefined || (await enrollment()) !== undefined)) return held;
  const k = await generatePhoneKeys();
  const keys: PhoneKeys = {
    signing: k.signing.privateKey,
    sealing: k.sealing.privateKey,
    hybrid: k.hybrid,
    ed25519: k.ed25519,
    x25519: k.x25519,
    code: k.code
  };
  await put('phone', keys);
  return keys;
}

export const enrollment = (): Promise<Enrollment | undefined> => get<Enrollment>('enrollment');

/** The circle this phone reads, by its root's 64 hex digits, once a page opened for it was kept (relay.ts). */
export const heldCircle = (): Promise<string | undefined> => get<string>('circle');
export const saveCircle = (hex: string): Promise<unknown> => put('circle', hex);
export const saveEnrollment = (e: Enrollment): Promise<unknown> => put('enrollment', e);

/** The log the phone holds, in relay order, and the relay position it runs through. */
export async function heldLog(): Promise<{ log: Held[]; after: number }> {
  const db = await open();
  try {
    const t = db.transaction([STORE, LOG], 'readonly');
    const after = t.objectStore(STORE).get(AFTER);
    const log = t.objectStore(LOG).getAll();
    await done(t);
    return { log: log.result as Held[], after: typeof after.result === 'number' ? after.result : 0 };
  } finally {
    db.close();
  }
}

/** Keep [changed], new envelopes and ones a retract emptied, and the position the log now runs through, in one transaction. */
export async function saveLog(changed: Held[], after: number): Promise<void> {
  const db = await open();
  try {
    const t = db.transaction([STORE, LOG], 'readwrite');
    const log = t.objectStore(LOG);
    for (const h of changed) log.put(h, h.stored.relay_id);
    t.objectStore(STORE).put(after, AFTER);
    await done(t);
  } finally {
    db.close();
  }
}

/**
 * Forget the phone's keys, enrollment and log so it shows a new pairing code, keeping the circle it
 * reads: a re-paired phone is admitted to that same circle, and a phone installed for a hosted
 * circle launches at a bare /app, so without the kept circle it would read the relay's home.
 */
export async function forgetPairing(): Promise<void> {
  const db = await open();
  try {
    const t = db.transaction([STORE, LOG], 'readwrite');
    const keys = t.objectStore(STORE);
    const circle = keys.get('circle');
    circle.onsuccess = () => {
      keys.clear();
      if (typeof circle.result === 'string') keys.put(circle.result, 'circle');
    };
    t.objectStore(LOG).clear();
    await done(t);
  } finally {
    db.close();
  }
}
