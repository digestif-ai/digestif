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

let version_at_least v =
  match
    ( Digestif_update.Version.of_string v,
      Digestif_update.Version.of_string first_relay )
  with
  | Ok v, Ok min -> Digestif_update.Version.compare v min >= 0
  | _ -> false

(* Whether every relay this node syncs with reports a version that accepts the kind; false with no
   relay, and for a relay never read or reporting none. *)
let relays_accept (log : Log.t) =
  match Log.relays log with
  | [] -> false
  | relays ->
      List.for_all
        (fun (r : Log.relay_row) ->
          match Digestif_relay_deploy.Lag.reported log r.url with
          | Some (Some v) -> version_at_least v
          | _ -> false)
        relays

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

(* Write [public] when it is due and every relay accepts the kind; [Ok None] otherwise, and for a
   node that is not an admitted member yet. *)
let publish ?(now = Unix.gettimeofday ()) (node : Node.t)
    (public : Yojson.Safe.t) =
  let fold = Node.fold node in
  match
    ( Log.get_config node.log Node.k_identity,
      Log.get_config node.log Node.k_device )
  with
  | Some me, Some device when Fold.identity_of fold device = Some me ->
      if not (relays_accept node.log) then Ok None
      else if not (due ~now ~public (newest_of node.log ~author:device)) then
        Ok None
      else Result.map (fun (h, _) -> Some h) (Node.write node ~kind public)
  | _ -> Ok None

(* Every admitted device's newest reading, newest first: the member's card name, the device key,
   when it was written, and the reading. A device the fold does not admit is left out. *)
let members (node : Node.t) : Yojson.Safe.t =
  let fold = Node.fold node in
  let rows = List.sort newest_first (Log.of_kind node.log kind) in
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
