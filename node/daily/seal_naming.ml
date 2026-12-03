(* How this node's writers name a sealed body's X-Wing recipients (docs/protocol.md, Sealing, Naming
   a recipient by its digest). A body reaches a member's node, the member's phone and, for the
   digest and its mail request, the mailing relay; the phone's app is the one its relay serves. So
   the node names each recipient by its key's digest only once every relay it syncs with reports
   [first_relay] or a newer release, the first relay release whose Worker and phone app find an
   entry by its digest, and by its key until then (Relay_deploy.Lag, read at most every six hours).
   A node finds either name from the release before the one that writes a digest, and nodes take
   every release as it is signed. *)

open Digestif_core

let first_relay = "0.2.8"

let of_log (log : Log.t) =
  if Digestif_relay_deploy.Lag.every_relay_at_least log first_relay then
    Digestif_mail.Seal.By_digest
  else Digestif_mail.Seal.By_key
