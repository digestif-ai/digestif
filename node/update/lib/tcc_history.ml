(* Digestif's own TCC requests over time, kept on the machine so a past window reads after macOS has
   dropped its Info-level com.apple.TCC lines: the nightly run's window, read the morning after.
   DIG-880

   Every TCC window the node reads (Service_health.read) is added here, with the requests in it whose
   code identity or accessing binary lies inside the data directory (Service_health.own_request),
   every one of them and nothing else: another app's request is never written here. A window holding
   no request is kept as well, since it is what says a run raised none; consecutive empty windows are
   joined into one. A window the node did not read (a node that was off, or a window older than the
   two days a reading looks back) is a gap, and [since] says so rather than reading it as quiet.

   The file is health-tcc.json beside health.json, which a trial does not clear; windows that ended
   more than [keep] ago are dropped. Nothing here leaves the machine. *)

type window = {
  since : float;
  until : float;
  requests : Yojson.Safe.t list;
      (** Service_health.request_json, oldest first. *)
}

let path dir = Filename.concat dir "health-tcc.json"
let format = "digestif-health-tcc-v0"

(* How long a window is kept after it ends. *)
let keep = 30. *. 86400.

let num = function
  | `Float f -> Some f
  | `Int i -> Some (float_of_int i)
  | _ -> None

let window_of = function
  | `Assoc f -> (
      match
        ( Option.bind (List.assoc_opt "since" f) num,
          Option.bind (List.assoc_opt "until" f) num )
      with
      | Some since, Some until ->
          let requests =
            match List.assoc_opt "requests" f with
            | Some (`List l) -> l
            | _ -> []
          in
          Some { since; until; requests }
      | _ -> None)
  | _ -> None

(* The windows kept, oldest first; none for a file missing or unreadable. *)
let load dir =
  match State.read_file (path dir) with
  | exception Sys_error _ -> []
  | bytes -> (
      match Yojson.Safe.from_string bytes with
      | exception Yojson.Json_error _ -> []
      | `Assoc f -> (
          match List.assoc_opt "windows" f with
          | Some (`List l) -> List.filter_map window_of l
          | _ -> [])
      | _ -> [])

let window_json w =
  `Assoc
    [
      ("since", `Float w.since);
      ("until", `Float w.until);
      ("requests", `List w.requests);
    ]

let save dir windows =
  Fs.write_atomic (path dir)
    (Yojson.Safe.pretty_to_string
       (`Assoc
          [
            ("format", `String format);
            ("windows", `List (List.map window_json windows));
          ])
    ^ "\n")

(* Whether [b] starts where [a] ended: a window starts at the end the reading before saved, which
   reads back as the same float, but a second's slack keeps a rounding from splitting a run. *)
let follows a b = Float.abs (b.since -. a.until) < 1.

(* [windows] with [w] added after them: joined to the last when both hold no request and [w]
   starts where it ended, and every window that ended before [now -. keep] dropped. *)
let add ~now windows w =
  let windows =
    match List.rev windows with
    | last :: rest when last.requests = [] && w.requests = [] && follows last w
      ->
        List.rev ({ last with until = w.until } :: rest)
    | _ -> windows @ [ w ]
  in
  List.filter (fun x -> x.until >= now -. keep) windows

(* Add the window [since, until] the node read, holding [requests]: Digestif's own and no other. *)
let record ~now dir ~since ~until requests =
  save dir (add ~now (load dir) { since; until; requests })

(* The instant of a log show timestamp, 2026-12-02 17:38:41.663123-0500. *)
let log_instant s =
  let n = String.length s in
  if n < 25 then None
  else
    let zone = String.sub s (n - 5) 5 in
    if zone.[0] <> '+' && zone.[0] <> '-' then None
    else
      Time_fmt.instant
        (String.mapi
           (fun i c -> if i = 10 && c = ' ' then 'T' else c)
           (String.sub s 0 (n - 5))
        ^ String.sub zone 0 3 ^ ":" ^ String.sub zone 3 2)

let request_at (r : Yojson.Safe.t) =
  match r with
  | `Assoc f -> (
      match List.assoc_opt "at" f with
      | Some (`String s) -> log_instant s
      | _ -> None)
  | _ -> None

(* The parts of [from, until] no window covers, oldest first. *)
let gaps ~from ~until windows =
  let rec go at acc = function
    | [] -> List.rev (if at < until then (at, until) :: acc else acc)
    | w :: rest ->
        let acc =
          if w.since > at +. 1. && at < until then
            (at, Float.min w.since until) :: acc
          else acc
        in
        go (Float.max at w.until) acc rest
  in
  go from [] (List.sort (fun a b -> compare a.since b.since) windows)

(* What the node recorded since [from], up to [now]: every request of Digestif's own raised from
   then on, oldest first (one whose time cannot be read is kept when its window reaches past
   [from]), the windows read, joined where they meet, and the parts no reading covers; times in the
   machine's zone, as the log's own are. *)
let since ~now ~from windows =
  let reaching = List.filter (fun w -> w.until > from) windows in
  let requests =
    List.concat_map
      (fun w ->
        List.filter
          (fun r ->
            match request_at r with Some at -> at >= from | None -> true)
          w.requests)
      reaching
  in
  let read =
    List.fold_left
      (fun acc w ->
        let s = Float.max w.since from in
        match acc with
        | (s0, u0) :: rest when s <= u0 +. 1. ->
            (s0, Float.max u0 w.until) :: rest
        | _ -> (s, w.until) :: acc)
      []
      (List.sort (fun a b -> compare a.since b.since) reaching)
    |> List.rev
  in
  let span (a, b) =
    `Assoc
      [
        ("from", `String (Time_fmt.of_unix_local a));
        ("to", `String (Time_fmt.of_unix_local b));
      ]
  in
  `Assoc
    [
      ("since", `String (Time_fmt.of_unix_local from));
      ("read", `List (List.map span read));
      ("not_read", `List (List.map span (gaps ~from ~until:now reaching)));
      ("requests", `List requests);
    ]

(* The instant a person names for [since]: a date time with Z or a UTC offset, a local date time
   (2026-12-11 07:00, a T or a space between, seconds optional), a local date (its midnight), or a
   time ago (12h, 2d, 90m). *)
let parse_since ~now s =
  let s = String.trim s in
  let ago =
    let n = String.length s in
    if n < 2 then None
    else
      match (float_of_string_opt (String.sub s 0 (n - 1)), s.[n - 1]) with
      | Some x, 'm' -> Some (now -. (x *. 60.))
      | Some x, 'h' -> Some (now -. (x *. 3600.))
      | Some x, 'd' -> Some (now -. (x *. 86400.))
      | _ -> None
  in
  let local () =
    let try_scan fmt f = try Some (Scanf.sscanf s fmt f) with _ -> None in
    let tm y mo d h mi sec = (y, mo, d, h, mi, sec) in
    let fields =
      List.find_map
        (fun f -> f ())
        [
          (fun () -> try_scan "%4d-%2d-%2d%_c%2d:%2d:%2d%!" tm);
          (fun () ->
            try_scan "%4d-%2d-%2d%_c%2d:%2d%!" (fun y mo d h mi ->
                tm y mo d h mi 0));
          (fun () -> try_scan "%4d-%2d-%2d%!" (fun y mo d -> tm y mo d 0 0 0));
        ]
    in
    Option.map
      (fun (y, mo, d, h, mi, sec) ->
        fst
          (Unix.mktime
             {
               Unix.tm_year = y - 1900;
               tm_mon = mo - 1;
               tm_mday = d;
               tm_hour = h;
               tm_min = mi;
               tm_sec = sec;
               tm_wday = 0;
               tm_yday = 0;
               tm_isdst = false;
             }))
      fields
  in
  match ago with
  | Some t -> Some t
  | None -> (
      match Time_fmt.instant s with Some t -> Some t | None -> local ())
