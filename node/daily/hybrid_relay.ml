(* A mailing relay's hybrid key reaches the circles it already hosts (docs/protocol.md, Sealing, Moving
   sealing to the hybrid construction). A founding writes the relay message with the relay's hybrid key
   (Founding.relay_message), but a circle founded before the relay published one holds a relay message
   naming its X25519 key alone, so the digest and its mail request would be sealed to that key for
   good. The relay's operator, whose device wrote its newest relay message, writes it again with the
   hybrid key GET /v0/relay reports beside the same X25519 key; the pass's sync posts it. Only the
   operator writes it, since the newest relay message names who operates the relay
   (Fold.relay_operator), and each relay is asked once a day at most. DIG-616 *)

open Digestif_core

let checked_key url = "hybrid_relay_checked:" ^ url
let today now = String.sub (Time_fmt.of_unix now) 0 10

(* The relays this node operates whose relay message mails and names an X25519 key but no hybrid
   key, by url, with that message. *)
let lacking (node : Node.t) =
  let fold = Node.fold node in
  match
    ( Log.get_config node.log Node.k_identity,
      Log.get_config node.log Node.k_device )
  with
  | Some me, Some device when Fold.identity_of fold device = Some me ->
      Hashtbl.fold
        (fun url (r : Bodies.relay) acc ->
          match (r.mailer, r.relay_encryption_key, r.relay_hybrid_key) with
          | true, Some _, None
            when Fold.relay_operator fold url = Some me
                 && Relay_url.from_circle url ->
              (url, r) :: acc
          | _ -> acc)
        fold.relays []
      |> List.sort compare
  | _ -> []

(* The hybrid key [url] reports, when it reports that it mails under the X25519 key
   [encryption_key]. *)
let reported transport ~url ~encryption_key =
  match Relay_client.relay_info transport ~base:url with
  | Ok (i : Relay_client.relay_info)
    when i.mailer && i.encryption_key = encryption_key -> (
      match i.hybrid_key with
      | Some k when Result.is_ok (Keys.decode_xwing k) -> Some k
      | _ -> None)
  | _ -> None

(* The relay message to write for [r] at [url], when the relay reports a hybrid key beside the same
   X25519 key its message names. *)
let wanted transport ~url (r : Bodies.relay) =
  Option.map
    (fun k ->
      Bodies.make_relay ~url ~mailer:true ?encryption_key:r.relay_encryption_key
        ~hybrid_key:k ())
    (reported transport ~url ~encryption_key:r.relay_encryption_key)

(* Write each relay message [wanted] says to, asking each relay once on a given UTC day and stamping
   it [now], so the fold orders it after the relay message it replaces. Answers the hashes written. *)
let publish ?(transport = Relay_client.curl) ?(now = Unix.gettimeofday ())
    (node : Node.t) =
  let day = today now in
  List.filter_map
    (fun (url, r) ->
      if Log.get_config node.log (checked_key url) = Some day then None
      else begin
        Log.set_config node.log (checked_key url) day;
        match wanted transport ~url r with
        | None -> None
        | Some body -> (
            match
              Node.write node ~created_at:(Time_fmt.of_unix now) ~kind:"relay"
                body
            with
            | Ok (h, _) -> Some h
            | Error e ->
                Printf.eprintf "%s relay %s: hybrid key: %s\n" (Time_fmt.now ())
                  url e;
                None)
      end)
    (lacking node)
