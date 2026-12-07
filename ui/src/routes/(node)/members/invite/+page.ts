import { createClient } from '#lib/api/client.ts';
import { unwrap } from '#lib/load.ts';
import type { PageLoad } from './$types';

/**
 * The admin's name signs the email (node/invite/invite_email.ml). An admin's agent fills the page
 * from the address digestif invite prints: to, role and message, the admin's own lines (DES-85466, The relay's new rule).
 * With replaces, a member's identity, it is their re-invite: To and Role are theirs.
 */
export const load: PageLoad = async ({ parent, url, fetch }) => {
  const { status } = await parent();
  const q = url.searchParams;
  const s = await status;
  const replaces = q.get('replaces');
  const member = replaces === null ? undefined : unwrap(await createClient(fetch).member(replaces));
  return {
    replaces: member?.identity,
    releaseSigner: member?.reinvite?.release_signer ?? false,
    sender: s.member_name ?? '',
    circle: s.circle_label ?? '',
    to: member?.reinvite?.to ?? q.get('to') ?? '',
    role: (member?.role ?? q.get('role')) === 'admin' ? 'admin' : 'member',
    message: q.get('message') ?? ''
  };
};
