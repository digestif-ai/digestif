(* The report a running node makes that it is healthy: `digestif run` writes health.json once it has
   started (its store open and initialized, its web UI serving), before its first pass. The
   supervisor reads it to end a switch's trial. *)

type t = { version : string; pid : int; at : float }

let write dir t =
  Fs.write_atomic (Layout.health_path dir)
    (Yojson.Safe.to_string
       (`Assoc
          [
            ("version", `String t.version);
            ("pid", `Int t.pid);
            ("at", `Float t.at);
          ])
    ^ "\n")

let read dir =
  match State.read_file (Layout.health_path dir) with
  | exception Sys_error _ -> None
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | exception Yojson.Json_error _ -> None
      | json -> (
          match
            ( Release.field "version" json,
              Release.field "pid" json,
              Release.field "at" json )
          with
          | Some (`String version), Some (`Int pid), Some at ->
              let at =
                match at with
                | `Float f -> f
                | `Int i -> float_of_int i
                | _ -> 0.
              in
              Some { version; pid; at }
          | _ -> None))

let clear dir = try Sys.remove (Layout.health_path dir) with Sys_error _ -> ()

(* Put one reading the node takes every pass in the report under [key], beside what the start
   wrote. A report a trial cleared is left cleared: only a start writes one. *)
let set dir key (reading : Yojson.Safe.t) =
  match State.read_file (Layout.health_path dir) with
  | exception Sys_error _ -> ()
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | `Assoc fields ->
          Fs.write_atomic (Layout.health_path dir)
            (Yojson.Safe.pretty_to_string
               (`Assoc
                  (List.filter (fun (k, _) -> k <> key) fields
                  @ [ (key, reading) ]))
            ^ "\n")
      | _ | (exception Yojson.Json_error _) -> ())

(* The reading the last pass put in the report under [key], if any. *)
let get dir key =
  match State.read_file (Layout.health_path dir) with
  | exception Sys_error _ -> None
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | `Assoc fields -> List.assoc_opt key fields
      | _ | (exception Yojson.Json_error _) -> None)

(* The node's reading of its macOS service (Service_health), every pass. DIG-672 *)
let set_service dir reading = set dir "service" reading

(* The service reading the last pass put in the report, if any. *)
let service dir = get dir "service"

(* Whether the machine's own node holds the member's hybrid key, every pass: one without it seals
   nothing (docs/protocol.md, Sealing), so the report says so, with the command that takes the key,
   until it is cached. DIG-689 *)
let hybrid_key_reading ~held : Yojson.Safe.t =
  if held then `Assoc [ ("held", `Bool true) ]
  else
    `Assoc
      [
        ("held", `Bool false);
        ( "fix",
          `String
            "this machine seals nothing until it holds the hybrid key: run \
             digestif hybrid-key with the recovery phrase on stdin" );
      ]

let set_hybrid_key dir ~held = set dir "hybrid_key" (hybrid_key_reading ~held)
let hybrid_key dir = get dir "hybrid_key"
