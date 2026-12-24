(* What the local UI keeps that never travels: the member's brief, rules, deny list, source choice,
   mutes, the messages refused before signing, the member's notes and their versions, and the UI's
   launch tokens and sessions. Tables beside the log in the same SQLite file; envelopes stay in Log. *)

open Digestif_core
module K = Ai_digestif_digestif_relay.Kind
module Gen = Ai_digestif_digestif_node

let schema =
  {|
CREATE TABLE IF NOT EXISTS ui_sources (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  label TEXT NOT NULL,
  paths TEXT NOT NULL,
  yields TEXT NOT NULL,
  selected INTEGER NOT NULL DEFAULT 0,
  position INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_deny (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  value TEXT NOT NULL,
  created_at TEXT NOT NULL,
  trips INTEGER NOT NULL DEFAULT 0,
  UNIQUE (kind, value)
);
CREATE INDEX IF NOT EXISTS ui_deny_created ON ui_deny (created_at, id);
CREATE TABLE IF NOT EXISTS ui_mutes (
  identity TEXT PRIMARY KEY,
  muted_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_outbox (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  voice TEXT NOT NULL,
  reply_to TEXT,
  text TEXT,
  status TEXT NOT NULL,
  refused_rule TEXT,
  created_at TEXT NOT NULL,
  posted_hash TEXT,
  held_reason TEXT
);
CREATE TABLE IF NOT EXISTS ui_ticks (
  id TEXT PRIMARY KEY,
  at TEXT NOT NULL,
  outcome TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ui_ticks_at ON ui_ticks (at);
CREATE TABLE IF NOT EXISTS ui_launch (
  token_hash TEXT PRIMARY KEY,
  expires_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_sessions (
  token_hash TEXT PRIMARY KEY,
  created_at TEXT NOT NULL
);
|}

(* Columns added after a table was first created, for a data directory that predates them. *)
let added_columns = [ ("ui_outbox", "held_reason", "TEXT") ]

let add_columns (log : Log.t) columns =
  List.iter
    (fun (table, column, ty) ->
      let present =
        Log.rows log (Printf.sprintf "PRAGMA table_info(%s)" table) []
        |> List.exists (fun r -> Array.length r > 1 && Log.text r.(1) = column)
      in
      if not present then
        Log.exec log
          (Printf.sprintf "ALTER TABLE %s ADD COLUMN %s %s" table column ty)
          [])
    columns

let init_base (log : Log.t) =
  Log.check log.db (Sqlite3.exec log.db schema);
  add_columns log added_columns

let now = Time_fmt.now
let config log key = Log.get_config log key
let set_config log key value = Log.set_config log key value
let random_id () = Hex.encode (Crypto.random 16)
let local_hash () = "sha256:" ^ Crypto.sha256_hex (Crypto.random 32)

(* brief and rules: one text each, with the time it was last saved *)

type text_doc = { text : string; updated_at : string option }

let k_brief = "ui_brief"
let k_rules = "ui_rules"

let default_rules =
  "Never name a customer, an employer-confidential project, a colleague or a \
   third party.\n\
   Never quote code or a log."

let get_doc log key ~default =
  {
    text = Option.value (config log key) ~default;
    updated_at = config log (key ^ "_updated_at");
  }

let set_doc log key text =
  set_config log key text;
  set_config log (key ^ "_updated_at") (now ())

let brief log = get_doc log k_brief ~default:""
let set_brief log text = set_doc log k_brief text
let rules log = get_doc log k_rules ~default:default_rules
let set_rules log text = set_doc log k_rules text

(* sources *)

type source = {
  id : string;
  kind : string;
  label : string;
  paths : string list;
  yields : string list;
  selected : bool;
}

let json_strings l =
  Yojson.Safe.to_string (`List (List.map (fun s -> `String s) l))

(* DIG-236: a condition on an index table's [hash], and its parameters: signed by one of [authors]
   (keys), or every row for None. *)
let signed_by = function
  | None -> ("1", [])
  | Some authors ->
      ( "hash IN (SELECT hash FROM envelopes WHERE author IN (SELECT value \
         FROM json_each(?)))",
        [ Log.s (json_strings authors) ] )

let strings_of_json s =
  match Yojson.Safe.from_string s with
  | `List l -> List.filter_map (function `String s -> Some s | _ -> None) l
  | _ -> []
  | exception _ -> []

(* The sources in the order the page lists them: every one, or with [limit] one page of them,
   starting after the source [after] (ISS-41944). An [after] the store does not hold starts
   nowhere: the page is empty. *)
let sources ?after ?limit (log : Log.t) =
  let cursor, cursor_params =
    match after with
    | None -> ("", [])
    | Some id ->
        ( " WHERE position > (SELECT position FROM ui_sources WHERE id = ?)",
          [ Log.s id ] )
  in
  let lim, lim_params =
    match limit with None -> ("", []) | Some n -> (" LIMIT ?", [ Log.i n ])
  in
  List.map
    (function
      | [| id; kind; label; paths; yields; selected |] ->
          {
            id = Log.text id;
            kind = Log.text kind;
            label = Log.text label;
            paths = strings_of_json (Log.text paths);
            yields = strings_of_json (Log.text yields);
            selected = Log.int selected <> 0;
          }
      | _ -> assert false)
    (Log.rows log
       ("SELECT id, kind, label, paths, yields, selected FROM ui_sources"
      ^ cursor ^ " ORDER BY position" ^ lim)
       (cursor_params @ lim_params))

(* A command source is the member's own (docs/behaviors.md, Command sources): added and removed by
   them, never by a rediscovery. *)
let k_command = "command"

let insert_source (log : Log.t) ~pos s =
  Log.exec log
    "INSERT INTO ui_sources (id, kind, label, paths, yields, selected, \
     position) VALUES (?, ?, ?, ?, ?, ?, ?)"
    [
      Log.s s.id;
      Log.s s.kind;
      Log.s s.label;
      Log.s (json_strings s.paths);
      Log.s (json_strings s.yields);
      Log.i (if s.selected then 1 else 0);
      Log.i pos;
    ]

(* Replace the offered sources, keeping the member's choice for any id still offered and every
   command source after them. *)
let set_offered (log : Log.t) offered =
  let current = sources log in
  let chosen =
    List.filter_map (fun s -> if s.selected then Some s.id else None) current
  in
  let commands = List.filter (fun s -> s.kind = k_command) current in
  let offered =
    List.filter (fun s -> s.kind <> k_command) offered
    |> List.map (fun s ->
        { s with selected = s.selected || List.mem s.id chosen })
  in
  Log.transaction log (fun () ->
      Log.exec log "DELETE FROM ui_sources" [];
      List.iteri (fun pos s -> insert_source log ~pos s) (offered @ commands))

(* Appends a command source, unselected. The caller has checked the label and the program. *)
let add_command_source (log : Log.t) ~id ~label ~command =
  let pos =
    match
      Log.rows log "SELECT COALESCE(MAX(position) + 1, 0) FROM ui_sources" []
    with
    | [ [| p |] ] -> Log.int p
    | _ -> 0
  in
  insert_source log ~pos
    {
      id;
      kind = k_command;
      label;
      paths = command;
      yields = [ "Lines the program prints for the last day" ];
      selected = false;
    }

let remove_source (log : Log.t) id =
  Log.exec log "DELETE FROM ui_sources WHERE id = ?" [ Log.s id ]

(* DIG-512: the folders the Claude Code source reads sessions started under, each shown with ~ for
   the home directory, one setting for the source. It is kept apart from ui_sources, which a
   rediscovery rewrites (set_offered), so the member's choice survives one. None until it is first
   set (Sources.session_folders). *)
let k_session_folders = "claude_code_folders"

let session_folders (log : Log.t) =
  Option.map strings_of_json (config log k_session_folders)

let set_session_folders (log : Log.t) folders =
  set_config log k_session_folders (json_strings folders)

let k_sources_saved = "ui_sources_saved"

let select_sources (log : Log.t) ids =
  Log.transaction log (fun () ->
      Log.exec log "UPDATE ui_sources SET selected = 0" [];
      List.iter
        (fun id ->
          Log.exec log "UPDATE ui_sources SET selected = 1 WHERE id = ?"
            [ Log.s id ])
        ids;
      set_config log k_sources_saved (now ()))

(* the deny list *)

type deny_entry = {
  d_id : string;
  d_kind : string;
  value : string;
  created_at : string;
  trips : int;
}

let deny_of = function
  | [| id; kind; value; created_at; trips |] ->
      {
        d_id = Log.text id;
        d_kind = Log.text kind;
        value = Log.text value;
        created_at = Log.text created_at;
        trips = Log.int trips;
      }
  | _ -> assert false

let deny_columns = "id, kind, value, created_at, trips"

(* The deny list in the order Settings lists it, oldest first: every entry, or with [limit] one page
   of them, starting after the entry [after] (ISS-41988). An [after] the store does not hold starts
   nowhere: the page is empty. *)
let deny_list ?after ?limit (log : Log.t) =
  let cursor, cursor_params =
    match after with
    | None -> ("", [])
    | Some id ->
        ( " WHERE (created_at, id) > (SELECT created_at, id FROM ui_deny WHERE \
           id = ?)",
          [ Log.s id ] )
  in
  let lim, lim_params =
    match limit with None -> ("", []) | Some n -> (" LIMIT ?", [ Log.i n ])
  in
  List.map deny_of
    (Log.rows log
       ("SELECT " ^ deny_columns ^ " FROM ui_deny" ^ cursor
      ^ " ORDER BY created_at, id" ^ lim)
       (cursor_params @ lim_params))

let deny_entry (log : Log.t) id =
  match
    Log.rows log
      ("SELECT " ^ deny_columns ^ " FROM ui_deny WHERE id = ?")
      [ Log.s id ]
  with
  | [ r ] -> Some (deny_of r)
  | _ -> None

let add_deny (log : Log.t) ?(created_at = now ()) ~kind ~value () =
  let id = "deny-" ^ random_id () in
  Log.exec log
    "INSERT INTO ui_deny (id, kind, value, created_at) VALUES (?, ?, ?, ?)"
    [ Log.s id; Log.s kind; Log.s value; Log.s created_at ];
  Option.get (deny_entry log id)

let remove_deny (log : Log.t) id =
  Log.exec log "DELETE FROM ui_deny WHERE id = ?" [ Log.s id ]

let deny_tripped (log : Log.t) id =
  Log.exec log "UPDATE ui_deny SET trips = trips + 1 WHERE id = ?" [ Log.s id ]

(* mutes *)

let muted (log : Log.t) identity =
  Log.rows log "SELECT 1 FROM ui_mutes WHERE identity = ?" [ Log.s identity ]
  <> []

let set_muted (log : Log.t) identity m =
  if m then
    Log.exec log
      "INSERT OR IGNORE INTO ui_mutes (identity, muted_at) VALUES (?, ?)"
      [ Log.s identity; Log.s (now ()) ]
  else Log.exec log "DELETE FROM ui_mutes WHERE identity = ?" [ Log.s identity ]

(* The outbox: a message this member's node wrote that the deny layer refused before signing. A
   note is not here: notes are Notes, below. *)

type outbound = {
  o_id : string;
  o_kind : string;
  voice : string;
  reply_to : string option;
  o_text : string option;
  status : string;
  refused_rule : string option;
  o_created_at : string;
  posted_hash : string option;
  held_reason : string option;
      (** Why the check at signing did not send the note: Not sent. ... Edit it.
      *)
}

let outbound_columns =
  "id, kind, voice, reply_to, text, status, refused_rule, created_at, \
   posted_hash, held_reason"

let outbound_of = function
  | [| id; kind; voice; reply_to; text; status; rule; at; posted; held |] ->
      {
        o_id = Log.text id;
        o_kind = Log.text kind;
        voice = Log.text voice;
        reply_to = Log.text_opt reply_to;
        o_text = Log.text_opt text;
        status = Log.text status;
        refused_rule = Log.text_opt rule;
        o_created_at = Log.text at;
        posted_hash = Log.text_opt posted;
        held_reason = Log.text_opt held;
      }
  | _ -> assert false

let outbox (log : Log.t) =
  List.map outbound_of
    (Log.rows log
       ("SELECT " ^ outbound_columns ^ " FROM ui_outbox ORDER BY created_at")
       [])

let outbound (log : Log.t) id =
  match
    Log.rows log
      ("SELECT " ^ outbound_columns ^ " FROM ui_outbox WHERE id = ?")
      [ Log.s id ]
  with
  | [ r ] -> Some (outbound_of r)
  | _ -> None

let add_outbound (log : Log.t) o =
  Log.exec log
    ("INSERT INTO ui_outbox (" ^ outbound_columns
   ^ ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")
    [
      Log.s o.o_id;
      Log.s o.o_kind;
      Log.s o.voice;
      Log.opt o.reply_to;
      Log.opt o.o_text;
      Log.s o.status;
      Log.opt o.refused_rule;
      Log.s o.o_created_at;
      Log.opt o.posted_hash;
      Log.opt o.held_reason;
    ]

let settle_outbound (log : Log.t) id ~status ?text ?refused_rule ?posted_hash ()
    =
  Log.exec log
    "UPDATE ui_outbox SET status = ?, text = ?, refused_rule = ?, posted_hash \
     = ? WHERE id = ?"
    [
      Log.s status;
      Log.opt text;
      Log.opt refused_rule;
      Log.opt posted_hash;
      Log.s id;
    ]

(* The nightly tick: one row per run of the member's pipeline, written by `digestif note` when the
   run hands over a note and by `digestif tick` when it had nothing to say. A run that failed records
   a problem instead (Problems below). The Members page reads the ticks to say whether the work run
   still runs. *)

type tick_outcome =
  | Posted  (** the note was signed *)
  | Held  (** the note waits for the member's approval *)
  | Quiet  (** the run had nothing to say *)

let tick_outcomes = [ (Posted, "posted"); (Held, "held"); (Quiet, "quiet") ]
let tick_outcome_name o = List.assoc o tick_outcomes

let tick_outcome_of_name n =
  List.find_map (fun (o, s) -> if s = n then Some o else None) tick_outcomes

type tick = { t_at : string; outcome : tick_outcome }

let add_tick (log : Log.t) ?(at = now ()) outcome =
  Log.exec log "INSERT INTO ui_ticks (id, at, outcome) VALUES (?, ?, ?)"
    [
      Log.s ("tick-" ^ random_id ());
      Log.s at;
      Log.s (tick_outcome_name outcome);
    ]

(* The newest tick first. A row whose outcome this binary does not know is skipped. *)
let ticks (log : Log.t) ~limit =
  List.filter_map
    (function
      | [| at; outcome |] ->
          Option.map
            (fun o -> { t_at = Log.text at; outcome = o })
            (tick_outcome_of_name (Log.text outcome))
      | _ -> assert false)
    (Log.rows log
       "SELECT at, outcome FROM ui_ticks ORDER BY at DESC, rowid DESC LIMIT ?"
       [ Log.i limit ])

(* Launch tokens and sessions are kept as hashes: the database never holds a value that opens the
   UI. A launch token is good once, for five minutes. *)

let digest_token t = Crypto.sha256_hex t
let launch_ttl = 300.0

let new_launch_token (log : Log.t) =
  let token = B64url.encode (Crypto.random 32) in
  let t = Unix.gettimeofday () in
  Log.exec log "DELETE FROM ui_launch WHERE expires_at < ?"
    [ Sqlite3.Data.FLOAT t ];
  Log.exec log "INSERT INTO ui_launch (token_hash, expires_at) VALUES (?, ?)"
    [ Log.s (digest_token token); Sqlite3.Data.FLOAT (t +. launch_ttl) ];
  token

let spend_launch_token (log : Log.t) token =
  let h = digest_token token in
  let live =
    Log.rows log "SELECT expires_at FROM ui_launch WHERE token_hash = ?"
      [ Log.s h ]
  in
  Log.exec log "DELETE FROM ui_launch WHERE token_hash = ?" [ Log.s h ];
  match live with
  | [ [| Sqlite3.Data.FLOAT e |] ] -> e > Unix.gettimeofday ()
  | _ -> false

let new_session = Local_session.mint
let session_valid = Local_session.valid

(* A behavior's session ends when the behavior does. *)
let end_session = Local_session.end_

(* The member experience (DES-37265, docs/design.md): one section per row that builds it, each a
   module of its own with its own tables and keys, so the rows edit disjoint lines. A section
   creates its tables in its own [init], which [init] below runs after the tables above. *)

(* ISS-38781: where each note starts, per source, and the first note's reach (DES-37265, The
   record and where each note starts). A source is keyed [source:<id>] (a session directory or a
   command), [repository:<id>] or [author:<email>]. Its POINT is how far the last approved note
   read it: a time, and for a repository the newest default-branch commit read. A note fixes where
   it ends when it is handed over ([set_ends]); approval moves every source it read to that end
   ([approve]), and nothing else moves a point, so a waiting or unwritten note skips no work. A
   source with no point starts at the 24 hours before the node first saw it approved; until the
   first note is approved, no source has a start and the behavior reads the first note's reach. *)
module Record = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_record_points (
  key TEXT PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  sha TEXT
);
CREATE TABLE IF NOT EXISTS ui_record_approved (
  key TEXT PRIMARY KEY,
  at_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_record_ends (
  note_id TEXT NOT NULL,
  key TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  sha TEXT,
  PRIMARY KEY (note_id, key)
);
CREATE TABLE IF NOT EXISTS ui_record_version_ends (
  version_id TEXT NOT NULL,
  note_id TEXT NOT NULL,
  key TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  sha TEXT,
  PRIMARY KEY (version_id, key)
);
CREATE INDEX IF NOT EXISTS ui_record_version_ends_note ON ui_record_version_ends (note_id);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  (* Set when a note's ends first move the points: from then on, no note is the first. *)
  let k_first_approved = "record_first_approved"

  (* A source with no point starts this long before it was approved. *)
  let fresh_ms = 86_400_000

  type point = { at_ms : int; sha : string option }

  let source_key id = "source:" ^ id
  let repository_key id = "repository:" ^ id
  let author_key email = "author:" ^ String.lowercase_ascii (String.trim email)
  let first_note (log : Log.t) = config log k_first_approved = None

  let point (log : Log.t) key =
    match
      Log.rows log "SELECT at_ms, sha FROM ui_record_points WHERE key = ?"
        [ Log.s key ]
    with
    | [ [| at; sha |] ] -> Some { at_ms = Log.int at; sha = Log.text_opt sha }
    | _ -> None

  let approved_at (log : Log.t) key =
    match
      Log.rows log "SELECT at_ms FROM ui_record_approved WHERE key = ?"
        [ Log.s key ]
    with
    | [ [| at |] ] -> Some (Log.int at)
    | _ -> None

  (* Records when each key was first seen approved. The node asks on every pass, so a source
     approved between two notes is dated within a pass of its approval. *)
  let observe (log : Log.t) ~now_ms keys =
    List.iter
      (fun key ->
        Log.exec log
          "INSERT OR IGNORE INTO ui_record_approved (key, at_ms) VALUES (?, ?)"
          [ Log.s key; Log.i now_ms ])
      keys

  (* Where a source starts: its point; else, after the first note, the 24 hours before it was
     approved; else nothing, which is the first note's reach. [recorded] says it is a point.
     ISS-42314 (DES-37153, correcting DES-37265's start rule): a repository a scan after setup
     found ([found_ms]) starts at the 24 hours before it was found, not before it was approved, so
     the member's delay in answering costs no work done meanwhile. *)
  type start = {
    start_ms : int option;
    start_sha : string option;
    recorded : bool;
  }

  let start ?found_ms (log : Log.t) ~now_ms key =
    match point log key with
    | Some p -> { start_ms = Some p.at_ms; start_sha = p.sha; recorded = true }
    | None when first_note log ->
        { start_ms = None; start_sha = None; recorded = false }
    | None ->
        let at =
          match found_ms with
          | Some found -> found
          | None -> Option.value (approved_at log key) ~default:now_ms
        in
        { start_ms = Some (at - fresh_ms); start_sha = None; recorded = false }

  (* Where a note ends, per source, as the behavior handed it over with the note. *)
  let set_ends (log : Log.t) ~note_id (ends : (string * point) list) =
    Log.transaction log (fun () ->
        List.iter
          (fun (key, p) ->
            Log.exec log
              "INSERT OR REPLACE INTO ui_record_ends (note_id, key, at_ms, \
               sha) VALUES (?, ?, ?, ?)"
              [ Log.s note_id; Log.s key; Log.i p.at_ms; Log.opt p.sha ])
          ends)

  (* DIG-133: where an agent version written after the note's first ends, read again later than
     the first: a revised version's record reaches further, so approving it moves each source
     further than approving the first would. *)
  let set_version_ends (log : Log.t) ~note_id ~version_id
      (ends : (string * point) list) =
    Log.transaction log (fun () ->
        List.iter
          (fun (key, p) ->
            Log.exec log
              "INSERT OR REPLACE INTO ui_record_version_ends (version_id, \
               note_id, key, at_ms, sha) VALUES (?, ?, ?, ?, ?)"
              [
                Log.s version_id;
                Log.s note_id;
                Log.s key;
                Log.i p.at_ms;
                Log.opt p.sha;
              ])
          ends)

  let has_version_ends (log : Log.t) version_id =
    Log.rows log
      "SELECT 1 FROM ui_record_version_ends WHERE version_id = ? LIMIT 1"
      [ Log.s version_id ]
    <> []

  (* The note is approved: every source it read starts at its end from now on, the ends of the
     agent version the approved one is ([version_id]) when it has its own, else the note's. A
     note handed over with no ends (an older behavior) moves nothing but still ends the first
     note. *)
  let approve ?version_id (log : Log.t) ~note_id =
    Log.transaction log (fun () ->
        (match version_id with
        | Some v when has_version_ends log v ->
            Log.exec log
              "INSERT OR REPLACE INTO ui_record_points (key, at_ms, sha) \
               SELECT key, at_ms, sha FROM ui_record_version_ends WHERE \
               version_id = ?"
              [ Log.s v ]
        | _ ->
            Log.exec log
              "INSERT OR REPLACE INTO ui_record_points (key, at_ms, sha) \
               SELECT key, at_ms, sha FROM ui_record_ends WHERE note_id = ?"
              [ Log.s note_id ]);
        List.iter
          (fun t ->
            Log.exec log
              (Printf.sprintf "DELETE FROM %s WHERE note_id = ?" t)
              [ Log.s note_id ])
          [ "ui_record_ends"; "ui_record_version_ends" ];
        if first_note log then set_config log k_first_approved (now ()))

  (* A note that will never be approved (the deny layer refused it) moves nothing. *)
  let forget (log : Log.t) ~note_id =
    List.iter
      (fun t ->
        Log.exec log
          (Printf.sprintf "DELETE FROM %s WHERE note_id = ?" t)
          [ Log.s note_id ])
      [ "ui_record_ends"; "ui_record_version_ends" ]
end

(* ISS-38777: what each check run removed and where, and the deny list's part in the PII check.
   One row per entry of a note's Log, kept as the log_entry it is served as
   (spec/digestif-node.json), in the order it happened. An entry names a part and what was broken,
   never text, so nothing here holds what a check removed. *)
module Checks = struct
  let init (log : Log.t) =
    Log.check log.db
      (Sqlite3.exec log.db
         "CREATE TABLE IF NOT EXISTS ui_note_log (note_id TEXT NOT NULL, at \
          TEXT NOT NULL, entry TEXT NOT NULL);\n\
          CREATE INDEX IF NOT EXISTS ui_note_log_note ON ui_note_log (note_id);")

  let add (log : Log.t) ~note_id (entry : string) =
    Log.exec log "INSERT INTO ui_note_log (note_id, at, entry) VALUES (?, ?, ?)"
      [ Log.s note_id; Log.s (now ()); Log.s entry ]

  (* The note's entries, oldest first. *)
  let entries (log : Log.t) ~note_id =
    List.map
      (function [| entry |] -> Log.text entry | _ -> assert false)
      (Log.rows log
         "SELECT entry FROM ui_note_log WHERE note_id = ? ORDER BY rowid"
         [ Log.s note_id ])
end

(* The problem record (docs/design.md, One way a failure is reported): every job reports a failure
   through [report], and the job's next success closes it through [resolve]. The same job, kind and
   source add to one open problem rather than a new one. Each job keeps its own retry; this is only
   how its failure is seen, by the note's Log, the header of Notes and the status note alike. *)
module Problems = struct
  let jobs = List.map Gen.Problem_job.to_string Gen.Problem_job.all
  let kinds = List.map Gen.Problem_kind.to_string Gen.Problem_kind.all

  (* The jobs a work run is: the status note is could_not_run while one is open. *)
  let work_run_jobs =
    Gen.Problem_job.(
      List.map to_string [ Write_version; Pii_check; Rules_check ])

  (* The jobs that write, check or send a note: a problem opened on one is a run that could not. *)
  let note_jobs = work_run_jobs @ [ Gen.Problem_job.(to_string Send) ]

  let init (log : Log.t) =
    Log.check log.db
      (Sqlite3.exec log.db
         "CREATE TABLE IF NOT EXISTS ui_problems (id TEXT PRIMARY KEY, job \
          TEXT NOT NULL, kind TEXT NOT NULL, source TEXT NOT NULL DEFAULT '', \
          first_seen_at TEXT NOT NULL, last_seen_at TEXT NOT NULL, count \
          INTEGER NOT NULL, closed_at TEXT, detail TEXT NOT NULL DEFAULT '');\n\
          CREATE INDEX IF NOT EXISTS ui_problems_open ON ui_problems (job, \
          closed_at);");
    (* A data directory whose problem record predates [detail]. *)
    let has_detail =
      Log.rows log "PRAGMA table_info(ui_problems)" []
      |> List.exists (fun r -> Array.length r > 1 && Log.text r.(1) = "detail")
    in
    if not has_detail then
      Log.exec log
        "ALTER TABLE ui_problems ADD COLUMN detail TEXT NOT NULL DEFAULT ''" []

  type problem = {
    p_id : string;
    job : string;
    kind : string;
    p_source : string option;
        (** with kind source_failed: the source's label *)
    p_detail : string option;
        (** where the job failed, as its latest report said: the file a source
            overran in *)
    first_seen_at : string;
    last_seen_at : string;
    count : int;
    closed_at : string option;
  }

  let columns =
    "id, job, kind, source, first_seen_at, last_seen_at, count, closed_at, \
     detail"

  let of_row = function
    | [| id; job; kind; source; first; last; count; closed; detail |] ->
        {
          p_id = Log.text id;
          job = Log.text job;
          kind = Log.text kind;
          p_source = (match Log.text source with "" -> None | s -> Some s);
          p_detail = (match Log.text detail with "" -> None | s -> Some s);
          first_seen_at = Log.text first;
          last_seen_at = Log.text last;
          count = Log.int count;
          closed_at = Log.text_opt closed;
        }
    | _ -> assert false

  let find (log : Log.t) id =
    match
      Log.rows log
        ("SELECT " ^ columns ^ " FROM ui_problems WHERE id = ?")
        [ Log.s id ]
    with
    | [ r ] -> Some (of_row r)
    | _ -> None

  (* The one function every job calls when it fails. Answers the open problem it added to. Its
     [detail] is the latest report's: a report with none leaves the one before. *)
  let report (log : Log.t) ?(at = now ()) ?source ?detail ~job ~kind () =
    if not (List.mem job jobs) then invalid_arg ("problem job: " ^ job);
    if not (List.mem kind kinds) then invalid_arg ("problem kind: " ^ kind);
    let source = Option.value source ~default:"" in
    let detail = Option.value detail ~default:"" in
    Log.transaction log (fun () ->
        match
          Log.rows log
            "SELECT id FROM ui_problems WHERE job = ? AND kind = ? AND source \
             = ? AND closed_at IS NULL"
            [ Log.s job; Log.s kind; Log.s source ]
        with
        | [| id |] :: _ ->
            Log.exec log
              "UPDATE ui_problems SET last_seen_at = ?, count = count + 1, \
               detail = CASE WHEN ? = '' THEN detail ELSE ? END WHERE id = ?"
              [ Log.s at; Log.s detail; Log.s detail; id ];
            Option.get (find log (Log.text id))
        | _ ->
            let id = "problem-" ^ random_id () in
            Log.exec log
              ("INSERT INTO ui_problems (" ^ columns
             ^ ") VALUES (?, ?, ?, ?, ?, ?, 1, NULL, ?)")
              [
                Log.s id;
                Log.s job;
                Log.s kind;
                Log.s source;
                Log.s at;
                Log.s at;
                Log.s detail;
              ];
            Option.get (find log id))

  (* What an open problem says, replaced: one failure said again in better words is no second
     failure, so its count and times stay. *)
  let say (log : Log.t) id ~detail =
    Log.exec log "UPDATE ui_problems SET detail = ? WHERE id = ?"
      [ Log.s detail; Log.s id ]

  (* The job succeeded: every open problem of it closes. A source job names the source that read,
     so one source's success does not close another's failure. *)
  let resolve (log : Log.t) ?(at = now ()) ?source ~job () =
    match source with
    | None ->
        Log.exec log
          "UPDATE ui_problems SET closed_at = ? WHERE job = ? AND closed_at IS \
           NULL"
          [ Log.s at; Log.s job ]
    | Some s ->
        Log.exec log
          "UPDATE ui_problems SET closed_at = ? WHERE job = ? AND source = ? \
           AND closed_at IS NULL"
          [ Log.s at; Log.s job; Log.s s ]

  (* Open problems first, then closed; newest first within each. *)
  let list (log : Log.t) ?(open_only = false) ~limit () =
    List.map of_row
      (Log.rows log
         ("SELECT " ^ columns ^ " FROM ui_problems"
         ^ (if open_only then " WHERE closed_at IS NULL" else "")
         ^ " ORDER BY closed_at IS NOT NULL, last_seen_at DESC, rowid DESC \
            LIMIT ?")
         [ Log.i limit ])

  let open_ (log : Log.t) = list log ~open_only:true ~limit:100 ()

  (* Whether the last work run failed: a problem in writing, checking or reading is open. *)
  let work_run_failed (log : Log.t) =
    List.exists (fun p -> List.mem p.job work_run_jobs) (open_ log)
end

(* ISS-38778: organizations, repositories and commit authors (DES-37265, Repositories). A
   repository is one remote, every clone of it counted once, and its organization is the remote's
   owner; a clone with no remote is a repository and an organization of its own. What the machine
   holds comes in through [apply_scan]; the member's choices are only ever changed by the member. *)
module Repositories = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_organizations (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  choice TEXT NOT NULL,
  found_at TEXT NOT NULL,
  sort_key TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS ui_repositories (
  id TEXT PRIMARY KEY,
  organization_id TEXT NOT NULL,
  name TEXT NOT NULL,
  status TEXT NOT NULL,
  found_at TEXT NOT NULL,
  paths TEXT NOT NULL,
  sort_key TEXT NOT NULL DEFAULT '',
  found_by TEXT,
  last_own_commit_at TEXT
);
CREATE INDEX IF NOT EXISTS ui_repositories_org ON ui_repositories (organization_id, name);
CREATE TABLE IF NOT EXISTS ui_commit_authors (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL UNIQUE,
  name TEXT,
  label TEXT NOT NULL,
  member_set INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);
|}

  (* ISS-41944: each list reads one page from an index, in the order the page shows it. An
     organization's sort key is its name, case aside, then its id; a repository's is its
     organization's, then its own name, case aside, then its id. The parts are joined by \x01,
     which sorts below every character a name holds, so the keys sort exactly as the tuples do and
     a page starts after the key of the row before it. *)
  let sep = "\x01"
  let org_sort_key ~id ~name = String.lowercase_ascii name ^ sep ^ id

  let repo_sort_key ~org_key ~id ~name =
    org_key ^ sep ^ String.lowercase_ascii name ^ sep ^ id

  let indexes =
    {|
CREATE INDEX IF NOT EXISTS ui_organizations_sort ON ui_organizations (sort_key);
CREATE INDEX IF NOT EXISTS ui_repositories_sort ON ui_repositories (sort_key);
CREATE INDEX IF NOT EXISTS ui_repositories_org_sort ON ui_repositories (organization_id, sort_key);
CREATE INDEX IF NOT EXISTS ui_repositories_status_sort ON ui_repositories (status, sort_key);
|}

  let has_column (log : Log.t) table column =
    Log.rows log (Printf.sprintf "PRAGMA table_info(%s)" table) []
    |> List.exists (fun r -> Array.length r > 1 && Log.text r.(1) = column)

  (* A data directory from before the sort keys gains them, each row's computed once. *)
  let add_sort_keys (log : Log.t) =
    List.iter
      (fun table ->
        if not (has_column log table "sort_key") then
          Log.exec log
            (Printf.sprintf
               "ALTER TABLE %s ADD COLUMN sort_key TEXT NOT NULL DEFAULT ''"
               table)
            [])
      [ "ui_organizations"; "ui_repositories" ];
    Log.transaction log (fun () ->
        Log.rows log "SELECT id, name FROM ui_organizations WHERE sort_key = ''"
          []
        |> List.iter (function
          | [| id; name |] ->
              Log.exec log
                "UPDATE ui_organizations SET sort_key = ? WHERE id = ?"
                [
                  Log.s (org_sort_key ~id:(Log.text id) ~name:(Log.text name));
                  id;
                ]
          | _ -> ());
        Log.rows log
          "SELECT r.id, r.name, o.sort_key FROM ui_repositories r JOIN \
           ui_organizations o ON o.id = r.organization_id WHERE r.sort_key = \
           ''"
          []
        |> List.iter (function
          | [| id; name; org_key |] ->
              Log.exec log
                "UPDATE ui_repositories SET sort_key = ? WHERE id = ?"
                [
                  Log.s
                    (repo_sort_key ~org_key:(Log.text org_key) ~id:(Log.text id)
                       ~name:(Log.text name));
                  id;
                ]
          | _ -> ()))

  (* ISS-42314: a data directory from before the where-and-how line gains its columns, empty: a
     repository stored then was found by setup, or carries no own commit yet. *)
  let add_found_columns (log : Log.t) =
    List.iter
      (fun column ->
        if not (has_column log "ui_repositories" column) then
          Log.exec log
            (Printf.sprintf "ALTER TABLE ui_repositories ADD COLUMN %s TEXT"
               column)
            [])
      [ "found_by"; "last_own_commit_at" ]

  let init (log : Log.t) =
    Log.check log.db (Sqlite3.exec log.db schema);
    add_sort_keys log;
    add_found_columns log;
    Log.check log.db (Sqlite3.exec log.db indexes)

  (* organization_choice, repository_status and author_label, as the spec spells them. *)
  let choices =
    List.map Gen.Organization_choice.to_string Gen.Organization_choice.all

  let statuses =
    List.map Gen.Repository_status.to_string Gen.Repository_status.all

  let labels = List.map Gen.Author_label.to_string Gen.Author_label.all

  type organization = {
    o_id : string;
    o_name : string;
    choice : string;
    repositories : int;
  }

  type repository = {
    r_id : string;
    organization_id : string;
    r_name : string;
    status : string;
    found_at : string;
    r_paths : string list;
    found_by : string option;
        (** [new_clone] or [new_remote] for a repository found after setup; None
            for setup's *)
    last_own_commit_at : string option;
        (** the newest commit by one of the member's authors in any clone,
            author date *)
  }

  (* One clone the scan found: its remote's repository and organization, and where it is. *)
  type found = {
    f_id : string;
    f_name : string;
    f_org_id : string;
    f_org_name : string;
    f_path : string;
  }

  let k_scanned = "ui_repositories_scanned"

  let org_of = function
    | [| id; name; choice; n |] ->
        {
          o_id = Log.text id;
          o_name = Log.text name;
          choice = Log.text choice;
          repositories = Log.int n;
        }
    | _ -> assert false

  let org_select =
    "SELECT o.id, o.name, o.choice, (SELECT COUNT(*) FROM ui_repositories r \
     WHERE r.organization_id = o.id) FROM ui_organizations o"

  (* The organizations in the order the page lists them, by name: every one, or with [limit] one
     page of them, starting after the organization [after] (ISS-41944). An [after] the store does
     not hold starts nowhere: the page is empty. *)
  let organizations ?after ?limit (log : Log.t) =
    let cursor, cursor_params =
      match after with
      | None -> ("", [])
      | Some id ->
          ( " WHERE o.sort_key > (SELECT sort_key FROM ui_organizations WHERE \
             id = ?)",
            [ Log.s id ] )
    in
    let lim, lim_params =
      match limit with None -> ("", []) | Some n -> (" LIMIT ?", [ Log.i n ])
    in
    List.map org_of
      (Log.rows log
         (org_select ^ cursor ^ " ORDER BY o.sort_key" ^ lim)
         (cursor_params @ lim_params))

  let organization (log : Log.t) id =
    match Log.rows log (org_select ^ " WHERE o.id = ?") [ Log.s id ] with
    | [ r ] -> Some (org_of r)
    | _ -> None

  let repo_columns =
    "r.id, r.organization_id, r.name, r.status, r.found_at, r.paths, \
     r.found_by, r.last_own_commit_at"

  let repo_of = function
    | [| id; org; name; status; found_at; paths; found_by; last_own |] ->
        {
          r_id = Log.text id;
          organization_id = Log.text org;
          r_name = Log.text name;
          status = Log.text status;
          found_at = Log.text found_at;
          r_paths = strings_of_json (Log.text paths);
          found_by = Log.text_opt found_by;
          last_own_commit_at = Log.text_opt last_own;
        }
    | _ -> assert false

  (* The WHERE clause for the filters given and only those, so the store reads the index the
     filter names rather than every row: [q] matches a repository's or its organization's name,
     case aside. *)
  let filters ?q ?status ?organization_id ?after () =
    let clause sql param = Option.map (fun v -> (sql, [ Log.s v ])) param in
    let parts =
      List.filter_map Fun.id
        [
          Option.map
            (fun q ->
              ( "(instr(lower(r.name), lower(?)) > 0 OR instr(lower(o.name), \
                 lower(?)) > 0)",
                [ Log.s q; Log.s q ] ))
            q;
          clause "r.status = ?" status;
          clause "r.organization_id = ?" organization_id;
          clause
            "r.sort_key > (SELECT sort_key FROM ui_repositories WHERE id = ?)"
            after;
        ]
    in
    match parts with
    | [] -> ("", [])
    | _ ->
        ( " WHERE " ^ String.concat " AND " (List.map fst parts),
          List.concat_map snd parts )

  let from =
    " FROM ui_repositories r JOIN ui_organizations o ON o.id = \
     r.organization_id"

  (* One page of repositories in the order the page lists them: by organization, then name,
     starting after the repository [after] when it is given (ISS-41944), else [offset] rows in. An
     [after] the store does not hold starts nowhere: the page is empty. *)
  let repositories ?q ?status ?organization_id ?after ?(offset = 0) ~limit
      (log : Log.t) =
    let where, params = filters ?q ?status ?organization_id ?after () in
    List.map repo_of
      (Log.rows log
         ("SELECT " ^ repo_columns ^ from ^ where
        ^ " ORDER BY r.sort_key LIMIT ? OFFSET ?")
         (params @ [ Log.i limit; Log.i offset ]))

  (* ISS-38823: how many repositories the list would hold under each status, for the same [q] and
     [organization_id]: one pair per status, in [statuses]' order, a zero included. *)
  let counts ?q ?organization_id (log : Log.t) =
    let where, params = filters ?q ?organization_id () in
    let held =
      Log.rows log
        ("SELECT r.status, COUNT(*)" ^ from ^ where ^ " GROUP BY r.status")
        params
      |> List.filter_map (function
        | [| s; n |] -> Some (Log.text s, Log.int n)
        | _ -> None)
    in
    List.map
      (fun s -> (s, Option.value ~default:0 (List.assoc_opt s held)))
      statuses

  (* Every clone path the stored repositories carry, as the scan recorded them (with ~). *)
  let clone_paths (log : Log.t) =
    Log.rows log "SELECT paths FROM ui_repositories ORDER BY id" []
    |> List.concat_map (function
      | [| paths |] -> strings_of_json (Log.text paths)
      | _ -> [])

  let repository (log : Log.t) id =
    match
      Log.rows log
        ("SELECT " ^ repo_columns ^ " FROM ui_repositories r WHERE r.id = ?")
        [ Log.s id ]
    with
    | [ r ] -> Some (repo_of r)
    | _ -> None

  (* What an organization's choice makes of a repository found in it later. *)
  let status_for_new choice =
    if choice = Gen.Organization_choice.(to_string All_automatic) then
      Gen.Repository_status.(to_string Approved)
    else Gen.Repository_status.(to_string Undecided)

  (* Folds one scan in. The first scan proposes everything it found approved, under All
     repositories with new ones read automatically: the value is there, and unchecking is one
     click. After it, a repository found in a known organization takes what that organization's
     choice says, and an organization first seen later is Chosen repositories with every
     repository in it undecided, since nobody has been shown it. A known repository keeps its
     status and takes the clones found now; one not found keeps its row and its choice.
     ISS-42314: a repository found after the first scan records how it turned up: [new_remote]
     when one of its clones is a folder an earlier scan already held under another remote, else
     [new_clone]. *)
  let apply_scan (log : Log.t) ~at (found : found list) =
    let first = config log k_scanned = None in
    let scanned = Hashtbl.create 256 in
    if not first then
      List.iter (fun p -> Hashtbl.replace scanned p ()) (clone_paths log);
    let by_repo = Hashtbl.create 64 in
    List.iter
      (fun f ->
        let clones =
          Option.value ~default:[] (Hashtbl.find_opt by_repo f.f_id)
        in
        if not (List.exists (fun c -> c.f_path = f.f_path) clones) then
          Hashtbl.replace by_repo f.f_id (f :: clones))
      found;
    Log.transaction log (fun () ->
        Hashtbl.iter
          (fun id clones ->
            let clones =
              List.sort (fun a b -> compare a.f_path b.f_path) clones
            in
            let f = List.hd clones in
            let paths = json_strings (List.map (fun c -> c.f_path) clones) in
            let choice =
              match organization log f.f_org_id with
              | Some o -> o.choice
              | None ->
                  let choice =
                    Gen.Organization_choice.(
                      to_string (if first then All_automatic else Chosen))
                  in
                  Log.exec log
                    "INSERT INTO ui_organizations (id, name, choice, found_at, \
                     sort_key) VALUES (?, ?, ?, ?, ?)"
                    [
                      Log.s f.f_org_id;
                      Log.s f.f_org_name;
                      Log.s choice;
                      Log.s at;
                      Log.s (org_sort_key ~id:f.f_org_id ~name:f.f_org_name);
                    ];
                  choice
            in
            match repository log id with
            | Some r ->
                if r.r_paths <> List.map (fun c -> c.f_path) clones then
                  Log.exec log
                    "UPDATE ui_repositories SET paths = ? WHERE id = ?"
                    [ Log.s paths; Log.s id ]
            | None ->
                let org_key =
                  match
                    Log.rows log
                      "SELECT sort_key FROM ui_organizations WHERE id = ?"
                      [ Log.s f.f_org_id ]
                  with
                  | [ [| k |] ] -> Log.text k
                  | _ -> org_sort_key ~id:f.f_org_id ~name:f.f_org_name
                in
                let found_by =
                  if first then None
                  else if
                    List.exists (fun c -> Hashtbl.mem scanned c.f_path) clones
                  then Some "new_remote"
                  else Some "new_clone"
                in
                Log.exec log
                  "INSERT INTO ui_repositories (id, organization_id, name, \
                   status, found_at, paths, sort_key, found_by) VALUES (?, ?, \
                   ?, ?, ?, ?, ?, ?)"
                  [
                    Log.s id;
                    Log.s f.f_org_id;
                    Log.s f.f_name;
                    Log.s (status_for_new choice);
                    Log.s at;
                    Log.s paths;
                    Log.s (repo_sort_key ~org_key ~id ~name:f.f_name);
                    Log.opt found_by;
                  ])
          by_repo;
        set_config log k_scanned at)

  (* ISS-42314: the newest commit by one of the member's authors in the repository's clones, as
     Repo_scan.last_own_commit read it; None when it found none. *)
  let set_last_own_commit (log : Log.t) id at =
    Log.exec log
      "UPDATE ui_repositories SET last_own_commit_at = ? WHERE id = ?"
      [ Log.opt at; Log.s id ]

  (* All approves every repository not declined when it is chosen; Chosen changes no status. *)
  let set_choice (log : Log.t) id choice =
    Log.transaction log (fun () ->
        Log.exec log "UPDATE ui_organizations SET choice = ? WHERE id = ?"
          [ Log.s choice; Log.s id ];
        if choice <> Gen.Organization_choice.(to_string Chosen) then
          Log.exec log
            "UPDATE ui_repositories SET status = 'approved' WHERE \
             organization_id = ? AND status = 'undecided'"
            [ Log.s id ])

  (* Unchecking a repository under All declines it and keeps the organization's choice. *)
  let set_status (log : Log.t) id status =
    Log.exec log "UPDATE ui_repositories SET status = ? WHERE id = ?"
      [ Log.s status; Log.s id ]

  (* Every clone of every approved repository; what the record reads is
     [Sources.repositories], which drops the clones the scan judged to hold
     financial records. *)
  let approved_paths (log : Log.t) =
    Log.rows log
      "SELECT paths FROM ui_repositories WHERE status = 'approved' ORDER BY id"
      []
    |> List.concat_map (function
      | [| p |] -> strings_of_json (Log.text p)
      | _ -> [])

  (* commit authors: the member owns the list *)

  type author = {
    a_id : string;
    email : string;
    a_name : string option;
    label : string;
    member_set : bool;
  }

  let author_of = function
    | [| id; email; name; label; member_set |] ->
        {
          a_id = Log.text id;
          email = Log.text email;
          a_name = Log.text_opt name;
          label = Log.text label;
          member_set = Log.int member_set <> 0;
        }
    | _ -> assert false

  let author_columns = "id, email, name, label, member_set"

  (* Yours first, then Your fleet, each by email. *)
  let authors (log : Log.t) =
    List.map author_of
      (Log.rows log
         ("SELECT " ^ author_columns
        ^ " FROM ui_commit_authors ORDER BY label = 'your_fleet', email")
         [])

  let author (log : Log.t) id =
    match
      Log.rows log
        ("SELECT " ^ author_columns ^ " FROM ui_commit_authors WHERE id = ?")
        [ Log.s id ]
    with
    | [ r ] -> Some (author_of r)
    | _ -> None

  let normalize_email e = String.lowercase_ascii (String.trim e)

  let author_by_email (log : Log.t) email =
    List.find_opt (fun a -> a.email = normalize_email email) (authors log)

  let insert_author (log : Log.t) ~email ~name ~label ~member_set =
    let id = random_id () in
    Log.exec log
      "INSERT INTO ui_commit_authors (id, email, name, label, member_set, \
       created_at) VALUES (?, ?, ?, ?, ?, ?)"
      [
        Log.s id;
        Log.s (normalize_email email);
        (match name with Some n -> Log.s n | None -> Sqlite3.Data.NULL);
        Log.s label;
        Log.i (if member_set then 1 else 0);
        Log.s (now ());
      ];
    id

  let k_authors_proposed = "ui_commit_authors_proposed"
  let authors_proposed log = config log k_authors_proposed <> None

  (* The scan's proposal enters the list once, when the list is first read: after that a newly
     seen identity is only ever proposed, never added, and nothing a scan sees removes or
     relabels an author. [proposals] is (email, name, label). *)
  let propose_authors (log : Log.t) proposals =
    if not (authors_proposed log) then
      Log.transaction log (fun () ->
          List.iter
            (fun (email, name, label) ->
              if author_by_email log email = None then
                ignore (insert_author log ~email ~name ~label ~member_set:false))
            proposals;
          set_config log k_authors_proposed (now ()))

  (* An identity the member added is theirs from then on. *)
  let add_author (log : Log.t) ~email ~name ~label =
    match author_by_email log email with
    | Some _ -> Error `Duplicate
    | None -> Ok (insert_author log ~email ~name ~label ~member_set:true)

  let label_author (log : Log.t) id label =
    Log.exec log
      "UPDATE ui_commit_authors SET label = ?, member_set = 1 WHERE id = ?"
      [ Log.s label; Log.s id ]

  let remove_author (log : Log.t) id =
    Log.exec log "DELETE FROM ui_commit_authors WHERE id = ?" [ Log.s id ]

  (* The emails whose default-branch commits enter the record. *)
  let owned_emails log = List.map (fun a -> a.email) (authors log)
end

(* ISS-41944: what the machine scan last read, so a rescan rereads only what changed since
   (Machine_scan). One row per clone discovery considered, keyed by its path, with the stamp of
   what was read (its .git/config's size and modification time and its own folders'), what that
   read found, and whether it holds financial records; and one row per Claude Code project
   directory, with its modification time and the paths its name decoded to. *)
module Scan_index = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_scan_clones (
  path TEXT PRIMARY KEY,
  stamp TEXT NOT NULL,
  financial INTEGER NOT NULL,
  repository_id TEXT NOT NULL,
  repository_name TEXT NOT NULL,
  organization_id TEXT NOT NULL,
  organization_name TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_scan_projects (
  name TEXT PRIMARY KEY,
  stamp TEXT NOT NULL,
  paths TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS ui_scan_own_commits (
  head TEXT NOT NULL,
  authors TEXT NOT NULL,
  at REAL,
  PRIMARY KEY (head, authors)
);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  type clone = {
    stamp : string;
    financial : bool;
    found : Repositories.found;  (** its f_path is the caller's to fill *)
  }

  let clones (log : Log.t) =
    let t = Hashtbl.create 256 in
    Log.rows log
      "SELECT path, stamp, financial, repository_id, repository_name, \
       organization_id, organization_name FROM ui_scan_clones"
      []
    |> List.iter (function
      | [| path; stamp; financial; id; name; org_id; org_name |] ->
          Hashtbl.replace t (Log.text path)
            {
              stamp = Log.text stamp;
              financial = Log.int financial <> 0;
              found =
                {
                  f_id = Log.text id;
                  f_name = Log.text name;
                  f_org_id = Log.text org_id;
                  f_org_name = Log.text org_name;
                  f_path = "";
                };
            }
      | _ -> ());
    t

  let put_clone (log : Log.t) path c =
    Log.exec log
      "INSERT OR REPLACE INTO ui_scan_clones (path, stamp, financial, \
       repository_id, repository_name, organization_id, organization_name) \
       VALUES (?, ?, ?, ?, ?, ?, ?)"
      [
        Log.s path;
        Log.s c.stamp;
        Log.i (if c.financial then 1 else 0);
        Log.s c.found.f_id;
        Log.s c.found.f_name;
        Log.s c.found.f_org_id;
        Log.s c.found.f_org_name;
      ]

  let remove_clone (log : Log.t) path =
    Log.exec log "DELETE FROM ui_scan_clones WHERE path = ?" [ Log.s path ]

  let projects (log : Log.t) =
    let t = Hashtbl.create 256 in
    Log.rows log "SELECT name, stamp, paths FROM ui_scan_projects" []
    |> List.iter (function
      | [| name; stamp; paths |] ->
          Hashtbl.replace t (Log.text name)
            (Log.text stamp, strings_of_json (Log.text paths))
      | _ -> ());
    t

  let put_project (log : Log.t) name ~stamp paths =
    Log.exec log
      "INSERT OR REPLACE INTO ui_scan_projects (name, stamp, paths) VALUES (?, \
       ?, ?)"
      [ Log.s name; Log.s stamp; Log.s (json_strings paths) ]

  let remove_project (log : Log.t) name =
    Log.exec log "DELETE FROM ui_scan_projects WHERE name = ?" [ Log.s name ]

  (* ISS-48149: the member's newest own commit reachable from one commit, for one list of authors
     (Repo_scan.last_own_commit): a commit's history never changes, so the answer is read once per
     HEAD a clone has been on, and a clone on a HEAD already read is not asked again. [at] is None
     when that history holds no commit of theirs. *)
  let own_commits (log : Log.t) ~authors =
    let t = Hashtbl.create 256 in
    Log.rows log "SELECT head, at FROM ui_scan_own_commits WHERE authors = ?"
      [ Log.s authors ]
    |> List.iter (function
      | [| head; at |] ->
          Hashtbl.replace t (Log.text head)
            (match at with Sqlite3.Data.FLOAT f -> Some f | _ -> None)
      | _ -> ());
    t

  let put_own_commit (log : Log.t) ~authors head at =
    Log.exec log
      "INSERT OR REPLACE INTO ui_scan_own_commits (head, authors, at) VALUES \
       (?, ?, ?)"
      [
        Log.s head;
        Log.s authors;
        (match at with
        | Some f -> Sqlite3.Data.FLOAT f
        | None -> Sqlite3.Data.NULL);
      ]

  (* Every row but those for [heads] under [authors]: what no clone is on any more, and what another
     list of authors read. *)
  let keep_own_commits (log : Log.t) ~authors heads =
    let keep = Hashtbl.create 256 in
    List.iter (fun h -> Hashtbl.replace keep h ()) heads;
    Log.rows log "SELECT head, authors FROM ui_scan_own_commits" []
    |> List.iter (function
      | [| head; a |] ->
          let head = Log.text head and a = Log.text a in
          if a <> authors || not (Hashtbl.mem keep head) then
            Log.exec log
              "DELETE FROM ui_scan_own_commits WHERE head = ? AND authors = ?"
              [ Log.s head; Log.s a ]
      | _ -> ())
end

(* A run asked for now rather than at Note time: the setup chat starting the first note, and Write
   it now (POST /notes/runs). *)
let k_nightly_run_now = "behavior_nightly_run_now"
let request_nightly_run log = set_config log k_nightly_run_now "1"
let nightly_run_requested log = config log k_nightly_run_now <> None

let clear_nightly_run log =
  Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k_nightly_run_now ]

(* The nightly run writing now: its pid, from its spawn until the node reaps it or ends it on
   stopping. The first note's page reads it to say whether a run is writing. ISS-48141 *)
let k_nightly_running = "behavior_nightly_running"

let set_nightly_running log pid =
  set_config log k_nightly_running (string_of_int pid)

let clear_nightly_running log =
  Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k_nightly_running ]

let alive pid =
  match Unix.kill pid 0 with
  | () -> true
  | exception Unix.Unix_error (Unix.EPERM, _, _) -> true
  | exception Unix.Unix_error _ -> false

(* Whether the nightly run's process is writing now. *)
let nightly_running log =
  match Option.bind (config log k_nightly_running) int_of_string_opt with
  | Some pid -> alive pid
  | None -> false

(* Whether a nightly run is writing, or one is asked for and the node's next pass starts it. *)
let nightly_run_in_progress log =
  nightly_run_requested log || nightly_running log

(* The program a settable hook runs, by the hook's name (Behaviors.hooks), and the mark a member's
   own unset leaves, so the node never sets that hook back by itself. *)
let k_behavior name = "behavior_" ^ name
let k_behavior_unset name = "behavior_" ^ name ^ "_unset"

(* The nightly's local dates (Behaviors): the last one a run handled, and the failed runs of one. *)
let k_nightly_last_date = "behavior_nightly_last_date"
let k_nightly_failures = "behavior_nightly_failures"

(* DIG-484: when the nightly last ended a local date with no note, its last try failed. A problem in
   writing opened by then is told (Digest_lines.could_not_run); one opened since has a try to come. *)
let k_nightly_no_note_at = "behavior_nightly_no_note_at"

(* Reopens the nightly: no date is handled and no run has failed, so the nightly catch-up owes a
   run today even when today's note was written. ISS-48141 *)
let reopen_nightly log =
  List.iter
    (fun k -> Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k ])
    [ k_nightly_last_date; k_nightly_failures ]

(* DIG-133: the source retry a waiting note keeps. A nightly run that hands over a note while a
   command source it could not read stays failed arms it: from then until [within] after, every
   [every] while the note waits for the member, the node runs the revise hook, which reads the
   record again from the same starts and, once the source reads, hands the note a revised version. *)
module Revise = struct
  let k = "behavior_nightly_revise"
  let every = 600.0
  let within = 3600.0

  type t = { note_id : string; next_at : float; until : float }

  let get log =
    match Option.map (String.split_on_char ' ') (config log k) with
    | Some [ note_id; n; u ] -> (
        match (float_of_string_opt n, float_of_string_opt u) with
        | Some next_at, Some until -> Some { note_id; next_at; until }
        | _ -> None)
    | _ -> None

  let set log r =
    set_config log k (Printf.sprintf "%s %.3f %.3f" r.note_id r.next_at r.until)

  let arm log ~note_id ~now =
    set log { note_id; next_at = now +. every; until = now +. within }

  (* A revise run was spawned: the next try is [every] on. *)
  let tried log ~now =
    Option.iter (fun r -> set log { r with next_at = now +. every }) (get log)

  let clear log = Log.exec log "DELETE FROM config WHERE key = ?" [ Log.s k ]
end

(* ISS-38782: notes, their versions and Log, Learnings, the approval setting and the count of
   unchanged approvals behind its suggestion (DES-37265, Approve and Edit, Rules and Learnings,
   Status and Shared, Approval and sending are two small jobs).

   A note is written once and then waits. Its first version is the agent's, already checked; every
   edit is a new version, which both checks run on like any other. A version's [text] is what the
   member may read: the checked text once its checks passed. While an edit's checks have not
   finished its submitted words are kept in [submitted] so the check behavior can read them, and
   they are dropped the moment the checked text arrives: removed text is not kept. Who approved is
   the status itself. The send is not here: a note approved and not yet signed is the send job's
   (Api.send_notes), and Shared is read from the relays' sightings of the envelope it became. *)
module Notes = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_notes (
  id TEXT PRIMARY KEY,
  written_at TEXT NOT NULL,
  status TEXT NOT NULL,
  approved_version TEXT,
  approved_at TEXT,
  posted_hash TEXT,
  held_reason TEXT,
  suggestion TEXT
);
CREATE TABLE IF NOT EXISTS ui_note_versions (
  id TEXT PRIMARY KEY,
  note_id TEXT NOT NULL,
  number INTEGER NOT NULL,
  voice TEXT NOT NULL,
  created_at TEXT NOT NULL,
  edited_version_id TEXT,
  submitted TEXT,
  text TEXT,
  pii TEXT NOT NULL,
  rules TEXT NOT NULL,
  removed INTEGER NOT NULL DEFAULT 0,
  approve INTEGER NOT NULL DEFAULT 0,
  learned INTEGER NOT NULL DEFAULT 1,
  next_try_at REAL,
  prompt_id TEXT,
  UNIQUE (note_id, number)
);
CREATE INDEX IF NOT EXISTS ui_note_versions_note ON ui_note_versions (note_id);
CREATE INDEX IF NOT EXISTS ui_notes_written ON ui_notes (written_at);
CREATE INDEX IF NOT EXISTS ui_notes_status ON ui_notes (status, posted_hash);
|}

  (* ISS-51009: the suggestion a note judges, and the prompt that wrote each version. *)
  let init (log : Log.t) =
    Log.check log.db (Sqlite3.exec log.db schema);
    (* codegen-lint-ignore: SQLite column names added to ui_notes, not item subjects *)
    add_columns log
      [
        ("ui_notes", "suggestion", "TEXT");
        ("ui_note_versions", "prompt_id", "TEXT");
      ]

  (* notes *)

  type note = {
    n_id : string;
    written_at : string;
    n_status : string;  (** waiting, approved, auto_approved or dismissed *)
    approved_version : string option;
    approved_at : string option;
    n_posted_hash : string option;
    n_held_reason : string option;
    n_suggestion : string option;
        (** the suggestion this note was written in two versions for
            (Suggestions) *)
  }

  let note_columns =
    "id, written_at, status, approved_version, approved_at, posted_hash, \
     held_reason, suggestion"

  let note_of = function
    | [| id; at; status; version; approved_at; posted; held; suggestion |] ->
        {
          n_id = Log.text id;
          written_at = Log.text at;
          n_status = Log.text status;
          approved_version = Log.text_opt version;
          approved_at = Log.text_opt approved_at;
          n_posted_hash = Log.text_opt posted;
          n_held_reason = Log.text_opt held;
          n_suggestion = Log.text_opt suggestion;
        }
    | _ -> assert false

  (* Every note the run has handed over, newest first; with [limit] one page of them, starting after
     the note [after] (ISS-41988), which starts nowhere when the store does not hold it. The first
     note's row, from the setup chat starting it until the run hands its first version over, is not
     one: it is [pending]. *)
  (* The handed-over notes matching [cond], newest first: [cond] is SQL over ui_notes' own columns. *)
  let handed_over_sql cond =
    "SELECT " ^ note_columns
    ^ " FROM ui_notes WHERE EXISTS (SELECT 1 FROM ui_note_versions v WHERE \
       v.note_id = ui_notes.id)" ^ cond
    ^ " ORDER BY written_at DESC, rowid DESC"

  let handed_over ?(cond = "") ?(params = []) ?limit (log : Log.t) =
    let lim, lim_params =
      match limit with None -> ("", []) | Some n -> (" LIMIT ?", [ Log.i n ])
    in
    List.map note_of
      (Log.rows log (handed_over_sql cond ^ lim) (params @ lim_params))

  let all ?after ?limit (log : Log.t) =
    match after with
    | None -> handed_over ?limit log
    | Some id ->
        handed_over
          ~cond:
            " AND (written_at, rowid) < (SELECT written_at, rowid FROM \
             ui_notes WHERE id = ?)"
          ~params:[ Log.s id ]
          ?limit log

  let find (log : Log.t) id =
    match
      Log.rows log
        ("SELECT " ^ note_columns ^ " FROM ui_notes WHERE id = ?")
        [ Log.s id ]
    with
    | [ r ] -> Some (note_of r)
    | _ -> None

  (* Read through ui_notes_status, so it costs the waiting notes and not every note written. *)
  let waiting_cond = " AND status = 'waiting'"
  let waiting (log : Log.t) = handed_over ~cond:waiting_cond log

  (* The first note (docs/design.md, The setup chat and the first note): the setup chat starting it
     makes its row, so its page has an id while the run reads, writes and checks; the run's hand-over
     fills that row rather than adding one. *)
  let k_first = "setup_first_note_id"
  let first_id (log : Log.t) = config log k_first

  let has_versions (log : Log.t) id =
    Log.rows log "SELECT 1 FROM ui_note_versions WHERE note_id = ? LIMIT 1"
      [ Log.s id ]
    <> []

  (* The first note's row while the run has not handed it over. *)
  let pending (log : Log.t) =
    match Option.bind (first_id log) (find log) with
    | Some n when not (has_versions log n.n_id) -> Some n
    | _ -> None

  let start (log : Log.t) =
    if first_id log = None then begin
      let id = local_hash () in
      Log.exec log
        ("INSERT INTO ui_notes (" ^ note_columns
       ^ ") VALUES (?, ?, 'waiting', NULL, NULL, NULL, NULL, NULL)")
        [ Log.s id; Log.s (now ()) ];
      set_config log k_first id
    end

  (* versions *)

  type version = {
    v_id : string;
    v_note : string;
    number : int;
    v_voice : string;  (** agent or person *)
    v_created_at : string;
    edited_version_id : string option;
    submitted : string option;  (** an edit's words until its checks finish *)
    v_text : string option;  (** the checked text *)
    pii : string;  (** running, passed or could_not_finish *)
    rules : string;
    removed : bool;
    approve : bool;  (** Save & approve *)
    learned : bool;  (** Learnings were updated from this edit's diff *)
    next_try_at : float option;
    prompt_id : string option;
        (** the prompt that wrote it; an edit carries the one of the version it
            edited *)
  }

  let version_columns =
    "id, note_id, number, voice, created_at, edited_version_id, submitted, \
     text, pii, rules, removed, approve, learned, next_try_at, prompt_id"

  let version_of = function
    | [|
        id;
        note;
        number;
        voice;
        at;
        edited;
        submitted;
        text;
        pii;
        rules;
        removed;
        approve;
        learned;
        next;
        prompt;
      |] ->
        {
          v_id = Log.text id;
          v_note = Log.text note;
          number = Log.int number;
          v_voice = Log.text voice;
          v_created_at = Log.text at;
          edited_version_id = Log.text_opt edited;
          submitted = Log.text_opt submitted;
          v_text = Log.text_opt text;
          pii = Log.text pii;
          rules = Log.text rules;
          removed = Log.int removed = 1;
          approve = Log.int approve = 1;
          learned = Log.int learned = 1;
          next_try_at =
            (match next with
            | Sqlite3.Data.FLOAT f -> Some f
            | Sqlite3.Data.INT i -> Some (Int64.to_float i)
            | _ -> None);
          prompt_id = Log.text_opt prompt;
        }
    | _ -> assert false

  (* A note's versions, oldest first. *)
  let versions (log : Log.t) ~note_id =
    List.map version_of
      (Log.rows log
         ("SELECT " ^ version_columns
        ^ " FROM ui_note_versions WHERE note_id = ? ORDER BY number")
         [ Log.s note_id ])

  let version (log : Log.t) id =
    match
      Log.rows log
        ("SELECT " ^ version_columns ^ " FROM ui_note_versions WHERE id = ?")
        [ Log.s id ]
    with
    | [ r ] -> Some (version_of r)
    | _ -> None

  let passed v =
    (v.pii = Gen.Check_state.(to_string Passed))
    && v.rules = Gen.Check_state.(to_string Passed)

  let b x = Log.i (if x then 1 else 0)

  let insert_version (log : Log.t) v =
    Log.exec log
      ("INSERT INTO ui_note_versions (" ^ version_columns
     ^ ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)")
      [
        Log.s v.v_id;
        Log.s v.v_note;
        Log.i v.number;
        Log.s v.v_voice;
        Log.s v.v_created_at;
        Log.opt v.edited_version_id;
        Log.opt v.submitted;
        Log.opt v.v_text;
        Log.s v.pii;
        Log.s v.rules;
        b v.removed;
        b v.approve;
        b v.learned;
        Log.opt v.prompt_id;
      ]

  (* The agent's note, checked by the behavior that wrote it: a note and its first version. With
     [could_not_finish], a check could not finish on it: the version stays unseen and unapproved,
     and the check behavior runs the checks alone again at [retry_at], never the writing. [prompt]
     is the id of the prompt that wrote it. With [pair] (ISS-51009) the note was written twice for
     the suggestion its member judges: [pair] is the suggestion and the second version, written with
     the suggested prompt, and the two versions take numbers 1 and 2 in an order drawn at random, so
     nothing on the page says which prompt wrote which. A pair always waits for its member: the pick
     is theirs. Answers the note and its versions, in number order. *)
  let add (log : Log.t) ?(at = now ()) ?could_not_finish ?prompt ?pair ~status
      text =
    let pair = if could_not_finish = None then pair else None in
    let status = if pair = None then status else "waiting" in
    let id =
      match pending log with
      | Some n ->
          Log.exec log "UPDATE ui_notes SET written_at = ? WHERE id = ?"
            [ Log.s at; Log.s n.n_id ];
          n.n_id
      | None ->
          let id = local_hash () in
          Log.exec log
            ("INSERT INTO ui_notes (" ^ note_columns
           ^ ") VALUES (?, ?, ?, NULL, NULL, NULL, NULL, NULL)")
            [ Log.s id; Log.s at; Log.s "waiting" ];
          id
    in
    let agent ~number ~prompt text =
      {
        v_id = local_hash ();
        v_note = id;
        number;
        v_voice = "agent";
        v_created_at = at;
        edited_version_id = None;
        submitted = None;
        v_text = Some text;
        pii = Gen.Check_state.(to_string Passed);
        rules = Gen.Check_state.(to_string Passed);
        removed = false;
        approve = false;
        learned = true;
        next_try_at = None;
        prompt_id = prompt;
      }
    in
    match pair with
    | Some (suggestion, (suggested_prompt, suggested_text)) ->
        Log.exec log "UPDATE ui_notes SET suggestion = ? WHERE id = ?"
          [ Log.s suggestion; Log.s id ];
        let first, second =
          if Char.code (Crypto.random 1).[0] land 1 = 0 then (1, 2) else (2, 1)
        in
        let current = agent ~number:first ~prompt text in
        let suggested =
          agent ~number:second ~prompt:(Some suggested_prompt) suggested_text
        in
        insert_version log current;
        insert_version log suggested;
        ( id,
          List.sort
            (fun a b -> compare a.number b.number)
            [ current; suggested ] )
    | None ->
        let v = agent ~number:1 ~prompt text in
        let v =
          match could_not_finish with
          | None -> v
          | Some (check, _) ->
              {
                v with
                v_text = None;
                submitted = Some text;
                pii =
                  (if check = "pii" then
                     Gen.Check_state.(to_string Could_not_finish)
                   else Gen.Check_state.(to_string Running));
                rules =
                  (if check = "rules" then
                     Gen.Check_state.(to_string Could_not_finish)
                   else Gen.Check_state.(to_string Running));
              }
        in
        insert_version log v;
        Option.iter
          (fun (_, retry_at) ->
            Log.exec log
              "UPDATE ui_note_versions SET next_try_at = ? WHERE id = ?"
              [ Sqlite3.Data.FLOAT retry_at; Log.s v.v_id ])
          could_not_finish;
        if status <> "waiting" && could_not_finish = None then
          Log.exec log
            "UPDATE ui_notes SET status = ?, approved_version = ?, approved_at \
             = ? WHERE id = ?"
            [ Log.s status; Log.s v.v_id; Log.s at; Log.s id ];
        (id, [ v ])

  (* A note written in two versions whose member has not edited it yet: both of the agent's
     versions are its pair, and either is the pick. *)
  let pair (log : Log.t) (n : note) =
    match n.n_suggestion with
    | None -> None
    | Some _ -> (
        match versions log ~note_id:n.n_id with
        | [ a; b ] when a.v_voice = "agent" && b.v_voice = "agent" -> Some (a, b)
        | _ -> None)

  (* DIG-133: a note the agent may still revise: it waits, it is not a pair the member picks from,
     and every version of it is the agent's, so no edit of the member's is passed over. *)
  let revisable (log : Log.t) note_id =
    match find log note_id with
    | Some n when n.n_status = "waiting" && n.n_suggestion = None -> (
        match versions log ~note_id with
        | [] -> false
        | vs -> List.for_all (fun v -> v.v_voice = "agent") vs)
    | _ -> false

  (* The agent's revised version of a waiting note, already checked: written from a record read
     again once a source that failed when the note was written could be read. It is the newest
     version, so the note shows it, and the member approves either. *)
  let add_agent_version (log : Log.t) ?(at = now ()) ?prompt ~note_id text =
    let number =
      1 + List.fold_left (fun m v -> max m v.number) 0 (versions log ~note_id)
    in
    let v =
      {
        v_id = local_hash ();
        v_note = note_id;
        number;
        v_voice = "agent";
        v_created_at = at;
        edited_version_id = None;
        submitted = None;
        v_text = Some text;
        pii = Gen.Check_state.(to_string Passed);
        rules = Gen.Check_state.(to_string Passed);
        removed = false;
        approve = false;
        learned = true;
        next_try_at = None;
        prompt_id = prompt;
      }
    in
    insert_version log v;
    v

  (* The member's edit: a new version whose checks have not run. *)
  let add_edit (log : Log.t) ~note_id ~edited ~approve text =
    let number =
      1 + List.fold_left (fun m v -> max m v.number) 0 (versions log ~note_id)
    in
    let prompt_id =
      Option.bind (version log edited) (fun (e : version) -> e.prompt_id)
    in
    let v =
      {
        v_id = local_hash ();
        v_note = note_id;
        number;
        v_voice = "person";
        v_created_at = now ();
        edited_version_id = Some edited;
        submitted = Some text;
        v_text = None;
        pii = Gen.Check_state.(to_string Running);
        rules = Gen.Check_state.(to_string Running);
        removed = false;
        approve;
        learned = false;
        next_try_at = None;
        prompt_id;
      }
    in
    insert_version log v;
    (* An edit answers the reason the check at signing gave. *)
    Log.exec log "UPDATE ui_notes SET held_reason = NULL WHERE id = ?"
      [ Log.s note_id ];
    v

  (* An edit's checks finished: the checked text replaces the words submitted. *)
  let checked (log : Log.t) id ~text ~removed =
    Log.exec log
      "UPDATE ui_note_versions SET text = ?, submitted = NULL, pii = 'passed', \
       rules = 'passed', removed = ?, next_try_at = NULL WHERE id = ?"
      [ Log.s text; b removed; Log.s id ]

  (* A check could not finish: the version stays unseen and is tried again at [retry_at]. *)
  let could_not_finish (log : Log.t) id ~check ~retry_at =
    let other = if check = "pii" then "rules" else "pii" in
    Log.exec log
      (Printf.sprintf
         "UPDATE ui_note_versions SET %s = 'could_not_finish', %s = 'running', \
          next_try_at = ? WHERE id = ?"
         check other)
      [ Sqlite3.Data.FLOAT retry_at; Log.s id ]

  let set_learned (log : Log.t) id =
    Log.exec log
      "UPDATE ui_note_versions SET learned = 1, next_try_at = NULL WHERE id = ?"
      [ Log.s id ]

  (* What the check behavior is handed and has not finished: a version whose checks have not passed
     (the member's edit, or the agent's own when a check could not finish on it), or an edit whose
     Learnings update has not been made, once its next try is due. Handing them over sets the next
     try an hour on, so a run that dies is retried at most once an hour. *)
  let due (log : Log.t) ~now =
    List.map version_of
      (Log.rows log
         ("SELECT " ^ version_columns
        ^ " FROM ui_note_versions WHERE (pii <> 'passed' OR rules <> 'passed' \
           OR learned = 0) AND (next_try_at IS NULL OR next_try_at <= ?) ORDER \
           BY created_at")
         [ Sqlite3.Data.FLOAT now ])

  (* A note the checks emptied before anyone could read it is not written: it goes, with its
     versions and Log. The first note's row stays, for the next note time to fill. *)
  let delete (log : Log.t) ~note_id =
    let keep = first_id log = Some note_id && Record.first_note log in
    Log.transaction log (fun () ->
        List.iter
          (fun t ->
            Log.exec log
              (Printf.sprintf "DELETE FROM %s WHERE %s = ?" t
                 (if t = "ui_notes" then "id" else "note_id"))
              [ Log.s note_id ])
          ([ "ui_note_log"; "ui_note_versions" ]
          @ if keep then [] else [ "ui_notes" ]))

  (* A note none could read yet: no version of it has passed its checks. *)
  let readable (log : Log.t) ~note_id =
    List.exists passed (versions log ~note_id)

  let retry_hour = 3600.0

  let handed (log : Log.t) ids ~now =
    List.iter
      (fun id ->
        Log.exec log "UPDATE ui_note_versions SET next_try_at = ? WHERE id = ?"
          [ Sqlite3.Data.FLOAT (now +. retry_hour); Log.s id ])
      ids

  (* approval and sending *)

  (* The agent's version a version is, or was edited from: the one whose record it was written from. *)
  let rec written_from (log : Log.t) id =
    match version log id with
    | Some v when v.v_voice = "agent" -> Some v.v_id
    | Some { edited_version_id = Some e; _ } when e <> id -> written_from log e
    | _ -> None

  (* Approving a note also moves each source it read to where the approved version's record ends
     (Record.approve). *)
  let approve (log : Log.t) ~note_id ~version_id ~status =
    Log.exec log
      "UPDATE ui_notes SET status = ?, approved_version = ?, approved_at = ?, \
       held_reason = NULL WHERE id = ?"
      [ Log.s status; Log.s version_id; Log.s (now ()); Log.s note_id ];
    Record.approve ?version_id:(written_from log version_id) log ~note_id

  let posted (log : Log.t) ~note_id ~hash =
    Log.exec log "UPDATE ui_notes SET posted_hash = ? WHERE id = ?"
      [ Log.s hash; Log.s note_id ]

  (* The check at signing refused the approved version: the note waits again, with the reason. *)
  let not_sent (log : Log.t) ~note_id reason =
    Log.exec log
      "UPDATE ui_notes SET status = 'waiting', approved_version = NULL, \
       approved_at = NULL, held_reason = ? WHERE id = ?"
      [ Log.s reason; Log.s note_id ]

  (* Approved and not yet signed: the send job's. A dismissed note is never sent. *)
  let unsent_cond =
    " AND status IN ('approved', 'auto_approved') AND posted_hash IS NULL"

  let unsent (log : Log.t) = List.rev (handed_over ~cond:unsent_cond log)

  (* The member dismissed a waiting note: it is never sent, and nothing it read moves (Record): the
     next note starts where the last approved one ended. Whether it was waiting. ISS-47299 *)
  let dismiss (log : Log.t) ~note_id =
    match find log note_id with
    | Some n when n.n_status = "waiting" ->
        Log.exec log
          "UPDATE ui_notes SET status = 'dismissed', held_reason = NULL WHERE \
           id = ? AND status = 'waiting'"
          [ Log.s note_id ];
        true
    | _ -> false

  (* The notes the feed shows as messages of their own: handed over and not yet signed, waiting
     for the member or approved and on their way, newest first. ISS-47299 *)
  let in_feed ?before ~limit (log : Log.t) =
    let cursor, params =
      match before with
      | None -> ("", [])
      | Some b -> (" AND written_at < ?", [ Log.s b ])
    in
    List.map note_of
      (Log.rows log
         ("SELECT " ^ note_columns
        ^ " FROM ui_notes WHERE posted_hash IS NULL AND status IN ('waiting', \
           'approved', 'auto_approved') AND EXISTS (SELECT 1 FROM \
           ui_note_versions v WHERE v.note_id = ui_notes.id)" ^ cursor
        ^ " ORDER BY written_at DESC, rowid DESC LIMIT ?")
         (params @ [ Log.i limit ]))

  (* The note a signed message was sent as. *)
  let of_posted (log : Log.t) hash =
    match
      Log.rows log
        ("SELECT " ^ note_columns ^ " FROM ui_notes WHERE posted_hash = ?")
        [ Log.s hash ]
    with
    | r :: _ -> Some (note_of r)
    | [] -> None

  (* Learnings: one text the agent keeps from the member's edits, which the member can also edit. *)
  let k_learnings = "ui_learnings"
  let learnings log = get_doc log k_learnings ~default:""
  let set_learnings log text = set_doc log k_learnings text

  (* The one control for auto approval, off until the member saves it. *)
  let k_approval = "ui_approval"
  let settings = [ "every_note_waits"; "auto_approve" ]

  let approval log =
    match config log k_approval with
    | Some s when List.mem s settings -> s
    | _ -> "every_note_waits"

  let approval_updated_at log = config log (k_approval ^ "_updated_at")

  (* Notes in a row the member approved with no change, behind the suggestion. An edited note, Not
     now, or turning the setting off restarts it; an auto approved note neither counts nor breaks
     it. *)
  let k_unchanged = "ui_unchanged_approvals"
  let suggest_after = 5

  let unchanged log =
    Option.value
      (Option.bind (config log k_unchanged) int_of_string_opt)
      ~default:0

  let set_unchanged log n = set_config log k_unchanged (string_of_int n)
  let restart_count log = set_unchanged log 0

  let set_approval log setting =
    set_doc log k_approval setting;
    if setting = "every_note_waits" then restart_count log

  let suggest log =
    approval log = "every_note_waits" && unchanged log >= suggest_after
end

(* DIG-808: the node's setting for writing adoption records, on by default since DIG-853. Only an
   explicit choice is stored, so a node whose member never chose follows the default, and a node
   upgraded from DIG-808's off default with nothing stored starts writing; a member who stored off
   keeps off. The node keeps the time writing was last turned on, stamped on the first pass that
   finds it on (send_notes, or the first credit sent): no credit signed before it ever gets a
   record, so there is no backfill. *)
module Adoption = struct
  let k = "adoption_records"
  let k_since = "adoption_records_since"
  let default = true

  let enabled log =
    match config log k with
    | Some "true" -> true
    | Some "false" -> false
    | _ -> default

  (* An explicit choice. Turning it on keeps the time once; turning it off clears it. *)
  let set log on =
    set_config log k (if on then "true" else "false");
    if on then
      begin if config log k_since = None then set_config log k_since (now ())
      end
    else Log.unset_config log k_since

  (* When writing was last turned on: None with the setting off. A setting found on with no time
     kept (the default turned it on) stores the current time. *)
  let since log =
    if not (enabled log) then None
    else
      match config log k_since with
      | Some t -> Some t
      | None ->
          let t = now () in
          set_config log k_since t;
          Some t
end

(* The setup chat's progress (docs/design.md, The setup chat and the first note): each confirmed
   item is saved at once, so a chat closed halfway resumes at the first item not done. *)
module Setup = struct
  let init (_ : Log.t) = ()
  let k_names = "setup_names_saved"
  let k_first_note = "setup_first_note_started"
  let k_inbox = "setup_inbox"

  type item = Names | Sources | Brief | Inbox | First_note

  let item_name = function
    | Names -> "names"
    | Sources -> "sources"
    | Brief -> "brief"
    | Inbox -> "inbox"
    | First_note -> "first_note"

  (* The optional Inbox step (ISS-80140): "done" once the chat saved the member's Inbox prompt,
     "skipped" once they kept the default, and "not_reached" before either. *)
  let inbox_step log =
    match config log k_inbox with
    | Some (("done" | "skipped") as s) -> s
    | _ -> "not_reached"

  let set_inbox_step log s =
    if not (List.mem s [ "done"; "skipped" ]) then invalid_arg ("inbox: " ^ s);
    set_config log k_inbox s

  (* The first item not done; None once the first note has started. Names holds the digest email
     too: without one no digest is written, so nothing would tell the member a note waits. The
     Inbox step comes after the brief and is optional: it is next until it is done or skipped, but
     never holds back the first note, and a node whose first note started has nothing left. *)
  let next log =
    if
      config log k_names = None
      || config log Digestif_daily.Daily_digest.k_email = None
    then Some Names
    else if config log k_sources_saved = None then Some Sources
    else if String.trim (brief log).text = "" then Some Brief
    else if config log k_first_note <> None then None
    else if inbox_step log = "not_reached" then Some Inbox
    else Some First_note

  let names_saved log = set_config log k_names (now ())
  let first_note_started log = config log k_first_note

  (* Setup is done once the chat has started the first note, or once the node holds a note at all:
     a node that created its circle, or was set up before the setup chat, writes notes without ever
     having started one through the chat. Nothing a note goes on to do moves this back. ISS-47299 *)
  let finished (log : Log.t) =
    first_note_started log <> None
    || Log.rows log "SELECT 1 FROM ui_notes LIMIT 1" [] <> []

  (* Starts the first note: its row, so the browser opens on its page, and the run that fills it.
     The run is the nightly's, through its catch-up: starting reopens the nightly, so today is owed
     a run even when today's note was written, and the nightly is due all of today while the note
     is not handed over (Behaviors.first_note_due); a run the node's stopping ended, or a failed
     one, is run again by the next pass like any nightly. ISS-48141 *)
  let start_first_note log =
    if first_note_started log = None then begin
      Notes.start log;
      set_config log k_first_note (now ());
      reopen_nightly log;
      request_nightly_run log
    end

  (* One source chosen, beside whatever is chosen already: a command source once its test passes. *)
  let choose_source (log : Log.t) id =
    Log.exec log "UPDATE ui_sources SET selected = 1 WHERE id = ?" [ Log.s id ]

  (* A rule the member gave in the chat, as a line of the one Rules text. *)
  let add_rule log text =
    let current = String.trim (rules log).text in
    set_rules log (if current = "" then text else current ^ "\n" ^ text)
end

(* ISS-38780: Note time, HH:MM in the member's time zone, kept in config. Until the member saves
   one it reads as [default_note_time]. *)
module Settings = struct
  let init (_ : Log.t) = ()
  let k_note_time = "note_time"
  let default_note_time = "07:00"

  (* "7:05" and "07:05" are 07:05; anything else is not a time of day. *)
  let parse_note_time s =
    match String.split_on_char ':' (String.trim s) with
    | [ h; m ]
      when String.length h >= 1 && String.length h <= 2 && String.length m = 2
      -> (
        match (int_of_string_opt h, int_of_string_opt m) with
        | Some h, Some m when h >= 0 && h < 24 && m >= 0 && m < 60 ->
            Some (Printf.sprintf "%02d:%02d" h m)
        | _ -> None)
    | _ -> None

  let note_time (log : Log.t) =
    match Option.bind (Log.get_config log k_note_time) parse_note_time with
    | Some t -> t
    | None -> default_note_time

  let set_note_time (log : Log.t) t = Log.set_config log k_note_time t
end

(* ISS-38784: the stage and the clock (DES-37265, Onboarding, Active and Paused; The clock).

   The stage is this member's own: Onboarding from the join until their first approved note goes
   out, Active from then, Paused from Pause until Unpause (Pause below moves it). Every summary the
   member signs carries it, which is how the rest of the circle learns it.

   The clock tracks that an Active member's machine sends a note every 24 hours. It is set when the
   store is first opened, at install, and again by any note going out and by Unpause. It is read
   only while Active: Onboarding sends nothing, and Paused stops it until Unpause sets it again. *)
module Stages = struct
  let stages = List.map Gen.Stage.to_string Gen.Stage.all
  let k_stage = "ui_stage"
  let k_clock = "ui_clock_set_at"
  let k_read_mark = "ui_read_mark"
  let day = 86400.0

  let stage log =
    match config log k_stage with
    | Some s when List.mem s stages -> s
    | _ -> Gen.Stage.(to_string Onboarding)

  let set log s =
    if not (List.mem s stages) then invalid_arg ("stage: " ^ s);
    set_config log k_stage s

  let active log = stage log = Gen.Stage.(to_string Active)
  let reset_clock ~now log = set_config log k_clock (Printf.sprintf "%.3f" now)
  let clock_set_at log = Option.bind (config log k_clock) float_of_string_opt

  let init (log : Log.t) =
    if clock_set_at log = None then reset_clock ~now:(Unix.gettimeofday ()) log

  (* When the clock runs out: 24 hours after it was last set. *)
  let clock_runs_out log =
    Option.value (clock_set_at log) ~default:(Unix.gettimeofday ()) +. day

  let clock_out log ~now = active log && now >= clock_runs_out log

  (* A note is going out: the first approved one ends Onboarding, so it already carries Active.
     Answers the stage the note carries. *)
  let going_out log =
    if stage log = Gen.Stage.(to_string Onboarding) then
      set log Gen.Stage.(to_string Active);
    stage log

  (* What the reading agent has been handed: the newest envelope's local order when its run was
     spawned. Messages that arrive while Onboarding or Paused are kept and read from there. *)
  let read_mark log =
    Option.value
      (Option.bind (config log k_read_mark) int_of_string_opt)
      ~default:0

  let set_read_mark log n = set_config log k_read_mark (string_of_int n)

  (* Whether the last read run said it left messages for the next one (it exited
     Behaviors.read_left_more): what is past its batch is read on the next pass, rather than once
     another message arrives. Cleared when a read run that reads the circle is spawned. DIG-294 *)
  let k_read_more = "ui_read_more"
  let read_more log = config log k_read_more = Some "1"
  let set_read_more log b = set_config log k_read_more (if b then "1" else "0")

  let newest_order (log : Log.t) =
    match Log.rows log "SELECT MAX(local_order) FROM envelopes" [] with
    | [ [| v |] ] -> Log.int v
    | _ -> 0

  (* Whether the reading agent has something to read: a message or an Inbox item (ISS-52611) from
     another member past the read mark that is not a status note. Status notes are skipped here, in code, so they cost no model
     call. *)
  let unread (log : Log.t) ~own =
    Log.rows log
      ("SELECT " ^ Log.envelope_columns
     ^ " FROM envelopes WHERE local_order > ? AND kind IN ("
      ^ String.concat ", "
          (List.map
             (fun k -> "'" ^ k ^ "'")
             (K.to_string K.Item :: Content.feed_kinds))
      ^ ") ORDER BY local_order")
      [ Log.i (read_mark log) ]
    |> List.map Log.row_of
    |> List.exists (fun (r : Log.row) ->
        (not (List.mem r.signed.envelope.author own))
        && not
             (r.signed.envelope.kind = K.to_string K.Summary
             && Content.status_of r.signed.body <> None))
end

(* Why a run asked for now cannot start, as an error code and its sentence: writing is paused, a
   note waits for approval (while it waits note time writes nothing), or a run is writing already.
   A request is refused while one holds, and a request one comes to hold lapses (Behaviors.after_pass),
   so it never keeps the node passing nor fires later unasked. DIG-212 *)
let nightly_run_refusal log =
  if Stages.stage log = Gen.Stage.(to_string Paused) then
    Some ("paused", "Writing is paused; resume it to write a note.")
  else if Notes.waiting log <> [] then
    Some
      ( "note_waiting",
        "A note is waiting for approval; approve or dismiss it first." )
  else if nightly_running log then
    Some ("running", "A note is being written now.")
  else None

(* ISS-38785: when and why the member paused, and the last Unpause (DES-37265, Pause).

   Pause moves the stage from Active to Paused, by the member's press or because a note waited 30
   days, and Unpause moves it back to Active and sets the clock. Only Unpause ends Paused: a note
   going out does not (Stages.going_out leaves Paused alone).

   The 30 days count from when the note could first be read, the first version that passed its
   checks, or from the last Unpause, whichever is later. A version records no time its checks
   finished, so the first pass that finds a waiting note readable records it here, which is at most
   one pass late and never early. *)
module Pause = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_note_readable (
  note_id TEXT PRIMARY KEY,
  readable_at REAL NOT NULL
);
|}

  let reasons = [ "pressed_pause"; "note_waited" ]
  let k_since = "ui_paused_at"
  let k_reason = "ui_pause_reason"
  let k_unpaused = "ui_unpaused_at"
  let day = 86400.0
  let waits = 30.0 *. day
  let warns = 3.0 *. day
  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)
  let paused log = Stages.stage log = Gen.Stage.(to_string Paused)
  let float_config log k = Option.bind (config log k) float_of_string_opt
  let since log = if paused log then float_config log k_since else None

  let reason log =
    match config log k_reason with
    | Some r when List.mem r reasons -> r
    | _ -> "pressed_pause"

  let unpaused_at log = float_config log k_unpaused

  (* Pause, from Active only: answers false for any other stage. *)
  let pause log ~now ~reason =
    if not (List.mem reason reasons) then invalid_arg ("pause reason: " ^ reason);
    if not (Stages.active log) then false
    else begin
      Log.transaction log (fun () ->
          Stages.set log Gen.Stage.(to_string Paused);
          set_config log k_since (Printf.sprintf "%.3f" now);
          set_config log k_reason reason);
      true
    end

  (* Unpause: Active at once, the clock set to a normal day. Answers false when not Paused. *)
  let unpause log ~now =
    if not (paused log) then false
    else begin
      Log.transaction log (fun () ->
          Stages.set log Gen.Stage.(to_string Active);
          set_config log k_unpaused (Printf.sprintf "%.3f" now);
          Stages.reset_clock ~now log);
      true
    end

  let readable_at (log : Log.t) ~note_id =
    match
      Log.rows log "SELECT readable_at FROM ui_note_readable WHERE note_id = ?"
        [ Log.s note_id ]
    with
    | [ [| Sqlite3.Data.FLOAT f |] ] -> Some f
    | [ [| Sqlite3.Data.INT i |] ] -> Some (Int64.to_float i)
    | _ -> None

  let set_readable_at (log : Log.t) ~note_id at =
    Log.exec log
      "INSERT OR REPLACE INTO ui_note_readable (note_id, readable_at) VALUES \
       (?, ?)"
      [ Log.s note_id; Sqlite3.Data.FLOAT at ]

  (* Record [now] for each waiting note first found readable. The write runs through [upkeep], which
     a page's read hands in so it never waits for the write lock (Api.Inbox.upkeep, ISS-78820), and
     only when there is a note to record. *)
  let observe ?(upkeep = fun f -> f ()) (log : Log.t) ~now =
    match
      List.filter
        (fun (n : Notes.note) ->
          readable_at log ~note_id:n.n_id = None
          && Notes.readable log ~note_id:n.n_id)
        (Notes.waiting log)
    with
    | [] -> ()
    | found ->
        upkeep (fun () ->
            List.iter
              (fun (n : Notes.note) -> set_readable_at log ~note_id:n.n_id now)
              found)

  (* The waiting note that pauses the member first, with when its 30 days began and when they end.
     None while no waiting note can be read. *)
  let next ?upkeep (log : Log.t) ~now =
    observe ?upkeep log ~now;
    let from at =
      match unpaused_at log with Some u when u > at -> u | _ -> at
    in
    Notes.waiting log
    |> List.filter_map (fun (n : Notes.note) ->
        Option.map
          (fun at ->
            let f = from at in
            (n, f, f +. waits))
          (readable_at log ~note_id:n.n_id))
    |> List.sort (fun (_, _, a) (_, _, b) -> compare a b)
    |> function
    | x :: _ -> Some x
    | [] -> None

  (* The note whose 30 days have run out, for an Active member. *)
  let due (log : Log.t) ~now =
    if not (Stages.active log) then None
    else
      match next log ~now with
      | Some (n, _, at) when now >= at -> Some n
      | _ -> None

  (* The banner: three days or less before the pause, for an Active member. *)
  let warning ?upkeep (log : Log.t) ~now =
    if not (Stages.active log) then None
    else
      match next ?upkeep log ~now with
      | Some (n, from, at) when now >= at -. warns -> Some (n, from, at)
      | _ -> None
end

(* DIG-219: how far an index of the log has read, per envelope kind, so an Inbox read costs what
   arrived since its last pass rather than a probe of every envelope of the kind. The watermark is
   the newest local order a pass read (local orders are never given twice, Log.insert); an
   envelope at or under it whose body had not arrived waits in ui_index_waiting until its body
   does, and is read from there. A kind's index that drops rows to open them again ([forget]) reads
   from the start once. *)
module Index_mark = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_index_waiting (
  kind TEXT NOT NULL,
  hash TEXT NOT NULL,
  PRIMARY KEY (kind, hash)
);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)
  let key kind = "ui_index_mark_" ^ kind

  let mark (log : Log.t) kind =
    Option.value
      (Option.bind (Log.get_config log (key kind)) int_of_string_opt)
      ~default:0

  (* The unreadable rows of [kinds], each [(kind, table, unreadable)], are about to be dropped so
     the next pass opens them again. Without [authors] every one is: the watermark goes back to the
     start. With [authors] only those they signed are (DIG-236): each waits, the watermark stays. *)
  let forget ?authors (log : Log.t) kinds =
    List.iter
      (fun (kind, table, unreadable) ->
        match authors with
        | None ->
            Log.unset_config log (key kind);
            Log.exec log "DELETE FROM ui_index_waiting WHERE kind = ?"
              [ Log.s kind ]
        | Some _ ->
            let cond, p = signed_by authors in
            Log.exec log
              (Printf.sprintf
                 "INSERT OR IGNORE INTO ui_index_waiting (kind, hash) SELECT \
                  ?, hash FROM %s WHERE %s AND %s"
                 table unreadable cond)
              (Log.s kind :: p))
      kinds

  (* One pass's reading: the [kind] envelopes [table] has no row for, past the watermark or
     waiting, oldest first, and the newest local order it read up to. *)
  type pass = {
    kind : string;
    table : string;
    upto : int;
    hashes : string list;
  }

  let missing table =
    Printf.sprintf "NOT EXISTS (SELECT 1 FROM %s i WHERE i.hash = e.hash)" table

  let read (log : Log.t) ~table kind =
    let upto =
      match Log.rows log "SELECT MAX(local_order) FROM envelopes" [] with
      | [ [| v |] ] -> Log.int v
      | _ -> 0
    in
    let hashes =
      Log.rows log
        (Printf.sprintf
           "SELECT hash, local_order FROM envelopes e WHERE local_order > ?2 \
            AND local_order <= ?3 AND kind = ?1 AND %s UNION SELECT e.hash, \
            e.local_order FROM ui_index_waiting w JOIN envelopes e ON e.hash = \
            w.hash WHERE w.kind = ?1 AND %s ORDER BY 2"
           (missing table) (missing table))
        [ Log.s kind; Log.i (mark log kind); Log.i upto ]
      |> List.map (fun r -> Log.text r.(0))
    in
    { kind; table; upto; hashes }

  (* After the pass has indexed what it could: what it read and left without a row waits, what
     waited and now has one stops waiting, and the watermark moves to what it read up to. *)
  let settle (log : Log.t) p =
    List.iter
      (fun h ->
        let indexed =
          Log.rows log
            (Printf.sprintf "SELECT 1 FROM %s WHERE hash = ?" p.table)
            [ Log.s h ]
          <> []
        in
        if indexed then
          Log.exec log
            "DELETE FROM ui_index_waiting WHERE kind = ? AND hash = ?"
            [ Log.s p.kind; Log.s h ]
        else
          Log.exec log
            "INSERT OR IGNORE INTO ui_index_waiting (kind, hash) VALUES (?, ?)"
            [ Log.s p.kind; Log.s h ])
      p.hashes;
    if p.upto > mark log p.kind then
      Log.set_config log (key p.kind) (string_of_int p.upto)
end

(* ISS-52609: the member's Inbox (docs/protocol.md, Items). One row per item this node holds: a
   draft the member or their agent wrote, an item sent, and an item that reached them, indexed
   from the log once per envelope. What is the member's alone lives here and never
   travels: a draft, Read, Done and why, New again on a question they asked, and what their
   agent's reading run did with it. Answers, closes and picks are indexed beside it, one row per
   envelope. An envelope this node cannot read (sealed to others, malformed, of an unknown kind)
   keeps a row with no kind, so it is opened once. *)
(* DIG-221: the picks the circle's summaries make on prompt suggestions (Suggestions), indexed as
   the summaries arrive, so reading a suggestion's rounds never scans the summary bodies of the log.

   A summary judged a suggestion when its body names one with the prompt that wrote it
   ([pick_of]). Each pass walks only the envelopes past the mark, by the local order index,
   and keeps a pick's row; a summary held without its body yet is kept with no suggestion until its
   body is restored (Log.insert, Body_restored) or it is retracted. A pick whose summary is retracted
   later stays here and is left out when it is read. *)
module Suggestion_picks = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_suggestion_picks (
  hash TEXT PRIMARY KEY,
  signer TEXT NOT NULL,
  created_at TEXT NOT NULL,
  suggestion TEXT,
  prompt TEXT
);
CREATE INDEX IF NOT EXISTS ui_suggestion_picks_bodyless ON ui_suggestion_picks (hash) WHERE suggestion IS NULL;
CREATE INDEX IF NOT EXISTS ui_suggestion_picks_order ON ui_suggestion_picks (created_at, hash) WHERE suggestion IS NOT NULL;
|}

  (* The highest local order every summary up to has been indexed. *)
  let k_mark = "ui_suggestion_picks_mark"
  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  (* The suggestion a summary body judged and the id of the prompt that wrote it. *)
  let pick_of body =
    match Yojson.Safe.from_string body with
    | b -> (
        match
          (Content.str_field "suggestion" b, Content.str_field "prompt" b)
        with
        | Some s, Some p -> Some (s, p)
        | _ -> None)
    | exception _ -> None

  let put (log : Log.t) ~hash ~signer ~at pick =
    Log.exec log
      "INSERT INTO ui_suggestion_picks (hash, signer, created_at, suggestion, \
       prompt) VALUES (?, ?, ?, ?, ?) ON CONFLICT (hash) DO UPDATE SET \
       suggestion = excluded.suggestion, prompt = excluded.prompt"
      [
        Log.s hash;
        Log.s signer;
        Log.s at;
        Log.opt (Option.map fst pick);
        Log.opt (Option.map snd pick);
      ]

  let mark (log : Log.t) =
    Option.value (Option.bind (config log k_mark) int_of_string_opt) ~default:0

  let top (log : Log.t) =
    match Log.rows log "SELECT MAX(local_order) FROM envelopes" [] with
    | [ [| v |] ] -> Log.int v
    | _ -> 0

  let settled_sql =
    "FROM ui_suggestion_picks p JOIN envelopes e ON e.hash = p.hash WHERE \
     p.suggestion IS NULL AND (e.body IS NOT NULL OR e.retracted_by IS NOT \
     NULL)"

  (* Whether a pass has anything to do, read without a write: an envelope past the mark, or a
     bodyless summary whose body arrived or that was retracted. *)
  let behind (log : Log.t) =
    top log > mark log
    || Log.rows log ("SELECT 1 " ^ settled_sql ^ " LIMIT 1") [] <> []

  (* Index every summary that arrived since the last pass, and settle the bodyless ones whose body
     has since arrived or that were retracted. Run inside a transaction (Api.upkeep). *)
  let index (log : Log.t) =
    let mark = mark log and top = top log in
    if top > mark then begin
      Log.rows log
        "SELECT hash, author, created_at, body FROM envelopes INDEXED BY \
         envelopes_local_order WHERE local_order > ? AND local_order <= ? AND \
         kind = 'summary' AND retracted_by IS NULL AND (body IS NULL OR \
         instr(body, '\"suggestion\":') > 0)"
        [ Log.i mark; Log.i top ]
      |> List.iter (function
        | [| hash; signer; at; body |] -> (
            let put =
              put log ~hash:(Log.text hash) ~signer:(Log.text signer)
                ~at:(Log.text at)
            in
            match Log.text_opt body with
            | None -> put None
            | Some b -> (
                match pick_of b with Some p -> put (Some p) | None -> ()))
        | _ -> ());
      set_config log k_mark (string_of_int top)
    end;
    Log.rows log ("SELECT p.hash, e.body " ^ settled_sql) []
    |> List.iter (function
      | [| hash; body |] -> (
          match Option.bind (Log.text_opt body) pick_of with
          | Some (s, p) ->
              Log.exec log
                "UPDATE ui_suggestion_picks SET suggestion = ?, prompt = ? \
                 WHERE hash = ?"
                [ Log.s s; Log.s p; hash ]
          | None ->
              Log.exec log "DELETE FROM ui_suggestion_picks WHERE hash = ?"
                [ hash ])
      | _ -> ())

  (* Every pick of a summary still standing, oldest first: (suggestion, signing key, signed at,
     prompt id). *)
  let picks (log : Log.t) =
    Log.rows log
      "SELECT p.suggestion, p.signer, p.created_at, p.prompt FROM \
       ui_suggestion_picks p JOIN envelopes e ON e.hash = p.hash WHERE \
       p.suggestion IS NOT NULL AND e.retracted_by IS NULL ORDER BY \
       p.created_at, p.hash"
      []
    |> List.filter_map (function
      | [| s; signer; at; p |] ->
          Some (Log.text s, Log.text signer, Log.text at, Log.text p)
      | _ -> None)
end

module Items = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_items (
  id TEXT PRIMARY KEY,
  hash TEXT UNIQUE,
  author TEXT,
  kind TEXT,
  subject TEXT,
  voice TEXT,
  to_circle INTEGER NOT NULL DEFAULT 0,
  to_members TEXT NOT NULL DEFAULT '[]',
  title TEXT,
  detail TEXT,
  about TEXT,
  options TEXT NOT NULL DEFAULT '[]',
  default_option TEXT,
  deadline_at TEXT,
  created_at TEXT NOT NULL,
  sent_at TEXT,
  local INTEGER NOT NULL DEFAULT 0,
  drafted_title TEXT,
  drafted_detail TEXT,
  read_at TEXT,
  fresh INTEGER NOT NULL DEFAULT 0,
  done TEXT,
  done_at TEXT,
  closed INTEGER NOT NULL DEFAULT 0,
  closes_unix REAL,
  reviewed_at TEXT,
  review TEXT,
  adopted TEXT,
  quote TEXT,
  link TEXT,
  credit TEXT,
  archived_at TEXT,
  clock_due INTEGER NOT NULL DEFAULT 0,
  archived_why TEXT,
  kept_at TEXT,
  ideas TEXT
);
CREATE INDEX IF NOT EXISTS ui_items_created ON ui_items (created_at, id);
CREATE INDEX IF NOT EXISTS ui_items_about ON ui_items (about);
CREATE TABLE IF NOT EXISTS ui_item_answers (
  hash TEXT PRIMARY KEY,
  item TEXT,
  author TEXT,
  voice TEXT,
  text TEXT,
  created_at TEXT,
  counts INTEGER,
  in_time INTEGER,
  at_z INTEGER
);
CREATE INDEX IF NOT EXISTS ui_item_answers_item ON ui_item_answers (item, created_at);
CREATE TABLE IF NOT EXISTS ui_item_closes (
  hash TEXT PRIMARY KEY,
  item TEXT,
  author TEXT,
  closed INTEGER,
  answer TEXT,
  voice TEXT,
  created_at TEXT,
  counts INTEGER,
  at_z INTEGER
);
CREATE INDEX IF NOT EXISTS ui_item_closes_item ON ui_item_closes (item, created_at);
CREATE TABLE IF NOT EXISTS ui_item_picks (
  hash TEXT PRIMARY KEY,
  item TEXT,
  author TEXT,
  option TEXT,
  created_at TEXT,
  created_unix REAL,
  counts INTEGER
);
CREATE INDEX IF NOT EXISTS ui_item_picks_item ON ui_item_picks (item, created_unix);
|}

  (* DIG-102: set once the items indexed before an item's own time had to be in the Z form are
     brought under that rule. *)
  let k_items_z = "ui_items_created_z"

  (* DIG-673: a signed time as an instant-ordered text: the Z form at a fixed three fraction digits,
     an offset form brought to UTC, so text order is time order (12:00:00.5Z after 12:00:00Z, which
     raw text puts the other way). A text SQLite cannot read as a time is its own key. [created_key]
     is this of created_at; the signed created_at stays the value shown. [instant_param_sql] is the
     key of one parameter, a time in the Z form (a cursor row's created_at, since, until), which
     SQLite always reads. *)
  let instant_format = "'%Y-%m-%dT%H:%M:%fZ'"

  let instant_key_sql e =
    "COALESCE(strftime(" ^ instant_format ^ ", " ^ e ^ "), " ^ e ^ ")"

  let instant_param_sql = "strftime(" ^ instant_format ^ ", ?)"

  (* An item's rank: 0 for a Draft or New one ([status_sql]), 1 for a Read one. *)
  let rank_sql =
    "CASE WHEN sent_at IS NULL OR read_at IS NULL OR fresh = 1 THEN 0 ELSE 1 \
     END"

  (* ISS-85004: a credit's [adopted]. ISS-85463: the [quote] of the message an item came from.
     DIG-124: [link], where a work notice's or a credit's idea was filed.
     ISS-88476: [archived_at], when the member archived it out of their Inbox, and [clock_due], set
     on the member's own question or choice until the clock closing it has made it New again.
     DIG-507: [archived_why], why the node archived it by itself (age_out); NULL when the member
     did. DIG-683: [kept_at], when the member moved it back to their Inbox; the node archives it by
     itself no more. *)
  let init (log : Log.t) =
    Log.check log.db (Sqlite3.exec log.db schema);
    (* codegen-lint-ignore: SQLite column names added to ui_items, not item subjects *)
    add_columns log
      [
        ("ui_items", "adopted", "TEXT");
        ("ui_items", "quote", "TEXT");
        ("ui_items", "link", "TEXT");
        ("ui_items", "credit", "TEXT");
        ("ui_items", "archived_at", "TEXT");
        ("ui_items", "clock_due", "INTEGER NOT NULL DEFAULT 0");
        ("ui_items", "archived_why", "TEXT");
        ("ui_items", "kept_at", "TEXT");
        ("ui_items", "ideas", "TEXT");
        ("ui_item_answers", "counts", "INTEGER");
        ("ui_item_picks", "counts", "INTEGER");
        ("ui_item_answers", "in_time", "INTEGER");
        ("ui_item_closes", "counts", "INTEGER");
        ("ui_item_answers", "at_z", "INTEGER");
        ("ui_item_closes", "at_z", "INTEGER");
      ];
    (* DIG-99: [at_z] on the answers and closes indexed before the column existed. *)
    List.iter
      (fun table ->
        Log.rows log
          (Printf.sprintf "SELECT hash, created_at FROM %s WHERE at_z IS NULL"
             table)
          []
        |> List.iter (function
          | [| h; at |] ->
              Log.exec log
                (Printf.sprintf "UPDATE %s SET at_z = ? WHERE hash = ?" table)
                [ Log.i (if Time_fmt.is_z (Log.text at) then 1 else 0); h ]
          | _ -> ()))
      [ "ui_item_answers"; "ui_item_closes" ];
    (* DIG-102: an item that reached the member signed at a time not in the Z form is unreadable
       (Api.Inbox.index_item); one indexed before that rule is kept as unreadable once. *)
    if Log.get_config log k_items_z <> Some "1" then (
      Log.rows log
        "SELECT hash, created_at FROM ui_items WHERE kind IS NOT NULL AND hash \
         IS NOT NULL AND id = hash"
        []
      |> List.iter (function
        | [| h; at |] when not (Time_fmt.is_z (Log.text at)) ->
            Log.exec log "DELETE FROM ui_items WHERE hash = ?" [ h ];
            Log.exec log
              "INSERT INTO ui_items (id, hash, created_at) VALUES (?, ?, ?)"
              [ h; h; at ]
        | _ -> ());
      Log.set_config log k_items_z "1");
    (* DIG-219: an item's place in the Inbox, Draft and New first ([rank_sql]), stored beside the
       columns it reads, so a page walks ui_items_inbox_key (DIG-679) in its order and stops at its limit rather
       than ranking and sorting every row; the index leaves out the rows this node cannot read.
       table_xinfo, since table_info does not list a generated column. *)
    if
      not
        (Log.rows log "PRAGMA table_xinfo(ui_items)" []
        |> List.exists (fun r ->
            Array.length r > 1 && Log.text r.(1) = "inbox_rank"))
    then
      Log.exec log
        ("ALTER TABLE ui_items ADD COLUMN inbox_rank INTEGER GENERATED ALWAYS \
          AS (" ^ rank_sql ^ ") VIRTUAL")
        [];
    (* DIG-673: [created_key], the order of the questions list (questions_sql), and the index it
       walks. *)
    if
      not
        (Log.rows log "PRAGMA table_xinfo(ui_items)" []
        |> List.exists (fun r ->
            Array.length r > 1 && Log.text r.(1) = "created_key"))
    then
      Log.exec log
        ("ALTER TABLE ui_items ADD COLUMN created_key TEXT GENERATED ALWAYS AS \
          ("
        ^ instant_key_sql "created_at"
        ^ ") VIRTUAL")
        [];
    Log.exec log
      "CREATE INDEX IF NOT EXISTS ui_items_questions ON ui_items (created_key, \
       id) WHERE kind = 'question'"
      [];
    (* DIG-679: the Inbox page's order, rank then the instant ([created_key]) newest first, under
       its own name: CREATE INDEX IF NOT EXISTS keeps an index of an older shape under the old
       name, which the page no longer walks and is dropped. *)
    Log.exec log
      "CREATE INDEX IF NOT EXISTS ui_items_inbox_key ON ui_items (inbox_rank, \
       created_key DESC, id DESC) WHERE kind IS NOT NULL"
      [];
    Log.exec log "DROP INDEX IF EXISTS ui_items_inbox" [];
    (* DIG-554: the follow-ups still to decide, found without a scan. After add_columns, which an
       older store needs before the column exists. *)
    Log.exec log
      "CREATE INDEX IF NOT EXISTS ui_item_answers_undecided ON ui_item_answers \
       (item) WHERE counts IS NULL"
      [];
    Log.exec log
      "CREATE INDEX IF NOT EXISTS ui_item_picks_undecided ON ui_item_picks \
       (item) WHERE counts IS NULL"
      [];
    Log.exec log
      "CREATE INDEX IF NOT EXISTS ui_item_closes_undecided ON ui_item_closes \
       (item) WHERE counts IS NULL"
      []

  (* ISS-88476: an item is a draft, New or Read; settling it never takes it out of the Inbox, an
     Archive does. "done" stays in the spec's enum for readers of older nodes and is never read. *)
  let statuses =
    Gen.Item_status.(
      List.filter
        (function Draft | New | Read -> true | Done | Undefined _ -> false)
        all
      |> List.map to_string)

  type row = {
    id : string;
    hash : string option;
    author : string;  (** identity *)
    item : Item.t;
    to_ : Item.to_;
    created_at : string;
    sent_at : string option;
    local : bool;
    drafted : (string * string) option;  (** the agent's title and detail *)
    read_at : string option;
    done_ : string option;
    closed_flag : bool;
    closes_unix : float option;
    reviewed_at : string option;
    review : string option;
    archived_at : string option;
    archived_why : string option;
        (** DIG-507: why the node archived it by itself; None when the member
            did *)
    status : string;  (** at the time it was read *)
  }

  let real = function
    | Some f -> Sqlite3.Data.FLOAT f
    | None -> Sqlite3.Data.NULL

  let bool b = Log.i (if b then 1 else 0)

  let options_json (l : Item.option_ list) =
    Yojson.Safe.to_string (`List (List.map Item.option_json l))

  let options_of s =
    match Yojson.Safe.from_string s with
    | j -> (
        match Item.options_of (`Assoc [ ("options", j) ]) with
        | Ok l -> l
        | Error _ -> [])
    | exception _ -> []

  (* The status, for this member (ISS-88476): a draft until it is sent; New until opened, and New
     again on new activity (a counted follow-up from someone else, its close by the clock)
     or a Mark unread ([fresh]); Read after. The CTE's first parameter is [now], unix. *)
  let status_sql =
    "CASE WHEN sent_at IS NULL THEN 'draft' WHEN read_at IS NULL OR fresh = 1 \
     THEN 'new' ELSE 'read' END"

  let columns =
    "id, hash, author, kind, subject, voice, to_circle, to_members, title, \
     detail, about, options, default_option, deadline_at, created_at, sent_at, \
     local, drafted_title, drafted_detail, read_at, done, closed, closes_unix, \
     reviewed_at, review, adopted, quote, link, credit, archived_at, \
     archived_why, ideas"

  (* Every item a reader is shown, with its status, its rank (Draft and New first) and whether it is
     shut: closed by a close or a pick, or by the clock at [now]. *)
  let shown =
    Printf.sprintf
      "WITH r AS (SELECT %s, %s AS status, CASE WHEN closed = 1 OR \
       (closes_unix IS NOT NULL AND closes_unix <= ?1) THEN 1 ELSE 0 END AS \
       shut, inbox_rank AS rank, created_key FROM ui_items i WHERE kind IS NOT \
       NULL AND NOT EXISTS (SELECT 1 FROM envelopes e WHERE e.hash = i.hash \
       AND e.retracted_by IS NOT NULL)) "
      columns status_sql

  let ideas_of = function
    | None -> []
    | Some s -> (
        match Yojson.Safe.from_string s with
        | j -> Item.ideas_of_json (Some j)
        | exception Yojson.Json_error _ -> [])

  let ideas_column = function
    | [] -> None
    | l -> Some (Yojson.Safe.to_string (`List (List.map Item.idea_json l)))

  let row_of = function
    | [|
        id;
        hash;
        author;
        kind;
        subject;
        voice;
        to_circle;
        to_members;
        title;
        detail;
        about;
        options;
        default_option;
        deadline_at;
        created_at;
        sent_at;
        local;
        drafted_title;
        drafted_detail;
        read_at;
        done_;
        closed;
        closes_unix;
        reviewed_at;
        review;
        adopted;
        quote;
        link;
        credit;
        archived_at;
        archived_why;
        ideas;
        status;
      |] ->
        Some
          {
            id = Log.text id;
            hash = Log.text_opt hash;
            author = Log.text author;
            item =
              {
                kind = Log.text kind;
                subject = Log.text_opt subject;
                voice = Log.text voice;
                title = Log.text title;
                detail = Log.text detail;
                about = Log.text_opt about;
                options = options_of (Log.text options);
                default = Log.text_opt default_option;
                deadline = Log.text_opt deadline_at;
                adopted = Log.text_opt adopted;
                quote = Log.text_opt quote;
                link = Log.text_opt link;
                credit = Log.text_opt credit;
                ideas = ideas_of (Log.text_opt ideas);
              };
            to_ =
              (if Log.int to_circle = 1 then Circle
               else Members (strings_of_json (Log.text to_members)));
            created_at = Log.text created_at;
            sent_at = Log.text_opt sent_at;
            local = Log.int local = 1;
            drafted =
              (match (Log.text_opt drafted_title, drafted_detail) with
              | Some t, d -> Some (t, Log.text d)
              | None, _ -> None);
            read_at = Log.text_opt read_at;
            done_ = Log.text_opt done_;
            closed_flag = Log.int closed = 1;
            closes_unix =
              (match closes_unix with
              | Sqlite3.Data.FLOAT f -> Some f
              | Sqlite3.Data.INT i -> Some (Int64.to_float i)
              | _ -> None);
            reviewed_at = Log.text_opt reviewed_at;
            review = Log.text_opt review;
            archived_at = Log.text_opt archived_at;
            archived_why =
              (match Log.text_opt archived_at with
              | Some _ -> Log.text_opt archived_why
              | None -> None);
            status = Log.text status;
          }
    | _ -> None

  let select (log : Log.t) ~now where params =
    Log.rows log
      (shown ^ "SELECT " ^ columns ^ ", status FROM r " ^ where)
      (Sqlite3.Data.FLOAT now :: params)
    |> List.filter_map row_of

  let find (log : Log.t) ~now id =
    match select log ~now "WHERE id = ?2" [ Log.s id ] with
    | r :: _ -> Some r
    | [] -> None

  let by_hash (log : Log.t) ~now hash =
    match select log ~now "WHERE hash = ?2" [ Log.s hash ] with
    | r :: _ -> Some r
    | [] -> None

  (* DIG-812: the row of [hash] even when its envelope was retracted, which [by_hash] leaves out. *)
  let by_hash_retracted (log : Log.t) hash =
    Log.rows log
      ("SELECT " ^ columns ^ ", " ^ status_sql
     ^ " AS status FROM ui_items WHERE kind IS NOT NULL AND hash = ?1")
      [ Log.s hash ]
    |> List.filter_map row_of
    |> function
    | r :: _ -> Some r
    | [] -> None

  let to_columns = function
    | Item.Circle -> (Log.i 1, Log.s "[]")
    | Members l -> (Log.i 0, Log.s (json_strings l))

  (* A new row: a draft ([sent_at] None), an own item sent or local, or one that reached the
     member. [read_at] is when it counts as opened: an own item at once. *)
  let add (log : Log.t) ~id ?hash ~author ~(item : Item.t) ~to_ ~created_at
      ?sent_at ?read_at ?closes_unix () =
    let circle, members = to_columns to_ in
    Log.exec log
      "INSERT INTO ui_items (id, hash, author, kind, subject, voice, \
       to_circle, to_members, title, detail, about, options, default_option, \
       deadline_at, created_at, sent_at, local, read_at, closes_unix, adopted, \
       quote, link, credit, ideas) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, \
       ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
      [
        Log.s id;
        Log.opt hash;
        Log.s author;
        Log.s item.kind;
        Log.opt item.subject;
        Log.s item.voice;
        circle;
        members;
        Log.s item.title;
        Log.s item.detail;
        Log.opt item.about;
        Log.s (options_json item.options);
        Log.opt item.default;
        Log.opt item.deadline;
        Log.s created_at;
        Log.opt sent_at;
        bool (Item.local_subject item.subject);
        Log.opt read_at;
        real closes_unix;
        Log.opt item.adopted;
        Log.opt item.quote;
        Log.opt item.link;
        Log.opt item.credit;
        Log.opt (ideas_column item.ideas);
      ]

  (* An envelope this node cannot read, kept so it is opened once. *)
  let add_unreadable (log : Log.t) ~hash ~created_at =
    Log.exec log
      "INSERT OR IGNORE INTO ui_items (id, hash, created_at) VALUES (?, ?, ?)"
      [ Log.s hash; Log.s hash; Log.s created_at ]

  (* DIG-822: the hashes of the items indexed as readable that [authors] signed (every one without). *)
  let read_hashes ?authors (log : Log.t) =
    let cond, p = signed_by authors in
    List.map
      (function [| h |] -> Log.text h | _ -> assert false)
      (Log.rows log
         ("SELECT hash FROM ui_items WHERE kind IS NOT NULL AND local = 0 AND "
        ^ cond)
         p)

  (* DIG-706: the as_work credits indexed as readable whose source message this node now holds and
     which may name someone other than its author: the source is an item whose author is not the
     credit's one member, or a note (a summary envelope), whose author the fold names. The caller
     decides each (Api's credit_names_author); this only keeps the pass from reading every credit. *)
  let credits_to_check (log : Log.t) =
    List.map
      (function [| h |] -> Log.text h | _ -> assert false)
      (Log.rows log
         "SELECT c.hash FROM ui_items c WHERE c.kind IS NOT NULL AND c.local = \
          0 AND c.subject = 'credit' AND COALESCE(c.adopted, 'as_work') = \
          'as_work' AND c.about IS NOT NULL AND c.to_circle = 0 AND (EXISTS \
          (SELECT 1 FROM ui_items s WHERE s.hash = c.about AND s.kind IS NOT \
          NULL AND s.author IS NOT NULL AND NOT \
          (json_array_length(c.to_members) = 1 AND json_extract(c.to_members, \
          '$[0]') = s.author)) OR EXISTS (SELECT 1 FROM envelopes e WHERE \
          e.hash = c.about AND e.kind = 'summary'))"
         [])

  (* DIG-822: an item indexed as readable that the fold no longer reads (its author's key was
     revoked and it is past the cutoff) is dropped and waits, so the next pass keeps it as
     unreadable. *)
  let forget_read (log : Log.t) hashes =
    List.iter
      (fun h ->
        Log.exec log "DELETE FROM ui_items WHERE hash = ? AND local = 0"
          [ Log.s h ];
        Log.exec log
          "INSERT OR IGNORE INTO ui_index_waiting (kind, hash) VALUES ('item', \
           ?)"
          [ Log.s h ])
      hashes

  (* A draft's words and To, and the agent's words kept the first time the member changes them.
     Changed words ([drafted] or a person's own) drop a credit's typed ideas (DIG-842): the page
     then shows what the member wrote. *)
  let edit (log : Log.t) id ~title ~detail ~to_ ~voice ~drafted =
    let circle, members = to_columns to_ in
    Log.exec log
      "UPDATE ui_items SET ideas = CASE WHEN title = ? AND detail = ? THEN \
       ideas END, title = ?, detail = ?, to_circle = ?, to_members = ?, voice \
       = ?, drafted_title = COALESCE(drafted_title, ?), drafted_detail = \
       COALESCE(drafted_detail, ?) WHERE id = ? AND sent_at IS NULL"
      [
        Log.s title;
        Log.s detail;
        Log.s title;
        Log.s detail;
        circle;
        members;
        Log.s voice;
        Log.opt (Option.map fst drafted);
        Log.opt (Option.map snd drafted);
        Log.s id;
      ]

  (* ISS-81609: a local notice from the node told anew: its words replaced in place, and New again
     when [fresh], back from the Archive (ISS-88476). Only a local row is touched, so a signed item
     never changes under its hash. *)
  let revise (log : Log.t) id ~title ~detail ~fresh =
    Log.exec log
      "UPDATE ui_items SET title = ?, detail = ?, read_at = CASE WHEN ? THEN \
       NULL ELSE read_at END, archived_at = CASE WHEN ? THEN NULL ELSE \
       archived_at END, archived_why = CASE WHEN ? THEN NULL ELSE archived_why \
       END WHERE id = ? AND local = 1 AND voice = 'node'"
      [
        Log.s title; Log.s detail; bool fresh; bool fresh; bool fresh; Log.s id;
      ]

  let discard (log : Log.t) id =
    Log.exec log "DELETE FROM ui_items WHERE id = ? AND sent_at IS NULL"
      [ Log.s id ]

  (* A draft sent: it is the envelope [hash] now, created when it was signed, opened by its author.
     [opened] false leaves it New: what the member's agent sent to the member alone was written
     for them to read, not by them.
     An Inbox read on another request's thread can land between the sign and this stamp and index
     the envelope as a row of its own, keyed by the hash; the draft adopts the hash and that copy
     goes, in this one statement, so the item is one row and the send never fails on UNIQUE hash.
     A transaction across the sign would instead invert the lock order with Node.write's mutex.
     ISS-52834 *)
  let sent ?(opened = true) (log : Log.t) id ~hash ~at ~closes_unix =
    Log.exec log
      "UPDATE OR REPLACE ui_items SET hash = ?, created_at = ?, sent_at = ?, \
       read_at = ?, closes_unix = ? WHERE id = ?"
      [
        Log.s hash;
        Log.s at;
        Log.s at;
        Log.opt (if opened then Some at else None);
        real closes_unix;
        Log.s id;
      ]

  let read (log : Log.t) id ~at =
    Log.exec log
      "UPDATE ui_items SET read_at = COALESCE(read_at, ?), fresh = 0 WHERE id \
       = ?"
      [ Log.s at; Log.s id ]

  (* Settled for the member, for [why] (item_done): the first reason stands. It stays in the Inbox
     (ISS-88476); [read] when the member settled it themselves, so it is opened as well. *)
  let settle (log : Log.t) ?(read = false) id ~why ~at =
    Log.exec log
      "UPDATE ui_items SET done = COALESCE(done, ?), done_at = \
       COALESCE(done_at, ?), read_at = CASE WHEN ? THEN COALESCE(read_at, ?) \
       ELSE read_at END, fresh = CASE WHEN ? THEN 0 ELSE fresh END WHERE id = \
       ?"
      [ Log.s why; Log.s at; bool read; Log.s at; bool read; Log.s id ]

  (* ISS-88476: Archive takes the item out of the member's Inbox, for them alone; new activity on
     it brings it back (freshen). The member's own Archive ends a keep (unarchive). *)
  let archive (log : Log.t) id ~at =
    Log.exec log
      "UPDATE ui_items SET archived_why = CASE WHEN archived_at IS NULL THEN \
       NULL ELSE archived_why END, archived_at = COALESCE(archived_at, ?), \
       kept_at = NULL WHERE id = ?"
      [ Log.s at; Log.s id ]

  (* DIG-683: the member moving an item back to their Inbox at [at] keeps it there: age_out never
     archives it again, until the member archives it themselves. *)
  let unarchive (log : Log.t) id ~at =
    Log.exec log
      "UPDATE ui_items SET archived_at = NULL, archived_why = NULL, kept_at = \
       COALESCE(kept_at, ?) WHERE id = ?"
      [ Log.s at; Log.s id ]

  (* DIG-507: days a settled item stays in the Inbox with nothing new on it, and days a notice
     nobody acts on stays there unchanged, before the node archives it by itself. *)
  let settled_days = 7
  let unchanged_days = 30

  (* The newest answer or pick on the item being updated, else ''. *)
  let last_follow_up =
    "COALESCE((SELECT MAX(at) FROM (SELECT a.created_at AS at FROM \
     ui_item_answers a WHERE a.item = ui_items.hash UNION ALL SELECT \
     p.created_at FROM ui_item_picks p WHERE p.item = ui_items.hash)), '')"

  (* DIG-683: the newest close or reopen of the item being updated that counts, else ''. DIG-730:
     only what Api.Inbox.standing could stand on is activity: a close decided to count (by the
     item's author, under a valid key; decide_follow_ups) and signed in the Z form. A rejected or
     undecided close is kept but postpones nothing. *)
  let last_close =
    "COALESCE((SELECT MAX(c.created_at) FROM ui_item_closes c WHERE c.item = \
     ui_items.hash AND c.counts = 1 AND c.at_z = 1), '')"

  (* DIG-507: the node archives by itself, at [now], every item the member has opened (never a
     draft or a New one) that waits on nobody any more: [settled] once it has been settled, or shut
     by the clock, or closed (by its author, or by its picks), for [settled_days] with no answer,
     pick or close since; [unchanged] once a notice from a
     member or an agent, which nothing settles but the member, has had no answer for
     [unchanged_days]. A notice from the node is settled by its own cause and never ages out
     while that cause holds. New activity brings either back, as it brings back what the member
     archived (freshen, revise, clock_close). Never an item the member moved back to their Inbox
     (unarchive, DIG-683). *)
  let age_out (log : Log.t) ~now =
    let before days = Time_fmt.of_unix (now -. (float_of_int days *. 86400.)) in
    let settled = before settled_days and unchanged = before unchanged_days in
    let opened =
      "archived_at IS NULL AND sent_at IS NOT NULL AND read_at IS NOT NULL AND \
       fresh = 0 AND kind IS NOT NULL AND subject IS NOT 'adoption' AND \
       kept_at IS NULL"
    in
    Log.exec log
      ("UPDATE ui_items SET archived_at = ?1, archived_why = 'settled' WHERE "
     ^ opened
     ^ " AND ((done IS NOT NULL AND done_at <= ?2) OR (done IS NULL AND \
        closes_unix IS NOT NULL AND closes_unix <= ?3) OR (done IS NULL AND \
        closed = 1 AND created_at <= ?2 AND " ^ last_close ^ " <= ?2)) AND "
     ^ last_follow_up ^ " <= ?2")
      [
        Log.s (Time_fmt.of_unix now);
        Log.s settled;
        Sqlite3.Data.FLOAT (now -. (float_of_int settled_days *. 86400.));
      ];
    Log.exec log
      ("UPDATE ui_items SET archived_at = ?1, archived_why = 'unchanged' WHERE "
     ^ opened
     ^ " AND kind = 'notice' AND voice IS NOT 'node' AND done IS NULL AND \
        created_at <= ?2 AND " ^ last_follow_up ^ " <= ?2")
      [ Log.s (Time_fmt.of_unix now); Log.s unchanged ]

  (* Mark unread: New until the member opens it again. *)
  let unread (log : Log.t) id =
    Log.exec log
      "UPDATE ui_items SET fresh = 1 WHERE id = ? AND sent_at IS NOT NULL"
      [ Log.s id ]

  (* ISS-64736, ISS-88476, DIG-535: a counted follow-up (an answer or reply by a reader, or a pick
     that counts) from someone else is new activity on the item [hash] for the member [me] when
     the item is theirs, names them, or they have answered it themselves: it is New again and
     back in their Inbox, out of the Archive. The caller decides what counts (Api.Inbox.index_now);
     see docs/design.md. *)
  let freshen (log : Log.t) hash ~me =
    Option.iter
      (fun m ->
        Log.exec log
          "UPDATE ui_items SET fresh = 1, archived_at = NULL, archived_why = \
           NULL WHERE hash = ? AND voice <> 'node' AND (author = ? OR \
           (to_circle = 0 AND EXISTS (SELECT 1 FROM json_each(to_members) \
           WHERE value = ?)) OR EXISTS (SELECT 1 FROM ui_item_answers a WHERE \
           a.item = ui_items.hash AND a.author = ?))"
          [ Log.s hash; Log.s m; Log.s m; Log.s m ])
      me

  (* ISS-88476: the member's own question or choice closed by the clock at [now] since it was due
     is new activity: New again and out of the Archive, once. [sent] marks one due. *)
  let clock_close (log : Log.t) ~now =
    Log.exec log
      "UPDATE ui_items SET fresh = 1, archived_at = NULL, archived_why = NULL, \
       clock_due = 0 WHERE clock_due = 1 AND closed = 0 AND closes_unix IS NOT \
       NULL AND closes_unix <= ?"
      [ Sqlite3.Data.FLOAT now ]

  let due (log : Log.t) id =
    Log.exec log
      "UPDATE ui_items SET clock_due = 1 WHERE id = ? AND kind IN ('question', \
       'choice') AND voice <> 'node'"
      [ Log.s id ]

  let set_closed (log : Log.t) id ~closed ~closes_unix =
    Log.exec log "UPDATE ui_items SET closed = ?, closes_unix = ? WHERE id = ?"
      [ bool closed; real closes_unix; Log.s id ]

  (* What the member's agent's reading run did with the item (ISS-52611 writes it). *)
  let set_review (log : Log.t) id ~at ~review =
    Log.exec log "UPDATE ui_items SET reviewed_at = ?, review = ? WHERE id = ?"
      [ Log.s at; Log.opt review; Log.s id ]

  (* ISS-52613: every prompt suggestion this node can read, sent or received, oldest first, with
     whether its author retracted it: (hash, author, created_at, change, text, named judges,
     retracted). A suggestion's title is its change line and its detail the prompt. *)
  let suggestions (log : Log.t) =
    Log.rows log
      "SELECT i.hash, i.author, i.created_at, i.title, i.detail, i.to_members, \
       EXISTS (SELECT 1 FROM envelopes e WHERE e.hash = i.hash AND \
       e.retracted_by IS NOT NULL) FROM ui_items i WHERE i.subject = \
       'suggestion' AND i.kind = 'choice' AND i.hash IS NOT NULL AND i.sent_at \
       IS NOT NULL ORDER BY i.created_at, i.hash"
      []
    |> List.filter_map (function
      | [| hash; author; at; title; detail; members; retracted |] ->
          Some
            ( Log.text hash,
              Log.text author,
              Log.text at,
              Log.text title,
              Log.text detail,
              strings_of_json (Log.text members),
              Log.int retracted = 1 )
      | _ -> None)

  let kinds = K.(List.map to_string [ Item; Item_answer; Item_close; Decision ])

  (* The [kind] envelopes (one of [kinds]) the index has no row for yet, read past its watermark
     (Index_mark); [Index_mark.settle] once the pass has indexed them. *)
  let unindexed (log : Log.t) kind =
    let table =
      match K.of_string kind with
      | Ok K.Item -> "ui_items"
      | Ok K.Item_answer -> "ui_item_answers"
      | Ok K.Item_close -> "ui_item_closes"
      | _ -> "ui_item_picks"
    in
    Index_mark.read log ~table kind

  let counts_of = function Sqlite3.Data.INT i -> Some (i = 1L) | _ -> None

  type answer = {
    a_hash : string;
    a_author : string;
    a_voice : string;
    text : string;
    a_at : string;
    a_counts : bool option;
        (** DIG-554: whether it counts, decided once; None until its item is
            here *)
    a_z : bool;
        (** DIG-99: its signed time is in the Z form, read once where it is
            indexed. One that is not is kept and shown and counts for nothing
            (Api.Inbox.counted_answers, answer_in_time). *)
  }

  (* [answer] None: an envelope this node cannot read. *)
  let put_answer (log : Log.t) ~hash ~created_at answer =
    match answer with
    | Some (item, author, voice, text) ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_item_answers (hash, item, author, voice, \
           text, created_at, at_z) VALUES (?, ?, ?, ?, ?, ?, ?)"
          [
            Log.s hash;
            Log.s item;
            Log.s author;
            Log.s voice;
            Log.s text;
            Log.s created_at;
            bool (Time_fmt.is_z created_at);
          ]
    | None ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_item_answers (hash, created_at, at_z) \
           VALUES (?, ?, ?)"
          [ Log.s hash; Log.s created_at; bool (Time_fmt.is_z created_at) ]

  let answers (log : Log.t) item =
    Log.rows log
      "SELECT hash, author, voice, text, created_at, counts, at_z FROM \
       ui_item_answers WHERE item = ? ORDER BY created_at, hash"
      [ Log.s item ]
    |> List.filter_map (function
      | [| h; a; v; t; at; n; z |] ->
          Some
            {
              a_hash = Log.text h;
              a_author = Log.text a;
              a_voice = Log.text v;
              text = Log.text t;
              a_at = Log.text at;
              a_counts = counts_of n;
              a_z = counts_of z = Some true;
            }
      | _ -> None)

  type close = {
    c_hash : string;
    c_author : string;
    closed : bool;
    answer : string option;
    c_voice : string;
    c_at : string;
    c_counts : bool option;
        (** as [a_counts]: by the item's author, in force *)
    c_z : bool;
        (** as [a_z]: a close or reopen not in the Z form stands nowhere *)
  }

  let put_close (log : Log.t) ~hash ~created_at close =
    match close with
    | Some (item, author, closed, answer, voice) ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_item_closes (hash, item, author, closed, \
           answer, voice, created_at, at_z) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
          [
            Log.s hash;
            Log.s item;
            Log.s author;
            bool closed;
            Log.opt answer;
            Log.s voice;
            Log.s created_at;
            bool (Time_fmt.is_z created_at);
          ]
    | None ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_item_closes (hash, created_at, at_z) \
           VALUES (?, ?, ?)"
          [ Log.s hash; Log.s created_at; bool (Time_fmt.is_z created_at) ]

  let closes (log : Log.t) item =
    Log.rows log
      "SELECT hash, author, closed, answer, voice, created_at, counts, at_z \
       FROM ui_item_closes WHERE item = ? ORDER BY created_at DESC, hash DESC"
      [ Log.s item ]
    |> List.filter_map (function
      | [| h; a; c; ans; v; at; n; z |] ->
          Some
            {
              c_hash = Log.text h;
              c_author = Log.text a;
              closed = Log.int c = 1;
              answer = Log.text_opt ans;
              c_voice = Log.text v;
              c_at = Log.text at;
              c_counts = counts_of n;
              c_z = counts_of z = Some true;
            }
      | _ -> None)

  type pick = {
    p_hash : string;
    p_author : string;
    option : string;
    p_at : string;
    p_unix : float;
    p_counts : bool option;  (** as [a_counts] *)
  }

  let put_pick (log : Log.t) ~hash ~created_at ~created_unix pick =
    let item, author, option =
      match pick with
      | Some (i, a, o) -> (Log.s i, Log.s a, Log.s o)
      | None -> Sqlite3.Data.(NULL, NULL, NULL)
    in
    Log.exec log
      "INSERT OR REPLACE INTO ui_item_picks (hash, item, author, option, \
       created_at, created_unix) VALUES (?, ?, ?, ?, ?, ?)"
      [
        Log.s hash;
        item;
        author;
        option;
        Log.s created_at;
        Sqlite3.Data.FLOAT created_unix;
      ]

  (* Every pick on [item], oldest first. *)
  let picks (log : Log.t) item =
    Log.rows log
      "SELECT hash, author, option, created_at, created_unix, counts FROM \
       ui_item_picks WHERE item = ? ORDER BY created_unix, hash"
      [ Log.s item ]
    |> List.filter_map (function
      | [| h; a; o; at; u; n |] ->
          Some
            {
              p_hash = Log.text h;
              p_author = Log.text a;
              option = Log.text o;
              p_at = Log.text at;
              p_unix =
                (match u with
                | Sqlite3.Data.FLOAT f -> f
                | Sqlite3.Data.INT i -> Int64.to_float i
                | _ -> 0.0);
              p_counts = counts_of n;
            }
      | _ -> None)

  (* DIG-554: the answers and the picks whose result is not decided yet and whose item is here, as
     (item hash, follow-up hash). *)
  let undecided (log : Log.t) table =
    Log.rows log
      (Printf.sprintf
         "SELECT f.item, f.hash FROM %s f WHERE f.counts IS NULL AND f.item IS \
          NOT NULL AND EXISTS (SELECT 1 FROM ui_items i WHERE i.hash = f.item \
          AND i.kind IS NOT NULL) ORDER BY f.created_at, f.hash"
         table)
      []
    |> List.filter_map (function
      | [| i; h |] -> Some (Log.text i, Log.text h)
      | _ -> None)

  let undecided_answers log = undecided log "ui_item_answers"
  let undecided_picks log = undecided log "ui_item_picks"
  let undecided_closes log = undecided log "ui_item_closes"

  let decide (log : Log.t) table hash counts =
    Log.exec log
      (Printf.sprintf "UPDATE %s SET counts = ? WHERE hash = ?" table)
      [ bool counts; Log.s hash ]

  let decide_answer log = decide log "ui_item_answers"
  let decide_pick log = decide log "ui_item_picks"
  let decide_close log = decide log "ui_item_closes"

  (* DIG-100: which of [item]'s answers are in time (Api.Inbox.counted_answers), stored on their
     rows so that [answer_in_time] reads the OCaml rule rather than restating it. *)
  let set_in_time (log : Log.t) item in_time =
    Log.exec log "UPDATE ui_item_answers SET in_time = 0 WHERE item = ?"
      [ Log.s item ];
    List.iter
      (fun h ->
        Log.exec log "UPDATE ui_item_answers SET in_time = 1 WHERE hash = ?"
          [ Log.s h ])
      in_time

  (* DIG-554, DIG-101: the items, answers, closes and picks indexed as unreadable, which is how one
     signed by a key the fold did not know yet is kept. Dropped so the next pass opens them again:
     those signed by [authors] (DIG-236), every one without. *)
  let forget_unread ?authors (log : Log.t) =
    let cond, p = signed_by authors in
    let where = " AND " ^ cond in
    Index_mark.forget ?authors log
      [
        (K.to_string K.Item, "ui_items", "kind IS NULL AND local = 0");
        (K.to_string K.Item_answer, "ui_item_answers", "item IS NULL");
        (K.to_string K.Item_close, "ui_item_closes", "item IS NULL");
        (K.to_string K.Decision, "ui_item_picks", "item IS NULL");
      ];
    Log.exec log
      ("DELETE FROM ui_items WHERE kind IS NULL AND local = 0" ^ where)
      p;
    List.iter
      (fun table ->
        Log.exec log
          (Printf.sprintf "DELETE FROM %s WHERE item IS NULL" table ^ where)
          p)
      [ "ui_item_answers"; "ui_item_closes"; "ui_item_picks" ]

  (* The rule changed, or the fold's reading of [authors] did (DIG-236): every stored result, or
     those of the follow-ups [authors] signed, is undecided again. *)
  let forget_decisions ?authors (log : Log.t) =
    let cond, p = signed_by authors in
    let where = " WHERE " ^ cond in
    Log.exec log
      ("UPDATE ui_item_answers SET counts = NULL, in_time = NULL" ^ where)
      p;
    Log.exec log ("UPDATE ui_item_picks SET counts = NULL" ^ where) p;
    Log.exec log ("UPDATE ui_item_closes SET counts = NULL" ^ where) p

  (* DIG-535, DIG-554: SQL fragments for what counts as a follow-up, over the row [r] of [shown].
     Whether one counts is decided once, in OCaml (Api.Inbox.decide_follow_ups), when it and its
     item are both in the index, and stored in its [counts] column. These fragments read it and
     repeat no part of that rule. An answer counts when its author is a reader of the item; a pick,
     when it is by a reader, of an offered option, before the deadline. All of that is stored. What
     stays a read-time fold is a reader's first pick (Api.Inbox.picks): here any counted pick by
     the author is enough, which can differ only for a second pick by the same reader.

     DIG-87, DIG-100: whether an answer on a question is in time (signed before the question
     stopped taking answers) is Api.Inbox.counted_answers, and Api.Inbox.index_now stores its result
     in [in_time] for every item a pass touches; this reads it and states no part of the rule.

     DIG-99: an answer whose signed time is not in the Z form counts for nothing on any item, read
     once where it is indexed into [at_z] (a pick's is folded into its [counts], a close's into
     Api.Inbox.standing); it is still kept and shown. *)
  let answer_in_time =
    "(a.at_z = 1 AND (r.kind IS NOT 'question' OR a.in_time = 1))"

  let answer_by who =
    "EXISTS (SELECT 1 FROM ui_item_answers a WHERE a.item = r.hash AND \
     a.counts = 1 AND " ^ answer_in_time ^ " AND " ^ who "a.author" ^ ")"

  let pick_by who =
    "EXISTS (SELECT 1 FROM ui_item_picks p WHERE p.item = r.hash AND p.counts \
     = 1 AND " ^ who "p.author" ^ ")"

  let acted_by who =
    "(CASE WHEN r.kind = 'question' THEN " ^ answer_by who ^ " ELSE "
    ^ pick_by who ^ " END)"

  let not_author x = x ^ " IS NOT r.author"

  (* DIG-807: an adoption record is no Inbox item. Every read of the Inbox leaves it out with this
     one condition (in_inbox, the Archived state, [page], [thread]); it is read by id alone. *)
  let not_adoption = "r.subject IS NOT 'adoption'"

  (* ISS-64736, DIG-535: whether an item is in the Inbox of the member [me]. An item the member or
     their agent wrote and sent to someone else (a question from their note, one they asked the
     circle) stays out until someone else acts on it: a counted follow-up brings it back. Drafts,
     the node's own items and what their agent wrote to them alone are always in. An archived item
     is out (ISS-88476). Its parameters are [inbox_params me]. *)
  let in_inbox =
    "(" ^ not_adoption
    ^ " AND r.archived_at IS NULL AND (r.sent_at IS NULL OR r.voice = 'node' \
       OR r.author IS NOT ? OR (r.to_circle = 0 AND r.to_members = ?) OR "
    ^ answer_by not_author ^ " OR " ^ pick_by not_author ^ "))"

  let inbox_params me =
    [ Log.opt me; Log.opt (Option.map (fun m -> json_strings [ m ]) me) ]

  (* ISS-86956, ISS-88476, DIG-535: the member's own question or choice, sent to anyone but the
     member, still open and short of a counted follow-up of the kind it asks for (an answer on a
     question, a pick on a choice; a reply never acts): from anyone on a circle one, from someone it
     names on a named one. Its one parameter is the member. *)
  let waiting_on_others =
    "(r.sent_at IS NOT NULL AND r.voice IS NOT 'node' AND r.author IS ? AND \
     r.kind IN ('question', 'choice') AND r.shut = 0 AND CASE WHEN r.to_circle \
     = 1 THEN NOT " ^ acted_by not_author
    ^ " ELSE EXISTS (SELECT 1 FROM json_each(r.to_members) m WHERE m.value IS \
       NOT r.author AND NOT "
    ^ acted_by (fun x -> x ^ " = m.value")
    ^ ") END)"

  (* ISS-88476: an ask of the member: their draft to send, or a question, a choice or an approval
     from someone else or from their node that they have not settled and that is still open. *)
  let waiting_on_you =
    "(r.sent_at IS NULL OR (r.done IS NULL AND r.shut = 0 AND (r.voice = \
     'node' OR r.author IS NOT ?) AND (r.kind IN ('question', 'choice') OR \
     r.subject = 'approval')))"

  let states =
    Gen.Item_state.(
      List.filter
        (function
          | You | Others | Archived -> true | Done | Undefined _ -> false)
        all
      |> List.map to_string)

  (* ISS-88476: the Inbox's views of [me]'s items. Waiting on you is an ask of theirs in their
     Inbox; Waiting on others is their own open question or choice short of an answer, which
     [in_inbox] leaves out, so it alone reads past it; Archived is what they archived. *)
  let state_condition me state =
    let p = inbox_params (Some me) in
    match Gen.Item_state.of_string state with
    | Ok Archived -> ("(r.archived_at IS NOT NULL AND " ^ not_adoption ^ ")", [])
    | Ok Others ->
        ( "(r.archived_at IS NULL AND " ^ waiting_on_others ^ ")",
          [ Log.opt (Some me) ] )
    | _ ->
        ( "(" ^ in_inbox ^ " AND " ^ waiting_on_you ^ ")",
          p @ [ Log.opt (Some me) ] )

  (* An item's name in the Inbox (ISS-86956): the subject it serves, else its kind. [kinds] and
     [subjects] together pass an item serving one of [subjects], or serving none and of one of
     [kinds]. *)
  let named_condition kinds subjects =
    let qs l = String.concat ", " (List.map (fun _ -> "?") l) in
    ( "((r.subject IS NULL AND r.kind IN (" ^ qs kinds ^ ")) OR r.subject IN ("
      ^ qs subjects ^ "))",
      List.map Log.s kinds @ List.map Log.s subjects )

  (* One page of the Inbox: Draft and New first, then the newest by instant ([created_key], DIG-679),
     never by the signed text, in any of [status], of [kind],
     named by [kinds] and [subjects] (named_condition), in any of [state] and written in any of
     [voices] when they are given, starting after the item [after] when it is given. An item with
     no voice reads as the agent's, as [Item.voice_of] reads one (DIG-128). [inbox] names the member whose Inbox it is,
     leaving out what [in_inbox] leaves out but for the state Waiting on others; without it every
     item is read, and [state] reads by status alone. *)
  let page (log : Log.t) ~now ?inbox ?status ?kind ?kinds ?subjects ?state
      ?voices ?after ~limit () =
    let in_any l = String.concat " OR " (List.map fst l) in
    let inbox_condition =
      match (inbox, state) with
      | _, Some [] -> Some ("0", [])
      | None, Some l ->
          (* With no member known, nothing is theirs: Archived, else Waiting on you. *)
          let by_status s =
            match Gen.Item_state.of_string s with
            | Ok Archived -> Some "r.archived_at IS NOT NULL"
            | Ok You -> Some "r.archived_at IS NULL"
            | _ -> None
          in
          Some
            ( "("
              ^ String.concat " OR " ("0" :: List.filter_map by_status l)
              ^ ")",
              [] )
      | Some me, Some l ->
          let l = List.map (state_condition me) (List.sort_uniq compare l) in
          Some ("(" ^ in_any l ^ ")", List.concat_map snd l)
      | Some me, None -> Some (in_inbox, inbox_params (Some me))
      | None, None -> None
    in
    let named =
      match (kinds, subjects) with
      | None, None -> None
      | k, s ->
          Some
            (named_condition
               (Option.value k ~default:[])
               (Option.value s ~default:[]))
    in
    let conditions =
      List.filter_map Fun.id
        [
          Some (not_adoption, []);
          inbox_condition;
          Option.map
            (fun l ->
              ( "status IN ("
                ^ String.concat ", " (List.map (fun _ -> "?") l)
                ^ ")",
                List.map Log.s l ))
            status;
          Option.map (fun k -> ("kind = ?", [ Log.s k ])) kind;
          named;
          Option.map
            (fun l ->
              ( "COALESCE(r.voice, 'agent') IN ("
                ^ String.concat ", " (List.map (fun _ -> "?") l)
                ^ ")",
                List.map Log.s l ))
            voices;
          Option.map
            (fun id ->
              ( "EXISTS (SELECT 1 FROM ui_items c WHERE c.id = ? AND c.kind IS \
                 NOT NULL AND (r.rank > c.inbox_rank OR (r.rank = c.inbox_rank \
                 AND (r.created_key < c.created_key OR (r.created_key = \
                 c.created_key AND r.id < c.id)))))",
                [ Log.s id ] ))
            after;
        ]
    in
    let where =
      match conditions with
      | [] -> ""
      | l -> " WHERE " ^ String.concat " AND " (List.map fst l)
    in
    Log.rows log
      (shown ^ "SELECT " ^ columns ^ ", status FROM r" ^ where
     ^ " ORDER BY rank, created_key DESC, id DESC LIMIT ?")
      ((Sqlite3.Data.FLOAT now :: List.concat_map snd conditions)
      @ [ Log.i limit ])
    |> List.filter_map row_of

  (* DIG-795: the SQL of [questions]; [paged] adds the keyset condition, whose two parameters are the
     cursor row's created_at and id. Parameters, after [now]: the member twice, the cursor's two when
     [paged], the limit. Newest first is by [created_key], the instant (DIG-673), never the signed
     text, and the cursor is compared as the same key. The order is the ui_items_questions index's,
     read backwards, so no sort step is needed (tested by EXPLAIN QUERY PLAN in test_web.ml). *)
  let questions_sql ~paged ~conditions =
    shown ^ "SELECT " ^ columns
    ^ ", status FROM r WHERE kind = 'question' AND sent_at IS NOT NULL AND \
       local = 0 AND voice IS NOT 'node' AND (author = ? OR to_circle = 1 OR \
       EXISTS (SELECT 1 FROM json_each(to_members) m WHERE m.value = ?))"
    ^ String.concat "" (List.map (fun c -> " AND " ^ c) conditions)
    ^ (if paged then " AND (created_key, id) < (" ^ instant_param_sql ^ ", ?)"
       else "")
    ^ " ORDER BY created_key DESC, id DESC LIMIT ?"

  let questions_query ~paged = questions_sql ~paged ~conditions:[]

  (* DIG-796: the filters of [questions] as SQL conditions with their parameters, in the order they
     are written after the reader conditions. Different filters combine with AND, the values of one
     with OR. [askers] match the item's author (an agent writes under its member's identity),
     [voices] read a NULL voice as the agent's, as [page] does (DIG-128), [answerers] match an
     answer with counts = 1 by that identity (the rule of answer_count: late answers and ones not in
     the Z form match), and [since] and [until] are protocol Z texts compared with created_at as
     instants ([created_key], DIG-673), half-open: created_at >= since and created_at < until. *)
  let question_filters ?askers ?voices ?answerers ?since ?until () =
    let in_list column l =
      column ^ " IN (" ^ String.concat ", " (List.map (fun _ -> "?") l) ^ ")"
    in
    List.filter_map Fun.id
      [
        Option.map (fun l -> (in_list "author" l, List.map Log.s l)) askers;
        Option.map
          (fun l -> (in_list "COALESCE(voice, 'agent')" l, List.map Log.s l))
          voices;
        Option.map
          (fun l ->
            ( "EXISTS (SELECT 1 FROM ui_item_answers a WHERE a.item = r.hash \
               AND a.counts = 1 AND " ^ in_list "a.author" l ^ ")",
              List.map Log.s l ))
          answerers;
        Option.map
          (fun t -> ("created_key >= " ^ instant_param_sql, [ Log.s t ]))
          since;
        Option.map
          (fun t -> ("created_key < " ^ instant_param_sql, [ Log.s t ]))
          until;
      ]

  (* DIG-795: one page of every question the member [me] can read, newest first by its own
     created_at and then id, starting after the cursor row [after] (its created_at and id) when it
     is given. A question is a row of kind question that was sent, is not local and not the node's
     own, and that [me] wrote, that is to the circle or that names [me]; archived questions and the
     member's own ones the Inbox hides are in. [closed] is the [shut] of [shown], so the clock
     closes it too. Retracted items are out, as everywhere. It reads only; the answers are
     Api.Inbox.answers. *)
  let questions (log : Log.t) ~now ~me ?askers ?voices ?answerers ?since ?until
      ?after ~limit () =
    let cursor =
      match after with
      | None -> []
      | Some (created_at, id) -> [ Log.s created_at; Log.s id ]
    in
    let filters =
      question_filters ?askers ?voices ?answerers ?since ?until ()
    in
    Log.rows log
      (questions_sql ~paged:(after <> None) ~conditions:(List.map fst filters))
      ((Sqlite3.Data.FLOAT now :: [ Log.s me; Log.s me ])
      @ List.concat_map snd filters
      @ cursor
      @ [ Log.i limit ])
    |> List.filter_map row_of

  (* The threads in the Inbox of the member [me] holding a Draft or New item, the archived left
     out: the count beside Inbox, one for each bold row. A thread is the Inbox list's
     (ui/src/lib/threads.ts, itemThreadKey): every item about one message, else the item alone.
     DIG-179 *)
  let inbox_count (log : Log.t) ~now ?me () =
    match
      Log.rows log
        (shown
       ^ "SELECT COUNT(DISTINCT COALESCE(r.about, r.id)) FROM r WHERE rank = 0 \
          AND " ^ in_inbox)
        (Sqlite3.Data.FLOAT now :: inbox_params me)
    with
    | [ [| n |] ] -> Log.int n
    | _ -> 0

  (* DIG-225: one thread of the Inbox (ui/src/lib/threads.ts, itemThreadKey), oldest first: the
     items about the message [key], else the item whose id it is, read by the about index whatever
     their age. With [me] known, the items that are theirs: in the Inbox, Waiting on others or the
     Archive (ISS-88476). *)
  let thread (log : Log.t) ~now ?me key =
    let theirs, params =
      match me with
      | None -> (not_adoption, [])
      | Some m ->
          let others, p = state_condition m Gen.Item_state.(to_string Others) in
          ( "(" ^ in_inbox ^ " OR " ^ others
            ^ " OR r.archived_at IS NOT NULL) AND " ^ not_adoption,
            inbox_params (Some m) @ p )
    in
    Log.rows log
      (shown ^ "SELECT " ^ columns
     ^ ", status FROM r WHERE (r.about = ? OR (r.about IS NULL AND r.id = ?)) \
        AND " ^ theirs ^ " ORDER BY created_at, id")
      ((Sqlite3.Data.FLOAT now :: [ Log.s key; Log.s key ]) @ params)
    |> List.filter_map row_of
end

(* DIG-851: where the work filed for a credit's ideas stands. One row per work report envelope (an
   item_answer carrying [work]), kept apart from the answers so a report is never a reply: it makes
   nothing New and is listed in no conversation. What stands is read from the reports by the
   credit's own author. Which of this member's credits still have work to read, and when each link
   was last read, decide what a read run is handed. *)
module Work = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_item_work (
  hash TEXT PRIMARY KEY,
  item TEXT NOT NULL,
  author TEXT NOT NULL,
  created_at TEXT NOT NULL,
  work TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ui_item_work_item ON ui_item_work (item, created_at);
CREATE TABLE IF NOT EXISTS ui_item_work_handed (
  link TEXT PRIMARY KEY,
  at REAL NOT NULL
);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  (* How often a read run is asked, how soon again when it reported no read, and how long after a credit its work is read; the slower pace
     and later end of work that is merged and not yet released (DIG-856); and how many links one
     read takes. *)
  let every = 86_400.0
  let retry = 6.0 *. 3600.0
  let within = 60.0 *. 86_400.0
  let merged_every = 7.0 *. 86_400.0
  let merged_within = 180.0 *. 86_400.0
  let max_links = 30

  (* When the wait of [every] counts from, and what the last run was handed and has not reported. *)
  let k_handed = "inbox_agent_work_handed_at"
  let k_pending = "inbox_agent_work_pending"

  (* How often a link standing at [status] on a credit sent [age] ago is read; [None]: no more. *)
  let pace ~age status =
    match status with
    | Some s when Item.work_final s -> None
    | _ when age <= within -> Some every
    | Some "merged" when age <= merged_within -> Some merged_every
    | _ -> None

  let put (log : Log.t) ~hash ~item ~author ~at work =
    Log.exec log
      "INSERT OR REPLACE INTO ui_item_work (hash, item, author, created_at, \
       work) VALUES (?, ?, ?, ?, ?)"
      [
        Log.s hash;
        Log.s item;
        Log.s author;
        Log.s at;
        Log.s (Yojson.Safe.to_string (Item.work_json work));
      ]

  (* What stands on the item [hash] by the reports of [author] that [keep] and no retract took
     back: each link's newest status, and when it was first reported as that. *)
  let standing ?(keep = fun (_ : Log.row) -> true) (log : Log.t) ~author hash =
    Log.rows log
      "SELECT hash, created_at, work FROM ui_item_work WHERE item = ? AND \
       author = ? ORDER BY created_at, hash"
      [ Log.s hash; Log.s author ]
    |> List.fold_left
         (fun held row ->
           match row with
           | [| h; at; work |]
             when match Log.find log (Log.text h) with
                  | Some r -> r.retracted_by = None && keep r
                  | None -> false ->
               Item.work_of_json
                 (Some (Yojson.Safe.from_string (Log.text work)))
               |> List.fold_left
                    (fun held (link, status) ->
                      match List.assoc_opt link held with
                      | Some (s, _) when s = status -> held
                      | _ ->
                          (link, (status, Log.text at))
                          :: List.remove_assoc link held)
                    held
           | _ -> held)
         []

  (* The member [me]'s sent as_work credits that name a link still to be read ([pace]), newest
     first, each with those links and how often each is read. *)
  let open_credits (log : Log.t) ~me ~now =
    Items.select log ~now
      "WHERE author = ?2 AND subject = 'credit' AND COALESCE(adopted, \
       'as_work') = 'as_work' AND sent_at IS NOT NULL ORDER BY sent_at DESC"
      [ Log.s me ]
    |> List.filter_map (fun (r : Items.row) ->
        match (r.hash, Option.bind r.sent_at Time_fmt.to_unix) with
        | Some hash, Some sent when now -. sent <= merged_within -> (
            let held = standing log ~author:me hash in
            let paced (i : Item.credit_idea) =
              Option.bind i.i_link (fun link ->
                  Option.map
                    (fun p -> (link, p))
                    (pace ~age:(now -. sent)
                       (Option.map fst (List.assoc_opt link held))))
            in
            match List.filter_map paced r.item.ideas with
            | [] -> None
            | links -> Some (r, links))
        | _ -> None)

  let handed_at (log : Log.t) link =
    match
      Log.rows log "SELECT at FROM ui_item_work_handed WHERE link = ?"
        [ Log.s link ]
    with
    | [ [| Sqlite3.Data.FLOAT at |] ] -> Some at
    | _ -> None

  (* The links a read run is owed at [now]: none within [every] of a read, or within [retry] of a
     run that reported none. A link is owed once its own pace has passed since it was last read, at the shortest pace any credit
     naming it asks. Past [max_links] the longest unread go first, so every link is read in
     turn. *)
  let due (log : Log.t) ~me ~now =
    match Option.bind (config log k_handed) float_of_string_opt with
    | Some t when now -. t < every -> []
    | _ ->
        open_credits log ~me ~now |> List.concat_map snd
        |> List.fold_left
             (fun acc (link, p) ->
               match List.assoc_opt link acc with
               | None -> acc @ [ (link, p) ]
               | Some q ->
                   List.map
                     (fun (l, v) -> (l, if l = link then Float.min p q else v))
                     acc)
             []
        |> List.filter_map (fun (link, p) ->
            match handed_at log link with
            | Some at when now -. at < p -> None
            | at -> Some (Option.value at ~default:0.0, link))
        |> List.stable_sort (fun (a, _) (b, _) -> Float.compare a b)
        |> List.filteri (fun i _ -> i < max_links)
        |> List.map snd

  (* [due], kept as handed until [confirm]. A run that is skipped or fails confirms nothing, so the
     same links are owed again after [retry]. *)
  let hand (log : Log.t) ~me ~now =
    let links = due log ~me ~now in
    if links <> [] then begin
      set_config log k_handed (Printf.sprintf "%.3f" (now -. every +. retry));
      set_config log k_pending
        (Yojson.Safe.to_string
           (`Assoc
              [
                ("at", `Float now);
                ("links", `List (List.map (fun l -> `String l) links));
              ]))
    end;
    links

  (* The run read what it was handed: each of those links counts as read when it was handed. *)
  let confirm (log : Log.t) =
    match Option.map Yojson.Safe.from_string (config log k_pending) with
    | Some (`Assoc [ ("at", `Float at); ("links", `List links) ]) ->
        set_config log k_handed (Printf.sprintf "%.3f" at);
        List.iter
          (function
            | `String link ->
                Log.exec log
                  "INSERT OR REPLACE INTO ui_item_work_handed (link, at) \
                   VALUES (?, ?)"
                  [ Log.s link; Sqlite3.Data.FLOAT at ]
            | _ -> ())
          links;
        set_config log k_pending "null"
    | _ -> ()
end

(* ISS-87806: the approvals this node reads (docs/protocol.md, approval), indexed from the log once
   each with every answer to them, so a page reads two queries. An approval or an answer this node
   cannot open is kept as unreadable, and opened again only when the fold's reading of the keys
   changes (DIG-101, [forget_unread]). [request] and [reply] are the
   opened plaintexts. Once an approval ends, its state, when and the keys it needed are kept, so a
   later change of the signer set never reopens one that ended. *)
module Approvals = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_approvals (
  hash TEXT PRIMARY KEY,
  readable INTEGER NOT NULL DEFAULT 0,
  author TEXT,
  readers TEXT NOT NULL DEFAULT '[]',
  request TEXT,
  created_at TEXT,
  item TEXT,
  ended TEXT,
  ended_at REAL,
  needed TEXT,
  effected_at TEXT
);
CREATE INDEX IF NOT EXISTS ui_approvals_created ON ui_approvals (created_at, hash);
CREATE TABLE IF NOT EXISTS ui_approval_answers (
  hash TEXT PRIMARY KEY,
  approval TEXT,
  author TEXT,
  own INTEGER NOT NULL DEFAULT 0,
  reply TEXT,
  created_unix REAL
);
CREATE INDEX IF NOT EXISTS ui_approval_answers_approval ON ui_approval_answers (approval, created_unix);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  type row = {
    hash : string;
    author : string;  (** identity *)
    readers : string list;  (** identities, the author's included *)
    request : Approval.request;
    item : string option;  (** this member's Inbox item for it *)
    ended : (Approval.state * float * string list) option;
        (** the state it ended in, when, and the keys it needed *)
    effected_at : string option;
  }

  (* The [kind] envelopes ("approval" or "approval_answer") the index has no row for yet, read past
     its watermark (Index_mark). *)
  let unindexed (log : Log.t) kind =
    let table =
      if kind = K.to_string K.Approval then "ui_approvals"
      else "ui_approval_answers"
    in
    Index_mark.read log ~table kind

  (* DIG-101: the approvals and answers kept as unreadable, which is how one signed by a key the
     fold did not know yet is kept. Dropped so the next pass opens them again. *)
  let forget_unread ?authors (log : Log.t) =
    let cond, p = signed_by authors in
    let where = " AND " ^ cond in
    Index_mark.forget ?authors log
      [
        (K.to_string K.Approval, "ui_approvals", "readable = 0");
        ( K.to_string K.Approval_answer,
          "ui_approval_answers",
          "approval IS NULL" );
      ];
    Log.exec log ("DELETE FROM ui_approvals WHERE readable = 0" ^ where) p;
    Log.exec log
      ("DELETE FROM ui_approval_answers WHERE approval IS NULL" ^ where)
      p

  (* [opened] None: an approval this node cannot read. *)
  let put (log : Log.t) ~hash opened =
    match opened with
    | Some (author, readers, (r : Approval.request)) ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_approvals (hash, readable, author, \
           readers, request, created_at) VALUES (?, 1, ?, ?, ?, ?)"
          [
            Log.s hash;
            Log.s author;
            Log.s (json_strings readers);
            Log.s (Yojson.Safe.to_string (Approval.request_to_json r));
            Log.s r.created_at;
          ]
    | None ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_approvals (hash, readable) VALUES (?, 0)"
          [ Log.s hash ]

  (* [opened] None: an answer this node cannot read. *)
  let put_answer (log : Log.t) ~hash ~at opened =
    match opened with
    | Some (approval, author, own, (reply : Approval.reply)) ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_approval_answers (hash, approval, author, \
           own, reply, created_unix) VALUES (?, ?, ?, ?, ?, ?)"
          [
            Log.s hash;
            Log.s approval;
            Log.s author;
            Log.i (if own then 1 else 0);
            Log.s (Yojson.Safe.to_string (Approval.reply_to_json reply));
            Sqlite3.Data.FLOAT at;
          ]
    | None ->
        Log.exec log
          "INSERT OR REPLACE INTO ui_approval_answers (hash, created_unix) \
           VALUES (?, ?)"
          [ Log.s hash; Sqlite3.Data.FLOAT at ]

  let columns =
    "hash, author, readers, request, item, ended, ended_at, needed, effected_at"

  let row_of = function
    | [| hash; author; readers; request; item; ended; ended_at; needed; eff |]
      -> (
        match
          Result.bind
            (Approval.parse_json (Log.text request))
            Approval.request_of_json
        with
        | Error _ -> None
        | Ok request ->
            Some
              {
                hash = Log.text hash;
                author = Log.text author;
                readers = strings_of_json (Log.text readers);
                request;
                item = Log.text_opt item;
                ended =
                  (match
                     ( Option.bind (Log.text_opt ended) Approval.state_of_string,
                       ended_at )
                   with
                  | Some s, Sqlite3.Data.FLOAT at ->
                      Some (s, at, strings_of_json (Log.text needed))
                  | _ -> None);
                effected_at = Log.text_opt eff;
              })
    | _ -> None

  (* Every approval this node reads, newest first, at most [limit]. *)
  let page (log : Log.t) ~limit =
    Log.rows log
      (Printf.sprintf
         "SELECT %s FROM ui_approvals a WHERE readable = 1 AND NOT EXISTS \
          (SELECT 1 FROM envelopes e WHERE e.hash = a.hash AND e.retracted_by \
          IS NOT NULL) ORDER BY created_at DESC, hash DESC LIMIT ?"
         columns)
      [ Log.i limit ]
    |> List.filter_map row_of

  (* DIG-220: the approvals a pass still has work on: every one that has not ended, and a signed one
     whose effect is not taken yet. One that ended otherwise is left as the pass that ended it left
     it. *)
  let unsettled (log : Log.t) =
    Log.rows log
      (Printf.sprintf
         "SELECT %s FROM ui_approvals a WHERE readable = 1 AND (ended IS NULL \
          OR (ended = 'signed' AND effected_at IS NULL)) AND NOT EXISTS \
          (SELECT 1 FROM envelopes e WHERE e.hash = a.hash AND e.retracted_by \
          IS NOT NULL) ORDER BY created_at DESC, hash DESC"
         columns)
      []
    |> List.filter_map row_of

  let find (log : Log.t) hash =
    match
      Log.rows log
        (Printf.sprintf
           "SELECT %s FROM ui_approvals WHERE readable = 1 AND hash = ?" columns)
        [ Log.s hash ]
    with
    | [ r ] -> row_of r
    | _ -> None

  let by_item (log : Log.t) item =
    match
      Log.rows log
        (Printf.sprintf
           "SELECT %s FROM ui_approvals WHERE readable = 1 AND item = ?" columns)
        [ Log.s item ]
    with
    | [ r ] -> row_of r
    | _ -> None

  (* The approvals with an answer whose reply names one of [keys]: only such an answer can have
     counted as a signature by one of them (Approval.reply_to_json writes its key verbatim). *)
  let answered_naming (log : Log.t) keys =
    match keys with
    | [] -> []
    | _ ->
        Log.rows log
          ("SELECT DISTINCT approval FROM ui_approval_answers WHERE approval \
            IS NOT NULL AND reply IS NOT NULL AND ("
          ^ String.concat " OR "
              (List.map (fun _ -> "instr(reply, ?) > 0") keys)
          ^ ")")
          (List.map Log.s keys)
        |> List.filter_map (function [| h |] -> Some (Log.text h) | _ -> None)

  (* Every answer to [approval] this node opened: (hash, author, own, reply, unix time). *)
  let answers (log : Log.t) approval =
    Log.rows log
      "SELECT hash, author, own, reply, created_unix FROM ui_approval_answers \
       WHERE approval = ? AND reply IS NOT NULL ORDER BY created_unix, hash"
      [ Log.s approval ]
    |> List.filter_map (function
      | [| hash; author; own; reply; at |] -> (
          match
            Result.bind
              (Approval.parse_json (Log.text reply))
              Approval.reply_of_json
          with
          | Ok reply ->
              Some
                ( Log.text hash,
                  Log.text author,
                  Log.int own = 1,
                  reply,
                  match at with Sqlite3.Data.FLOAT f -> f | _ -> 0. )
          | Error _ -> None)
      | _ -> None)

  let set_item (log : Log.t) hash item =
    Log.exec log "UPDATE ui_approvals SET item = ? WHERE hash = ?"
      [ Log.s item; Log.s hash ]

  let set_ended (log : Log.t) hash ~state ~at ~needed =
    Log.exec log
      "UPDATE ui_approvals SET ended = ?, ended_at = ?, needed = ? WHERE hash \
       = ? AND ended IS NULL"
      [
        Log.s (Approval.state_to_string state);
        Sqlite3.Data.FLOAT at;
        Log.s (json_strings needed);
        Log.s hash;
      ]

  let set_effected (log : Log.t) hash ~at =
    Log.exec log
      "UPDATE ui_approvals SET effected_at = ? WHERE hash = ? AND effected_at \
       IS NULL"
      [ Log.s at; Log.s hash ]
end

(* ISS-52611: what the member's Inbox agent did (docs/design.md, The Inbox agent). An item's review
   lives on its own row (Items.set_review); a note's, which has no row of its own here, lives in
   ui_reviews by its envelope hash. An answer the agent wrote and could not send waits for the
   member in ui_agent_answers, beside the question it answers. *)
module Reviews = struct
  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_reviews (
  hash TEXT PRIMARY KEY,
  reviewed_at TEXT NOT NULL,
  review TEXT
);
CREATE TABLE IF NOT EXISTS ui_agent_answers (
  item TEXT PRIMARY KEY,
  text TEXT NOT NULL,
  reason TEXT,
  created_at TEXT NOT NULL
);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  let set (log : Log.t) hash ~at ~review =
    Log.exec log
      "INSERT INTO ui_reviews (hash, reviewed_at, review) VALUES (?, ?, ?) ON \
       CONFLICT (hash) DO UPDATE SET reviewed_at = excluded.reviewed_at, \
       review = excluded.review"
      [ Log.s hash; Log.s at; Log.opt review ]

  (* The review of the message [hash]: when the run finished and what it did. *)
  let find (log : Log.t) hash =
    match
      Log.rows log "SELECT reviewed_at, review FROM ui_reviews WHERE hash = ?"
        [ Log.s hash ]
    with
    | [ [| at; review |] ] -> Some (Log.text at, Log.text_opt review)
    | _ -> None

  (* How many messages the Inbox agent has reviewed, items and notes, and when it last did. *)
  let totals (log : Log.t) =
    match
      Log.rows log
        "SELECT (SELECT COUNT(*) FROM ui_items WHERE reviewed_at IS NOT NULL) \
         + (SELECT COUNT(*) FROM ui_reviews), MAX((SELECT MAX(reviewed_at) \
         FROM ui_items), (SELECT MAX(reviewed_at) FROM ui_reviews))"
        []
    with
    | [ [| n; last |] ] -> (Log.int n, Log.text_opt last)
    | _ -> (0, None)

  type agent_answer = { text : string; reason : string option; at : string }

  (* The agent's newest unsent answer to the item [item] replaces any earlier one. *)
  let set_agent_answer (log : Log.t) item ~text ~reason ~at =
    Log.exec log
      "INSERT INTO ui_agent_answers (item, text, reason, created_at) VALUES \
       (?, ?, ?, ?) ON CONFLICT (item) DO UPDATE SET text = excluded.text, \
       reason = excluded.reason, created_at = excluded.created_at"
      [ Log.s item; Log.s text; Log.opt reason; Log.s at ]

  let agent_answer (log : Log.t) item =
    match
      Log.rows log
        "SELECT text, reason, created_at FROM ui_agent_answers WHERE item = ?"
        [ Log.s item ]
    with
    | [ [| text; reason; at |] ] ->
        Some
          {
            text = Log.text text;
            reason = Log.text_opt reason;
            at = Log.text at;
          }
    | _ -> None

  (* The member answered it themselves (a note's reply sent from its draft): the agent's is done. *)
  let clear_agent_answer (log : Log.t) item =
    Log.exec log "DELETE FROM ui_agent_answers WHERE item = ?" [ Log.s item ]

  (* ISS-83154: a draft reply the member asked for, to the message [hash]. [asked] waits for the
     next read run, [drafting] was handed to one, and [failed] says why none came; the request is
     deleted once the agent's answer is kept (set_agent_answer). *)
  type draft_request = {
    d_status : string;
    d_at : string;
    d_why : string option;
  }

  let draft_schema =
    {|
CREATE TABLE IF NOT EXISTS ui_reply_drafts (
  hash TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  at TEXT NOT NULL,
  why TEXT
);
|}

  let init_drafts (log : Log.t) =
    Log.check log.db (Sqlite3.exec log.db draft_schema)

  let set_draft (log : Log.t) hash ~status ~at ~why =
    Log.exec log
      "INSERT INTO ui_reply_drafts (hash, status, at, why) VALUES (?, ?, ?, ?) \
       ON CONFLICT (hash) DO UPDATE SET status = excluded.status, at = \
       excluded.at, why = excluded.why"
      [ Log.s hash; Log.s status; Log.s at; Log.opt why ]

  let ask_draft (log : Log.t) hash ~at =
    set_draft log hash
      ~status:Gen.Reply_draft_status.(to_string Asked)
      ~at ~why:None

  let fail_draft (log : Log.t) hash ~at ~why =
    set_draft log hash
      ~status:Gen.Reply_draft_status.(to_string Failed)
      ~at ~why:(Some why)

  let end_draft (log : Log.t) hash =
    Log.exec log "DELETE FROM ui_reply_drafts WHERE hash = ?" [ Log.s hash ]

  let draft_request (log : Log.t) hash =
    match
      Log.rows log "SELECT status, at, why FROM ui_reply_drafts WHERE hash = ?"
        [ Log.s hash ]
    with
    | [ [| status; at; why |] ] ->
        Some
          {
            d_status = Log.text status;
            d_at = Log.text at;
            d_why = Log.text_opt why;
          }
    | _ -> None

  let hashes_with (log : Log.t) status =
    List.filter_map
      (function [| h |] -> Some (Log.text h) | _ -> None)
      (Log.rows log
         "SELECT hash FROM ui_reply_drafts WHERE status = ? ORDER BY at"
         [ Log.s status ])

  (* Whether a draft the member asked for waits for a read run to be handed it. *)
  let drafts_waiting (log : Log.t) =
    hashes_with log Gen.Reply_draft_status.(to_string Asked) <> []

  (* The drafts a read run is handed: every asked one, now drafting. *)
  let hand_drafts (log : Log.t) ~at =
    let hs = hashes_with log Gen.Reply_draft_status.(to_string Asked) in
    List.iter (fun h -> set_draft log h ~status:"drafting" ~at ~why:None) hs;
    hs

  (* A read run that ended: every draft it was handed and did not answer failed, with [why]. *)
  let settle_drafts (log : Log.t) ~at ~why =
    List.iter (fun h -> fail_draft log h ~at ~why) (hashes_with log "drafting")
end

(* DIG-825: the presses of Try again on a "Could not file" notice, one row each, so one reply is
   kept for each press. [asked] waits for the next read run, [handed] was given to one, [answered]
   has the run's reply and [failed] says why none came. The reply is kept on this machine; it is
   never signed, sent or an answer of the item. *)
module Retries = struct
  type press = {
    p_id : int;
    p_item : string;
    p_status : string;
    p_at : string;
    p_reply : string option;
  }

  let schema =
    {|
CREATE TABLE IF NOT EXISTS ui_filing_retries (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  item TEXT NOT NULL,
  status TEXT NOT NULL,
  at TEXT NOT NULL,
  reply TEXT
);
CREATE INDEX IF NOT EXISTS ui_filing_retries_item ON ui_filing_retries (item);
|}

  let init (log : Log.t) = Log.check log.db (Sqlite3.exec log.db schema)

  (* One press: a new row, asked. Each press is its own row, so a second press adds a second reply. *)
  let press (log : Log.t) item ~at =
    Log.exec log
      "INSERT INTO ui_filing_retries (item, status, at, reply) VALUES (?, \
       'asked', ?, NULL)"
      [ Log.s item; Log.s at ]

  let of_row = function
    | [| id; item; status; at; reply |] ->
        Some
          {
            p_id = Log.int id;
            p_item = Log.text item;
            p_status = Log.text status;
            p_at = Log.text at;
            p_reply = Log.text_opt reply;
          }
    | _ -> None

  (* The presses on the item [item], oldest first. *)
  let of_item (log : Log.t) item =
    List.filter_map of_row
      (Log.rows log
         "SELECT id, item, status, at, reply FROM ui_filing_retries WHERE item \
          = ? ORDER BY id"
         [ Log.s item ])

  let with_status (log : Log.t) status =
    List.filter_map of_row
      (Log.rows log
         "SELECT id, item, status, at, reply FROM ui_filing_retries WHERE \
          status = ? ORDER BY id"
         [ Log.s status ])

  (* Whether a press waits for a read run to be handed it. *)
  let waiting (log : Log.t) =
    with_status log Gen.Item_retry_status.(to_string Asked) <> []

  let set (log : Log.t) id ~status ~at ~reply =
    Log.exec log
      "UPDATE ui_filing_retries SET status = ?, at = ?, reply = ? WHERE id = ?"
      [ Log.s status; Log.s at; Log.opt reply; Log.i id ]

  (* The presses a read run is handed: every asked one, now handed. *)
  let hand (log : Log.t) ~at =
    let ps = with_status log Gen.Item_retry_status.(to_string Asked) in
    List.iter (fun p -> set log p.p_id ~status:"handed" ~at ~reply:None) ps;
    ps

  (* The reply a run wrote for a press it was handed. A press that was not handed, or has its reply
     already, is left as it is: false. *)
  let answer (log : Log.t) id ~at ~reply =
    match List.find_opt (fun p -> p.p_id = id) (with_status log "handed") with
    | Some _ ->
        set log id
          ~status:Gen.Item_retry_status.(to_string Answered)
          ~at ~reply:(Some reply);
        true
    | None -> false

  (* A read run that ended: every press it was handed and did not answer failed, with [why]. *)
  let settle (log : Log.t) ~at ~why =
    List.iter
      (fun p ->
        set log p.p_id
          ~status:Gen.Item_retry_status.(to_string Failed)
          ~at ~reply:(Some why))
      (with_status log "handed")
end

(* ISS-86960: global search over full bodies. An FTS5 index a kind holds the text of every feed
   message (ui_search_feed: a summary envelope's text), every Inbox item (ui_search_inbox: its title
   and detail) and every version of the member's notes (ui_search_notes), one document a row, each
   named in ui_search_docs by a key of its kind and its source row. A kind is a table of its own so a
   query ranks only that kind's matches: a word every night's note holds costs the Inbox nothing. Triggers on the source tables keep it current as envelopes fold and
   rows change, so nothing in OCaml has to remember to index a write, and a log the index has not
   seen is filled from its tables once, when the index is made. What a reader may see is not the
   index's to know: a query reads the matches best first and keeps only what the feed, the Inbox and
   the notes would show (Api.Search). *)
module Search = struct
  (* Bumped when a source's text or condition changes: the index is dropped and refilled. *)
  let version = "1"
  let k_version = "ui_search_version"

  type source = {
    name : string;  (** the trigger's prefix *)
    table : string;
    kind : string;
    key : string -> string;  (** the doc's key, from the row named [x] *)
    ref_ : string -> string;  (** the id a hit links to *)
    cond : string -> string;
    body : string -> string;
    columns : string;  (** the columns an update re-indexes on *)
  }

  let sources =
    [
      {
        name = "feed";
        table = "envelopes";
        kind = "feed";
        key = (fun x -> Printf.sprintf "'feed:' || %s.hash" x);
        ref_ = (fun x -> x ^ ".hash");
        cond =
          (fun x ->
            Printf.sprintf
              "%s.kind = 'summary' AND %s.body IS NOT NULL AND \
               json_valid(%s.body) AND json_type(%s.body, '$.text') = 'text' \
               AND json_type(%s.body, '$.status') IS NULL"
              x x x x x);
        body = (fun x -> Printf.sprintf "json_extract(%s.body, '$.text')" x);
        columns = "hash, kind, body";
      };
      {
        name = "inbox";
        table = "ui_items";
        kind = "inbox";
        key = (fun x -> Printf.sprintf "'inbox:' || %s.id" x);
        ref_ = (fun x -> x ^ ".id");
        cond = (fun x -> x ^ ".kind IS NOT NULL");
        body =
          (fun x ->
            Printf.sprintf
              "COALESCE(%s.title, '') || char(10) || COALESCE(%s.detail, '')" x
              x);
        columns = "id, kind, title, detail";
      };
      {
        name = "notes";
        table = "ui_note_versions";
        kind = "notes";
        key = (fun x -> Printf.sprintf "'notes:' || %s.id" x);
        ref_ = (fun x -> x ^ ".note_id");
        cond = (fun x -> x ^ ".text IS NOT NULL");
        body = (fun x -> x ^ ".text");
        columns = "id, note_id, text";
      };
    ]

  let fts s = "ui_search_" ^ s.kind

  let drop_doc s x =
    Printf.sprintf
      "DELETE FROM %s WHERE rowid IN (SELECT doc FROM ui_search_docs WHERE key \
       = %s); DELETE FROM ui_search_docs WHERE key = %s;"
      (fts s) (s.key x) (s.key x)

  (* Adds the doc of row [x] when it holds text: the key first, so the doc takes its rowid. *)
  let add_doc s x =
    Printf.sprintf
      "INSERT INTO ui_search_docs (key) SELECT %s WHERE %s; INSERT INTO %s \
       (rowid, ref, body) SELECT doc, %s, %s FROM ui_search_docs WHERE key = \
       %s;"
      (s.key x) (s.cond x) (fts s) (s.ref_ x) (s.body x) (s.key x)

  let triggers s =
    let t suffix = "ui_search_" ^ s.name ^ "_" ^ suffix in
    [
      ( t "in",
        Printf.sprintf "AFTER INSERT ON %s BEGIN %s END" s.table
          (add_doc s "NEW") );
      ( t "up",
        Printf.sprintf "AFTER UPDATE OF %s ON %s BEGIN %s %s END" s.columns
          s.table (drop_doc s "OLD") (add_doc s "NEW") );
      ( t "del",
        Printf.sprintf "AFTER DELETE ON %s BEGIN %s END" s.table
          (drop_doc s "OLD") );
    ]

  let exec_script (log : Log.t) sql = Log.check log.db (Sqlite3.exec log.db sql)

  let drop (log : Log.t) =
    List.iter
      (fun s ->
        List.iter
          (fun (name, _) -> exec_script log ("DROP TRIGGER IF EXISTS " ^ name))
          (triggers s);
        exec_script log ("DROP TABLE IF EXISTS " ^ fts s))
      sources;
    exec_script log "DROP TABLE IF EXISTS ui_search_docs;"

  let create (log : Log.t) =
    exec_script log
      "CREATE TABLE ui_search_docs (doc INTEGER PRIMARY KEY, key TEXT NOT NULL \
       UNIQUE);";
    List.iter
      (fun s ->
        exec_script log
          (Printf.sprintf
             "CREATE VIRTUAL TABLE %s USING fts5(ref UNINDEXED, body, tokenize \
              = 'unicode61 remove_diacritics 2', prefix = '2 3'); INSERT INTO \
              ui_search_docs (key) SELECT %s FROM %s x WHERE %s; INSERT INTO \
              %s (rowid, ref, body) SELECT d.doc, %s, %s FROM %s x JOIN \
              ui_search_docs d ON d.key = %s WHERE %s;"
             (fts s) (s.key "x") s.table (s.cond "x") (fts s) (s.ref_ "x")
             (s.body "x") s.table (s.key "x") (s.cond "x"));
        List.iter
          (fun (name, sql) ->
            exec_script log (Printf.sprintf "CREATE TRIGGER %s %s" name sql))
          (triggers s))
      sources

  (* The index as this release builds it: made and filled once, and again when [version] moves. *)
  let init (log : Log.t) =
    if Log.get_config log k_version <> Some version then
      Log.transaction log (fun () ->
          drop log;
          create log;
          Log.set_config log k_version version)

  (* The FTS5 query for what the member typed: every word, each a prefix, all of them needed. A word
     with no letter or digit in it matches nothing a tokenizer keeps, so it is left out; None when
     nothing is left. *)
  let query text =
    let words =
      String.split_on_char ' '
        (String.map
           (function '\t' | '\n' | '\r' -> ' ' | ch -> ch)
           (String.trim text))
      |> List.filter (fun w ->
          String.exists
            (fun ch ->
              match ch with
              | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
              | ch -> Char.code ch >= 128)
            w)
    in
    match words with
    | [] -> None
    | ws ->
        Some
          (String.concat " AND "
             (List.map
                (fun w ->
                  "\""
                  ^ String.concat "\"\"" (String.split_on_char '"' w)
                  ^ "\"*")
                ws))

  (* The feed messages whose text matches [q], best first, handed to [f] until it says stop. *)
  let each_feed (log : Log.t) q f =
    Log.with_stmt log
      "SELECT ref FROM ui_search_feed WHERE ui_search_feed MATCH ? ORDER BY \
       rank"
      [ Log.s q ]
      (fun stmt ->
        let rec go () =
          match Sqlite3.step stmt with
          | Sqlite3.Rc.ROW -> (
              match f (Log.text (Sqlite3.column stmt 0)) with
              | `Stop -> ()
              | `Continue -> go ())
          | DONE -> ()
          | rc -> Log.check log.db rc
        in
        go ())

  (* At most [limit] items the Inbox of [inbox] shows whose title or detail matches [q], best first:
     the Inbox's own rows (Items.shown, Items.in_inbox), so a search finds nothing the list hides. *)
  let items (log : Log.t) ~now ?inbox ~limit q =
    let cond, params =
      match inbox with
      | Some me -> (" WHERE " ^ Items.in_inbox, Items.inbox_params (Some me))
      | None -> ("", [])
    in
    Log.rows log
      (Items.shown ^ "SELECT " ^ Items.columns
     ^ ", status FROM r JOIN (SELECT ref, rank AS score FROM ui_search_inbox \
        WHERE ui_search_inbox MATCH ?) m ON m.ref = r.id" ^ cond
     ^ " ORDER BY m.score LIMIT ?")
      ((Sqlite3.Data.FLOAT now :: Log.s q :: params) @ [ Log.i limit ])
    |> List.filter_map Items.row_of

  (* At most [limit] notes whose shown version, the newest that passed its checks (what the Notes list
     previews), matches [q], best first: an older version's words do not find the note. A hit's doc
     key is 'notes:' and the version's id, so the version is looked up by its primary key from the
     key (substr from 7); joining on the key built from each version would make SQLite scan or index
     every version per query. *)
  let notes_sql =
    "SELECT " ^ Notes.note_columns
    ^ " FROM ui_notes JOIN (SELECT v.note_id AS nid, m.score AS score FROM \
       (SELECT rowid AS doc, rank AS score FROM ui_search_notes WHERE \
       ui_search_notes MATCH ?) m JOIN ui_search_docs d ON d.doc = m.doc JOIN \
       ui_note_versions v ON v.id = substr(d.key, 7) WHERE v.pii = 'passed' \
       AND v.rules = 'passed' AND v.number = (SELECT MAX(w.number) FROM \
       ui_note_versions w WHERE w.note_id = v.note_id AND w.pii = 'passed' AND \
       w.rules = 'passed')) h ON h.nid = ui_notes.id ORDER BY h.score LIMIT ?"

  let notes (log : Log.t) ~limit q =
    List.map Notes.note_of (Log.rows log notes_sql [ Log.s q; Log.i limit ])
end

(* The columns of these tables that name an envelope, moved with it when the node re-signs an own
   envelope a relay never took (Node.drop_refused), and the daily digest's re-sign check. *)
(* codegen-lint-ignore: SQLite table and column names (ui_items.item, ui_approval_answers.approval), not envelope kinds *)
let register_hash_columns () =
  Digestif_daily.Store.register_hash_columns ();
  Digestif_daily.Daily_digest.register_resign_check ();
  List.iter
    (fun (table, column, on_delete) ->
      Log.register_hash_column ~table ~column on_delete)
    [
      ("ui_outbox", "posted_hash", `Keep);
      ("ui_notes", "posted_hash", `Keep);
      ("ui_items", "hash", `Keep);
      ("ui_item_answers", "hash", `Delete);
      ("ui_item_answers", "item", `Keep);
      ("ui_item_work", "hash", `Delete);
      ("ui_item_work", "item", `Keep);
      ("ui_item_closes", "hash", `Delete);
      ("ui_item_closes", "item", `Keep);
      ("ui_item_closes", "answer", `Keep);
      ("ui_item_picks", "hash", `Delete);
      ("ui_item_picks", "item", `Keep);
      ("ui_reviews", "hash", `Keep);
      ("ui_approvals", "hash", `Keep);
      ("ui_approvals", "item", `Keep);
      ("ui_approval_answers", "hash", `Delete);
      ("ui_approval_answers", "approval", `Keep);
      ("ui_index_waiting", "hash", `Delete);
    ]

let init (log : Log.t) =
  register_hash_columns ();
  init_base log;
  Record.init log;
  Checks.init log;
  Problems.init log;
  Repositories.init log;
  Scan_index.init log;
  Setup.init log;
  Notes.init log;
  Settings.init log;
  Stages.init log;
  Pause.init log;
  Index_mark.init log;
  Items.init log;
  Work.init log;
  Suggestion_picks.init log;
  Approvals.init log;
  Reviews.init log;
  Reviews.init_drafts log;
  Retries.init log;
  Search.init log
