(* Behaviors (design.md, The agent is spawned, not embedded; docs/behaviors.md). The node holds no
   intelligence: the nightly note and the read loop are executables it spawns, the way a coding
   harness runs hooks. `digestif run` spawns the nightly behavior, the note's work run, on the
   first pass at or after the member's Note time, any time of day in their time zone, until a run
   handles that local date (a failed run is tried again on the next pass, up to three runs a date),
   so a laptop that was closed at Note time runs it when it next wakes, but never for a Note time
   that passed before the behavior was set up; and the read behavior after a pass whose sync
   stored something new. A behavior is handed a JSON context on stdin (the data directory, the local
   API address with a session for it, the chosen sources with where each starts, and the local
   date), writes its output to a
   log beside the node's, and hands its results back through the local API or `digestif note` and
   `digestif tick`. The session ends when the behavior exits, and a behavior that outlives its
   deadline, counted in time the machine is awake, is ended. *)

open Digestif_core
module Gen = Ai_digestif_digestif_node

(* [Check] is the member's edit of a note: both checks over each edited version, and Learnings
   updated from its diff (DES-37265, Approve and Edit). It is the nightly behavior's program, run
   with DIGESTIF_HOOK=check, since the checks are the note's own. [Revise] is the nightly
   behavior's program too, run with DIGESTIF_HOOK=revise while today's note waits and a command
   source it could not read may still read (DIG-133, Store.Revise). *)
type hook = Nightly | Read | Check | Revise

let hooks =
  [ (Nightly, "nightly"); (Read, "read"); (Check, "check"); (Revise, "revise") ]

let hook_name h = List.assoc h hooks

(* The hooks a member sets a program for; the check and revise hooks run the nightly's. *)
let settable = List.filter (fun (h, _) -> h <> Check && h <> Revise) hooks

let hook_of_name n =
  List.find_map (fun (h, s) -> if s = n then Some h else None) hooks

(* The version of the context a behavior is handed; docs/behaviors.md says what each one holds. *)
let interface = 0

let settable_name h =
  hook_name (match h with Check | Revise -> Nightly | Nightly | Read -> h)

let k_exe h = Store.k_behavior (settable_name h)
let k_unset h = Store.k_behavior_unset (settable_name h)
let k_last_date = Store.k_nightly_last_date

(* How long a run may take before the node ends it, and how long after SIGTERM before SIGKILL. The
   run's time is awake time: the node adds up the time between reaps, and a gap longer than
   [sleep_gap] is the machine asleep (the watch thread polls every [poll_every] seconds, whatever a
   pass is doing), a pause the run is not charged for. A wall clock would read a laptop shut mid-run as a run past its deadline. *)
let timeout = function Nightly | Revise -> 1800.0 | Read | Check -> 900.0
let grace = 30.0
let sleep_gap = 60.0

(* How often the watch thread looks at the running behaviors: the most an exit's recorded time can
   be late by. *)
let poll_every = 1.0

(* A nightly run that does not exit 0 is tried again on the next pass, and the local date is over
   after this many failed runs. *)
let max_tries = 3
let k_failures = Store.k_nightly_failures
let executable (log : Log.t) h = Log.get_config log (k_exe h)

let set_executable (log : Log.t) h path =
  Result.map
    (fun () ->
      Log.set_config log (k_exe h) (Sources.untilde path);
      Log.unset_config log (k_unset h))
    (Sources.check_program [ path ])

let unset_executable (log : Log.t) h =
  Log.unset_config log (k_exe h);
  Log.set_config log (k_unset h) (Time_fmt.now ())

(* The launcher a release carries for each settable hook (behaviors/README.md): a shell script that
   runs the hook's .ts with the release's own Node.js. *)
let launcher = function
  | Nightly | Check | Revise -> "bin/nightly-hook"
  | Read -> "bin/read-hook"

(* The hook's launcher in the current release, by the current link, so the path follows every
   release (Layout.hook_path). *)
let release_launcher ~dir h =
  Filename.concat
    (Digestif_update.Layout.behaviors_in
       (Digestif_update.Layout.current_link dir))
    (launcher h)

(* ISS-65250: a hook with no program set is set to the current release's launcher, unless the member
   unset it. Answers what it did, for the log: None when nothing was owed, Ok the path set, or Error
   why it could not be set. *)
let install ~dir (log : Log.t) h =
  if executable log h <> None || Log.get_config log (k_unset h) <> None then
    None
  else
    let path = release_launcher ~dir h in
    Some (Result.map (fun () -> path) (set_executable log h path))

(* The member's Note time as hours and minutes; the saved one, else Settings' default. *)
let note_time (log : Log.t) =
  match String.split_on_char ':' (Store.Settings.note_time log) with
  | [ h; m ] -> (int_of_string h, int_of_string m)
  | _ -> assert false

let local_date = Digestif_daily.Daily_digest.local_date
let last_date (log : Log.t) = Log.get_config log k_last_date

(* Today's slot: Note time on [now]'s local date, in the machine's zone. *)
let slot ~note_time:(hour, minute) ~now =
  let g = Unix.localtime now in
  fst (Unix.mktime { g with tm_hour = hour; tm_min = minute; tm_sec = 0 })

(* Due at or after today's slot on a local date it has not run on, when the nightly was armed (a
   behavior set and a source chosen) by the slot. A slot that passed before then is not owed: a
   member who sets the behavior up at 10 pm gets their first note at the next slot, not at once. A
   laptop that was closed at the slot runs it when it next wakes. *)
let nightly_due_at ~note_time ~last_date ~armed_since ~now =
  let at = slot ~note_time ~now in
  now >= at && armed_since <= at
  && match last_date with Some d -> d < local_date now | None -> true

let chosen_sources (log : Log.t) =
  List.filter (fun (s : Store.source) -> s.selected) (Store.sources log)

(* Every record key the chosen sources stand for. *)
let record_keys (log : Log.t) sources =
  List.concat_map
    (fun (s : Store.source) ->
      if s.kind = "git" then
        List.map
          (fun (r : Sources.repository) ->
            Store.Record.repository_key r.repo_id)
          (Sources.repositories log s)
        @ List.map Store.Record.author_key
            (Option.value (Sources.authors log) ~default:[])
      else [ Store.Record.source_key s.id ])
    sources

(* A source's start in the context: [start] (null for the first note's reach), and for a
   recorded point [recorded] true with a repository's [sha]. *)
let start_fields ?found_at (log : Log.t) ~now key :
    (string * Yojson.Safe.t) list =
  let found_ms =
    Option.bind found_at (fun t ->
        Option.map (fun s -> int_of_float (s *. 1000.)) (Time_fmt.to_unix t))
  in
  let st =
    Store.Record.start log ?found_ms ~now_ms:(int_of_float (now *. 1000.)) key
  in
  [
    ( "start",
      match st.start_ms with
      | Some ms -> `String (Time_fmt.of_unix (float_of_int ms /. 1000.))
      | None -> `Null );
    ("recorded", `Bool st.recorded);
  ]
  @ match st.start_sha with Some sha -> [ ("sha", `String sha) ] | None -> []

let source_record_fields (log : Log.t) ~now (s : Store.source) =
  let strings l = `List (List.map (fun s -> `String s) l) in
  if s.kind = "git" then
    let repos = Sources.repositories log s in
    [
      ( "paths",
        strings
          (List.concat_map (fun (r : Sources.repository) -> r.repo_paths) repos)
      );
      ( "repositories",
        `List
          (List.map
             (fun (r : Sources.repository) ->
               `Assoc
                 ([
                    ("id", `String r.repo_id);
                    ("name", `String r.repo_name);
                    ("paths", strings r.repo_paths);
                  ]
                 @ start_fields ?found_at:r.repo_found_at log ~now
                     (Store.Record.repository_key r.repo_id)))
             repos) );
      ( "authors",
        match Sources.authors log with
        | None -> `Null
        | Some emails ->
            `List
              (List.map
                 (fun e ->
                   `Assoc
                     (("email", `String e)
                     :: start_fields log ~now (Store.Record.author_key e)))
                 emails) );
    ]
  else
    ("paths", strings (List.map Sources.untilde s.paths))
    ::
    (if s.kind = "claude_code" then
       [
         ( "folders",
           strings
             (List.map Sources.untilde
                (Sources.session_folders ~paths:s.paths log)) );
       ]
     else [])
    @ start_fields log ~now (Store.Record.source_key s.id)

let k_armed_since = "behavior_nightly_armed_since"

(* Dates every chosen source the record has not seen approved yet: once a pass. *)
let observe_record (log : Log.t) ~now =
  Store.Record.observe log
    ~now_ms:(int_of_float (now *. 1000.))
    (record_keys log (chosen_sources log))

(* When the nightly was first seen armed, recorded the first time the schedule is asked while it
   is, and forgotten when it is not: a member who chose no sources reads and answers only, so
   there is no note to write. *)
let armed_since (log : Log.t) ~now =
  if executable log Nightly <> None && chosen_sources log <> [] then (
    match
      Option.bind (Log.get_config log k_armed_since) float_of_string_opt
    with
    | Some t -> Some t
    | None ->
        Log.set_config log k_armed_since (Printf.sprintf "%.0f" now);
        Some now)
  else begin
    Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k_armed_since ];
    None
  end

(* The first note is owed at any time of the local date the setup chat started it, until a run
   handles that date or the note is handed over: starting it reopened the nightly
   (Store.Setup.start_first_note), so a run the node's stopping ended is run again by the node's
   next pass, and a failed one is tried again up to [max_tries], like any nightly. ISS-48141 *)
let first_note_due (log : Log.t) ~now =
  Store.Notes.pending log <> None
  && (match
        Option.bind (Store.Setup.first_note_started log) Time_fmt.to_unix
      with
    | Some started -> local_date started = local_date now
    | None -> false)
  && match last_date log with Some d -> d < local_date now | None -> true

let nightly_due (log : Log.t) ~now =
  match armed_since log ~now with
  | None -> false
  | Some armed_since ->
      observe_record log ~now;
      first_note_due log ~now
      || nightly_due_at ~note_time:(note_time log) ~last_date:(last_date log)
           ~armed_since ~now

type api = { url : string; session : string }

(* The edits a check run is handed: each version's submitted words, or its checked text once only
   its Learnings update is owed, and the text of the version the member edited, which the diff is
   read against. *)
let edits_json (log : Log.t) (vs : Store.Notes.version list) : Yojson.Safe.t =
  let s = function Some t -> `String t | None -> `Null in
  `List
    (List.map
       (fun (v : Store.Notes.version) ->
         let edited =
           Option.bind v.edited_version_id (Store.Notes.version log)
         in
         `Assoc
           [
             ("id", `String v.v_id);
             ("note_id", `String v.v_note);
             ("voice", `String v.v_voice);
             ("text", s (if Store.Notes.passed v then v.v_text else v.submitted));
             ("checked", `Bool (Store.Notes.passed v));
             ("edited_text", s (Option.bind edited (fun e -> e.v_text)));
           ])
       vs)

let context ?log ?(edits = `Null) ?drafts ?(retries = []) ?(work = []) ?revise
    ~hook ~dir ~digestif ~api ~sources ~now ~deadline () : Yojson.Safe.t =
  let strings l = `List (List.map (fun s -> `String s) l) in
  let record_fields (s : Store.source) =
    match log with
    | Some log -> source_record_fields log ~now s
    | None -> [ ("paths", strings (List.map Sources.untilde s.paths)) ]
  in
  `Assoc
    ((if hook = Check then [ ("edits", edits) ] else [])
    (* ISS-83154: the notes the member asked a draft reply to, and whether the run also reads
       the circle, which it does only when a pass found something to read. *)
    @ (match drafts with
      | Some (hashes, read) ->
          [ ("draft_replies", strings hashes); ("read_circle", `Bool read) ]
      | None -> [])
    (* DIG-825: the presses of Try again on a "Could not file" notice, each (request, item id, hash of
       the note the notice is about), the way draft_replies arrives; listed only when there is one. *)
    @ (match retries with
      | [] -> []
      | l ->
          [
            ( "filing_retries",
              `List
                (List.map
                   (fun (request, item, hash) ->
                     `Assoc
                       [
                         ("request", `Int request);
                         ("item", `String item);
                         ("hash", `String hash);
                       ])
                   l) );
          ])
    (* DIG-851: the filed links whose work the run reads where it stands, once a day. *)
    @ (if work = [] then [] else [ ("work_links", strings work) ])
    (* DIG-133: the waiting note a revise run may hand a revised version to, and the command
       sources whose failure it waits on. *)
    @ (match revise with
      | Some (note_id, labels) ->
          [
            ( "revise",
              `Assoc
                [ ("note_id", `String note_id); ("sources", strings labels) ] );
          ]
      | None -> [])
    @ [
        ("interface", `Int interface);
        ("hook", `String (hook_name hook));
        ("local_date", `String (local_date now));
        ("data_dir", `String dir);
        ("digestif", `String digestif);
        ( "api",
          match api with
          | None -> `Null
          | Some a ->
              `Assoc
                [
                  ("url", `String a.url);
                  ( "headers",
                    `Assoc
                      [
                        ( "Cookie",
                          `String
                            (Local_session.cookie_name_of (Some a.url)
                            ^ "=" ^ a.session) );
                        ("Digestif-Local", `String "1");
                      ] );
                ] );
        ( "sources",
          `List
            (List.map
               (fun (s : Store.source) ->
                 `Assoc
                   ([
                      ("id", `String s.id);
                      ("kind", `String s.kind);
                      ("label", `String s.label);
                    ]
                   @ record_fields s
                   @ [ ("yields", strings s.yields) ]))
               sources) );
        ( "first_note",
          `Bool
            (match log with
            | Some log -> Store.Record.first_note log
            | None -> true) );
        ("deadline", `String (Time_fmt.of_unix deadline));
      ])

type running = {
  hook : hook;
  pid : int;
  started : float;
  date : string;  (** the local date it was handed *)
  session : string option;
  mutable awake : float;  (** seconds run while the machine was awake *)
  mutable seen : float;  (** when it was last reaped *)
  mutable terminated : float option;
  mutable exited : (string * float) option;
      (** how it ended and when a poll saw it: settled by the next reap *)
}

type t = {
  node : Node.t;
  digestif : string;
  api_url : string option;
  scan : now:float -> Log.t -> unit;
      (** the scan a work run starts with (Machine_scan.work_run_scan) *)
  mutable running : running list;
  lock : Mutex.t;
      (** guards [running]: the watch thread polls it while a pass spawns *)
}

let create ~digestif ?api_url
    ?(scan =
      fun ~now log ->
        match Machine_scan.work_run_scan ~now log with
        | Some r ->
            Printf.printf "%s scan: before the work run, %s\n%!"
              (Time_fmt.now ()) (Machine_scan.summary r)
        | None -> ()) node =
  { node; digestif; api_url; scan; running = []; lock = Mutex.create () }

let locked t f = Mutex.protect t.lock f

let is_running t h =
  locked t (fun () -> List.exists (fun r -> r.hook = h) t.running)

let busy t = locked t (fun () -> t.running <> [])
let dir t = Filename.concat t.node.dir "behaviors"

(* Which runs a node has in flight is this process's memory, and the machine's service runs a node
   per circle folder, each a process of its own. So each process keeps the pids of its running
   behaviors in [running.<its pid>] under the node's behaviors directory, rewritten as the list
   changes and removed once it is empty, and [running_at] reads them from any process: what
   decides to end the whole service (the reload of its job) asks it of every node first. A file a
   process left behind names pids that have ended, which read as idle. DIG-717 *)
let running_prefix = "running."

let record_running t =
  let path =
    Filename.concat (dir t) (running_prefix ^ string_of_int (Unix.getpid ()))
  in
  try
    match t.running with
    | [] -> ( try Sys.remove path with Sys_error _ -> ())
    | l ->
        Fs.mkdir_p (dir t);
        Fs.write_atomic ~fsync:ignore path
          (String.concat "" (List.map (fun r -> string_of_int r.pid ^ "\n") l))
  with Sys_error _ | Unix.Unix_error _ -> ()

let alive pid =
  match Unix.kill pid 0 with
  | () -> true
  | exception Unix.Unix_error (Unix.EPERM, _, _) -> true
  | exception Unix.Unix_error _ -> false

(* A pass about to spawn says so first, in [starting.<its pid>] (its own pid, alive while it is
   there), so a run between its process starting and [record_running] still reads as in flight. *)
let starting_prefix = "starting."

let marker_pid ~prefix f =
  if String.starts_with ~prefix f then
    int_of_string_opt
      (String.sub f (String.length prefix)
         (String.length f - String.length prefix))
  else None

(* Whether the markers [files] names, a listing of the behaviors directory [d] taken earlier, show a
   run in flight. A [starting.<pid>] marker is judged by the pid its name carries, never by opening
   it: the pass removes it only once every run it spawned is in [running.<pid>], a file a listing
   taken before that write does not name, so a starting marker gone by the time it is opened
   still reads as in flight while its process lives. A [running.<pid>] marker is judged by the
   pids it holds; one gone is a list that emptied. DIG-780 *)
let running_in d files =
  let pids f =
    match
      In_channel.with_open_bin (Filename.concat d f) In_channel.input_all
    with
    | s -> String.split_on_char '\n' s |> List.filter_map int_of_string_opt
    | exception Sys_error _ -> []
  in
  Array.exists
    (fun f ->
      match marker_pid ~prefix:starting_prefix f with
      | Some pid -> alive pid
      | None ->
          Option.is_some (marker_pid ~prefix:running_prefix f)
          && List.exists alive (pids f))
    files

let running_at node_dir =
  let d = Filename.concat node_dir "behaviors" in
  match Sys.readdir d with
  | files -> running_in d files
  | exception Sys_error _ -> false

(* A snapshot of [running_at] does not keep a run from starting after it, and every circle
   folder's node passes on its own. So the reload of the machine's job holds the nodes first: it
   writes [reload-hold], naming its pid, into each node's behaviors directory ([hold]), and only
   then reads [running_at]. A pass writes its [starting.<pid>] marker first and only then reads the
   hold ([held]), spawning nothing while one stands. Each writes before it reads the other's file,
   so the reload sees the pass's marker or the pass sees the hold, never neither. A hold stands
   while the process that wrote it is alive and for [hold_ttl] at most, so a reload that never ends
   its process does not stop the node's behaviors for good; one that does not go ahead is
   [release]d. DIG-757 *)
let hold_name = "reload-hold"
let hold_ttl = 300.

let hold_path node_dir =
  Filename.concat node_dir (Filename.concat "behaviors" hold_name)

let hold node_dirs =
  let line = string_of_int (Unix.getpid ()) ^ "\n" in
  List.for_all
    (fun d ->
      try
        Fs.mkdir_p (Filename.concat d "behaviors");
        Fs.write_atomic ~fsync:ignore (hold_path d) line;
        true
      with Sys_error _ | Unix.Unix_error _ -> false)
    node_dirs

let hold_pid path =
  match In_channel.with_open_bin path In_channel.input_all with
  | s -> int_of_string_opt (String.trim s)
  | exception Sys_error _ -> None

let release node_dirs =
  List.iter
    (fun d ->
      let p = hold_path d in
      if hold_pid p = Some (Unix.getpid ()) then
        try Sys.remove p with Sys_error _ -> ())
    node_dirs

let held ?(now = Unix.gettimeofday ()) node_dir =
  let p = hold_path node_dir in
  match (hold_pid p, Unix.stat p) with
  | Some pid, st -> alive pid && now -. st.Unix.st_mtime < hold_ttl
  | None, _ -> false
  | exception Unix.Unix_error _ -> false

let log_path t h = Filename.concat (dir t) (hook_name h ^ ".log")

let environment t h =
  let ours = [ "DIGESTIF_HOME"; "DIGESTIF_HOOK" ] in
  let inherited =
    Unix.environment () |> Array.to_list
    |> List.filter (fun kv ->
        match String.index_opt kv '=' with
        | Some i -> not (List.mem (String.sub kv 0 i) ours)
        | None -> true)
  in
  Array.of_list
    (inherited
    @ [ "DIGESTIF_HOME=" ^ t.node.dir; "DIGESTIF_HOOK=" ^ hook_name h ])

let say t h fmt =
  Printf.ksprintf
    (fun line ->
      Out_channel.with_open_gen [ Open_append; Open_creat; Open_wronly ]
        0o600 (log_path t h) (fun oc ->
          Printf.fprintf oc "%s digestif: %s\n" (Time_fmt.now ()) line))
    fmt

(* Spawn [h]: its context on stdin through a file unlinked once the child holds it, stdout and stderr
   appended to behaviors/<hook>.log. *)
let spawn ?(now = Unix.gettimeofday ()) ?(read_circle = true) ?revise t h =
  match executable t.node.log h with
  | None -> Error (hook_name h ^ ": no behavior is set")
  | Some _ when is_running t h -> Error (hook_name h ^ ": already running")
  | Some exe -> (
      (* A checkout's behaviors/ path runs from the current release (docs/releases.md). *)
      let exe = Digestif_update.Layout.hook_path ~dir:t.node.dir exe in
      Fs.mkdir_p (dir t);
      let deadline = now +. timeout h in
      let session =
        Option.map (fun _ -> Store.new_session t.node.log) t.api_url
      in
      let api =
        match (t.api_url, session) with
        | Some url, Some session -> Some { url; session }
        | _ -> None
      in
      (* ISS-42314: a work run scans the machine before its record is read, so the sources it is
         handed hold every repository found since the last pass, each stored by its
         organization's choice. *)
      if h = Nightly then begin
        let started = Unix.gettimeofday () in
        t.scan ~now t.node.log;
        (* ISS-48149: the run waits on its scan, so its log says for how long. *)
        say t h "scanned the machine in %.1fs" (Unix.gettimeofday () -. started)
      end;
      let edits =
        if h = Check then begin
          let due = Store.Notes.due t.node.log ~now in
          Store.Notes.handed t.node.log
            (List.map (fun (v : Store.Notes.version) -> v.v_id) due)
            ~now;
          edits_json t.node.log due
        end
        else `Null
      in
      let drafts =
        if h = Read then
          Some
            ( Store.Reviews.hand_drafts t.node.log ~at:(Time_fmt.of_unix now),
              read_circle )
        else None
      in
      (* DIG-825: each press of Try again is handed to a read run once, with the note its notice is
         about; one whose notice is gone is handed to none and settles failed when the run ends. *)
      let retries =
        if h = Read then
          List.filter_map
            (fun (p : Store.Retries.press) ->
              match Store.Items.find t.node.log ~now p.p_item with
              | Some (r : Store.Items.row) ->
                  Option.map (fun hash -> (p.p_id, p.p_item, hash)) r.item.about
              | None -> None)
            (Store.Retries.hand t.node.log ~at:(Time_fmt.of_unix now))
        else []
      in
      let work =
        match (h, Log.get_config t.node.log Node.k_identity) with
        | Read, Some me when Store.Stages.active t.node.log ->
            Store.Work.hand t.node.log ~me ~now
        | _ -> []
      in
      let ctx =
        context ~log:t.node.log ~edits ?drafts ~retries ~work ?revise ~hook:h
          ~dir:t.node.dir ~digestif:t.digestif ~api
          ~sources:(chosen_sources t.node.log)
          ~now ~deadline ()
      in
      let ctx_path = Filename.concat (dir t) (hook_name h ^ ".context.json") in
      let end_session () = Option.iter (Store.end_session t.node.log) session in
      try
        Out_channel.with_open_gen [ Open_trunc; Open_creat; Open_wronly ]
          0o600 ctx_path (fun oc -> Yojson.Safe.to_channel oc ctx);
        let stdin = Unix.openfile ctx_path [ O_RDONLY; O_CLOEXEC ] 0 in
        Sys.remove ctx_path;
        let out =
          Unix.openfile (log_path t h)
            [ O_WRONLY; O_APPEND; O_CREAT; O_CLOEXEC ]
            0o600
        in
        say t h "spawn %s" exe;
        let pid =
          Fun.protect
            ~finally:(fun () -> List.iter Unix.close [ stdin; out ])
            (fun () ->
              Unix.create_process_env exe [| exe |] (environment t h) stdin out
                out)
        in
        let r =
          {
            hook = h;
            pid;
            started = now;
            date = local_date now;
            session;
            awake = 0.;
            seen = now;
            terminated = None;
            exited = None;
          }
        in
        locked t (fun () ->
            t.running <- r :: t.running;
            record_running t);
        if h = Nightly then Store.set_nightly_running t.node.log pid;
        Ok pid
      with
      | Unix.Unix_error (e, _, _) ->
          end_session ();
          (try Sys.remove ctx_path with Sys_error _ -> ());
          Error (Printf.sprintf "%s: %s" exe (Unix.error_message e))
      | Sys_error e ->
          end_session ();
          Error e)

type finished = { f_hook : hook; status : string; seconds : float }

(* OCaml's signal numbers are its own negative constants, so the two the node sends are named. *)
let signal_name s =
  if s = Sys.sigterm then "SIGTERM"
  else if s = Sys.sigkill then "SIGKILL"
  else Printf.sprintf "signal %d" s

(* The exit status of a read run that read and recorded its batch and left messages past it for the
   next run (docs/behaviors.md, Output, exit and the deadline): a success, after which the read is
   due again on the next pass. The hook stops saying so once its day's budget is spent. DIG-294 *)
let read_left_more = "exited 3"

(* The exit status of a nightly run its agent's usage limit held (docs/behaviors.md, Output, exit and
   the deadline): the date stays due and the run is no try of it, so the next pass spawns it again,
   and the behavior returns at once until the limit's reset. DIG-371 *)
let nightly_waiting = "exited 4"

(* Whether a run ended as a success: exited 0, or a read run that left more for the next. *)
let succeeded h status =
  status = "exited 0" || (h = Read && status = read_left_more)

let status_of = function
  | Unix.WEXITED c -> Printf.sprintf "exited %d" c
  | WSIGNALED s -> "killed by " ^ signal_name s
  | WSTOPPED s -> "stopped by " ^ signal_name s

(* The nightly's local date is over once a run exits 0 (it posted, had nothing to say, or spent its
   own tries) or after [max_tries] runs that did not; until then each pass tries again. Each run that
   did not exit 0 is a problem in writing the note (docs/design.md, One way a failure is reported),
   which the header of Notes shows until a note is written. *)
let failures (log : Log.t) ~date =
  match
    Option.map (String.split_on_char ' ') (Log.get_config log k_failures)
  with
  | Some [ d; n ] when d = date -> Option.value (int_of_string_opt n) ~default:0
  | _ -> 0

let date_handled (log : Log.t) date =
  match last_date log with Some d -> d >= date | None -> false

let handle_date (log : Log.t) date =
  if not (date_handled log date) then Log.set_config log k_last_date date;
  Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k_failures ]

(* The chosen command sources whose failure is an open problem, by label; with [since], only those
   a run reported at or after it. *)
let failed_commands ?since (log : Log.t) =
  let commands =
    List.filter_map
      (fun (s : Store.source) ->
        if s.kind = Store.k_command then Some s.label else None)
      (chosen_sources log)
  in
  List.filter_map
    (fun (p : Store.Problems.problem) ->
      match p.p_source with
      | Some label
        when (p.job = Gen.Problem_job.(to_string Source))
             && (p.kind = Gen.Problem_kind.(to_string Source_failed))
             && List.mem label commands
             && match since with None -> true | Some t -> p.last_seen_at >= t ->
          Some label
      | _ -> None)
    (Store.Problems.open_ log)

(* DIG-133: a run that handed over a note that waits for the member while a command source it
   could not read stays failed keeps a source retry for the note (Store.Revise). *)
let arm_revise ~now (log : Log.t) r =
  let since = Time_fmt.of_unix r.started in
  let written =
    List.find_opt
      (fun (n : Store.Notes.note) ->
        n.written_at >= since && Store.Notes.revisable log n.n_id)
      (Store.Notes.waiting log)
  in
  match written with
  | Some n when failed_commands ~since log <> [] ->
      Store.Revise.arm log ~note_id:n.n_id ~now
  | _ -> ()

(* The retry a waiting note keeps, when a revise run is due: the note and the sources it waits on.
   It ends once the hour is out, the note no longer waits as the agent wrote it, every source it
   waits on reads, or the member pauses. *)
let revise_due (log : Log.t) ~now =
  match Store.Revise.get log with
  | None -> None
  | Some r -> (
      let over =
        now >= r.until
        || (not (Store.Notes.revisable log r.note_id))
        || Store.Stages.stage log = "paused"
      in
      match if over then [] else failed_commands log with
      | [] ->
          Store.Revise.clear log;
          None
      | labels -> if now >= r.next_at then Some (r.note_id, labels) else None)

(* The nightly's own report of where it is: progress.json, in its state directory. *)
let progress_file dir = Filename.concat dir "behaviors/nightly/progress.json"

(* The step the run [started] then was in, in the member's words, from its own report; None when the
   report is an earlier run's or cannot be read. [run_step] is the pipeline's step; a behavior that
   does not write it says the note page's [step]. *)
let reported_step ~dir ~started =
  let file = progress_file dir in
  match
    if (Unix.stat file).st_mtime < started -. 1. then None
    else Some (Yojson.Safe.from_file file)
  with
  | exception
      ( Unix.Unix_error _ | Sys_error _ | Yojson.Json_error _
      | Yojson.Safe.Util.Type_error _ ) ->
      None
  | Some (`Assoc f) -> (
      let text name fields =
        match List.assoc_opt name fields with
        | Some (`String s) -> Some s
        | _ -> None
      in
      let reading () =
        match List.assoc_opt "reading" f with
        | Some (`Assoc r) -> (
            match (text "source" r, text "file" r) with
            | Some s, Some file -> Printf.sprintf "reading %s, in %s" s file
            | Some s, None -> "reading " ^ s
            | None, _ -> "reading your sources")
        | _ -> "reading your sources"
      in
      match
        Option.fold ~none:(text "step" f) ~some:Option.some (text "run_step" f)
      with
      | Some "read" -> Some (reading ())
      | Some "close questions" -> Some "closing answered questions"
      | Some "write" -> Some "writing the note"
      | Some "check" -> Some "checking the note"
      | Some "hand over" -> Some "handing the note over"
      | Some step -> (
          match Gen.Note_step.of_string step with
          | Ok Gen.Note_step.Reading -> Some (reading ())
          | Ok Gen.Note_step.Writing -> Some "writing the note"
          | Ok Gen.Note_step.Checking -> Some "checking the note"
          | Ok (Gen.Note_step.Undefined _) | Error _ -> None)
      | None -> None)
  | Some _ | None -> None

(* A run ended at its deadline, or one that stopped without saying why, in the member's words. *)
let nightly_failure ~dir r status =
  if r.terminated <> None then
    Printf.sprintf "The run was ended at its %.0f minute deadline%s."
      (timeout r.hook /. 60.)
      (match reported_step ~dir ~started:r.started with
      | Some step -> ", while " ^ step
      | None -> "")
  else Printf.sprintf "The run stopped before it finished (%s)." status

(* DIG-484: [date]'s last try has failed and it is over with no note, so the problems in writing
   open now are told (Digest_lines.could_not_run). *)
let no_note (log : Log.t) ~now =
  Store.set_config log Store.k_nightly_no_note_at (Time_fmt.of_unix now)

let writing_problem ?since (log : Log.t) =
  List.find_opt
    (fun (p : Store.Problems.problem) ->
      (p.job = Gen.Problem_job.(to_string Write_version))
      && match since with Some t -> p.last_seen_at >= t | None -> true)
    (Store.Problems.open_ log)

(* A run that exits 0 has ended its date with a note, with nothing to say (both record a tick and
   close the problem), or with a failure it reported that no other try mends, the agent signed out
   or its own tries spent. *)
let ended_without_note (log : Log.t) r =
  writing_problem log <> None
  &&
  match Store.ticks log ~limit:1 with
  | [ t ] -> t.t_at < Time_fmt.of_unix r.started
  | _ -> true

(* A date that passed with a try still owed, the machine asleep or the agent's usage limit past
   midnight, is over with no note. [k_failures] names it. *)
let close_passed_date (log : Log.t) ~now =
  match
    Option.map (String.split_on_char ' ') (Log.get_config log k_failures)
  with
  | Some (d :: _) when d < local_date now ->
      if writing_problem log <> None then no_note log ~now;
      Log.unset_config log k_failures
  | _ -> ()

let count_failures (log : Log.t) ~date n =
  Log.set_config log k_failures (Printf.sprintf "%s %d" date n)

let settle_nightly ?(now = Unix.gettimeofday ()) ~dir ~say (log : Log.t) r
    status =
  if status = "exited 0" then begin
    if (not (date_handled log r.date)) && ended_without_note log r then
      no_note log ~now;
    handle_date log r.date;
    arm_revise ~now log r
  end
  else if status = nightly_waiting then begin
    (* No try of the date, which stays owed. *)
    if not (date_handled log r.date) then
      count_failures log ~date:r.date (failures log ~date:r.date);
    say
      "the agent's usage limit holds the run; the next pass tries again, not \
       counted"
  end
  else if not (date_handled log r.date) then begin
    let n = failures log ~date:r.date + 1 in
    (* A run that said why (the agent signed out, the model down) reported it itself, except that a
       run ended at its deadline cannot tell that from the node stopping: the node says so. *)
    (match writing_problem ~since:(Time_fmt.of_unix r.started) log with
    | None ->
        ignore
          (Store.Problems.report log ~at:(Time_fmt.of_unix now)
             ~job:Gen.Problem_job.(to_string Write_version)
             ~kind:Gen.Problem_kind.(to_string Failed)
             ~detail:(nightly_failure ~dir r status)
             ())
    | Some p when r.terminated <> None ->
        Store.Problems.say log p.p_id ~detail:(nightly_failure ~dir r status)
    | Some _ -> ());
    if n >= max_tries then begin
      no_note log ~now;
      handle_date log r.date;
      say (Printf.sprintf "%d runs failed; %s is over" n r.date)
    end
    else begin
      count_failures log ~date:r.date n;
      say
        (Printf.sprintf "run %d of %d failed; the next pass tries again" n
           max_tries)
    end
  end

(* Add the time since the last reap to a run's awake time, unless the gap says the machine slept. *)
let count_awake r ~now =
  let gap = now -. r.seen in
  if gap > 0. && gap <= sleep_gap then r.awake <- r.awake +. gap;
  r.seen <- Float.max r.seen now

(* Reading the circle is a job of its own (ISS-85467). A run that reported a problem of its own while
   it ran said why it failed, the Inbox agent signed out or its answer unusable, and exits 0 so its
   batch is read again: that report stands, and only a run that reported none is a success, which
   closes the streak. A run that did not exit 0 and said nothing is a failure in the member's words,
   the way it ended. *)
let read_failure status =
  if String.starts_with ~prefix:"killed by" status then
    "The run went past its deadline and was ended."
  else Printf.sprintf "The run stopped before it finished (%s)." status

let settle_read ?(now = Unix.gettimeofday ()) (log : Log.t) r status =
  let said_why =
    let since = Time_fmt.of_unix r.started in
    List.exists
      (fun (p : Store.Problems.problem) ->
        (p.job = Gen.Problem_job.(to_string Read_circle))
        && p.last_seen_at >= since)
      (Store.Problems.open_ log)
  in
  if said_why then ()
  else if succeeded Read status then
    Store.Problems.resolve log ~job:Gen.Problem_job.(to_string Read_circle) ()
  else
    ignore
      (Store.Problems.report log ~at:(Time_fmt.of_unix now)
         ~job:Gen.Problem_job.(to_string Read_circle)
         ~kind:Gen.Problem_kind.(to_string Failed)
         ~detail:(read_failure status) ())

(* Look at every running behavior without touching the store: record the exit of one that ended,
   with the time it was seen, and end every one past its deadline. The watch thread runs it every
   [poll_every] seconds, so neither depends on when the run loop's pass returns: a pass can take
   minutes (a sync, a scan), and a run that exited during one used to be timed and settled at its
   end. DIG-119 *)
let poll ?(now = Unix.gettimeofday ()) t =
  locked t (fun () ->
      List.iter
        (fun r ->
          if r.exited = None then
            match Unix.waitpid [ WNOHANG ] r.pid with
            | 0, _ -> (
                count_awake r ~now;
                match r.terminated with
                | None when r.awake >= timeout r.hook ->
                    say t r.hook "past its deadline; ending it";
                    (try Unix.kill r.pid Sys.sigterm
                     with Unix.Unix_error _ -> ());
                    r.terminated <- Some now
                | Some at when now -. at >= grace -> (
                    try Unix.kill r.pid Sys.sigkill
                    with Unix.Unix_error _ -> ())
                | _ -> ())
            | _, st -> r.exited <- Some (status_of st, now)
            | exception Unix.Unix_error (Unix.ECHILD, _, _) ->
                r.exited <- Some ("gone", now)
            | exception Unix.Unix_error (Unix.EINTR, _, _) -> ())
        t.running)

(* Poll the running behaviors on a thread of their own until [stop] says the node is stopping. *)
let watch ?(every = poll_every) t ~stop =
  Thread.create
    (fun () ->
      while not (stop ()) do
        (try Unix.sleepf every with Unix.Unix_error (Unix.EINTR, _, _) -> ());
        poll t
      done)
    ()

(* Collect every behavior that exited, end its session, and end every one past its deadline. A run
   is timed and settled as of the poll that saw it exit. *)
let reap ?(now = Unix.gettimeofday ()) t =
  poll ~now t;
  let finished =
    locked t (fun () ->
        let finished, running =
          List.partition_map
            (fun r ->
              match r.exited with
              | Some (status, at) -> Left (r, status, at)
              | None -> Right r)
            t.running
        in
        t.running <- running;
        if finished <> [] then record_running t;
        finished)
  in
  List.map
    (fun (r, status, now) ->
      Option.iter (Store.end_session t.node.log) r.session;
      say t r.hook "%s" status;
      if r.hook = Nightly then Store.clear_nightly_running t.node.log;
      if r.hook = Nightly then
        settle_nightly ~now ~dir:t.node.dir ~say:(say t Nightly "%s") t.node.log
          r status;
      (* A revise run's retry ends once nothing is left for it (revise_due). *)
      if r.hook = Revise then ignore (revise_due t.node.log ~now);
      (* A draft reply the run was handed and did not write has failed (ISS-83154). *)
      if r.hook = Read then
        Store.Reviews.settle_drafts t.node.log ~at:(Time_fmt.of_unix now)
          ~why:
            (if succeeded Read status then "Your agent wrote no reply."
             else "The run that drafts it failed.");
      (* A press of Try again the run was handed and wrote no reply for has failed (DIG-825). *)
      if r.hook = Read then
        Store.Retries.settle t.node.log ~at:(Time_fmt.of_unix now)
          ~why:
            (if succeeded Read status then "No reply to it was recorded."
             else "The run that retries it failed.");
      if r.hook = Read then settle_read ~now t.node.log r status;
      if r.hook = Read && status = read_left_more then
        Store.Stages.set_read_more t.node.log true;
      { f_hook = r.hook; status; seconds = now -. r.started })
    finished

(* Wait for every running behavior, ending any past its deadline: for `digestif behavior run`. *)
let wait_all ?(clock = Unix.gettimeofday) t =
  let rec go acc =
    if not (busy t) then List.rev acc
    else begin
      let f = reap ~now:(clock ()) t in
      (if busy t then
         try Unix.sleepf 0.2 with Unix.Unix_error (Unix.EINTR, _, _) -> ());
      go (List.rev_append f acc)
    end
  in
  go []

(* The reading agent replies and proposes in the member's name, so it starts at Active and from
   there reads what came in while Onboarding or Paused; a status note alone never starts it. A run
   that left messages past its batch (read_left_more) makes it due again on the next pass. *)
let read_due (log : Log.t) ~own =
  Store.Stages.active log
  && (Store.Stages.read_more log || Store.Stages.unread log ~own)

(* Whether the nightly run could start on this pass, due or asked for. *)
let nightly_can_start t =
  let log = t.node.log in
  Store.Stages.stage log <> "paused"
  && Store.Notes.waiting log = []
  && executable log Nightly <> None
  && (not (is_running t Nightly))
  && not (is_running t Revise)

(* A run asked for now that can start: the node passes at once for it (the daemon's loop), and on
   nothing else the request says. A request the run cannot start for (Store.nightly_run_refusal)
   lapses at the next pass rather than firing once that clears; one waiting only on the agent's
   program or a revise run stays asked for. DIG-212 *)
let nightly_run_wanted t =
  Store.nightly_run_requested t.node.log && nightly_can_start t

(* DIG-851: whether filed work is due to be read, which starts a read run of its own. *)
let work_due (log : Log.t) ~now =
  Store.Stages.active log
  &&
  match Log.get_config log Node.k_identity with
  | Some me -> Store.Work.due log ~me ~now <> []
  | None -> false

(* What a pass of `digestif run` spawns: the nightly behavior when it is due and no note waits (a
   note is written once and waits, and while it waits note time writes nothing), the revise
   behavior when the waiting note's source retry is due (revise_due), the check behavior
   when an edit's checks or its Learnings update are due, and the read behavior when something other
   than a status note came in since it last ran, once Active ([stored] is what the pass's sync
   stored, and the log itself says what of it is unread). Nothing writes while Paused. Each runs at
   most once at a time. *)
let spawn_due ~now t =
  let log = t.node.log in
  (* A try that runs past midnight is still a try of its date. *)
  if not (is_running t Nightly) then close_passed_date log ~now;
  let requested = Store.nightly_run_requested log in
  let nightly = (requested || nightly_due log ~now) && nightly_can_start t in
  if
    nightly
    || requested
       && (is_running t Nightly || Store.nightly_run_refusal log <> None)
  then Store.clear_nightly_run log;
  (* DIG-133: while today's note waits, its source retry, one run at a time beside the nightly. *)
  let revise =
    if
      nightly || is_running t Nightly || is_running t Revise
      || executable log Revise = None
    then None
    else revise_due log ~now
  in
  let want_nightly_check =
    (if nightly then [ Nightly ] else [])
    @
    if
      executable log Check <> None
      && (not (is_running t Check))
      && Store.Notes.due log ~now <> []
    then [ Check ]
    else []
  in
  let want =
    if executable log Read <> None && not (is_running t Read) then
      if read_due log ~own:(Node.own_keys t.node) then begin
        Store.Stages.set_read_mark log (Store.Stages.newest_order log);
        Store.Stages.set_read_more log false;
        [ (Read, true) ]
      end
      else if
        Store.Reviews.drafts_waiting log
        || Store.Retries.waiting log || work_due log ~now
      then [ (Read, false) ]
      else []
    else []
  in
  let revised =
    match revise with
    | Some rv ->
        Store.Revise.tried log ~now;
        [ (Revise, spawn ~now ~revise:rv t Revise) ]
    | None -> []
  in
  List.map
    (fun (h, read_circle) -> (h, spawn ~now ~read_circle t h))
    (List.map (fun h -> (h, true)) want_nightly_check @ want)
  @ revised

(* While the reload of the machine's job holds this node ([held]), a pass spawns nothing and marks
   nothing: what is due stays due for the pass after the reload. The [starting.<pid>] marker stands
   from before the hold is read until every run it spawned is in [running.<pid>]. DIG-757 *)
let after_pass ?(now = Unix.gettimeofday ()) t ~stored:_ =
  let marker =
    Filename.concat (dir t) (starting_prefix ^ string_of_int (Unix.getpid ()))
  in
  (try
     Fs.mkdir_p (dir t);
     Fs.write_atomic ~fsync:ignore marker (string_of_int (Unix.getpid ()) ^ "\n")
   with Sys_error _ | Unix.Unix_error _ -> ());
  Fun.protect
    ~finally:(fun () -> try Sys.remove marker with Sys_error _ -> ())
    (fun () -> if held t.node.dir then [] else spawn_due ~now t)

(* The node is stopping: end every running behavior and its session. A nightly run ended here is not
   settled, so it is not a failed try and its date stays owed: the node's next pass runs it again.
   ISS-48141 *)
let stop_all t =
  let running =
    locked t (fun () ->
        let running = t.running in
        t.running <- [];
        record_running t;
        running)
  in
  List.iter
    (fun r ->
      (try Unix.kill r.pid Sys.sigterm with Unix.Unix_error _ -> ());
      Option.iter (Store.end_session t.node.log) r.session;
      if r.hook = Nightly then Store.clear_nightly_running t.node.log;
      say t r.hook "the node is stopping; ended it")
    running
