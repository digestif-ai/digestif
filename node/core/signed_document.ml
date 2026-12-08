(* A signed release document (docs/releases.md, The channel; docs/protocol.md, release_revocation
   and signer_set): a document's exact bytes and the release-key signatures over a domain line plus
   those bytes. The one reader of the { document, signatures } body, of a signature list, of a
   digestif-signers-v0 and of a digestif-revocation-v0, and the one rule of a signer-set change, for
   every node reader: the admission fold (Fold), approvals (Approval) and the update state
   (Digestif_update.Release and Policy). conformance/src/admission.ts is the relay's copy, kept in
   step on purpose.

   Every reader here is strict (docs/protocol.md, Signed release documents): a body or a document
   that is not wholly of its shape is refused whole, never read in part, so a node and a relay
   holding the same bytes always reach the same verdict. *)

let signers_format = "digestif-signers-v0"
let signers_domain = "DIGESTIF-SIGNERS-V0\n"
let revocation_format = "digestif-revocation-v0"
let revocation_domain = "DIGESTIF-REVOCATION-V0\n"
let ( let* ) = Result.bind
let field name = function `Assoc f -> List.assoc_opt name f | _ -> None

let all f l =
  List.fold_right
    (fun x acc ->
      let* acc = acc in
      let* y = f x in
      Ok (y :: acc))
    l (Ok [])

(* A string member that is present and not empty. *)
let text name j =
  match field name j with Some (`String s) when s <> "" -> Some s | _ -> None

(* An optional string member: absent or null is None, any other non-string an error. *)
let optional_text name j =
  match field name j with
  | None | Some `Null -> Ok None
  | Some (`String s) -> Ok (Some s)
  | Some _ -> Error (Printf.sprintf "field %S must be a string" name)

(* ---- signatures ---- *)

type signature = { by : Keys.public_key; signature : string }

(* One entry of a signature list: an object whose key is an ed25519 key in its text form (ed25519:
   and the base64url of 32 bytes) and whose signature is a string. A signature that is a string and
   does not verify is a well-formed entry that counts for nobody (valid_signers); an entry of any
   other shape makes the list malformed. The key's form, and not whether it is a curve point, is
   checked, as the relay's copy checks it: a key that is not a point verifies nothing. *)
let signature_of_json j =
  match (field "key" j, field "signature" j) with
  | Some (`String by), Some (`String signature)
    when Result.is_ok (Keys.decode_ed25519 by) ->
      Ok { by; signature }
  | _ ->
      Error
        "every signature names an ed25519 key and carries its signature as a \
         string"

let signatures_of_json = function
  | `List l -> all signature_of_json l
  | _ -> Error "signatures must be a list"

let signatures_to_json sigs : Yojson.Safe.t =
  `List
    (List.map
       (fun s ->
         `Assoc [ ("key", `String s.by); ("signature", `String s.signature) ])
       sigs)

(* A { document, signatures } body as a circle message carries it: the document's exact bytes,
   decoded from base64url, and every signature, not yet checked against any set. *)
let of_body (json : Yojson.Safe.t) =
  let* encoded =
    match field "document" json with
    | Some (`String d) -> Ok d
    | _ -> Error "field \"document\" must be a string"
  in
  let* bytes =
    Result.map_error
      (fun e -> "field \"document\" is not base64url: " ^ e)
      (B64url.decode encoded)
  in
  let* signatures =
    match field "signatures" json with
    | Some l -> signatures_of_json l
    | None -> Error "field \"signatures\" must be a list"
  in
  Ok (bytes, signatures)

let to_body bytes sigs : Yojson.Safe.t =
  `Assoc
    [
      ("document", `String (B64url.encode bytes));
      ("signatures", signatures_to_json sigs);
    ]

(* The keys among [sigs] whose signature over [domain] and [bytes] verifies, each once, in the order
   they are listed. *)
let valid_signers ~domain bytes sigs =
  let msg = domain ^ bytes in
  List.rev
    (List.fold_left
       (fun acc s ->
         if List.mem s.by acc then acc
         else if Keys.verify ~pub:s.by ~signature:s.signature msg then
           s.by :: acc
         else acc)
       [] sigs)

(* ---- a digestif-signers-v0 ---- *)

(* One entry of a signer set: its holder's name, the ed25519 admin key, and the circle identity of
   the admin who holds it (docs/protocol.md, circle), which a node and a relay read to tell a sitting
   admin from a member. An entry without one leaves its key unbound. *)
type signer = { name : string; key : Keys.public_key; identity : string option }

(* An entry's optional [identity]: absent, or an ed25519 key; anything else is an error. *)
let parse_identity s =
  match field "identity" s with
  | None -> Ok None
  | Some (`String i) -> (
      match Keys.parse_ed25519 i with
      | Ok i -> Ok (Some i)
      | Error _ -> Error "a signer's identity is an ed25519 key")
  | Some _ -> Error "a signer's identity is an ed25519 key"

(* The entries of a digestif-signers-v0 or a circle root's admins, in order: each a non-empty name,
   an ed25519 key and an optional identity. *)
let parse_signer_list l =
  all
    (fun s ->
      match (text "name" s, Option.map Keys.parse_ed25519 (text "key" s)) with
      | Some name, Some (Ok key) ->
          let* identity = parse_identity s in
          Ok { name; key; identity }
      | _ -> Error "every signer has a name and an ed25519 key")
    l

type signer_set = { signers : signer list; created_at : string option }

let parse_signers_json j =
  if text "format" j <> Some signers_format then
    Error ("not a " ^ signers_format)
  else
    let* created_at = optional_text "created_at" j in
    match field "signers" j with
    | Some (`List l) ->
        let* signers = parse_signer_list l in
        Ok { signers; created_at }
    | _ -> Error "no signers list"

(* A digestif-signers-v0 as its bytes: a change of the signer set, or the release-signers.json a
   build carries, which names no created_at. *)
let parse_signers bytes =
  let* j = Jcs.parse_unique bytes in
  parse_signers_json j

(* ---- a digestif-revocation-v0 ---- *)

type revocation = {
  revoked_key : Keys.public_key;
  reason : string option;
  revoked_at : string;
}

(* A revocation as docs/releases.md (The channel) writes it: its format, the ed25519 key it revokes,
   an optional reason and the revoked_at it was written at. *)
let parse_revocation bytes =
  let* j = Jcs.parse_unique bytes in
  if text "format" j <> Some revocation_format then
    Error ("not a " ^ revocation_format)
  else
    let* revoked_key =
      match field "key" j with
      | Some (`String k) -> Keys.parse_ed25519 k
      | _ -> Error "field \"key\" must be a string"
    in
    let* reason = optional_text "reason" j in
    match field "revoked_at" j with
    | Some (`String revoked_at) -> Ok { revoked_key; reason; revoked_at }
    | _ -> Error "field \"revoked_at\" must be a string"

(* A revocation is honoured when any key of the current set signed it, revoked or not: a leaked key
   is still held by its owner, and a revocation grants nobody more than they already had
   (docs/releases.md, Revoking a release key). *)
let revocation_honoured ~current bytes sigs =
  let valid = valid_signers ~domain:revocation_domain bytes sigs in
  List.exists (fun k -> List.mem k valid) current

(* ---- lost keys ---- *)

(* The optional [lost] of a release-signers.json: the release keys nobody holds any more
   (docs/releases.md, A lost release key). Absent is none; anything but a list of ed25519 keys is an
   error. *)
let parse_lost bytes =
  let* j = Jcs.parse_unique bytes in
  match field "lost" j with
  | None -> Ok []
  | Some (`List l) ->
      all
        (function
          | `String k -> Keys.parse_ed25519 k
          | _ -> Error "every lost key is an ed25519 key")
        l
  | Some _ -> Error "field \"lost\" must be a list"

(* The lost keys this build names. Only the build says so, never a message or the channel: a build
   arrives by hand or signed by every key. A test sets its own. *)
let lost_keys =
  ref
    (match parse_lost Release_signers_data.json with
    | Ok l -> l
    | Error e -> failwith ("node/update/release-signers.json: " ^ e))

let is_lost key = List.mem key !lost_keys

(* [current] less its lost keys: what a new set carries over. A set lost whole keeps every key, so
   no change ever needs nobody's signature. *)
let held current =
  match List.filter (fun k -> not (is_lost k)) current with
  | [] -> current
  | l -> l

(* The keys of [current] whose signature a change naming [next] needs: all of them but the lost
   keys it drops. *)
let needed_of_current ~current next =
  let kept = held current in
  List.filter (fun k -> List.mem k kept || List.mem k next) current

(* ---- the rule of a signer-set change ---- *)

type change_refusal =
  | No_current_set
  | Already_adopted
  | Unsigned_by_current of Keys.public_key list
      (** Keys of the current set whose signature is absent. *)
  | Too_few_keys
  | Key_twice
  | Names_revoked of Keys.public_key list
  | Unsigned_by_new of Keys.public_key list
      (** Keys the new set names whose signature is absent. *)

(* The shape every signer set a change names keeps: at least two keys, none twice, none revoked. *)
let check_set_shape ~revoked keys =
  if List.length keys < 2 then Error Too_few_keys
  else if List.length (List.sort_uniq String.compare keys) <> List.length keys
  then Error Key_twice
  else
    match List.filter revoked keys with
    | [] -> Ok ()
    | bad -> Error (Names_revoked bad)

(* Whether the change whose document is [bytes], naming [next], replaces [current]
   (docs/releases.md, Changing the signer set): no document in [adopted] is adopted again (a removal
   followed by a replay of the promotion it undid would otherwise verify again against the smaller
   set); every key of [current] signed it, a revoked one included since a leaked key is still held
   by its owner, save a lost key the change drops ([needed_of_current]); the new set keeps its shape; and every key it names signed it, which proves each is
   held. A fold that starts from no set adopts nothing. *)
let check_change ?(adopted = []) ~current ~revoked ~bytes ~signatures next =
  let missing valid = List.filter (fun k -> not (List.mem k valid)) in
  if current = [] then Error No_current_set
  else if List.mem bytes adopted then Error Already_adopted
  else
    let valid = valid_signers ~domain:signers_domain bytes signatures in
    match missing valid (needed_of_current ~current next) with
    | _ :: _ as m -> Error (Unsigned_by_current m)
    | [] -> (
        match check_set_shape ~revoked next with
        | Error e -> Error e
        | Ok () -> (
            match missing valid next with
            | [] -> Ok ()
            | m -> Error (Unsigned_by_new m)))
