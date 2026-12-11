# Digestif node

One native binary for Mac and Linux: the member's keys, the circle log, the admission fold and
signed sync with every relay. It holds no intelligence; behaviors are programs it spawns.

## Build

OCaml 5.1 or later and opam. The node needs SQLite (on macOS the system library; on Linux
`libsqlite3-dev`), and talks to relays through `curl`, so it uses the system's TLS and certificate
store.

    cd node
    opam install . --deps-only --with-test
    dune build
    dune test

The binary is `_build/default/bin/main.exe`, installed as `digestif`. The suites run through
`ci_alcotest`, which is plain `Alcotest.run` unless the maintainers' `dev` tool is on PATH, where
it adds their CI's test reporting.

## Install and upgrade

From a checkout, `./install.sh` at the repository's root is the install and the upgrade step:

    git pull && ./install.sh

It builds the web UI and copies `ui/build` to `node/web/ui` (a plain `dune build` embeds no UI, and
`digestif open` then shows a page saying so) and builds the node. It puts the binary on PATH as the
CLI (`digestif` on PATH, else `~/.local/bin/digestif`, the old one kept as `<binary>.previous`).
When a service is installed, or with `--service`, it then runs `digestif service install
--behaviors behaviors/`, which makes this build and its behaviors a release in the node's data
directory, self-tests it against a copy of the node's data, points `current` and `good` at it,
links `~/.local/bin/digestif-update` (and an installer's `~/.local/bin/digestif` link) to `good`
(docs/releases.md, The commands on PATH), and restarts the service. `--to <path>` only copies the binary and leaves the service alone. It runs no
tests: `ci/build.slow.sh` is the whole check.

The service runs `good/bin/digestif supervise` (on macOS through the fixed-path launcher
`<data dir>/launcher/Digestif`, so a privacy grant survives an update: docs/releases.md, The
launcher), which runs `current/bin/digestif run` and installs
signed releases on its own (`digestif update`, docs/releases.md); `./install.sh` is the upgrade for
a node built from source.

## Keys

| Key | Where it lives |
|---|---|
| Identity (Ed25519) | Derived from the recovery phrase when a device or revoke message is signed, never stored |
| Encryption (X25519) | Derived from the phrase; cached in the keystore because every read needs it |
| Hybrid encryption (X-Wing) | Derived from the phrase beside the X25519 key; cached in the keystore the same way, for opening bodies sealed to it |
| Device (Ed25519) | This machine's key; signs everything but device and revoke messages |
| Mail (Ed25519) | The chainless key the digest's pre-signed answers ride on |

The keystore is the macOS Keychain (driven through `security`) or the Linux Secret Service (through
`secret-tool`, package `libsecret-tools`). A secret always goes over stdin, never an argv. Tests and
a throwaway CI circle may set `DIGESTIF_INSECURE_KEYSTORE_DIR` to keep keys in owner-only files
instead; a member's node never should.

The phrase is read from stdin by every command that needs it (`init`, `device publish`, `revoke`,
`join`, and `asks answer` when it revokes),
so it never lands in an argv or a shell history.

## Commands

    digestif phrase new                      a new 24-word recovery phrase, stored nowhere
    digestif init [--root <hash>] --relay <url>  set up this machine from the phrase on stdin; a node that
                                             will found its circle gives no root
    digestif sync                            read every relay, verify, fold, push what a relay lacks; an own
                                             envelope a relay refuses for good is dropped and the rest of
                                             its chain re-signed (docs/protocol.md, The envelope)
    digestif relay add <url> [--mine] | remove <url> | list
                                             the relays this node uses; --mine publishes a relay message,
                                             and every node adds the relay of an admitted member's message.
                                             A relay hosting many circles, named by its base url, is asked
                                             to host this circle (--circle <id>): the root with a fresh
                                             voucher from your other circle there, then its relay message
    digestif relay operate <url> [--remove] | status
                                             set up this node to deploy the relay you operate (deploy token
                                             at a hidden prompt), and what it deploys (docs/releases.md,
                                             Relay releases)
    digestif relay circles | suspend <root> | resume <root>
                                             on the operator's node: the circles its relay hosts (short root,
                                             opened, size, last append, who vouched, state), and stopping or
                                             restoring one (410 circle_suspended); <root> is any prefix of 8+
                                             hex digits naming one circle, through the D1 query API
    digestif circle                          the fold: epoch, admitted keys, cards, relays, refusals
    digestif circle found --name <n> [--circle <id>] [--guest "Name <email>"]... [--message <text|->]
                          [--from <n>] [--admin-key <key>] [--ask <url>]... [--relay <url>]
                                             found a circle in one command: its folder ~/digestif/<id>, a
                                             recovery phrase shown once, its keys and an admin key of its
                                             own; sign the root (founder, first guests, admin key, every
                                             relay asked) and ask each relay to host it, vouched by your
                                             other circle there (default: every relay your circles use);
                                             prints each refusal and the relay add line for it, and removes
                                             everything when no relay hosts it. --relay <url> founds a first
                                             circle on the relay you operate, which has no home: its
                                             Cloudflare details and token, HOME_ROOT, and its deploy setup
    digestif circle list                     every circle's node on this machine: id, name, short root, UI
                                             address, last sync, data dir
    digestif circle link [<id>]              make ~/digestif/<id> a link to this node (default: the slug of
                                             its circle's name); the node stays where it is
    digestif log | show <hash> | faults      the log, one envelope, forks and gaps
    digestif post --kind <kind> --body <file>  sign the next envelope of this device's chain, of a kind
                                             the protocol names; a summary passes the deny layer first
                                             (a trip signs nothing and exits 3)
    digestif card --name <n> --agent-name <n>  publish this member's card
    digestif device publish --role mail      admit the mail key (phrase on stdin); a repeat resumes the
                                             message no relay took yet, and an admitted key is refused
    digestif revoke <key> | retract <hash>   revoke a key (phrase on stdin), retract a note
    digestif invite --message <text|-> --guest "Name <email>"... [--role member|admin]
                                             print each guest's invite page for an admin to have every admin
                                             sign, or name the admins
    digestif invite list                     the invites and their state
    digestif invite email <guest>            the email of an invite every admin signed, filled in, to send
    digestif invite cancel <guest>           take back an open invite: no join on it is admitted afterward
    digestif join <dg1. token, text or link> set this machine up and join, in the terminal (Setup, below)
    digestif setup                           continue setup where it stopped: post the stored join, the
                                             service, the chosen agent's setup chat
    digestif setup check <token>             what an agent runs to show setup it can call setup's commands
    digestif setup found | names | sources | command | read | brief | rule | deny | first-note
                                             the setup chat's own commands, the only ones it may run: what was
                                             found, each item saved at once, and starting the first note
    digestif asks | asks answer <key> <option>  the node's own choices (join, paused), and the pick
    digestif url-handler print|install|uninstall  make digestif://join links open digestif join
    digestif run                             sync on an interval and on wake; self-update daily and on wake; serve the web UI
    digestif open [PAGE]                     open the running node's web UI with a one-time link, on PAGE (a link from the digest) when given
    digestif ui [--open]                     serve the web UI without syncing
    digestif note --text <file>              hand the node tonight's note: deny layer, then approval or signing
    digestif tick                            record a nightly run that had nothing to say
    digestif problem report|resolve --job <job> [--kind <kind>] [--source <label>] [--detail <text>]
                                             a job's failure, or its success, in the one problem record
    digestif behavior set|unset|list|run     the programs digestif run spawns (docs/behaviors.md)
    digestif writer set|show                 the program Draft for me runs
    digestif demo --home <dir>               serve the web UI over a made-up circle, for the UI's tests
    digestif update check|apply|pin|unpin    what a self-update would install, stage and switch now, pin a version
    digestif supervise                       what the service runs: current/bin/digestif run, rolled back
                                             to good when a new release does not report healthy, and
                                             under the machine's service every circle folder's node
    digestif self-test --expect-version <v>  a release's check before a switch: version, store, config
    digestif service print|install|uninstall  the launchd agent or systemd user unit, with this shell's
                                             PATH; install makes this binary (and --behaviors <dir>)
                                             the node's release and records $DIGESTIF_WRITER as the writer
    digestif conformance sync ...            the conformance suite's node adapter

The data directory is `$DIGESTIF_HOME`, else `~/Library/Application Support/Digestif` on macOS and
`$XDG_DATA_HOME/digestif` on Linux; `--data-dir` overrides it. Every circle's node lives at
`~/digestif/<circle id>` (`$DIGESTIF_CIRCLES` overrides the parent), and `--circle <id>` selects it
instead of `--data-dir`; `init` and `join` set up an id that names nothing yet, and every other
command refuses one. The parent holds nodes and links only: one holding anything else, such as a
clone of this repository at `~/digestif`, is refused with the way out (docs/design.md, Circles).

The node at that standard place (`DIGESTIF_HOME` aside) is the machine's first: its service is
`com.digestif.node` (launchd) or `digestif.service` (systemd), its UI answers on 7420, and the
commands on PATH run its release. That service is the machine's only one for its circles: its
supervisor runs the first node and, beside it, `digestif run --no-self-update` for every circle
folder under the parent (a link's target included, once a log is in it), starts one for a folder
that appears within a second, stops one whose folder goes, and starts one that exits again after a
pause that doubles while it keeps exiting (`node/update/lib/circle_nodes.ml`). Each folder's node
writes its output to its own `digestif.log` and answers on the UI port its directory derives, in
7421-7999, so a saved link keeps opening. Every folder's `releases` is a link to the first node's,
and its `current` and `good` name the release the first node's `good` names: a folder's node moves
to a release once the first node has kept it. `digestif --circle <id> service install` installs
the machine's service, and `digestif --circle <id> service uninstall` is refused, since it would
stop every circle. A service installed with `$DIGESTIF_CIRCLES` set carries it. On a machine whose only
nodes are circle folders the standard place holds the machine's releases and no node: the
supervisor runs the first circle folder's node as its own child in that place (named to it by
`DIGESTIF_NODE_DIR`), with that folder's store, keys and UI port and the standard place's
releases, trial, health report and update state, so each release is kept or rolled back by that
node, and nothing answers on 7420.

Before a folder's node first runs under the machine's service, every `com.digestif.node.<slug>` or
`digestif-<slug>.service` whose own `--data-dir` names that folder is unloaded and its file removed,
and the folder's own releases are removed. A node in a data directory outside the parent keeps a
service of its own, named from that directory (the slug is the directory's base name and eight hex
digits of its path), installed with `digestif --data-dir <dir> service install`, until `digestif
circle link` brings it under the parent; its updates move its own releases and never the commands
on PATH. A service a second node installed under the fixed names, before they were derived, is
retired by its next `service install`. A first node whose service's supervisor predates the circle
folders exits once its own release is good and a folder is waiting, so the service starts the
newer supervisor.

## The web UI

`digestif run` serves the web UI and the local API (`spec/digestif-node.json`) on 127.0.0.1:7420,
or a second node's own port (`--ui-port`, `--no-ui`), from one origin, with the UI's build embedded in the binary. Nothing
answers on any other interface. `digestif open` mints a launch link good once, for five minutes; it
sets an HttpOnly, SameSite=Strict session cookie good for 30 days and redirects to the UI, or to the
page `digestif open PAGE` names, a link the digest carries to this machine or its path. Every API request must
carry that cookie and the `Digestif-Local: 1` header, and its Host and Origin must name this
machine, so a page on another origin can neither read nor post. Any path the UI does not know
answers `index.html`.

What the UI keeps that never travels (the brief, the rules, the deny list, the source choice,
mutes, notes and their versions, and messages refused before signing) lives in `ui_*` tables beside the log.
Every outbound message passes the deny layer before it is signed: the member's deny list and the
built-in secret detectors, a trip naming the rule and never the text. Every note waits as a Feed message until
the member approves it on its message page, or the agent does when auto approval is saved. Draft for me, on the brief's edit page in Settings, runs the writer, `DIGESTIF_WRITER` or the program `digestif writer set` recorded (digest
lines on stdin, the answer on stdout), told `DIGESTIF_WRITER_TASK=brief`: it drafts a first brief from the member's card and the chosen
sources when the brief is empty, and reads of a git source, as `setup read` does, only the approved repositories and the
owned authors' default-branch commits; with no writer the action is absent
(docs/behaviors.md, What a behavior hands back).

Every job reports a failure the same way (docs/design.md, One way a failure is reported): one
function, `Store.Problems.report`, records a problem in `ui_problems` by job (`sync`, `read_circle`,
`write_version`, `pii_check`, `rules_check`, `send`, `source`, `learnings`, `self_update`,
`pull_request`, `pass`) and kind
(`signed_out`, `model_unavailable`, `out_of_budget`, `source_failed`, `relay_unreachable`,
`relay_refused`, `signing_refused`, `failed`), with the first and last time seen and how many times. The same job,
kind and source add to one open problem, and the job's next success closes it
(`Store.Problems.resolve`). Each job keeps its own retry. The node's own jobs call it directly: the
sync, sending, both checks of an edit, writing a note, the reading behavior's exit and self-update;
a behavior calls it through `digestif problem report|resolve`. The sync raises `relay_unreachable` only when
a relay failed while another relay or the release channel answered: every relay and the channel
failing together is the machine being offline, which raises nothing and leaves the record as it was
(`Sync_health`). A relay that answered with a refusal (a 4xx), of the sync's read or of one of this
node's envelopes, was reached: it raises `relay_refused` instead, one per relay keyed by its url,
whose line names the relay, what it refused and the version it runs when that is behind the newest
relay release ("dinners.example.dev refused your invite: it runs relay 0.2.4", "dinners.example.dev
does not admit this node", "dinners.example.dev suspended this circle"); the relay's next clean sync
closes it. `relay_unreachable` is a transport failure, a 5xx or a timeout. `GET /api/v0/problems?open=true` is
what the top of the Feed reads, one line per open problem; a problem in writing, checking or sending
a note is also an entry of that note's Log.

Every run of the nightly pipeline that does not fail leaves a tick in `ui_ticks`: `digestif note`
records whether the note was posted or held for approval, and a run with nothing to say calls
`digestif tick`.

The member's stage and the clock are `Store.Stages` (docs/design.md, Stages and the status note).
The stage starts Onboarding; the send job makes it Active as it signs the first approved note, so
that note already carries `active`, and every summary the node signs carries the stage it was
written in. The clock is set when the store is first opened and by every note that goes out. On
each pass of `digestif run`, after the work run was started, `Api.clock` sends an Active member's
status note when the clock has run out, waiting while the nightly behavior is running: Waiting for
approval when a note waits whose version passed its checks, Could not run when a problem in the
work run is open or the waiting note has no checked version, else Nothing to share. Members reads
everyone else's stage and last note from their summaries, and lists invites not yet used from the
dinners as Invited rows (`GET /api/v0/invitees`). The reading behavior starts only at Active, and
only when something other than a status note arrived since it last ran; Post to the circle
(`/feed/new`, `POST /api/v0/messages`) is refused until Active, and so is a behavior's `digestif post` of a
summary.

Pause is `Store.Pause` (docs/design.md, Pause). `POST /api/v0/paused` pauses an Active member and
signs the Paused status note in the same act; `DELETE` is Unpause, which makes them Active, sets
the clock to 24 hours and sends nothing; `GET` is the Paused page, 404 when not paused. A waiting
note's 30 days count from the first pass that found a version of it whose checks passed, recorded
in `ui_note_readable`, or from the last Unpause when that is later. `Api.clock` pauses an Active
member whose note has waited 30 days before it looks at the clock, and `GET /api/v0/status` carries
`pause_warning` for the last three days before. While Paused the nightly behavior and the reading
behavior do not run and the clock sends nothing; the send job still signs a note approved before
the pause, and that does not end Paused. The UI gates every page to `/paused` while Paused.

Quiet hours are a span of local time the member sets on the Rules page (`/api/v0/rules/quiet_hours`,
`HH:MM` to `HH:MM`, past midnight when the start is later than the end), kept in the log's config.
The digest, which carries every ask, waits for them to end, and a behavior reads the same resource,
whose `active` and `ends_at` say whether they hold now and until when, before it reaches the person
any other way.

## Behaviors

`digestif run` spawns the behaviors `digestif behavior set` names (docs/behaviors.md): the
`nightly` one on the first pass after the member's Note time (Settings, 07:00 local until they
save one), once per local date, so a laptop closed at that minute runs it on wake (a minute that
passed before the nightly was set up is not owed), and the `read` one after a sync that stored
something new. Each is handed a JSON context on stdin (the data directory, the local
API address with a session that ends with the run, the chosen sources and the local date), its
output goes to `behaviors/<hook>.log`, and it hands results back through `digestif note`,
`digestif tick` and the local API. A run past its deadline is ended.

`digestif demo` serves the same circle `ui/mock/fixtures.ts` describes, built from real keys and
signed envelopes in a throwaway directory, and answers `POST /api/v0/_reset` by reseeding it;
`ui/playwright/against-node.sh` runs the UI's Playwright suite against it. The seed is Ada Active,
with her notes gone out and one waiting; `{"seed": "new_member"}` reseeds her as a member who has
just joined, with setup not started (`Demo.New_member`). The demo runs the send job before every
request and after every write, as `digestif run` does on each pass, and runs no behavior: the
suite's `ui/playwright/tests/new-member.spec.ts` plays the member's agent by running `digestif
setup`, `digestif note` and `digestif learnings set` against the demo's directory.

## Layout

`core/` is the library `digestif-node.core` (`Digestif_core`): `Jcs` (RFC 8785), `B64url`, `Keys`,
`Crypto`, `Phrase`, `Envelope`, `Bodies`, `Request_sign`, `Keystore`, `Log` (SQLite), `Fold`,
`Quiet_hours`,
`Relay_client`, `Sync`, `View`, `Service`, `Asks` (the node's own choices, in the log's database) and
`Url_handler`. `web/` is the localhost server (`Digestif_web`): `Http`, `Server`, `Api`, `Store`,
`Deny`, `Content`, `Sources`, `Behaviors`, `Demo`, and `Assets`, generated from `web/ui` by `web/embed`.
The server answers each request on its own thread with its own connection to the log, so a slow
request never holds up a page load; `Node.write` serializes envelope writes. `digestif run` waits up
to 30 seconds for the UI's port to free (a restart after an install) and otherwise exits, so launchd
restarts it: a node never runs on without its UI.
`invite/` is `digestif-node.invite` (`Digestif_invite`): invite codes, the dinner, the invite email,
the guest's join, the host's join watcher (`Host_watch`, whose ledger is `invites.json` beside the
log) and `Invite_node`, which runs them on a node. `bin/` is the command line. `test/` runs the core
and the invite flow against two in-process relays. `update/` is self-update
(`digestif-node.update`, docs/releases.md) on the core's `B64url`, `Keys` and `Crypto`, and
`digestif-update`, the release signer's tool.

## Invites

`digestif invite` writes the dinner as the next envelope of this device's chain (a node with no root
is founding its circle, and the dinner becomes the root), records an invite per guest with the host's lines, prints each
guest's email with a `mailto:` link for the host to send from their own address, and syncs, which
appends the dinner to every relay. The email opens with the host's own lines (`--message`, which
the host's agent asks them for; the command refuses without them), then one fixed paragraph on
how Digestif works, why it is safe and where the code is, then the one install command for Mac and
Linux, `curl -fsSL https://digestif.io/install.sh | sh -s -- --join dg1.<token>`, the expiry in
Eastern time, and a closing offer of help. The `dg1.` token is the invite code as one shell-safe
word with two check bytes (`Invite_code.to_token`), and `digestif join` takes it as it takes the
text. The guest runs `digestif join` with the token, the invite text or the `digestif://join` link
(`digestif url-handler install` makes the link open it in a terminal), which is setup (below): it
sets the machine up from the phrase, reads the dinner through the bootstrap read signed by the
invite key, appends the join to every relay the dinner lists, and publishes a card named as the host
named the guest (`--agent-name` names their agent; `digestif card` or Names on Settings changes either, and
Names on Settings publishes the first card of a member who has none). A member with no card
reads as the name their invite gave them. A host with no card gets one from the `--from` name their
invite emails are signed with. Every sync on the host runs the join
watcher over the joins the log holds past the cursor saved on `invites.json`'s records, so a join
stored while the ledger could not be read is watched by the first sync that reads it: the first join on an open invite
is printed and shown, and a second identity on an invite that already admitted one is an ask,
`join:<invite key>`, answered `confirm` or `revoke`. A revoke
is signed by the identity key, so it reads the phrase.

In a circle that has a root, every admin signs an invite before it exists (docs/protocol.md,
Approvals), so `digestif invite` writes no dinner there. On an admin's machine (their
`signer.json` names a key of the signer set as `public_key`) it prints each guest's invite page,
`/members/invite` prefilled with the guest, the role and the host's lines, for the admin to read,
send to the admins and sign with `digestif-update approve`; on any other member's it refuses,
naming the admins who can invite. The node that starts the approval keeps the invite key's secret
half in its keystore (`Approved_invite.new_invite_key`). Once every admin signed the admission,
that node alone (`Approved_invite.take_effect`, which `Invite_effect.on_signed` runs) writes a
dinner listing the guest with the signed admission beside the entry, counts the guest's 72 hours
from then, and records the invite in the ledger with the email as the admins signed it;
`digestif invite email <guest>` prints it with its install command and expiry filled in, and a
second call for the same approval writes nothing. Every pass on that node raises one local notice
for each such invite still to be sent, Send <guest>'s invite (`Invite_notice`,
`Digest_lines.sync_send_invites`), whose page shows that email and its `mailto:` link; it is settled
once the admin marks it sent, or once the guest joined, the invite was revoked or it expired. Cancel
invite on that page, or `digestif invite cancel <guest>`, takes the invite back at once
(`Invite_cancel`): the invite key signs an `invite_cancel` every fold and relay spends the invite
on, the keystore drops its secret half, the ledger records it cancelled and the notice settles; no
other admin signs it. An invite to the admin role is followed by a
promotion: once the guest's join folds, every pass's sync on that node files it
(`Approved_invite.file_promotions`) and records it on the ledger, and one it could not file is
tried again on the next pass.

## Setup

`digestif join <invite>`, which the hosted install script runs, takes an invited member from the
invite to their agent's setup chat in one terminal window (docs/design.md, Install). Every prompt
reads `/dev/tty`, since under `curl | sh` standard input is the script; with no terminal it stops
before the join. The order is:

1. **What the machine needs** (`invite/machine_check.ml`): the keystore stores, reads and deletes a
   test key through the node's own `Keystore`, and on Linux `systemctl --user` answers. A locked
   macOS keychain names `security unlock-keychain`; no `secret-tool` or no running Secret Service
   names `libsecret-tools` and `gnome-keyring` and that the keyring must be running and unlocked for
   this user whenever the service runs.
2. **Coding agents** (`invite/agents.ml`): Claude Code and Codex are looked for on PATH and in their
   installers' directories, and the prompt always takes a path to another. Each agent must answer a
   one-line prompt and, told to, run `digestif setup check <token>` so setup sees the token. Claude
   Code and Codex run with their own flags (no tools to answer, only `setup check` for the second
   run, only `digestif setup` in the chat); any other program gets the prompt as its one argument,
   and setup says Digestif cannot limit what it runs. The chosen agent's path is the node's `agent`
   config, which Agent on Settings changes after the same check.
3. **The recovery phrase**: 24 words, c copies them (`pbcopy`; `wl-copy` or `xclip` on a Linux
   desktop; the terminal's OSC 52 escape over SSH and anywhere else), pasted back unechoed until it
   matches, a wrong word named. The clipboard is cleared once it matches.
4. **The join** (`Invite_node.prepare` and `post`): signed and stored in `join.json` beside the log
   before it is posted, so running `digestif join` again with the same invite, or `digestif setup`,
   posts the same envelope (a duplicate append to a relay) and never spends the invite twice.
5. **The service** (`digestif service install`), then **the chat**: the chosen agent started on the
   terminal with `behaviors/prompts/setup.md` from the node's release. A chat that fails asks for
   another agent.

Each stop before the join says the invite is unspent: nothing was stored and the same command works
afterwards. After the join it prints the way back in, `~/.local/bin/digestif setup` by its full
path.

A run says up front which of these steps it takes, and each step opens with one line, `Step N of M`,
saying what it does and what it waits on (`invite/setup.ml`). A rerun holding the stored join skips
the machine check and the phrase; a node that created its circle (`digestif setup` with no join)
skips the machine check, the phrase and the join, and says so: there is no invite to spend and no join
to post. Once the chat has started the first note, setup's last line says the window can close now,
that the service writes the first note in the background, and how to open Digestif later with the
installed CLI (`~/.local/bin/digestif open`). The recovery phrase is named only by a run that showed
it.

## Sync

A sync reads each relay from the cursor kept for it, verifies every envelope's hash, signature and
body hash, and stores the union. It then folds the union (protocol.md, The admission fold), records
forks, gaps and broken chains as faults, applies retracts, and pushes to each relay every envelope of
this node's own that the relay does not hold. A relay missing a range is backfilled from the relays
that hold it, and repaired with this node's own envelopes; a node cannot repair a relay with another
author's envelopes, because a relay accepts an append only from its author.
