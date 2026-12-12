(* The host takes back an invite nobody joined with (DIG-876; docs/protocol.md, invite_cancel).

   Once every admin signed an invite, the starting admin's node holds its code, and the code admits
   whoever holds it for 72 hours. Cancelling ends that at once, on the host's word alone, since the
   approval that admitted the guest is not changed by it: the invite key itself signs an
   invite_cancel naming the dinner that lists it, the one envelope its holder can write besides the
   join. Every node's fold and every relay's spends the invite on it, so no join on it is admitted
   afterward, and the relay's bootstrap read stops answering for it. The node stores the envelope,
   drops the invite's secret half from the keystore and records the invite Cancelled in the ledger
   ([cancel]); the command line then appends the envelope to every relay it reads at once
   ([append_everywhere]), and the web UI asks for a sync. A relay that does not take it then gets it
   from the next sync's replication (Sync.replicas).

   A re-run after a crash finishes what the first run did not: it reuses the invite_cancel already
   in the log (the invite key has one envelope, and a second would be a fork), and deletes a secret
   the keystore may still hold. *)

open Digestif_core

let ( let* ) = Result.bind
let ptime_now () = Option.get (Ptime.of_float_s (Unix.gettimeofday ()))
let kind = "invite_cancel"

type t = {
  record : Host_watch.record;  (** The ledger record, now Cancelled. *)
  hash : string;  (** The invite_cancel's envelope hash. *)
  signed : Envelope.signed;
}

(* The invite_cancel this node already holds for [invite_key], from an earlier run. *)
let stored (node : Node.t) invite_key =
  List.find_opt
    (fun (row : Log.row) -> row.signed.envelope.author = invite_key)
    (Log.of_kind node.log kind)

(* The invite_cancel, signed by the invite key: like the join, the invite key's only envelope, seq 1,
   no prev, epoch 0. *)
let sign (node : Node.t) ~now (r : Host_watch.record) =
  let* secret = Approved_invite.invite_secret node r.invite_key in
  let key = Invite_code.invite_key { relay = ""; secret } in
  let* () =
    if Keys.public key = r.invite_key then Ok ()
    else Error "the keystore's invite secret is not this invite's key"
  in
  Ok
    (Envelope.create ~key ~seq:1 ~created_at:(Dinner.iso8601 now) ~epoch:0 ~kind
       (Bodies.make_invite_cancel ~dinner_hash:r.dinner_hash))

let envelope (node : Node.t) ~now (r : Host_watch.record) =
  match stored node r.invite_key with
  | Some row -> Ok (row.hash, row.signed)
  | None ->
      let* signed = sign node ~now r in
      let* hash = Node.import node signed in
      Ok (hash, signed)

(* The cancel appended to every relay this node reads, as a bootstrap append: its signature by the
   invite key is its proof. Each relay, and what it answered. *)
let append_everywhere ?(transport = Relay_client.curl) (node : Node.t) c =
  let { hash; signed; _ } = c in
  List.map
    (fun (relay : Log.relay_row) ->
      let result =
        Relay_client.append transport ~base:relay.url ~key:None signed
      in
      (match result with
      | Ok receipt ->
          Log.add_sighting node.log ~relay:relay.url ~relay_id:receipt.relay_id
            ~hash ~received_at:None
      | Error _ -> ());
      (relay.url, result))
    (Log.relays node.log)

(* A join on the invite this node's log already holds. The ledger hears of a join only when the
   watcher observes it (Invite_node.sync), so a join stored since reads Open there while the fold
   has already spent the invite, and would refuse the cancel. DIG-896 *)
let not_joined (node : Node.t) ~invite_key ~guest_name =
  match Hashtbl.find_opt (Node.fold node).invites invite_key with
  | Some { spent_by = Some join; _ } ->
      Error
        (Printf.sprintf
           "%s already joined with this invite (join %s); sync to see the \
            join, then remove them from their member page instead"
           guest_name join)
  | _ -> Ok ()

(* The fold's verdict on the stored invite_cancel: refused only when the fold rejected it. *)
let accepted (node : Node.t) hash =
  match List.assoc_opt hash (Node.fold node).rejected with
  | None -> Ok ()
  | Some why -> Error ("the invite cannot be cancelled: " ^ why)

(* Cancel the invite whose key is [invite_key]: open, in this host's ledger and in this node's fold,
   and its secret half in this node's keystore. Nothing goes to a relay here. *)
let cancel ?(now = ptime_now ()) (node : Node.t) ~invite_key =
  let* ledger = Host_watch.load node.dir in
  let* ledger, record = Host_watch.cancel ledger ~invite_key ~now in
  let* () = not_joined node ~invite_key ~guest_name:record.guest_name in
  let* hash, signed = envelope node ~now record in
  let* () = accepted node hash in
  let* () = node.keystore.delete (Approved_invite.secret_name invite_key) in
  let* () = Host_watch.save node.dir ledger in
  Ok { record; hash; signed }

(* The open invite a host names on the command line: its invite key, or its guest's name when one
   open invite is theirs. *)
let find_open (ledger : Host_watch.ledger) guest =
  let wanted = String.lowercase_ascii (String.trim guest) in
  let open_ =
    List.filter
      (fun (r : Host_watch.record) ->
        r.state = Host_watch.Open
        && (r.invite_key = guest || String.lowercase_ascii r.guest_name = wanted))
      ledger
  in
  match open_ with
  | [ r ] -> Ok r
  | [] -> Error (Printf.sprintf "no open invite is for %S" guest)
  | rs ->
      Error
        (Printf.sprintf "%d open invites are for %S; name one by invite key: %s"
           (List.length rs) guest
           (String.concat ", "
              (List.map (fun (r : Host_watch.record) -> r.invite_key) rs)))
