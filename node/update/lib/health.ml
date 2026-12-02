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

(* Put the node's reading of its macOS service (Service_health) in the report, beside what the
   start wrote, every pass. A report a trial cleared is left cleared: only a start writes one.
   DIG-672 *)
let set_service dir (reading : Yojson.Safe.t) =
  match State.read_file (Layout.health_path dir) with
  | exception Sys_error _ -> ()
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | `Assoc fields ->
          Fs.write_atomic (Layout.health_path dir)
            (Yojson.Safe.pretty_to_string
               (`Assoc
                  (List.filter (fun (k, _) -> k <> "service") fields
                  @ [ ("service", reading) ]))
            ^ "\n")
      | _ | (exception Yojson.Json_error _) -> ())

(* The reading the last pass put in the report, if any. *)
let service dir =
  match State.read_file (Layout.health_path dir) with
  | exception Sys_error _ -> None
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | `Assoc fields -> List.assoc_opt "service" fields
      | _ | (exception Yojson.Json_error _) -> None)
