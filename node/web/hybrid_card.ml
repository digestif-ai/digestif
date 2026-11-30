(* The member's card carries their hybrid key (docs/protocol.md, Sealing) once this node holds one.
   A node set up before the hybrid key existed caches it the first time the member enters the
   phrase on a release that derives it (Node.identity_from_phrase), and its card from then on still
   names only the X25519 key; the pass writes the card again, its name and agent name unchanged, with
   the hybrid key beside them, so a writer that seals per recipient finds it. *)

open Digestif_core

(* The card to write, when this node's newest card lacks the hybrid key it holds; [None] otherwise,
   and for a node that is not an admitted member or has written no card yet (its first card carries
   the key). *)
let wanted (node : Node.t) =
  let fold = Node.fold node in
  match
    ( Log.get_config node.log Node.k_identity,
      Log.get_config node.log Node.k_device,
      Node.encryption_key node )
  with
  | Some me, Some device, Ok enc when Fold.identity_of fold device = Some me
    -> (
      match (Keys.hybrid_public enc, Hashtbl.find_opt fold.cards me) with
      | Some hybrid, Some ((c : Bodies.card), _)
        when c.card_hybrid_key <> Some hybrid ->
          Some
            (Bodies.make_card ~name:c.card_name ~agent_name:c.agent_name
               ~encryption_key:(Keys.encryption_public enc)
               ~hybrid_key:hybrid ())
      | _ -> None)
  | _ -> None

(* Write the card when [wanted] says to; the pass's sync posts it. *)
let publish (node : Node.t) =
  match wanted node with
  | None -> Ok None
  | Some body ->
      Result.map (fun (h, _) -> Some h) (Node.write node ~kind:"card" body)
