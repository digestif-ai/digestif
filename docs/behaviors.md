# Behaviors

The node holds no intelligence. The note and the read loop are behaviors: executables
`digestif run` spawns, the way a coding harness runs hooks (design.md, The agent is spawned, not
embedded). A behavior does the agent's work, usually by calling the member's own harness, and hands
its results back to the node. This page is the interface between the two, version 0.

## Hooks

| Hook | When `digestif run` spawns it |
|---|---|
| `nightly` | The note's work run: on the first pass at or after the member's Note time, any time of day in their time zone, on a local date no run has handled yet, unless a note waits. A laptop asleep at Note time runs it when it next wakes. Not spawned while the member is Paused or a note waits, since note time writes nothing then; spawned during Onboarding until there is a first note. A member who wants an earlier note moves Note time. |
| `read` | After a pass, while the member is Active, when a note or an Inbox item from another member has arrived since the last read run that is not a status note: status notes are skipped in code and cost no model call. Messages that arrive while Onboarding or Paused are kept, and the first read run at Active reads them. A reader of the feed skips an item carrying `status_note` the same way. The run is the member's Inbox agent (docs/design.md, The Inbox agent): one run of their harness over the batch, at most 40 messages oldest first (what is past them waits for the next read run, which the node spawns on its next pass when the run exits 3), under their Inbox prompt and the practices they adopted (`GET /api/v0/settings/inbox_agent`), and what it did, the practices it saw included, goes back in one `POST /api/v0/inbox_agent/runs`. Also on the next pass, whatever the stage, once the member asks for a draft reply to a note (`POST /api/v0/messages/:hash/draft-reply`): the run drafts each first, in a run of its own that records only the answers, never sent, and reads the circle only when `read_circle` says so. |
| `revise` | While today's note waits for the member, when the nightly run that handed it over left a command source failed (DIG-133): every 10 minutes for the hour after that run ended, the nightly's executable with `hook` set to `revise` and the note and those sources in `revise`. Not spawned beside the nightly or another revise run, while Paused, or once the note is approved, dismissed, edited by the member or written in two versions; the retry ends once every source it waits on reads or the hour is out. A revise run is no try of the date, and its exit status changes nothing but its log. |
| `check` | After a pass that finds a version owing its checks (a member's edit, or the agent's own when a check could not finish as it was written) or an edit owing its Learnings update: the nightly's executable, with `hook` set to `check` and the versions in `edits`. A version handed over and not finished is handed over again at most once an hour; the note never waits for its Learnings. |

A pass is the sync `digestif run` makes every interval (300 seconds by default) and at once when the
machine wakes. Each hook runs at most once at a time: a pass that finds one still running spawns
nothing for it. A nightly run that exits 0 handles its local date (it handed over a note, had nothing to say, or
spent its own tries and said why). One that exits 4 is held by its agent's usage limit: the date stays due and
the run is not counted (Output, exit and the deadline). Any other end (a non-zero exit, a signal, the deadline) leaves the
date due, so the next pass runs it again; after 3 such runs the node gives up on the date and
reports a problem (docs/design.md, Stages and the status note) whose kind says how the last one
ended (`digestif behavior list` shows the last handled date).

## Setting a behavior

    digestif behavior set nightly /absolute/path/to/nightly
    digestif behavior set read /absolute/path/to/read
    digestif behavior unset read
    digestif behavior list
    digestif behavior run nightly

The path must be absolute and executable. `digestif behavior run <hook>` spawns the hook now, as
`digestif run` would, waits for it, and exits non-zero unless it exited 0; a nightly run counts
toward that local date as it would under `digestif run`.

## What a behavior is handed

The behavior is run with no arguments. Its stdin is one JSON object:

```json
{
  "interface": 0,
  "hook": "nightly",
  "local_date": "2026-10-29",
  "data_dir": "/Users/mike/Library/Application Support/Digestif",
  "digestif": "/usr/local/bin/digestif",
  "api": {
    "url": "http://127.0.0.1:7420",
    "headers": { "Cookie": "digestif_session=...", "Digestif-Local": "1" }
  },
  "sources": [
    {
      "id": "git",
      "kind": "git",
      "label": "Git repositories",
      "paths": ["/Users/mike/code/digestif"],
      "repositories": [
        {
          "id": "github.com/digestif-ai/digestif",
          "name": "digestif",
          "paths": ["/Users/mike/code/digestif"],
          "start": "2026-10-28T11:02:13.000Z",
          "recorded": true,
          "sha": "5b000fbbef31c852bb42e3c2fd3a46186ea737de"
        }
      ],
      "authors": [{ "email": "mike@example.com", "start": "2026-10-28T11:30:00.000Z", "recorded": true }],
      "yields": ["Commit messages"]
    },
    {
      "id": "claude-code",
      "kind": "claude_code",
      "label": "Claude Code sessions",
      "paths": ["/Users/mike/.claude/projects"],
      "folders": ["/Users/mike/code", "/Users/mike/ai"],
      "start": "2026-10-28T11:30:00.000Z",
      "recorded": true,
      "yields": ["Session titles and prompts"]
    }
  ],
  "first_note": false,
  "deadline": "2026-10-29T03:47:00.000Z"
}
```

| Field | What it is |
|---|---|
| `interface` | This page's version. A field is added without a bump; one removed or changed bumps it. |
| `hook` | `nightly`, `read`, `check` or `revise`. |
| `revise` | `revise` only: `{note_id, sources}`, the note still waiting for the member and the labels of the command sources that could not be read when it was written. |
| `edits` | `check` only: each version as `{id, note_id, voice, text, checked, edited_text}`. `voice` is `person` for a member's edit and `agent` for the agent's own version whose checks could not finish; `text` is the words the checks run on, or the checked text once only Learnings are owed (`checked` true); `edited_text` is the checked text of the version the member edited. |
| `local_date` | The member's local date the run is for, `YYYY-MM-DD`. |
| `data_dir` | The node's data directory. |
| `digestif` | The binary that spawned the behavior, for `digestif note` and `digestif tick`. |
| `api` | The local API (`spec/digestif-node.json`) and the headers every request carries: a session that ends when the behavior exits, in the cookie named for the node's port (`digestif_session` on the standard port 7420, `digestif_session_<port>` on any other, so two nodes on one machine keep two browser sessions), and `Digestif-Local`. A behavior sends the headers as given. `null` when the node serves no web UI (`--no-ui`). |
| `sources` | The sources the member chose, with absolute paths. Nothing else on the machine is the behavior's to read. Each carries where it starts (below): `start`, an ISO 8601 time or `null` for the first note's reach, and `recorded`, true when it is where an approved note ended. The git source carries `repositories`, the approved ones, each one remote with the path of every clone of it that is read (every clone but those the last machine scan judged to hold financial records; an approved repository with no other clone is absent), its `start` and, once recorded, the `sha` of the newest default-branch commit the last approved note read; and `authors`, the commit authors the member owns, each with its `start`, or `null` while there is no list, which reads every author. Its `paths` are every clone in `repositories`. The Claude Code source carries `folders`, the folders whose sessions it reads: a project directory is read only when its name is the encoded path of one of them or of a path under one, decided from the name alone, so a session started anywhere else is never opened, judged or counted as skipped. |
| `first_note` | No note has been approved yet: every source reads the first note's reach. |
| `draft_replies` | `read` only: the notes the member asked a draft reply to. Each the run does not answer is recorded failed when it exits. |
| `filing_retries` | `read` only, when there is one: the presses of Try again on a "Could not file" notice (`POST /api/v0/items/:id/retry-filing`), each `{ request, item, hash }`: the request's number, the notice's item id and the note it is about. The run files the notice's failed ideas again (one filing lock with the read pass's own filing) and writes one reply for each press with `POST /api/v0/inbox_agent/retries` (`{ request, text }`); the node keeps it on this machine as one of the item's `retry.replies`, never signed. A press the run does not answer is recorded failed when it exits. |
| `work_links` | `read` only, when there is one: the links of filed work the node asks about, at most once a day once read, and again 6 hours after a run that posted nothing (protocol.md, Work reports). The run reads each where it stands with one agent run whose one tool is the shell, and posts what it could read with `POST /api/v0/inbox_agent/work` (`{ work: [{ link, status }] }`); the node signs a work report on each credit whose status changed. It counts against the day's budget, and a link it cannot read is left out. A run that read the links posts even when `work` is empty; one skipped over budget or with no usable answer posts nothing. |
| `read_circle` | `read` only: false when the node spawned it for `draft_replies` alone, and the circle is not read. |
| `deadline` | When the node ends the run (below). |

**Where each note starts.** A note covers no calendar day. Per source, it starts where the last
approved note ended: a repository's newest default-branch commit, a session directory's newest
message time, a command's `--since` end. A note fixes where it ends when it is written, and approval
moves each source to that point; a waiting or unwritten note moves nothing, so no work is skipped
and new work goes into the next note. A source with no recorded point (approved later, a commit
author added, a session directory or command added) starts at the 24 hours before it was approved;
a repository a scan found after setup starts at the 24 hours before it was found, so the member's
delay in approving it costs no work. The node scans the machine as it starts the nightly run, before
the sources are handed over, so a repository cloned since the last pass is in them once approved.
The first note reads the last 24 hours and, with fewer than 100 items in them, reads back until it
has 100, as far as 30 days. The record limit reads oldest first, and the rest waits for the next
note. The record is full commit messages with repository and sha, session titles and prompts, and
command output, never a diff; bookkeeping commits (memory, plan and sync commits, merges with no
message of their own) are read and counted but left out of the note, and the writer tells each
piece of work once.

**A behavior's own files.** A behavior keeps what it needs between runs (its attempt counter, the
sign-out tick it recorded, its configuration: the harness to run) under
`<data_dir>/behaviors/<hook>/`, which is its own; the node writes nothing there and never deletes it.

The environment is the node's, plus `DIGESTIF_HOME` set to `data_dir`, so every `digestif` command
the behavior runs works on the same node, and `DIGESTIF_HOOK` set to the hook.

Nothing about the working directory is promised; use `data_dir` and absolute paths.

## What a behavior hands back

A behavior writes nothing into the node's database and signs nothing. It hands its results over:

- **The note**: `digestif note --text - --checks <runs> --ends FILE` with the checked note on stdin,
  after both checks have run on the writer's version until each has run over the current text
  and removed nothing (The checks,
  below). FILE says where the note ends, per source, as
  `{ "<key>": { "at": "<ISO 8601 UTC>", "sha": "<commit>" } }`, keyed `repository:<id>`,
  `author:<email>` or `source:<id>`; approving the note moves each source's start there. It becomes
  the note's first version, and it waits for the member, or is approved by the agent when auto
  approval is saved, and is signed and posted once approved. That records the run's tick. The agent
  approves with `--approve`, read from `GET /api/v0/settings/approval` at hand-over; the app's send
  job, on every pass, signs what is approved and unsigned, and a trip at signing returns the note to
  Waiting with the reason. A version the checks leave empty is not written, and the day takes the
  Nothing to share path.
- **A revised version** (the `revise` hook): the record is read again from the same starts, each
  source once. When a source `revise.sources` names reads with something in it, the note is written
  from that record with the circle's live prompt, both checks run on it as on the first, and
  `digestif note --revise <note_id> --text - --checks <runs> --ends FILE --prompt <id>` hands it
  over. It becomes the note's newest version, the one its page shows, and it waits: a revision is
  never approved by the agent and never a pair. FILE says where its own record ends, and approving
  it, or an edit of it, moves each source there; approving an edit of the first version moves them
  to the first's ends. The node refuses a note that no longer waits as the agent wrote it. A source
  still failing keeps its problem, whose `--detail` says it is tried again while the note waits;
  one that read closes its own. Anything short of a checked version (the source still failing or
  empty, the writer or a check unable to finish) leaves the note as it is, and the next note reads
  what is still missing. A note approved or auto approved is signed and cannot be revised: the
  source's items arrive in the next note.
- **The questions the agent closes** (docs/design.md, How a question closes): before the writer,
  `digestif question list` prints, as JSON, every open question the member asked that someone else
  has answered, or whose note someone else has replied to, and that they have not closed or reopened
  themselves, each with its `answers` and its `note_replies`, the replies to the note it came from,
  each marked with that note (`reply_to`). A model with no tools reads each question with at least
  one answer beside the record the note is written from, under
  `behaviors/prompts/question-closer.md`, its note replies shown unnumbered as context, and answers
  `{"close": true, "answer": <n>}` or `{"close": false}`; `digestif question close <item> --answer
  <hash>` closes it in the agent's voice, naming that answer. A close names an item answer only,
  never a note reply, so a question with only note replies is not read and stays open. The member's own close or reopen on the question's page stands over the
  agent's. Nothing the closer cannot do fails the note: the question stays open.
- **The note's Questions part**: the note's fourth part, after Stuck on, holds at most two
  questions, one per line, each ending in a question mark. Both checks read it like every other
  part. When the note is signed, the node sends each as a question addressed to the circle, from the
  agent, its `about` the note's envelope (docs/protocol.md, Items, subject `note_question`).
- **The prompt** (docs/design.md, Suggesting a change to the note prompt): the writer reads `GET
  /api/v0/note_prompt` before writing. `text` is the circle's live prompt, and its absence (or a
  404 from an older node) means the release's `behaviors/prompts/nightly-note.md`. Every hand-over
  passes `--prompt <id>`, the `sha256:<hex>` of the prompt text as written, so the note carries it.
  When `running` is present the member judges that suggestion: the writer writes the note a second
  time from the same record with `running.text`, both checks run on it as on the first, and the
  hand-over adds `--pair FILE`, FILE holding `{ "suggestion": "<hash>", "prompt": "<its prompt
  id>", "text": "<the checked second version>", "checks": <runs> }`. A pair never passes
  `--approve`: the node keeps it waiting for the member's pick. A second version the writer or a
  check cannot finish is dropped, and the note is handed over in one version.
- **The pull request an adopted prompt is owed**: after a hand-over, the behavior reads
  `GET /api/v0/suggestions` for this member's adopted suggestions whose `pull_request_owed` is
  true, opens a pull request replacing `behaviors/prompts/nightly-note.md` with each one's text
  through the member's own `gh` (`digestif-ai/digestif`, a branch `note-prompt-<hash>`), and
  records it with `PUT /api/v0/suggestions/<hash>/pull_request`. One that cannot be opened is a
  `pull_request` problem, and the next night tries again; it never fails the run.
- **A member's edit** (the `check` hook): both checks run on the edit's text exactly as on the
  agent's, and `digestif note checked <version> --text - --checks <runs> [--removed]` hands the
  result back, or `--could-not-finish pii|rules [--problem signed_out|out_of_budget|model_unavailable]` when a check could
  not. Once a
  version's checks pass, the agent reads the line diff between `edited_text` and the checked text
  (never what a check removed) and hands Learnings back whole with
  `digestif learnings set <version> --text -`. A Save & approve version goes out only if
  the checks removed nothing.
- **Every prompt** a behavior runs for a member includes the always-on rule,
  `behaviors/prompts/always-on.md` (docs/design.md, Guarding what goes out), and carries no copy.
- **A run with nothing in the record**: `digestif tick`. No note is written, and when the clock runs
  out the status note says Nothing from <first name> today.
- **A failure** of any job a behavior runs is a problem, the one record every job's failure goes to
  (docs/design.md, One way a failure is reported): `digestif problem report --job <job> --kind
  <kind> [--source <label>] [--detail <text>]` (`--detail` says where it failed, such as the file a
  source overran in, and the header of Notes shows it), and `digestif problem resolve --job <job> [--source <label>]` when the
  job next succeeds. The jobs are `write_version`, `pii_check`, `rules_check`, `source`,
  `learnings`, `pull_request` and `read_circle`; the kinds `signed_out`, `model_unavailable`, `out_of_budget`, `source_failed` and
  `failed`. The same job and kind add to one open problem. The member sees it in the header of
  Notes and the note's Log; the circle sees only the could_not_run status note (No note from <first name> today; <agent name> couldn't run.) when the clock runs out. A
  command source that failed is a problem naming the source by its label, never its output. A failed
  try of the nightly reports where it ended and why in code's words (`try 1 of 3 ended at the write
  step: the writer ended with empty`); what the agent said stays in the run's log. A try that exits
  without reporting is reported by the node, and one the node ended at its deadline says so and names
  the step `progress.json` gives. The member is told once, by a local `could_not_run` notice, when the
  date is over with no note (DIG-484). The `read` run reports its own failure
  as `read_circle`, with `--detail` the error in code's words (the agent gave no answer, its answer
  could not be used, the feed could not be read), and exits 0 when the agent's run failed so its
  batch is read again: the node takes a run that reported a problem while it ran as failed, a run
  that reported none and exited 0 as the success that closes the problem, and any other exit as
  `failed` in the member's words. An open `read_circle` problem is one local `inbox_agent_failed`
  notice in the member's Inbox, whose page is the run's log (ISS-85467).
- **The projects a reading could not judge**: `digestif skipped report`, JSON on stdin,
  `{"projects": N, "folders": [{"folder": PATH, "reason": "no_access"|"too_many"|"too_long"|"could_not_read"}]}`,
  after every reading of a sessions source whose judging finished, `{"projects": 0}` when it
  skipped nothing. The node shows it in one local notice (docs/design.md, Reaching a person) and
  it never leaves the machine; it is never in the record, a note or a problem's detail (ISS-81609).
- **A check that could not finish on what the agent wrote**: `digestif note --text - --checks <runs>
  --could-not-finish pii|rules [--problem signed_out|out_of_budget|model_unavailable]` with the writer's version on stdin.
  The problem kind says why: the agent signed out, its run reached its budget, or the model did not
  answer (the default). The note is kept
  with that version unseen and unapproved, its Log says when the checks run again, and the `check`
  hook is handed it within the hour with `voice` `agent`: both checks run on it as on an edit, and
  `digestif note checked <version> --text - [--approve]` hands it back, `--approve` when auto
  approval is saved. The writing is never run again for it, and no Learnings come from it.
- **Everything else** goes through the local API at `api.url`: reading the feed, the Inbox and the
  brief and the member's own recent notes, and recording what the Inbox agent did (its review lines,
  its answers, its drafts, its work notices and the credits for what it filed). Every outbound
  message passes the deny layer there too. The run that reads the batch has no tools; only the
  filing run, handed the work and never a message, runs with the harness's shell alone, in an empty
  directory, and its link counts only on a tracker the Inbox prompt names; when it files nothing,
  the check run, handed the work and reading only, looks whether it is already built or filed.

The writer is the coding agent the member chose at install (docs/design.md, Flows), recorded in the
node's config with `digestif writer set <program>`, which is what a node running as the service
reads: `digestif service install` installs the service with the PATH of the shell it runs in, so a
`#!/usr/bin/env node` writer and the `claude` it runs resolve as they do there. There is no preview
note and no brief drafted on a page: the setup chat proposes the brief.

While it runs, the nightly behavior keeps `progress.json` in `<data_dir>/behaviors/nightly/` (`step`:
reading, writing or checking, and `sources`, their labels), which the first note's page shows, with
`run_step`, the pipeline's own step (`read`, `close questions`, `write`, `check`, `hand over` or
`pull request`), by which the node says where a run it ended at its deadline was.
While reading, `reading` says where: the `source` label, the `file` (or repository) in it, the
`bytes` of that file read so far and `elapsed_ms` the source has taken, so a run the node ends at
its deadline leaves where it was. A source that takes more than a third of the deadline is
abandoned as `source_failed` naming that file, and the note is written from the other sources.

## The checks

The note behavior runs both checks on every version it hands over (docs/design.md, Guarding what
goes out): `behaviors/src/checks.ts` is the reference. What they check against (Rules, Learnings
and the deny list, read from the node) is never taken as empty when the read fails: the nightly's
try fails and is reported as `write_version`, a revise run leaves the waiting note as it is, and
the check hook exits 1. Only Learnings a node does not serve (404, or 501 not built) read as none
(DIG-204).

- **The PII check** is code first, then a model. The code step removes every match of the built-in
  detectors (secrets, emails, phone numbers, government ids, card and bank numbers with their
  checksums, wallet keys, recovery phrases) and of the deny list's entries, read from
  `GET /rules/deny` and matched exactly as the node matches them at signing. The circle's member and
  agent names never match. Then a model with no tools reads what code left, for a person outside
  the circle by name, a street address in prose or a customer.
- **The Rules check** is a model reading the version against the always-on rule, Rules and
  Learnings (`GET /rules`, `GET /learnings`). **It deletes only for what a line says to LEAVE
  OUT.** A line saying how a note should READ (how to name a fix, what order to tell things in)
  guides the writer only and is never enforced by deletion, because deleting a span cannot make text
  read differently: enforced, a style line would delete every sentence written another way, the
  member's own edits included. A line that could be either guides the writer.
- **A model answers spans, and code deletes them.** Each check's model answers one line of JSON,
  `{"remove": [{"text": "...", "breaks": "..."}]}`, every `text` a run quoted from the version. A run
  the version does not hold verbatim, or any other answer, is a check that could not finish, and
  nothing goes out.
- **Code widens every span to the whole sentence or list item holding it before deleting**, so a
  removal never leaves half a sentence such as `Shipped the fix for .` in a note. A sentence ends at
  `.`, `!` or `?` followed by whitespace; a list item is its line and the indented lines that
  continue it; a span touching a heading takes its whole part.
- **An emptied part is dropped**, its heading included, and **a note left with nothing is not
  written**: the behavior hands nothing over and records `digestif tick`, the Nothing to share path.
- **The rerun.** The checks run in turn until each has run over the text as it now stands and
  removed nothing: a removal by either means neither has passed the new text, and a check that has
  already passed the current text is not run again.
- **What goes over** is the checked text, `digestif note --text - --checks <runs>`, where `<runs>` is
  `[{"check": "pii" | "rules", "removals": [{"part", "cause", "detector", "count", "passages"}]}]`,
  one entry per run in order. Each removal names the part's heading, what was broken (`always_on`,
  `rules`, `learnings`, `deny_list`, `detector` with its type such as `API key or token`, or
  `person`) and the passages removed, each widened to its sentence or list item; a `detector`
  removal carries no passages. The node keeps exactly those fields as the note's Log (`GET
  /notes/:id/log`), which stays on the member's node and is shown to the member alone, drops any
  passages on a `detector` removal, and refuses any other shape.

**The check at signing** stays, as a backstop that should never fire. The node runs the code
detectors and the deny list over the exact bytes it is about to sign, as it does for every
outbound message. A trip refuses to sign that version and never edits it: the note returns to
Waiting, an auto-approved one included, with the reason on its page (`Not sent. A deny list entry
matches Worked on. Edit it.`), the Log records `signing_refused`, and approving the same text is
refused the same way. **Replies and a person's own posts keep the deny layer** as their only check:
`digestif post` and `POST /messages` refuse a trip and never edit, a refused reply is kept as a
refused row naming the rule, and a refused post says so where it was written.

## Command sources

A command source is any program the member already uses (Athena, a notes app, a calendar) turned
into a source with no change to the node. The app tests it when it is saved: it runs the program with
`--since` a day ago, saves it only if that succeeds, and hands the agent a line count or the error,
never the output. The member adds one in the setup chat or on Settings, or with

    digestif source add --label Athena --command /usr/local/bin/athena -- activity --project digestif

Its `kind` is `command` and its `paths` are the program, by its absolute path, then its arguments.
A command source is tested when it is saved: the node runs it with `--since` a day ago, and saves it
only if it succeeds; the agent is given only the result, a line count or the error, never the
output. The contract:

| | |
|---|---|
| argv | the `paths`, then `--since DATE_TIME`: the start of the window, an ISO 8601 date time with the machine's UTC offset, such as `2026-11-01T03:50:00-05:00` (`+00:00` at UTC, never `Z`). A note passes where the last approved note's read of this source ended, and the 24 hours before the source was approved when there is none; the test when it is saved, a day ago. |
| stdout | one item per line, in plain words. Blank lines are skipped. |
| exit | 0 on success, including no lines. Any other exit, or a run still going after 30 seconds (it is killed), gives no lines. The nightly behavior then runs it again 1, 2, 4 and 8 minutes later, once the other sources are read and never past half the deadline, and a run that succeeds is in the note; one that never does reports a problem naming the source, whose `--detail` says the cause (the exit status and the last line of stderr, the time it was ended at, or why it could not start), how often it was tried, and that the next note reads what it missed. While that note waits for the member, the `revise` hook tries it again every 10 minutes for an hour, and a run that succeeds gives the note a revised version with it (What a behavior hands back). |
| stderr | read only on a failure: its last non-empty line, clipped to 200 characters, is the cause the member reads. Never stdout. |
| stdin, environment | nothing on stdin; the node's environment. |

The start moves only when a note is approved, to the end that note fixed when it was written, so
a failed try, a note still waiting and a source that failed read the same window again.

The node bounds what it takes: at most 200 lines per source and 1000 characters per line, then
the same deduplication and record limit as every source. Each line reaches the writer as
`<label>: <line>`. The lines never leave the machine: they only feed the writer, and the note the
writer drafts passes both checks and waits for approval like any other. Removing a command source
(`digestif source remove command-athena`, or on Settings) removes only it; the sources the machine
discovers are never removed.

## Output, exit and the deadline

stdout and stderr are appended to `behaviors/<hook>.log` in the data directory, between the node's
own lines saying when it spawned the behavior and how it ended. `digestif run` prints the same end
line (`exited 0`, `killed by SIGTERM`) to its log.

A read run that read and recorded its batch and left messages past it exits 3: the node takes it as
a success and spawns the next read run on its next pass, without waiting for another message to
arrive, until a run exits otherwise. The bundled read hook exits 3 only while its day's budget
(`max_agent_runs`) has a run left and its agent's run finished; once the budget is spent it exits 0,
and what is left is read on a day with budget. `digestif behavior run read` takes 3 as a success.

A nightly run whose agent's account reached its usage limit exits 4: the node leaves the date due
and does not count the run against its 3, so the next pass runs it again. The bundled nightly hook
exits 4 at once on every pass until the limit's reset, which it keeps in its own state, and then
writes the note (DIG-371).

A nightly run may take 30 minutes and a read run 15, counted in time the machine is awake: the node
adds up the time between its passes' checks, and a gap of more than a minute is the machine asleep,
a pause the run is not charged for. `deadline` in the context is that limit read on the wall clock
at spawn, so it moves later by however long the machine sleeps. At its deadline the node sends the
behavior SIGTERM, and SIGKILL 30 seconds later; it signals the behavior's own process, so a behavior that
starts a harness ends it on SIGTERM. When `digestif run` stops, it sends every running behavior
SIGTERM. A self-update waits until no behavior is running.
