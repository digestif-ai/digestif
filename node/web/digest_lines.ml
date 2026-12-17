(* ISS-42319 (DES-37153, What the digest says without an ask): the lines a digest carries that leave
   the member nothing to decide, each carried once, on the day it happens, under the rule that a
   line off the machine says only what the circle could already know. They are the digest's
   "On your machine" section:

   - New repositories: a scan found repositories not told before. The count of every one that
     waits undecided, never a name (DIG-944).
   - A note waiting: a note waits for the member to approve, the first one in its own words while
     Onboarding, any other while Active.
   - A run that failed: the day's last try at a note failed, or a note could not be checked or sent.
     The notice says why and is local; the digest's title says only that it could not run.
   - A pause coming: the day the pause banner first shows, for a member not looking at the page.

   What each line has told is kept in config, so a line that has gone out is never carried again;
   [told] records it inside the digest's own transaction, so a digest that fails to write tells
   nothing. *)

open Digestif_core

let k_repositories = "digest_told_repositories_found_at"
let k_notes = "digest_told_notes_waiting"
let k_problems = "digest_told_problems"

(* What a node before DIG-484 told: every problem first seen by this time. Never written. *)
let k_problems_before = "digest_told_problems_first_seen_at"
let k_pause = "digest_told_pause_warning"

(* [about] is what the line told of, kept beside the notice it raises so the notice clears itself
   once that no longer holds ([resolved]). *)
type line = { text : string; tell : unit -> unit; about : string }

(* DIG-944: the one repositories notice counts every repository that waits undecided, so it says
   the whole job: a scan that finds repositories not told before supersedes it with a notice New
   again ([raise_notices]), deciding one revises its count in place ([sync_repositories]), and it
   clears once none waits ([resolved]). [k_repositories] holds the newest found_at told, so each
   repository makes the notice New once. *)
let repositories_subject = "repositories"

let undecided_repositories (log : Log.t) =
  match
    Log.rows log
      "SELECT COUNT(*) FROM ui_repositories WHERE status = 'undecided'" []
  with
  | [ [| n |] ] -> Some (Log.int n)
  | _ -> None

let repositories_title = function
  | 1 -> "1 repository waits for you on your machine."
  | n -> Printf.sprintf "%d repositories wait for you on your machine." n

(* Undecided repositories found after the last ones told: the notice is raised again, counting
   every one that waits. *)
let repositories (log : Log.t) =
  let after = Store.config log k_repositories in
  match
    Log.rows log
      "SELECT COUNT(*), MAX(found_at) FROM ui_repositories WHERE status = \
       'undecided' AND (? IS NULL OR found_at > ?)"
      [ Log.opt after; Log.opt after ]
  with
  | [ [| n; latest |] ] when Log.int n > 0 ->
      let all =
        Option.value (undecided_repositories log) ~default:(Log.int n)
      in
      Some
        {
          about = "";
          text = repositories_title all;
          tell =
            (fun () ->
              Option.iter
                (Store.set_config log k_repositories)
                (Log.text_opt latest));
        }
  | _ -> None

(* Every note handed over and waiting for the member, each told once (ISS-50720): the first one,
   while Onboarding, in its own words; any other while Active. Paused writes no note and tells
   none. What has been told is the ids of the waiting notes already carried, pruned to the ones
   still waiting, so a note approved or dismissed drops out and a new one is told on its day. *)
let notes_waiting (log : Log.t) =
  let stage = Store.Stages.stage log in
  if stage = "paused" then None
  else
    let told =
      Option.fold ~none:[] ~some:(String.split_on_char ' ')
        (Store.config log k_notes)
    in
    let first = Store.Notes.first_id log in
    let waiting =
      Store.Notes.waiting log
      |> List.filter (fun (n : Store.Notes.note) ->
          Store.Notes.has_versions log n.n_id
          && (stage <> "onboarding" || first = Some n.n_id))
    in
    let fresh =
      List.filter
        (fun (n : Store.Notes.note) -> not (List.mem n.n_id told))
        waiting
    in
    let text =
      match fresh with
      | [] -> None
      | [ _ ] when stage = "onboarding" ->
          Some "Your first note is ready on your machine."
      | [ _ ] -> Some "A note waits for you to approve on your machine."
      | ns ->
          Some
            (Printf.sprintf "%d notes wait for you to approve on your machine."
               (List.length ns))
    in
    Option.map
      (fun text ->
        {
          about =
            String.concat " "
              (List.map (fun (n : Store.Notes.note) -> n.n_id) fresh);
          text;
          tell =
            (fun () ->
              Store.set_config log k_notes
                (String.concat " "
                   (List.map (fun (n : Store.Notes.note) -> n.n_id) waiting)));
        })
      text

(* A problem in writing the note has a try to come until the nightly ends its date with no note
   (Store.k_nightly_no_note_at): DIG-484. A problem on any other of a note's jobs has no such end. *)
let last_try_failed (log : Log.t) (p : Store.Problems.problem) =
  p.job <> "write_version"
  ||
  match Store.config log Store.k_nightly_no_note_at with
  | Some at -> p.first_seen_at <= at
  | None -> false

(* The open problems on a note's job not told yet, told together, once each: what has been told is
   their ids, pruned to the ones still open. Local, since its words carry the failure as the run
   reported it (could_not_run_detail). *)
let could_not_run (log : Log.t) =
  let told =
    Option.fold ~none:[] ~some:(String.split_on_char ' ')
      (Store.config log k_problems)
  in
  let before = Store.config log k_problems_before in
  let is_told (p : Store.Problems.problem) =
    List.mem p.p_id told
    || match before with Some at -> p.first_seen_at <= at | None -> false
  in
  let open_ = Api.Problems.open_note_problems log in
  let due =
    List.filter (fun p -> (not (is_told p)) && last_try_failed log p) open_
  in
  let ids ps = List.map (fun (p : Store.Problems.problem) -> p.p_id) ps in
  match due with
  | [] -> None
  | _ ->
      Some
        {
          about = String.concat " " (ids due);
          text = "Digestif could not run today.";
          tell =
            (fun () ->
              Store.set_config log k_problems
                (String.concat " "
                   (List.filter (fun id -> List.mem id told) (ids open_)
                   @ ids due)));
        }

(* The notice's words: the newest of the failures it tells of, in the member's words and then where
   it happened, then where to read more. [about] is the line's. *)
let could_not_run_detail (log : Log.t) about =
  let told = String.split_on_char ' ' about in
  Api.Problems.open_note_problems log
  |> List.find_opt (fun (p : Store.Problems.problem) -> List.mem p.p_id told)
  |> Option.map (fun p ->
      Api.Problems.note_sentence p
      ^ " "
      ^ Option.value (Item.notice_instruction "could_not_run") ~default:"")

(* ISS-85467: the Inbox agent's run failed. One notice a failure streak, from the first problem in
   reading the circle until none is open: a later failure of the same streak, of any kind, revises
   its words in place (sync_agent_failed) rather than raising another, and the run that next
   succeeds closes the problem and so the notice ([resolved]). Local, since its words carry the
   error as the run reported it. [k_agent_failed] holds the streak's start while it is told. *)
let k_agent_failed = "digest_told_inbox_agent_failed"
let agent_failed_subject = "inbox_agent_failed"
let agent_failed_title = "Your Inbox agent's last run failed."

let reading_problems (log : Log.t) =
  Store.Problems.open_ log
  |> List.filter (fun (p : Store.Problems.problem) -> p.job = "read_circle")

(* The notice's words: the newest failure, in the member's words, then where to read the log. *)
let agent_failed_detail = function
  | [] -> None
  | (p : Store.Problems.problem) :: _ ->
      Some
        (Api.Problems.agent_sentence p
        ^ " "
        ^ Option.value
            (Item.notice_instruction agent_failed_subject)
            ~default:"")

let agent_failed (log : Log.t) =
  match (reading_problems log, Store.config log k_agent_failed) with
  | [], _ | _, Some _ -> None
  | ps, None ->
      let first =
        List.fold_left
          (fun acc (p : Store.Problems.problem) -> min acc p.first_seen_at)
          (List.hd ps).first_seen_at ps
      in
      Some
        {
          about = "";
          text = agent_failed_title;
          tell = (fun () -> Store.set_config log k_agent_failed first);
        }

(* The pause banner, told once for each note and each start of its 30 days. *)
let pause_coming (log : Log.t) ~now =
  match Store.Pause.warning log ~now with
  | None -> None
  | Some (n, from, at) ->
      let key = Printf.sprintf "%s@%.0f" n.n_id from in
      if Store.config log k_pause = Some key then None
      else
        let written =
          Option.value (Time_fmt.to_unix n.written_at) ~default:from
        in
        Some
          {
            about = key;
            text =
              Printf.sprintf
                "Your %s note has waited %d days. Digestif pauses on %s at %s \
                 unless it goes out."
                (Api.Pause.Ask.day written)
                (int_of_float ((now -. from) /. Store.Pause.day))
                (Api.Pause.Ask.day at) (Api.Pause.Ask.clock at);
            tell = (fun () -> Store.set_config log k_pause key);
          }

(* ISS-52614 (docs/design.md, Inbox): each of these is a notice from the node now, not a digest
   line: raised once, on the day it happens, New in the member's Inbox, and carried by the digest's
   Inbox part with Acknowledge. New repositories is local and stays on the machine. *)
(* ISS-81607: a folder macOS refuses with a session project under it (Folder_access), one notice
   per folder, local like New repositories: its title names the folder, so it never leaves the
   machine, and the digest carries it under a title that names nothing (Item.off_machine_title). *)
let folder_access (log : Log.t) =
  List.map
    (fun ((dir, _) as f) ->
      ( "folder_access",
        {
          text = Folder_access.title f;
          about = dir;
          tell = (fun () -> Folder_access.tell log dir);
        } ))
    (Folder_access.fresh log)

(* DES-85466 (While a revoked key is in the set): when a revocation folds, the admin this machine
   speaks for (signer.json's public_key is in the set) gets one notice, Invites halted, naming the
   revoked key and the act that lifts it, settled once the halt lifts. Raised once per set of
   revoked keys, so a second revocation is a notice of its own. *)
let k_halt = "digest_told_invites_halted"

let halt_of (dir : string) =
  let module U = Digestif_update in
  match U.State.load (U.Schedule.state_path dir) with
  | Error _ -> None
  | Ok st -> (
      match (U.Signer_halt.revoked st.trust, U.Signer_halt.own_key ()) with
      | [], _ | _, None -> None
      | halted, Some key ->
          if
            List.exists
              (fun (s : U.Release.signer) -> s.key = key)
              st.trust.signers
          then
            Some
              ( halted,
                String.concat " "
                  (List.map (fun (s : U.Release.signer) -> s.key) halted) )
          else None)

let invites_halted (node : Node.t) =
  match halt_of node.dir with
  | Some (halted, about) when Store.config node.log k_halt <> Some about ->
      Some
        {
          text = Digestif_update.Signer_halt.title halted;
          about;
          tell = (fun () -> Store.set_config node.log k_halt about);
        }
  | _ -> None

(* DIG-848: the mailing relay has no hybrid key to seal any mail to, so the reason the member would
   be mailed is a notice from their node: one per stop, settled once a digest can be sealed. *)
let mail_stopped_subject = "mail_stopped"
let k_mail_stopped = "digest_told_mail_stopped"

let mail_stopped (log : Log.t) =
  let module M = Digestif_daily.Mail_stopped in
  match M.unsealable log with
  | Some stop when Store.config log k_mail_stopped <> Some stop ->
      Some
        {
          text = M.title;
          about = stop;
          tell = (fun () -> Store.set_config log k_mail_stopped stop);
        }
  | _ -> None

let notices (log : Log.t) ~now =
  List.filter_map
    (fun (subject, line) -> Option.map (fun l -> (subject, l)) line)
    [
      ("repositories", repositories log);
      ("note_ready", notes_waiting log);
      ("could_not_run", could_not_run log);
      (agent_failed_subject, agent_failed log);
      ("pause_coming", pause_coming log ~now);
      (mail_stopped_subject, mail_stopped log);
    ]
  @ folder_access log

let k_about id = "digest_notice_about:" ^ id
let words s = List.filter (( <> ) "") (String.split_on_char ' ' s)

(* Whether what a notice of [subject] told of, [about], no longer holds: the notes it told of were
   approved or dismissed, the problems closed, no repository waits undecided (DIG-944: the
   repositories notice counts them all, whatever it was raised for), the note it warned of went
   out or its 30 days began again. A pause warning stays open once the pause lands: the member is no
   longer Active then, and what it warned of happened. A notice raised before [about] was kept has
   none, and clears from the state now: no note waits, no problem on a note's job is open, no
   repository waits undecided, no pause warning shows. ISS-71859 *)
let resolved ?halt (log : Log.t) ~now subject about =
  let open_problems () =
    Api.Problems.open_note_problems log
    |> List.map (fun (p : Store.Problems.problem) -> p.p_id)
  in
  match (subject, about) with
  | "note_ready", about ->
      let waiting =
        Store.Notes.waiting log
        |> List.filter (fun (n : Store.Notes.note) ->
            Store.Notes.has_versions log n.n_id)
        |> List.map (fun (n : Store.Notes.note) -> n.n_id)
      in
      let told = words (Option.value about ~default:"") in
      if told = [] then waiting = []
      else not (List.exists (fun id -> List.mem id waiting) told)
  | "could_not_run", Some about ->
      let open_ = open_problems () in
      not (List.exists (fun id -> List.mem id open_) (words about))
  | "could_not_run", None -> open_problems () = []
  | "pause_coming", _ when not (Store.Stages.active log) -> false
  | "pause_coming", None -> Store.Pause.warning log ~now = None
  | "pause_coming", Some about -> (
      let note_id =
        match String.rindex_opt about '@' with
        | Some i -> String.sub about 0 i
        | None -> about
      in
      let still_waiting =
        List.exists
          (fun (n : Store.Notes.note) -> n.n_id = note_id)
          (Store.Notes.waiting log)
      in
      (not still_waiting)
      ||
      match Store.Pause.next log ~now with
      | None -> true
      | Some (n, from, _) -> Printf.sprintf "%s@%.0f" n.n_id from <> about)
  | "repositories", _ -> undecided_repositories log = Some 0
  | "inbox_agent_failed", _ -> reading_problems log = []
  | "mail_stopped", about -> Digestif_daily.Mail_stopped.unsealable log <> about
  | "folder_access", Some dir -> Folder_access.resolved log dir
  | "folder_access", None -> Folder_access.refused_folders log = []
  | "invites_halted", about -> (
      match (halt, about) with
      | None, _ -> true
      | Some (_, now_about), Some told -> now_about <> told
      | Some _, None -> false)
  | _ -> false

(* Settle every open notice from the node whose cause is gone, for the member as resolved, so
   the Inbox holds only what still waits on them. *)
let clear_notices (node : Node.t) ~now =
  let log = node.log in
  Log.rows log
    "SELECT id, subject FROM ui_items WHERE kind = 'notice' AND voice =      \
     'node' AND done IS NULL AND subject IS NOT NULL"
    []
  |> List.iter (fun row ->
      match row with
      | [| id; subject |] ->
          let id = Log.text id and subject = Log.text subject in
          if
            resolved ?halt:(halt_of node.dir) log ~now subject
              (Store.config log (k_about id))
          then
            Store.Items.settle log ~read:true id ~why:"resolved"
              ~at:(Time_fmt.of_unix now)
      | _ -> ());
  (* What a notice told of, and where an Ask your agent on it stands (DIG-378), are kept only while
     it is open: once it is settled (resolved here, or acknowledged by the member), its key goes.
     A plain Archive does not settle it, so an archived notice keeps both. An ask still running
     keeps its row, since the worker writes its answer there. *)
  let drop prefix ~except =
    Log.exec log
      ("DELETE FROM config WHERE substr(key, 1, ?) = ? AND substr(key, ?) IN \
        (SELECT id FROM ui_items WHERE done IS NOT NULL)" ^ except)
      Sqlite3.Data.
        [
          INT (Int64.of_int (String.length prefix));
          Log.s prefix;
          INT (Int64.of_int (String.length prefix + 1));
        ]
  in
  drop (k_about "") ~except:"";
  drop (Api.Inbox.k_ask "")
    ~except:" AND value NOT LIKE '%\"status\":\"asked\"%'"

(* ISS-81609 (docs/design.md, Reaching a person): the one notice that names the folders the newest
   reading could not judge (Skipped). A folder skipped for the same reason on reading after reading
   is told once: the notice stays as it is while what it names still holds, and a member who settled
   it is not told it again. A folder or reason not told before makes it New again, or raises a
   fresh one when none is open; a folder that clears drops out of its words; and once a reading
   skips nothing it settles by itself, as resolved. What was told is pruned to what still holds, so
   a folder that clears and is skipped again later is told again. *)
let skipped_subject = "skipped_projects"

let open_skipped (log : Log.t) =
  Log.rows log
    "SELECT id, title, detail FROM ui_items WHERE kind = 'notice' AND voice = \
     'node' AND subject = ? AND done IS NULL ORDER BY created_at DESC"
    [ Log.s skipped_subject ]
  |> List.filter_map (function
    | [| id; title; detail |] ->
        Some (Log.text id, Log.text title, Log.text detail)
    | _ -> None)

(* ISS-81607: a folder the start-up check found refused (Folder_access) is told by its own notice,
   which carries the Full Disk Access step, so a reading's no access at or under it is left out of
   this one: one refused folder is one item in the Inbox. *)
let without_folder_access (log : Log.t) (t : Skipped.t) =
  let refused = List.map fst (Folder_access.refused_folders log) in
  {
    t with
    folders =
      List.filter
        (fun (f, r) ->
          not (r = Skipped.No_access && Sources.under_any f refused))
        t.folders;
  }

let sync_skipped (node : Node.t) ~now =
  let log = node.log in
  let t = without_folder_access log (Skipped.current log) in
  let at = Time_fmt.of_unix now in
  let opened = open_skipped log in
  if t.projects = 0 || t.folders = [] then (
    List.iter
      (fun (id, _, _) ->
        Store.Items.settle log ~read:true id ~why:"resolved" ~at)
      opened;
    Skipped.set_told log Skipped.none)
  else
    let told = Skipped.told log in
    let fresh =
      List.exists (fun p -> not (List.mem p told)) (Skipped.pairs t)
    in
    let title = Skipped.title t and detail = Skipped.detail t in
    let told_now =
      match opened with
      | (id, title', detail') :: rest ->
          if fresh || title <> title' || detail <> detail' then
            Store.Items.revise log id ~title ~detail ~fresh;
          List.iter
            (fun (id, _, _) ->
              Store.Items.settle log ~read:true id ~why:"resolved" ~at)
            rest;
          true
      | [] when fresh -> (
          match
            Api.Inbox.raise_notice (Api.ctx_of node) ~subject:skipped_subject
              ~title ~detail ()
          with
          | Ok _ -> true
          | Error e ->
              Printf.eprintf "%s the %s notice: %s\n" (Time_fmt.now ())
                skipped_subject e;
              false)
      | [] -> true
    in
    if told_now then Skipped.set_told log t

(* DIG-944: at most one repositories notice is open, and its title counts what waits now. The newest
   open one is kept, its count revised in place and never New again; any other is settled as
   resolved, so notices raised one per scan before DIG-944 collapse into one on the first pass. A
   scan finding repositories not told before settles it too, and raises one New again. *)
let open_repositories (log : Log.t) =
  Log.rows log
    "SELECT id, title, detail FROM ui_items WHERE kind = 'notice' AND voice = \
     'node' AND subject = ? AND done IS NULL ORDER BY created_at DESC, rowid \
     DESC"
    [ Log.s repositories_subject ]
  |> List.filter_map (function
    | [| id; title; detail |] ->
        Some (Log.text id, Log.text title, Log.text_opt detail)
    | _ -> None)

let settle_repositories (log : Log.t) ~now ids =
  List.iter
    (fun id ->
      Store.Items.settle log ~read:true id ~why:"resolved"
        ~at:(Time_fmt.of_unix now))
    ids

let sync_repositories (node : Node.t) ~now =
  let log = node.log in
  match (open_repositories log, undecided_repositories log) with
  | [], _ | _, (None | Some 0) -> ()
  | (id, title', detail) :: rest, Some n ->
      let title = repositories_title n in
      (if title <> title' then
         let detail =
           match detail with
           | Some d when d <> "" -> d
           | _ ->
               Option.value
                 (Item.notice_instruction repositories_subject)
                 ~default:""
         in
         Store.Items.revise log id ~title ~detail ~fresh:false);
      settle_repositories log ~now (List.map (fun (id, _, _) -> id) rest)

(* ISS-85467: the streak's notice says the newest failure. While a problem in reading is open its
   words follow the newest report, revised in place and never New again; once none is open the
   streak is over, and the next failure raises a notice of its own. *)
let sync_agent_failed (node : Node.t) =
  let log = node.log in
  let ps = reading_problems log in
  if ps = [] then Log.unset_config log k_agent_failed
  else
    Option.iter
      (fun detail ->
        Log.rows log
          "SELECT id, detail FROM ui_items WHERE kind = 'notice' AND voice = \
           'node' AND subject = ? AND done IS NULL"
          [ Log.s agent_failed_subject ]
        |> List.iter (function
          | [| id; d |] when Log.text d <> detail ->
              Store.Items.revise log (Log.text id) ~title:agent_failed_title
                ~detail ~fresh:false
          | _ -> ()))
      (agent_failed_detail ps)

(* ISS-88004: one Send <guest>'s invite notice for every invite the admins signed that is still to
   be sent (Invite_notice), raised once. One whose invite the guest joined, was revoked or ran out
   settles by itself, as resolved; one the admin marked sent stays settled and is never raised
   again. *)
let sync_send_invites (node : Node.t) ~now =
  let module N = Invite_notice in
  let log = node.log in
  match Digestif_invite.Host_watch.load node.dir with
  | Error e ->
      Printf.eprintf "%s the %s notices: %s\n" (Time_fmt.now ()) N.subject e
  | Ok ledger ->
      let due = N.due ledger ~now:(Option.get (Ptime.of_float_s now)) in
      let is_due key =
        List.exists
          (fun (r : Digestif_invite.Host_watch.record) -> r.invite_key = key)
          due
      in
      List.iter
        (fun (id, key) ->
          if not (Option.fold ~none:false ~some:is_due key) then
            Store.Items.settle log ~read:true id ~why:"resolved"
              ~at:(Time_fmt.of_unix now))
        (N.open_notices log);
      let c = Api.ctx_of node in
      List.iter
        (fun (r : Digestif_invite.Host_watch.record) ->
          if not (N.told log r.invite_key) then
            match
              Api.Inbox.raise_notice c ~subject:N.subject ~title:(N.title r)
                ~detail:(N.detail r) ()
            with
            | Ok id -> N.record log ~id ~invite_key:r.invite_key
            | Error e ->
                Printf.eprintf "%s the %s notice: %s\n" (Time_fmt.now ())
                  N.subject e)
        due

(* Clear the notices whose cause is gone, then raise every notice not raised yet, each recorded as
   told once it is in the Inbox, with what it told of. Run on every pass and again inside the
   digest's own transaction, so a notice is New on the day it happens, a digest never misses one,
   and none outlives its cause by more than a pass. *)
let raise_notices (node : Node.t) ~now =
  clear_notices node ~now;
  sync_skipped node ~now;
  sync_repositories node ~now;
  sync_agent_failed node;
  sync_send_invites node ~now;
  let c = Api.ctx_of node in
  List.iter
    (fun (subject, (l : line)) ->
      let detail =
        if subject = agent_failed_subject then
          agent_failed_detail (reading_problems node.log)
        else if subject = "could_not_run" then
          could_not_run_detail node.log l.about
        else if subject = mail_stopped_subject then
          Some (Digestif_daily.Mail_stopped.relay_detail l.about)
        else Item.notice_instruction subject
      in
      match Api.Inbox.raise_notice c ~subject ~title:l.text ?detail () with
      | Ok id ->
          if subject = repositories_subject then
            settle_repositories node.log ~now
              (List.filter_map
                 (fun (o, _, _) -> if o = id then None else Some o)
                 (open_repositories node.log));
          Store.set_config node.log (k_about id) l.about;
          l.tell ()
      | Error e ->
          Printf.eprintf "%s digest: the %s notice: %s\n" (Time_fmt.now ())
            subject e)
    (notices node.log ~now
    @
    match invites_halted node with
    | Some l -> [ ("invites_halted", l) ]
    | None -> [])

(* ISS-51009 (docs/design.md, Suggesting a change to the note prompt): a suggestion this member
   judges, told once when it arrives; each of its rounds, told once when every judge has picked in
   it; and the circle's live prompt changing, told to every member once. Each says only what the
   circle's own messages already say. *)
let k_suggestion hash = "digest_told_suggestion:" ^ hash
let k_round hash = "digest_told_suggestion_round:" ^ hash
let k_live = "digest_told_live_prompt"

let suggestion_lines (node : Node.t) =
  let log = node.log in
  let c = Api.ctx_of node in
  let module P = Api.Prompts in
  let module S = Suggestions in
  match Api.self_identity c with
  | None -> []
  | Some me ->
      let judged = P.all c in
      let name id = if id = me then "you" else P.name_of c id in
      let quoted (j : S.judged) = "\"" ^ j.s.change ^ "\"" in
      let arrivals =
        List.filter_map
          (fun (j : S.judged) ->
            if
              j.status = S.Judging && S.judges_ j ~me && j.s.author <> me
              && Store.config log (k_suggestion j.s.hash) = None
            then
              Some
                {
                  text =
                    Printf.sprintf
                      "%s suggested a change to the nightly note prompt: %s. \
                       You judge it: %s."
                      (P.name_of c j.s.author) j.s.change
                      (match S.running judged ~me with
                      | Some r when r.s.hash = j.s.hash ->
                          "your notes come in two versions until it is decided"
                      | _ ->
                          "it waits for the suggestion you judge now to be \
                           decided");
                  about = "";
                  tell =
                    (fun () ->
                      Store.set_config log (k_suggestion j.s.hash) "told");
                }
            else None)
          judged
      in
      let rounds =
        List.concat_map
          (fun (j : S.judged) ->
            if not (S.judges_ j ~me) then []
            else
              let told =
                Option.value
                  (Option.bind
                     (Store.config log (k_round j.s.hash))
                     int_of_string_opt)
                  ~default:0
              in
              List.filter_map
                (fun (r : S.round) ->
                  match r.result with
                  | Some result when r.number > told ->
                      let picks =
                        String.concat ", "
                          (List.map
                             (fun (who, p, _) ->
                               Printf.sprintf "%s picked the %s version"
                                 (name who)
                                 (match p with
                                 | S.Suggested -> "suggested"
                                 | S.Current -> "current"))
                             r.picks)
                      in
                      let outcome =
                        match result with
                        | S.Adopted ->
                            "Adopted: it is the circle's nightly note prompt."
                        | S.Not_adopted ->
                            "Not adopted: the suggestion is closed."
                        | S.Split ->
                            "Split: both versions again with your next note."
                      in
                      Some
                        {
                          text =
                            Printf.sprintf
                              "The note prompt suggestion %s: %s. %s" (quoted j)
                              picks outcome;
                          about = "";
                          tell =
                            (fun () ->
                              Store.set_config log (k_round j.s.hash)
                                (string_of_int r.number));
                        }
                  | _ -> None)
                j.rounds)
          judged
      in
      let live =
        match P.live c judged with
        | Some l when Store.config log k_live <> Some l.l_suggestion ->
            [
              {
                text =
                  Printf.sprintf
                    "The circle's nightly note prompt changed: %s suggestion \
                     \"%s\" was adopted. Your notes are written with it from \
                     now on."
                    (if l.l_author = me then "your"
                     else P.name_of c l.l_author ^ "'s")
                    l.l_change;
                about = "";
                tell = (fun () -> Store.set_config log k_live l.l_suggestion);
              };
            ]
        | _ -> []
      in
      arrivals @ rounds @ live

(* The relay lines (docs/releases.md, Relay releases): what this node deployed to the relay it
   operates or why it rolled back (Relay_deploy.Deploy), a deploy token held for a relay another
   member operates (Relay_deploy.Operate), and a relay left behind (Relay_deploy.Lag).
   Each module keeps what it has told. *)
let relay_lines (node : Node.t) ~now =
  List.map
    (fun (l : Digestif_relay_deploy.Line.t) ->
      { text = l.text; tell = l.tell; about = "" })
    (Digestif_relay_deploy.Deploy.digest_lines node ~now
    @ Digestif_relay_deploy.Operate.digest_lines node ~now
    @ Digestif_relay_deploy.Lag.digest_lines node ~now)

(* A rollback the deploy pass could not finish (Relay_deploy.Deploy.lead_lines) leads the
   section, on every digest until the relay answers a version the node knows. *)
let lead_lines (node : Node.t) ~now =
  List.map
    (fun (l : Digestif_relay_deploy.Line.t) ->
      { text = l.text; tell = l.tell; about = "" })
    (Digestif_relay_deploy.Deploy.lead_lines node ~now)

(* Where the member opens an item on this machine. *)
let page (node : Node.t) id =
  Option.value (Server.url node) ~default:"http://127.0.0.1" ^ "/inbox/" ^ id

(* Where the member reads a message on this machine, the Feed's page of it; None until the UI has
   answered somewhere, since a guessed port links to nothing. ISS-78222 *)
let message (node : Node.t) =
  Option.map (fun base hash -> base ^ "/feed/" ^ hash) (Server.url node)

(* Where the member answers an Inbox item on this machine, for an entry the digest carries without
   its answer links; None until the UI has answered somewhere, as [message]. DIG-746 *)
let item_page (node : Node.t) =
  Option.map (fun base id -> base ^ "/inbox/" ^ id) (Server.url node)

(* The digest's hook (Daily_digest.machine), run inside the digest's transaction: this machine's
   stage, its lines, the Inbox part and Your agent did. *)
let machine (node : Node.t) ~now : Digestif_daily.Daily_digest.machine =
  let log = node.log in
  raise_notices node ~now;
  let ls =
    lead_lines node ~now @ suggestion_lines node @ relay_lines node ~now
  in
  let c = Api.ctx_of node in
  let inbox = Api.Inbox.digest_entries c ~page:(page node) in
  {
    paused = Store.Pause.paused log;
    lines = List.map (fun l -> l.text) ls;
    inbox;
    agent_did =
      Api.Inbox.agent_did c
        ~since:(Log.get_config log Digestif_daily.Daily_digest.k_last_at)
      |> List.map (fun (line, path) ->
          (line, Option.map (fun base -> base ^ path) (Server.url node)));
    message = message node;
    page = item_page node;
    told = (fun () -> List.iter (fun l -> l.tell ()) ls);
  }
