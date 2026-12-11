(* What a sync's relay failures say, and the sync job's problem records they settle. A relay that
   could not be read while another relay, or the release channel, answered is the relay's problem:
   relay_unreachable. Every relay failing while the release channel cannot be reached either is
   this machine being offline, which is not a problem to fix and raises nothing. ISS-65273

   A relay that answered with a refusal, of the sync's read or of one of this node's envelopes, was
   reached: it is no relay_unreachable, but its own problem, relay_refused, one per relay, whose
   line names the relay, what it refused (this node, or the envelope) and the version it runs when
   that is behind the newest relay release. DIG-877 DIG-878 *)

type verdict =
  | Reached_every_relay
  | Offline  (** no relay and not the release channel: the machine's network *)
  | Relay_unreachable  (** a relay failed while something else answered *)

(* [channel_reachable] is asked only when every relay failed, so a sync that reached a relay never
   spends a request on the release channel. A node with no relays reached every one of them. *)
let judge ~(relay_errors : string option list) ~channel_reachable =
  if List.for_all Option.is_none relay_errors then Reached_every_relay
  else if List.for_all Option.is_some relay_errors && not (channel_reachable ())
  then Offline
  else Relay_unreachable

(* What [judge] reads of one relay's sync: its error, unless the relay answered with a refusal. *)
let unreached (rr : Digestif_core.Sync.relay_report) =
  match rr.refusal with Some _ -> None | None -> rr.error

(* A sync that reached every relay closes the problem. An offline machine leaves the record as it
   was: it says nothing about the relays either way. *)
let settle (log : Digestif_core.Log.t) verdict =
  let module P = Store.Problems in
  match verdict with
  | Reached_every_relay ->
      (* The relays' own problem, sourceless; a source's (the join watcher's invites.json, a
         refusing relay's url) is closed by that source reading. *)
      P.resolve log ~job:"sync" ~source:"" ()
  | Offline -> ()
  | Relay_unreachable ->
      ignore (P.report log ~job:"sync" ~kind:"relay_unreachable" ())

(* An envelope of this node's, in the member's words: the bootstrap kinds by what they do, every
   other kind by its name. *)
let envelope_words kind =
  let module K = Ai_digestif_digestif_relay.Kind in
  match K.of_string kind with
  | Ok K.Dinner -> "your invite"
  | Ok K.Circle -> "your circle's founding"
  | Ok K.Join -> "your join"
  | Ok K.Device -> "your device"
  | Ok k ->
      "your " ^ String.map (function '_' -> ' ' | c -> c) (K.to_string k)
  | Error _ -> "your " ^ kind

(* What a relay that refused the sync's read with [code] did, in the member's words: a suspended
   circle (the relay_suspended fault says the same), a circle it does not host, a rate limit, or
   this node not admitted. None for a code a read is not refused with. DIG-878 *)
let read_code_words =
  let module E = Ai_digestif_digestif_relay.Error_code in
  function
  | E.Circle_suspended -> Some "suspended this circle"
  | E.Circle_unknown | E.Not_hosting -> Some "does not host this circle"
  | E.Circle_moved | E.Moving -> Some "moved this circle to another address"
  | E.Rate_limited -> Some "is limiting this node's requests"
  | E.Stale_request -> Some "refused this node's clock"
  | E.Not_admitted | E.Bad_signature | E.Replayed_nonce ->
      Some "does not admit this node"
  | E.Malformed | E.Sequence_regression | E.Fork | E.Too_large | E.Wrong_circle
  | E.Retract_not_author | E.Not_mailer | E.Unknown_digest | E.Not_vouched
  | E.Relay_full | E.Circle_full | E.Too_many_circles | E.Undefined _ ->
      None

(* The read refusal's words: its first code's, else its status's. *)
let read_words (f : Digestif_core.Sync.refusal) =
  let module E = Ai_digestif_digestif_relay.Error_code in
  match
    List.find_map
      (fun c ->
        Result.to_option (E.of_string c) |> Fun.flip Option.bind read_code_words)
      f.codes
  with
  | Some w -> w
  | None when f.status = 429 -> "is limiting this node's requests"
  | None when f.status = 401 || f.status = 403 -> "does not admit this node"
  | None -> "refused this node's read (" ^ string_of_int f.status ^ ")"

(* "dinners.example.dev refused your invite: it runs relay 0.2.4", or "dinners.example.dev does not
   admit this node". [behind] is the relay's reported version when that is behind the newest relay
   release (Lag.behind). *)
let refused_line ~(behind : string option option) ~relay
    (f : Digestif_core.Sync.refusal) =
  let module S = Digestif_core.Sync in
  Digestif_relay_deploy.Lag.name relay
  ^ (match f.refused with
    | S.Envelope { kind; _ } -> " refused " ^ envelope_words kind
    | S.This_node -> " " ^ read_words f)
  ^
  match behind with
  | Some (Some v) -> ": it runs relay " ^ v
  | Some None -> ": it reports no relay version"
  | None -> ""

(* A relay that refused an envelope opens or adds to its own relay_refused problem, keyed by its
   url; one that read clean and took every push closes it. A relay that could not be read leaves
   it as it was. *)
let settle_refusals (log : Digestif_core.Log.t)
    ~(behind : string -> string option option)
    (reports : Digestif_core.Sync.relay_report list) =
  let module P = Store.Problems in
  List.iter
    (fun (rr : Digestif_core.Sync.relay_report) ->
      match rr.refusal with
      | Some f ->
          ignore
            (P.report log ~job:"sync" ~kind:"relay_refused" ~source:rr.relay
               ~detail:
                 (refused_line ~behind:(behind rr.relay) ~relay:rr.relay f)
               ())
      | None when rr.error = None ->
          P.resolve log ~job:"sync" ~source:rr.relay ()
      | None -> ())
    reports
