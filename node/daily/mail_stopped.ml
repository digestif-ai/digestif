(* The one email a member gets when their digest stops for want of a hybrid key (docs/protocol.md,
   The digest, When the digest stops): this machine's own, or the mailing relay's. It is a digest
   with no Inbox part and no answer links, sealed to the mailing relay's X-Wing key and to the
   member's when this machine holds it, so it goes out through the mail route every digest takes. A
   machine with no hybrid key of its own still writes it, since the relay is the only reader it
   needs. One goes out for each cause until a digest is written again. DIG-841

   A mailing relay with no hybrid key anywhere leaves nothing to seal that email to, so the node
   keeps which relay it is ([unsealable]) and raises the reason as a notice from the node, sealed to
   the member's own key, which their Inbox and phone show (Digest_lines in the web library).
   DIG-848 *)

open Digestif_core
open Digestif_mail

type cause = No_hybrid_here | No_hybrid_at_relay

(* The cause and time of the last one written. *)
let k_cause = "mail_stopped_cause"
let k_at = "mail_stopped_at"
let k_digest = "mail_stopped_digest"
let title = "Your mail has stopped"

(* The mailing relay no mail could be sealed to and the time of the first pass that found it so,
   which name one stop; kept until a digest can be sealed to a relay again. A stop after that is
   named by its own time, whether or not a digest was written in between. DIG-858 *)
let k_unsealable = "mail_stopped_unsealable"
let relay_of stop = List.hd (String.split_on_char ' ' stop)

let set_unsealable (node : Node.t) ~relay ~now =
  match Log.get_config node.log k_unsealable with
  | Some stop when relay_of stop = relay -> ()
  | _ ->
      Log.set_config node.log k_unsealable (relay ^ " " ^ Time_fmt.of_unix now)

let sealable (node : Node.t) = Log.unset_config node.log k_unsealable
let unsealable (log : Log.t) = Log.get_config log k_unsealable

let cause_name = function
  | No_hybrid_here -> "here"
  | No_hybrid_at_relay -> "relay"

(* Whether [cause] was told since the last digest, written at [last]. *)
let told (node : Node.t) ~last cause =
  Log.get_config node.log k_cause = Some (cause_name cause)
  &&
  match (Log.get_config node.log k_at, last) with
  | Some at, Some last -> at > last
  | at, None -> at <> None
  | None, Some _ -> false

(* Whether the digest envelope stamped [created_at] is the notice, which took nothing as read. *)
let is_notice (node : Node.t) ~created_at =
  Log.get_config node.log k_at = Some created_at

let lines ~host ~relay = function
  | No_hybrid_here ->
      [
        Printf.sprintf
          "Your machine %s holds no hybrid key, so it sends no digest, ask or \
           answer."
          host;
        "On that machine, open a terminal and run: digestif hybrid-key";
        "When it asks for your recovery phrase, paste it, press Return, then \
         press Control-D.";
        "Your mail then starts again by itself.";
      ]
  | No_hybrid_at_relay ->
      [
        Printf.sprintf
          "The relay that mails your digest, %s, has no hybrid key in your \
           circle, so no digest can be sealed to it."
          relay;
        "There is nothing to run on your machine. The person who runs that \
         relay upgrades it and keeps their Digestif running, which publishes \
         the key.";
        "Your mail then starts again by itself.";
      ]

(* The words of the node's notice for the stop [stop] ([unsealable]): why, naming its relay. *)
let relay_detail stop =
  String.concat " " (lines ~host:"" ~relay:(relay_of stop) No_hybrid_at_relay)

(* The mail request of [digest] was given up unsent: if it was the notice's, the member was told
   nothing, so the next pass writes it again. *)
let unsent (node : Node.t) digest =
  if Log.get_config node.log k_digest = Some digest then
    Log.unset_config node.log k_cause

(* Write the notice and keep its mail request, for the pass to send once the relay holds it.
   Answers the envelope's hash. *)
let write (node : Node.t) ~cause ~now ~date ~subject ~to_ ~relay ~mailer_key
    ?member_key () =
  let ( let* ) = Result.bind in
  let* device_key = Node.device_key node in
  let* mail_key = Node.mail_key node in
  let fold = Node.fold node in
  let created_at = Time_fmt.of_unix now in
  let naming = Seal_naming.of_log node.log in
  let section =
    {
      Digest.title;
      lines = lines ~host:(Unix.gethostname ()) ~relay cause;
      urls = [];
    }
  in
  Log.transaction node.log (fun () ->
      let seq, prev = Node.next_position node device_key in
      let w =
        Digest.write ~naming ~device_key ~seq ?prev ~epoch:fold.epoch
          ~created_at ~date ~to_ ~subject ~sections:[ section ] ~mail_key
          ~next_mail_seq:(Mail_key.next_seq node) ?member_key ~mailer_key ()
      in
      let digest = Node.store node w.signed in
      Store.add_mail_request node.log ~digest ~relay
        (Digest.mail_request ~naming ~mailer_key w);
      Log.set_config node.log k_cause (cause_name cause);
      Log.set_config node.log k_at created_at;
      Log.set_config node.log k_digest digest;
      Ok digest)
