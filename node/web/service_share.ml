(* The node's service reading, off the machine (docs/protocol.md, service_health; DIG-678). The
   machine's own node reads its macOS service every pass (Digestif_update.Service_health) and keeps
   the reading in health.json; this module publishes the reading's public form
   (Service_health.public_json) as a plaintext `service_health` envelope on the device's own chain,
   so a reader on any member's machine reads every member's node with `digestif service health
   --circle`.

   A pass writes one only when it says something new: when the public form differs from the newest
   one this device wrote (its read time and TCC window left out), at most once an hour, and once a
   day whatever it holds, so a reader can tell a node that stopped reading from one with nothing new
   to say. That is a few envelopes a day against the relay's 500.

   Each reading's TCC requests are only those since the previous reading (Service_health keeps the
   window's end), so a reading that is not written hands its requests on: they are kept in the
   log's config ([k_pending]) and folded into every later reading until one is written. Requests a
   written reading had no room for are held the same way.

   A relay that predates the kind answers it 422 malformed, which the node reads as a refusal for
   good and records as an open dropped_own fault. So nothing is written until every relay this node
   syncs with has reported a relay_version at or past [first_relay] (Relay_deploy.Lag, read at most
   every six hours). *)

open Digestif_core

let kind = "service_health"

(* The first relay release that accepts the kind. *)
let first_relay = "0.2.5"
let hour = 3600.
let day = 86400.

(* Whether every relay this node syncs with reports a version that accepts the kind; false with no
   relay, and for a relay never read or reporting none. *)
let relays_accept (log : Log.t) =
  Digestif_relay_deploy.Lag.every_relay_at_least log first_relay

let newest_first (a : Log.row) (b : Log.row) =
  match compare b.signed.envelope.created_at a.signed.envelope.created_at with
  | 0 -> compare b.hash a.hash
  | c -> c

(* The public form with what changes on every reading left out: when it was read, and where the
   TCC window began. *)
let comparable (j : Yojson.Safe.t) =
  match j with
  | `Assoc f ->
      `Assoc
        (List.filter_map
           (fun (k, v) ->
             match (k, v) with
             | "read_at", _ -> None
             | "tcc", `Assoc t ->
                 Some (k, `Assoc (List.filter (fun (k, _) -> k <> "since") t))
             | _ -> Some (k, v))
           f)
  | j -> j

(* The newest envelope of the kind [author] wrote, and its body. *)
let newest_of (log : Log.t) ~author =
  Log.of_kind log kind
  |> List.filter (fun (r : Log.row) -> r.signed.envelope.author = author)
  |> List.sort newest_first
  |> List.find_map (fun (r : Log.row) ->
      Option.map (fun b -> (r.signed.envelope.created_at, b)) r.signed.body)

(* Whether [public], read at [now], is to be written after [last], the newest this device wrote. *)
let due ~now ~(public : Yojson.Safe.t) (last : (string * Yojson.Safe.t) option)
    =
  match last with
  | None -> true
  | Some (at, body) -> (
      match Time_fmt.to_unix at with
      | None -> true
      | Some at ->
          let age = now -. at in
          if age < 0. then true
          else if age >= day then true
          else
            age >= hour
            && Yojson.Safe.to_string (comparable body)
               <> Yojson.Safe.to_string (comparable public))

(* The TCC requests read but not yet written: the [tcc] object of the readings no envelope carried,
   their requests oldest first. *)
let k_pending = "service_share_pending_tcc"

(* The most requests carried from one written reading to the next; the oldest go first. *)
let max_pending = 200

let pending (log : Log.t) =
  match Log.get_config log k_pending with
  | None -> None
  | Some s -> (
      match Yojson.Safe.from_string s with
      | `Assoc _ as j -> Some j
      | _ | (exception Yojson.Json_error _) -> None)

(* [j]'s [tcc] object, when the TCC was read. *)
let read_tcc (j : Yojson.Safe.t) =
  match j with
  | `Assoc f -> (
      match List.assoc_opt "tcc" f with
      | Some (`Assoc t as tcc) when List.assoc_opt "read" t = Some (`Bool true)
        ->
          Some tcc
      | _ -> None)
  | _ -> None

let requests_of (tcc : Yojson.Safe.t) =
  match tcc with
  | `Assoc t -> (
      match List.assoc_opt "requests" t with Some (`List l) -> l | _ -> [])
  | _ -> []

let rec drop n l =
  if n <= 0 then l else match l with [] -> [] | _ :: r -> drop (n - 1) r

(* [public] with [carried]'s requests ahead of its own and its window starting where [carried]'s
   did; [None] when [public]'s TCC was not read, which leaves nothing to fold them into. *)
let with_carried ~(carried : Yojson.Safe.t) (public : Yojson.Safe.t) =
  match (public, read_tcc public) with
  | `Assoc f, Some (`Assoc t as tcc) ->
      let all = requests_of carried @ requests_of tcc in
      let all = drop (List.length all - max_pending) all in
      let since =
        match carried with `Assoc c -> List.assoc_opt "since" c | _ -> None
      in
      let tcc =
        `Assoc
          (List.map
             (fun (k, v) ->
               match (k, since) with
               | "since", Some s -> (k, s)
               | "requests", _ -> (k, `List all)
               | _ -> (k, v))
             t)
      in
      Some
        (`Assoc
           (List.map (fun (k, v) -> if k = "tcc" then (k, tcc) else (k, v)) f))
  | _ -> None

(* The most bytes a reading's body takes: what a relay takes of an append (Node.max_envelope_bytes)
   less room for the envelope around it, whose fields (an ed25519 key and signature, the hashes and
   times) take well under a kilobyte. *)
let max_body_bytes = Node.max_envelope_bytes - 4096

(* [public] with [l] as its TCC requests; a reading whose TCC was not read holds none and is left as
   it is. *)
let set_requests (public : Yojson.Safe.t) l =
  match public with
  | `Assoc f ->
      `Assoc
        (List.map
           (fun (k, v) ->
             match (k, v) with
             | "tcc", `Assoc t ->
                 ( k,
                   `Assoc
                     (List.map
                        (fun (k, v) ->
                          if k = "requests" then (k, `List l) else (k, v))
                        t) )
             | _ -> (k, v))
           f)
  | j -> j

let size j = String.length (Yojson.Safe.to_string j)

(* [public] with the oldest of its TCC requests left out until it is at most [max_body_bytes]
   encoded. Requests carry identifiers and paths of any length, so a count alone does not bound a
   reading: one that is too large is refused by Node.write, kept for the next, and carried into every
   later reading, so it would never be written and nothing after it would be either. What it keeps is
   a suffix of [public]'s requests; [publish] holds the rest for the next reading. *)
let fit (public : Yojson.Safe.t) =
  let rec shrink excess = function
    | [] -> []
    | r :: rest as l ->
        if excess <= 0 then l else shrink (excess - size r - 1) rest
  in
  let rec go l =
    let j = set_requests public l in
    let excess = size j - max_body_bytes in
    if excess <= 0 || l = [] then j
    else
      match shrink excess l with
      | l' when List.length l' = List.length l -> go (List.tl l)
      | l' -> go l'
  in
  if size public <= max_body_bytes then public
  else
    match read_tcc public with
    | Some tcc -> go (requests_of tcc)
    | None -> public

(* [public] without the requests too large for any reading to take, which would otherwise be held
   for good and keep every request older than them from being written. *)
let sendable (public : Yojson.Safe.t) =
  match read_tcc public with
  | None -> public
  | Some tcc ->
      set_requests public
        (List.filter
           (fun r -> size (set_requests public [ r ]) <= max_body_bytes)
           (requests_of tcc))

(* [public] with the requests earlier readings left unwritten folded in, and whether it carries them
   (true too when none were left). *)
let carry (log : Log.t) (public : Yojson.Safe.t) =
  match pending log with
  | None -> (sendable public, true)
  | Some carried -> (
      match with_carried ~carried public with
      | Some p -> (sendable p, true)
      | None -> (public, false))

(* Keep [body]'s TCC requests for the next reading, when it was read and holds any; a reading whose
   TCC was not read leaves what is kept as it is. *)
let hold (log : Log.t) (body : Yojson.Safe.t) =
  match read_tcc body with
  | Some tcc when requests_of tcc <> [] ->
      Log.set_config log k_pending (Yojson.Safe.to_string tcc)
  | _ -> ()

(* Hold, of [full]'s requests, the oldest ones [sent] had no room for, and nothing else. *)
let hold_omitted (log : Log.t) ~(full : Yojson.Safe.t) ~(sent : Yojson.Safe.t) =
  let requests j = Option.fold ~none:[] ~some:requests_of (read_tcc j) in
  let all = requests full in
  let omitted = List.length all - List.length (requests sent) in
  Log.unset_config log k_pending;
  hold log (set_requests full (List.filteri (fun i _ -> i < omitted) all))

(* Write [public] when it is due and every relay accepts the kind; [Ok None] otherwise, and for a
   node that is not an admitted member yet. A reading that is not written keeps its TCC requests
   for the next one, and a written one keeps those it had no room for. *)
let publish ?(now = Unix.gettimeofday ()) (node : Node.t)
    (public : Yojson.Safe.t) =
  let fold = Node.fold node in
  match
    ( Log.get_config node.log Node.k_identity,
      Log.get_config node.log Node.k_device )
  with
  | Some me, Some device when Fold.identity_of fold device = Some me -> (
      let full, carried = carry node.log public in
      let public = fit full in
      if not (relays_accept node.log) then (
        hold node.log full;
        Ok None)
      else if not (due ~now ~public (newest_of node.log ~author:device)) then (
        hold node.log full;
        Ok None)
      else
        match
          Node.write node ~created_at:(Time_fmt.of_unix now) ~kind public
        with
        | Ok (h, _) ->
            if carried then hold_omitted node.log ~full ~sent:public;
            Ok (Some h)
        | Error e ->
            hold node.log full;
            Error e)
  | _ -> Ok None

(* Every admitted device's newest reading, newest first: the member's card name, the device key,
   when it was written, and the reading. A device the fold does not admit is left out, and only a
   reading the feed believes counts (View.believed: its author in force when it wrote, so nothing
   past a revoke's cutoff, and on no side of a fork), so one it does not believe never stands in for
   the device's newest believed reading. *)
let members (node : Node.t) : Yojson.Safe.t =
  let fold = Node.fold node in
  let rows =
    Log.of_kind node.log kind
    |> List.filter (View.believed node.log fold)
    |> List.sort newest_first
  in
  let seen = Hashtbl.create 16 in
  `List
    (List.filter_map
       (fun (r : Log.row) ->
         let author = r.signed.envelope.author in
         if Hashtbl.mem seen author then None
         else (
           Hashtbl.add seen author ();
           match (Fold.identity_of fold author, r.signed.body) with
           | Some identity, Some body ->
               let name =
                 match Hashtbl.find_opt fold.cards identity with
                 | Some ((c : Bodies.card), _) -> `String c.card_name
                 | None -> `Null
               in
               Some
                 (`Assoc
                    [
                      ("member", name);
                      ("identity", `String identity);
                      ("device", `String author);
                      ("written_at", `String r.signed.envelope.created_at);
                      ("service", body);
                    ])
           | _ -> None))
       rows)
