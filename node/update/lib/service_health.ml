(* What macOS holds about the node's launchd job, read on every pass and kept in the node's health
   report (Health.set_service), so whether a privacy decision is keyed to the launcher (Launcher;
   docs/releases.md, The launcher) is read from the node rather than by a person at its Mac:

   - launcher: whether <data dir>/launcher holds Digestif and Digestif.source;
   - program: what launchd runs for the job (`launchctl print gui/<uid>/<label>`), and whether it is
     the launcher;
   - cdhash: the launcher's code directory hash (`codesign -dvvv`; -dv alone prints none on a current macOS), and whether it differs from the
     one read while the previous release the node ran was running;
   - tcc: the TCC log's requests since the last reading (`log show`, subsystem com.apple.TCC), each
     with the code identity it named;
   - last_exit: launchd's last exit reason and code for the job, so an OS_REASON_CODESIGNING exit
     shows.

   A reading the node cannot take (a command missing, refused or timed out, a job launchd does not
   hold) is reported as not read, with why; it is never an absent value. Every command here only
   reads: nothing writes to launchd, TCC or the launcher. The previous release's cdhash and the end
   of the last TCC window are kept in health-service.json beside health.json, which a trial
   clears. Every window read, with Digestif's own requests in it and no other app's, is kept in
   Tcc_history, so a past window reads after macOS has dropped its lines. DIG-672 DIG-880 *)

type 'a reading = Read of 'a | Not_read of string
type program = { program : string; is_launcher : bool }
type previous = { release : string; cdhash : string }

type cdhash = {
  cdhash : string;
  previous_release : previous option;
      (** The cdhash read while the release before this one ran; None until a
          second release has been read. *)
}

type tcc_request = {
  at : string;  (** The log's own timestamp. *)
  kind : string;  (** code_identity or attribution: the line it came from. *)
  identifier : string option;
  path : string option;  (** The code identity's path TCC named. *)
  accessing : string option;
      (** For an attribution, the accessing binary when it is not [path]. *)
  tcc_service : string option;
  message : string option;
      (** The line, cut short, when no path could be read from it. *)
}

type tcc = { since : float; requests : tcc_request list; more : int }
type last_exit = { reason : string option; code : string option }

type t = {
  read_at : float;
  release : string;
  launcher : string list reading;
      (** The launcher files missing; [] when both are present. *)
  program : program reading;
  cdhash : cdhash reading;
  tcc : tcc reading;
  last_exit : last_exit reading;
}

(* The commands, and the clock, so a test reads a machine it describes. *)
type ops = {
  run : string array -> (Proc.result, string) result;
  exists : string -> bool;
  now : unit -> float;
  uid : int;
}

let timeout = 120.

let default_ops () =
  {
    run = (fun argv -> Proc.run ~timeout argv);
    exists = Sys.file_exists;
    now = Unix.gettimeofday;
    uid = Unix.getuid ();
  }

let codesigning = "OS_REASON_CODESIGNING"

(* The most requests one reading keeps; the rest are counted. Digestif's own requests are kept
   before any other app's (keep_requests), so the cap never drops the request a reading exists to
   report. *)
let max_requests = 50

(* How far back a TCC window reaches: the first reading looks back a day, and a node that was off
   for longer reads the last two days. *)
let first_window = 86400.
let longest_window = 2. *. 86400.

let short s =
  let s = String.trim s in
  if String.length s > 300 then String.sub s 0 300 ^ "…" else s

(* A command's output, or why it could not be read. *)
let output ops argv =
  let said = String.concat " " (Array.to_list argv) in
  match ops.run argv with
  | Error e -> Error (Printf.sprintf "%s could not run: %s" said e)
  | Ok { code = 0; stdout; stderr } -> Ok (stdout, stderr)
  | Ok { code; stdout; stderr } ->
      let why = if String.trim stderr <> "" then stderr else stdout in
      Error (Printf.sprintf "%s exited %d: %s" said code (short why))

let launcher_files ops dir =
  let missing =
    List.filter
      (fun p -> not (ops.exists p))
      [ Launcher.path dir; Launcher.source_path dir ]
  in
  Read missing

(* The value of a top-level "key = value" line of `launchctl print`: one tab deep, since nested
   blocks (endpoints, the environment) are deeper. *)
let print_value key text =
  let prefix = key ^ " = " in
  List.find_map
    (fun line ->
      if
        String.length line > 1
        && line.[0] = '\t'
        && line.[1] <> '\t'
        && String.starts_with ~prefix
             (String.sub line 1 (String.length line - 1))
      then
        Some
          (String.trim
             (String.sub line
                (1 + String.length prefix)
                (String.length line - 1 - String.length prefix)))
      else None)
    (String.split_on_char '\n' text)

let print_program ~dir text =
  let program =
    match print_value "program" text with
    | Some p -> Some p
    | None -> (
        match Service.held_arguments text with
        | Some (p :: _) -> Some p
        | _ -> None)
  in
  match program with
  | None -> Not_read "launchctl print names no program for the job"
  | Some program -> Read { program; is_launcher = program = Launcher.path dir }

let print_last_exit text =
  Read
    {
      reason = print_value "last exit reason" text;
      code = print_value "last exit code" text;
    }

let cdhash_of text =
  List.find_map
    (fun line ->
      let line = String.trim line in
      if String.starts_with ~prefix:"CDHash=" line then
        Some (String.sub line 7 (String.length line - 7))
      else None)
    (String.split_on_char '\n' text)

(* The value after [key] in a log line: key=value or key = "value", ending at a quote, or at a
   comma, a semicolon, a brace or the line's end. *)
let value_after key s =
  let n = String.length s and k = String.length key in
  let rec find i =
    if i + k > n then None
    else if String.sub s i k = key then Some (i + k)
    else find (i + 1)
  in
  match find 0 with
  | None -> None
  | Some i ->
      let rec skip i =
        if i < n && (s.[i] = ' ' || s.[i] = '=' || s.[i] = ':') then skip (i + 1)
        else i
      in
      let i = skip i in
      if i < n && s.[i] = '"' then
        match String.index_from_opt s (i + 1) '"' with
        | Some j -> Some (String.sub s (i + 1) (j - i - 1))
        | None -> None
      else
        let rec stop j =
          if j < n && not (List.mem s.[j] [ ','; ';'; '}'; '\n' ]) then
            stop (j + 1)
          else j
        in
        let j = stop i in
        let v = String.trim (String.sub s i (j - i)) in
        if v = "" then None else Some v

(* The part of an attribution between "<name>={" and its closing brace. *)
let block name s =
  let key = name ^ "={" in
  let n = String.length s and k = String.length key in
  let rec find i =
    if i + k > n then None
    else if String.sub s i k = key then Some (i + k)
    else find (i + 1)
  in
  Option.map
    (fun i ->
      let j = Option.value (String.index_from_opt s i '}') ~default:n in
      String.sub s i (j - i))
    (find 0)

let request_of ~at message =
  let tcc_service = value_after "service" message in
  let tcc_service =
    match tcc_service with
    | Some s when String.starts_with ~prefix:"kTCCService" s -> Some s
    | _ -> None
  in
  if Layout.contains ~sub:"kTCCCodeIdentityIdentifier" message then
    let path = value_after "kTCCCodeIdentityPath" message in
    Some
      {
        at;
        kind = "code_identity";
        identifier = value_after "kTCCCodeIdentityIdentifier" message;
        path;
        accessing = None;
        tcc_service;
        message = (if path = None then Some (short message) else None);
      }
  else if Layout.contains ~sub:"AUTHREQ_ATTRIBUTION" message then
    let responsible = block "responsible" message in
    let accessing = block "accessing" message in
    let from b k = Option.bind b (value_after k) in
    let path =
      match from responsible "responsible_path" with
      | Some p -> Some p
      | None -> from responsible "binary_path"
    in
    let accessing_path = from accessing "binary_path" in
    Some
      {
        at;
        kind = "attribution";
        identifier = from responsible "identifier";
        path;
        accessing = (if accessing_path = path then None else accessing_path);
        tcc_service;
        message = (if path = None then Some (short message) else None);
      }
  else None

(* The requests in `log show --style ndjson` output, oldest first. *)
let requests_of_ndjson text =
  List.filter_map
    (fun line ->
      match Yojson.Safe.from_string line with
      | exception Yojson.Json_error _ -> None
      | `Assoc f -> (
          match
            (List.assoc_opt "eventMessage" f, List.assoc_opt "timestamp" f)
          with
          | Some (`String m), Some (`String at) -> request_of ~at m
          | Some (`String m), _ -> request_of ~at:"" m
          | _ -> None)
      | _ -> None)
    (String.split_on_char '\n' text)

(* `log show --start` reads a local date and time. *)
let local_stamp t =
  let l = Unix.localtime t in
  Printf.sprintf "%04d-%02d-%02d %02d:%02d:%02d" (l.tm_year + 1900)
    (l.tm_mon + 1) l.tm_mday l.tm_hour l.tm_min l.tm_sec

let tcc_since ~now last =
  match last with
  | Some t when t <= now -> Float.max t (now -. longest_window)
  | _ -> now -. first_window

let inside ~dir p =
  let under d =
    let d = if String.ends_with ~suffix:"/" d then d else d ^ "/" in
    String.starts_with ~prefix:d p
  in
  let real = try Unix.realpath dir with Unix.Unix_error _ -> dir in
  under dir || under real

(* Whether a request is Digestif's own: its code identity, or the binary that made it, lies inside
   the data directory. *)
let own_request ~dir r =
  let is p = Option.fold ~none:false ~some:(inside ~dir) p in
  is r.path || is r.accessing

(* At most max_requests of [all], oldest first: Digestif's own requests take the room first (the
   newest of them when even they do not fit), and other apps' requests fill what is left, oldest
   first. A window is read once (read saves its end as the next window's start), so a request
   dropped here is never reported; dropping another app's keeps Digestif's own. *)
let keep_requests ~own all =
  let owned = List.length (List.filter own all) in
  let skip_owned = max 0 (owned - max_requests) in
  let room = max 0 (max_requests - owned) in
  let rec go ~owned_seen ~others acc = function
    | [] -> List.rev acc
    | r :: rest when own r ->
        let acc = if owned_seen >= skip_owned then r :: acc else acc in
        go ~owned_seen:(owned_seen + 1) ~others acc rest
    | r :: rest ->
        if others < room then
          go ~owned_seen ~others:(others + 1) (r :: acc) rest
        else go ~owned_seen ~others acc rest
  in
  go ~owned_seen:0 ~others:0 [] all

let read_tcc ops ~dir ~since =
  match
    output ops
      [|
        "/usr/bin/log";
        "show";
        "--style";
        "ndjson";
        "--info";
        "--start";
        local_stamp since;
        "--predicate";
        {|subsystem == "com.apple.TCC" AND (eventMessage CONTAINS "kTCCCodeIdentityIdentifier" OR eventMessage CONTAINS "AUTHREQ_ATTRIBUTION")|};
      |]
  with
  | Error e -> (Not_read e, [])
  | Ok (stdout, _) ->
      let all = requests_of_ndjson stdout in
      let n = List.length all in
      let requests = keep_requests ~own:(own_request ~dir) all in
      ( Read { since; requests; more = n - List.length requests },
        List.filter (own_request ~dir) all )

(* health-service.json: what the next reading compares with. *)
type memory = {
  m_release : string option;
  m_cdhash : string option;
  m_previous : previous option;
  tcc_until : float option;
}

let no_memory =
  { m_release = None; m_cdhash = None; m_previous = None; tcc_until = None }

let memory_path dir = Filename.concat dir "health-service.json"
let memory_format = "digestif-health-service-v0"

let load_memory dir =
  match State.read_file (memory_path dir) with
  | exception Sys_error _ -> no_memory
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | exception Yojson.Json_error _ -> no_memory
      | `Assoc f ->
          let str k =
            match List.assoc_opt k f with
            | Some (`String s) -> Some s
            | _ -> None
          in
          let num k =
            match List.assoc_opt k f with
            | Some (`Float x) -> Some x
            | Some (`Int i) -> Some (float_of_int i)
            | _ -> None
          in
          let m_previous =
            match List.assoc_opt "previous" f with
            | Some (`Assoc p) -> (
                match
                  (List.assoc_opt "release" p, List.assoc_opt "cdhash" p)
                with
                | Some (`String release), Some (`String cdhash) ->
                    Some { release; cdhash }
                | _ -> None)
            | _ -> None
          in
          {
            m_release = str "release";
            m_cdhash = str "cdhash";
            m_previous;
            tcc_until = num "tcc_until";
          }
      | _ -> no_memory)

let opt_str = function None -> `Null | Some s -> `String s

let save_memory dir m =
  Fs.write_atomic (memory_path dir)
    (Yojson.Safe.pretty_to_string
       (`Assoc
          [
            ("format", `String memory_format);
            ("release", opt_str m.m_release);
            ("cdhash", opt_str m.m_cdhash);
            ( "previous",
              match m.m_previous with
              | None -> `Null
              | Some p ->
                  `Assoc
                    [
                      ("release", `String p.release);
                      ("cdhash", `String p.cdhash);
                    ] );
            ( "tcc_until",
              match m.tcc_until with None -> `Null | Some f -> `Float f );
          ])
    ^ "\n")

(* The memory after a cdhash read under [release]: the release it was read under before becomes
   the previous one once another release reads it. *)
let remember m ~release cdhash =
  let m_previous =
    match (m.m_release, m.m_cdhash) with
    | Some r, Some c when r <> release -> Some { release = r; cdhash = c }
    | _ -> m.m_previous
  in
  { m with m_release = Some release; m_cdhash = Some cdhash; m_previous }

let request_json r =
  `Assoc
    (List.filter_map
       (fun (k, v) -> match v with `Null -> None | v -> Some (k, v))
       [
         ("at", `String r.at);
         ("kind", `String r.kind);
         ("identifier", opt_str r.identifier);
         ("path", opt_str r.path);
         ("accessing", opt_str r.accessing);
         ("service", opt_str r.tcc_service);
         ("message", opt_str r.message);
       ])

let read ?(ops = default_ops ()) ~release dir =
  let now = ops.now () in
  let memory = load_memory dir in
  let target = Printf.sprintf "gui/%d/%s" ops.uid (Service.label_of dir) in
  let printed = output ops [| "/bin/launchctl"; "print"; target |] in
  let from_print f =
    match printed with Ok (text, _) -> f text | Error e -> Not_read e
  in
  let program = from_print (print_program ~dir) in
  let last_exit = from_print print_last_exit in
  let launcher = launcher_files ops dir in
  let cdhash, memory =
    if not (ops.exists (Launcher.path dir)) then
      (Not_read ("no launcher at " ^ Launcher.path dir), memory)
    else
      match
        output ops [| "/usr/bin/codesign"; "-dvvv"; Launcher.path dir |]
      with
      | Error e -> (Not_read e, memory)
      | Ok (stdout, stderr) -> (
          (* codesign -d writes what it displays to stderr. *)
          match cdhash_of (stderr ^ "\n" ^ stdout) with
          | None -> (Not_read "codesign -dvvv printed no CDHash", memory)
          | Some c ->
              let memory = remember memory ~release c in
              (Read { cdhash = c; previous_release = memory.m_previous }, memory)
          )
  in
  let since = tcc_since ~now memory.tcc_until in
  let tcc, own = read_tcc ops ~dir ~since in
  (* The next pass starts where this one ended only once this window is kept in the history: a
     window read but not written is read again, never skipped as though it were kept. *)
  let recorded =
    match tcc with
    | Read _ -> (
        try
          Tcc_history.record ~now dir ~since ~until:now
            (List.map request_json own);
          true
        with Sys_error _ | Unix.Unix_error _ -> false)
    | Not_read _ -> false
  in
  let memory =
    if recorded then { memory with tcc_until = Some now } else memory
  in
  (try save_memory dir memory with Sys_error _ | Unix.Unix_error _ -> ());
  { read_at = now; release; launcher; program; cdhash; tcc; last_exit }

let reading f = function
  | Read x -> `Assoc (("read", `Bool true) :: f x)
  | Not_read why -> `Assoc [ ("read", `Bool false); ("why", `String why) ]

let to_json t =
  `Assoc
    [
      ("read_at", `String (Time_fmt.of_unix t.read_at));
      ("release", `String t.release);
      ( "launcher",
        reading
          (fun missing ->
            [
              ("present", `Bool (missing = []));
              ("missing", `List (List.map (fun p -> `String p) missing));
            ])
          t.launcher );
      ( "program",
        reading
          (fun (p : program) ->
            [
              ("program", `String p.program);
              ("is_launcher", `Bool p.is_launcher);
            ])
          t.program );
      ( "cdhash",
        reading
          (fun (c : cdhash) ->
            [
              ("cdhash", `String c.cdhash);
              ( "previous_release",
                match c.previous_release with
                | None -> `Null
                | Some p ->
                    `Assoc
                      [
                        ("release", `String p.release);
                        ("cdhash", `String p.cdhash);
                      ] );
              ( "changed_since_previous_release",
                match c.previous_release with
                | None -> `Null
                | Some p -> `Bool (p.cdhash <> c.cdhash) );
            ])
          t.cdhash );
      ( "tcc",
        reading
          (fun (c : tcc) ->
            [
              ("since", `String (Time_fmt.of_unix c.since));
              ("requests", `List (List.map request_json c.requests));
              ("more", `Int c.more);
            ])
          t.tcc );
      ( "last_exit",
        reading
          (fun e ->
            [
              ("reason", opt_str e.reason);
              ("code", opt_str e.code);
              ( "codesigning",
                `Bool
                  (match e.reason with
                  | Some r -> Layout.contains ~sub:codesigning r
                  | None -> false) );
            ])
          t.last_exit );
    ]

(* The reading in the form that may leave the machine (docs/protocol.md, service_health), which the
   node publishes to its circle so a reader on any member's machine can read every node's service
   (DIG-678). It carries Digestif's own facts and nothing else of the machine:

   - every path is relative to the data directory, and a path outside it is not named, only that
     it is outside (the data directory itself names the member's home);
   - of the TCC requests, only the ones whose code identity or accessing binary lies inside the
     data directory (the launcher, a release's binary): a request naming another app stays home,
     uncounted, and so does a line no path could be read from;
   - a reading not taken says why with the data directory and the home directory replaced by
     <data dir> and ~;
   - the cdhash and the last exit are carried as they are: they name Digestif's own launcher and
     job. *)

let relative ~dir p =
  let cut d =
    let d = if String.ends_with ~suffix:"/" d then d else d ^ "/" in
    if String.starts_with ~prefix:d p then
      Some (String.sub p (String.length d) (String.length p - String.length d))
    else None
  in
  match cut dir with
  | Some r -> Some r
  | None -> (
      match cut (try Unix.realpath dir with Unix.Unix_error _ -> dir) with
      | Some r -> Some r
      | None -> None)

let replace_all ~sub ~by s =
  if sub = "" then s
  else
    let b = Buffer.create (String.length s) in
    let n = String.length s and k = String.length sub in
    let rec go i =
      if i > n - k then Buffer.add_string b (String.sub s i (n - i))
      else if String.sub s i k = sub then (
        Buffer.add_string b by;
        go (i + k))
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
    in
    go 0;
    Buffer.contents b

(* [why] with the data directory and then the home directory written as <data dir> and ~. *)
let scrub ~dir ~home why =
  let why = replace_all ~sub:dir ~by:"<data dir>" why in
  let why =
    match try Some (Unix.realpath dir) with Unix.Unix_error _ -> None with
    | Some r when r <> dir -> replace_all ~sub:r ~by:"<data dir>" why
    | _ -> why
  in
  match home with
  | Some h when String.length h > 1 -> replace_all ~sub:h ~by:"~" why
  | _ -> why

let public_json ?(home = Sys.getenv_opt "HOME") ~dir t =
  let reading f = function
    | Read x -> `Assoc (("read", `Bool true) :: f x)
    | Not_read why ->
        `Assoc
          [ ("read", `Bool false); ("why", `String (scrub ~dir ~home why)) ]
  in
  let rel p =
    match relative ~dir p with Some r -> `String r | None -> `Null
  in
  let full = to_json t in
  let field k = match full with `Assoc f -> List.assoc k f | _ -> `Null in
  let own_request_json r =
    `Assoc
      (List.filter_map
         (fun (k, v) -> match v with `Null -> None | v -> Some (k, v))
         [
           ("at", `String r.at);
           ("kind", `String r.kind);
           ("identifier", opt_str r.identifier);
           ("path", Option.fold ~none:`Null ~some:rel r.path);
           ("accessing", Option.fold ~none:`Null ~some:rel r.accessing);
           ("service", opt_str r.tcc_service);
         ])
  in
  `Assoc
    [
      ("read_at", `String (Time_fmt.of_unix t.read_at));
      ("release", `String t.release);
      ( "launcher",
        reading
          (fun missing ->
            [
              ("present", `Bool (missing = []));
              ("missing", `List (List.map rel missing));
            ])
          t.launcher );
      ( "program",
        reading
          (fun (p : program) ->
            ("is_launcher", `Bool p.is_launcher)
            ::
            (match relative ~dir p.program with
            | Some r ->
                [ ("program", `String r); ("inside_data_dir", `Bool true) ]
            | None -> [ ("inside_data_dir", `Bool false) ]))
          t.program );
      ( "cdhash",
        match t.cdhash with
        | Read _ -> field "cdhash"
        | Not_read _ -> reading (fun _ -> []) t.cdhash );
      ( "tcc",
        reading
          (fun (c : tcc) ->
            [
              ("since", `String (Time_fmt.of_unix c.since));
              ( "requests",
                `List
                  (List.map own_request_json
                     (List.filter (own_request ~dir) c.requests)) );
            ])
          t.tcc );
      ( "last_exit",
        match t.last_exit with
        | Read _ -> field "last_exit"
        | Not_read _ -> reading (fun _ -> []) t.last_exit );
    ]
