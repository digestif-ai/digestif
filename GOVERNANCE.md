# Governance

The node reads session directories and replaces its own binary, so who can ship code to it is the
point of the system. This file says who holds what. [docs/releases.md](docs/releases.md) is how the
node enforces it.

## Release signers

| Signer | Release key |
|---|---|
| Mike Bryzek | `ed25519:UiEqBPmT4YLMOyovbJQ-W9jWTXWnQAGC-upBMVFImNY` |
| Roman Cherkasov | `ed25519:SMohOr7p4WGpjoRKamyBmclyzqxy6ajrh9w4iRQ_OSI` |

A node installs only a release both signers signed. The keys a build trusts are in
[`node/update/release-signers.json`](node/update/release-signers.json); until both public keys are
there, a node installs no update. A signer's take-backs (a recall, a revocation, a signer-set
change) are written by their own `digestif-update` to the channel's addresses, `release/` on
main, which nodes read, and the `channel` branch while the repository holds one, which nodes older
than that move read (the repository holds none, so a take-back is written to `release/` alone). Each signer makes their key with `digestif-update keygen` and keeps
the secret in their own password manager (1Password, or the macOS Keychain behind its password),
never in a plain file on the disk of a machine that runs a node. A signer
signs a version with `digestif-update sign --next`, which reads the key from the password manager,
or from a hidden prompt the signer pastes it into, into memory only, shows every commit the version adds, and asks before it signs
([docs/releases.md](docs/releases.md), Signing a release). Either signer may instead drop a waiting
version there, which deletes its draft and every signature on it. Nothing signs unattended: a
signer is asked when a version waits (Mike in his Inbox, Roman by mail from Athena) and signs it
themselves with `digestif-update sign --next`. idempotent's signing check reads each waiting version
for the signer, and its reading signs nothing ([docs/releases.md](docs/releases.md), Signing a
release).

A member may pin a version (`digestif update pin <version>`) and stay on it as long as they like.

## Disagreement

Either signer can halt every update by not signing. A dispute is raised as an issue on this repo and
settled by the founding circle. Until it is settled, nodes stay on the last release both signed.

## Replacing a signer

A signer is replaced by a signer-set change, a `digestif-signers-v0` naming the new set, signed by
every current signer and by every key in the new set (docs/releases.md, Changing the signer set).
The node accepts nothing else as a change of signers; the one signature it can go without is a lost
key's (docs/releases.md, A lost release key).

## A compromised release key

1. The other signer publishes a revocation of the key, signed with their own release key, with
   `digestif-update revoke <key> --reason "..."`, which writes it to the channel's `revocations/` at
   its addresses (`release/` on main, and the `channel` branch while it exists), and posts it on the circle
   ([docs/releases.md](docs/releases.md), Revoking a release key).
2. Nodes refuse every ordinary release while the revoked key is in the set.
3. Every current key, the revoked one included, signs a signer-set change naming a set without the
   revoked key; adopting it clears the halt, of updates and of admissions. A revoked key never returns to a signer set.

A key that is lost rather than leaked cannot sign the replacement. A build then names it lost, the
remaining signers and the new keys sign the change without it, and members take it by a fresh install,
announced on this repo and on the circle ([docs/releases.md](docs/releases.md), A lost release key).

## A recall

Either signer can recall a published version alone, with `digestif-update recall <version> --reason
"..."` ([docs/releases.md](docs/releases.md), A recall). It is the one act a single signer takes for
members: nodes refuse the version, and a node that installed it within the past week moves back to
the newest older release on its disk. The next version both sign is the way forward. A recall both
signers signed has no week's limit.

What one key can do with it, in plain words: make nodes refuse a version they have not installed,
which withholding a signature already does; and send nodes back from a version they installed in the
past week, to older code both signers signed, which could undo a fix shipped in that week until the
key is removed. It cannot move a node off a version it has run for more than a week, cannot ship
anything, and cannot take a node to anything that lacks both signatures. A recall counts only while
its signer's key is in the set and unrevoked, so a stolen key's recalls end with the revocation and
the signer-set change above.

## Accounts

| Account | Holder | Backup holder |
|---|---|---|
| First relay's Cloudflare account ("Digestif") | Mike Bryzek | Andrey Kartashov |
| The circle's domain, `digestif.io` (Cloudflare Registrar, same account) | Mike Bryzek | Andrey Kartashov |
| Mail API (Resend, its own account) for the digest mailer | Mike Bryzek | Andrey Kartashov |
| Second relay's Cloudflare account | Roman Cherkasov | Mike Bryzek |
| The `digestif-ai` GitHub organization and this repository | Mike Bryzek | Roman Cherkasov (second owner) |

A holder names their backup holder here. The backup holder can reach the account if the holder
cannot, and the change to this file is the record that they agreed.

## The organization

The repo lives in the `digestif-ai` organization on GitHub, at
[github.com/digestif-ai/digestif](https://github.com/digestif-ai/digestif). Nodes read the release
channel from that address, `release/` on main (a node older than the move reads the `channel`
branch, which the repository no longer holds, so such a node is reinstalled to update), so none
depends on GitHub's redirect from an earlier one.
