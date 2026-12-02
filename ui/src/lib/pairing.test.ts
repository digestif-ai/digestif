import { createHash } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { pairingCode } from '#lib/mail.ts';
import { CHECK_MISMATCH, NOT_A_CODE, OLD_CODE, checkPairingCode } from './pairing.ts';

const codeOf = (prefix: string, keys: Buffer) =>
  prefix + '.' + keys.toString('base64url') + '.' + createHash('sha256').update(keys).digest().subarray(0, 3).toString('base64url');
const code = codeOf('p2', Buffer.alloc(64 + 1216, 9));
const p1 = codeOf('p1', Buffer.alloc(64, 9));

describe('checkPairingCode', () => {
  it('accepts a p2 code and refuses a p1 one, from a phone app before the hybrid key', async () => {
    expect(await checkPairingCode(code)).toEqual({ state: 'ok' });
    expect(await checkPairingCode(p1)).toEqual({ state: 'mistyped', message: OLD_CODE });
  });

  it("accepts a p2 code, which carries the phone's X-Wing key, wrapped over lines as a long paste is", async () => {
    const built = await pairingCode(new Uint8Array(32).fill(1), new Uint8Array(32).fill(2), new Uint8Array(1216).fill(3));
    expect(built.startsWith('p2.')).toBe(true);
    expect(await checkPairingCode(built)).toEqual({ state: 'ok' });
    expect(await checkPairingCode(built.replace(/(.{64})/g, '$1\n'))).toEqual({ state: 'ok' });
    expect(await checkPairingCode('p2' + p1.slice(2))).toEqual({ state: 'mistyped', message: NOT_A_CODE });
  });

  it('ignores the spaces a paste picked up', async () => {
    expect(await checkPairingCode('  ' + code.slice(0, 20) + ' ' + code.slice(20) + '\n')).toEqual({ state: 'ok' });
  });

  it('says nothing before anything is typed', async () => {
    expect(await checkPairingCode('   ')).toEqual({ state: 'empty' });
  });

  it('says a wrong check does not match', async () => {
    const wrong = code.slice(0, -1) + (code.endsWith('A') ? 'B' : 'A');
    expect(await checkPairingCode(wrong)).toEqual({ state: 'mistyped', message: CHECK_MISMATCH });
  });

  it('says what is not a pairing code at all', async () => {
    for (const bad of ['hello', 'p2.AAAA.AAAA', code.slice(0, 40), code + '.x', 'p2.' + '+'.repeat(86) + '.AAAA'])
      expect(await checkPairingCode(bad)).toEqual({ state: 'mistyped', message: NOT_A_CODE });
  });
});
