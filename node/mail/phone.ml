(* Pairing a phone (docs/protocol.md, The phone): the phone shows a code carrying its public keys,
   and the node admits the signing key with a device body whose enrollment hands the phone the
   member's encryption key. A [p2] code carries the phone's X-Wing key too: its enrollment is sealed
   to that key alone and hands the phone the member's hybrid key as well. A [p1] code, from a phone
   app before the hybrid key, gets the enrollment sealed to its X25519 key, with no hybrid key in
   it, since anything sealed to an X25519 key alone is open to whoever breaks X25519. *)

open Digestif_core

let check_of keys = B64url.encode (String.sub (Mail_crypto.sha256 keys) 0 3)

let pairing_code ?xwing ~ed25519 ~x25519 () =
  match xwing with
  | None ->
      let keys = ed25519 ^ x25519 in
      "p1." ^ B64url.encode keys ^ "." ^ check_of keys
  | Some xw ->
      let keys = ed25519 ^ x25519 ^ xw in
      "p2." ^ B64url.encode keys ^ "." ^ check_of keys

(* The phone's public keys, from its code. *)
type phone_keys = { ed25519 : string; x25519 : string; xwing : string option }

let ( let* ) = Result.bind

(* The member reads these on the Add a phone page; the UI's mock (ui/mock/node.ts) answers the
   same sentences. *)
let not_a_code =
  "Not a pairing code: it starts with p2. and comes from the phone."

let check_mismatch = "The pairing code's check does not match; retype it."

(* The phone's raw public keys. Whitespace a paste picked up, a line break included, is ignored. *)
let parse_pairing_code code =
  let code =
    String.concat ""
      (String.split_on_char ' '
         (String.map
            (function '\n' | '\r' | '\t' -> ' ' | c -> c)
            (String.trim code)))
  in
  let keys_of version raw =
    match (version, String.length raw) with
    | "p1", 64 ->
        Some
          {
            ed25519 = String.sub raw 0 32;
            x25519 = String.sub raw 32 32;
            xwing = None;
          }
    | "p2", n when n = 64 + Xwing.public_size ->
        Some
          {
            ed25519 = String.sub raw 0 32;
            x25519 = String.sub raw 32 32;
            xwing = Some (String.sub raw 64 Xwing.public_size);
          }
    | _ -> None
  in
  match String.split_on_char '.' code with
  | [ (("p1" | "p2") as version); keys; check ] -> (
      match B64url.decode keys with
      | Ok raw -> (
          match keys_of version raw with
          | None -> Error not_a_code
          | Some k ->
              if check_of raw <> check then Error check_mismatch else Ok k)
      | Error _ -> Error not_a_code)
  | _ -> Error not_a_code

(* The enrollment for a phone with keys [phone]: sealed to its X-Wing key with the member's hybrid
   key in it when the phone has one and [encryption] holds one, else to its X25519 key without. *)
let enrollment ~(phone : phone_keys) ~identity_key
    ~(encryption : Crypto.encryption_key) ~relays =
  let fields =
    [
      ("encryption_key", `String (B64url.encode encryption.secret));
      ("identity_key", `String (Keys.public identity_key));
      ("relays", `List (List.map (fun r -> `String r) relays));
    ]
  in
  match (phone.xwing, encryption.hybrid) with
  | Some xw, Some h ->
      Seal.seal_to ~recipients:[ Seal.Xwing xw ]
        (`Assoc
           (fields @ [ ("hybrid_key", `String (B64url.encode h.hybrid_secret)) ]))
  | _ -> Seal.seal ~recipients:[ phone.x25519 ] (`Assoc fields)

(* The device body admitting the phone. The laptop's device key appends it. *)
let device_body ~identity_key ~encryption ~relays code =
  let* phone = parse_pairing_code code in
  Ok
    (Device.body ~identity_key ~key:phone.ed25519 ~role:Bodies.Device
       ~enrollment:(enrollment ~phone ~identity_key ~encryption ~relays)
       ())

(* The phone's half: the member's encryption private key, identity key and relays, and the member's
   hybrid key when the enrollment carries one. [phone_xwing] is the phone's own X-Wing key. *)
let open_enrollment ?phone_xwing ~phone_x25519_priv body =
  let* e = Seal.member "enrollment" body in
  let* p = Seal.open_ ?hybrid:phone_xwing ~priv:phone_x25519_priv e in
  let* key = Seal.b64_member "encryption_key" p in
  let hybrid =
    match Seal.b64_member "hybrid_key" p with
    | Ok h when String.length h = Xwing.secret_size -> Some h
    | _ -> None
  in
  let* identity = Seal.string_member "identity_key" p in
  let* relays = Seal.member "relays" p in
  let relays =
    match relays with
    | `List l -> List.filter_map (function `String s -> Some s | _ -> None) l
    | _ -> []
  in
  Ok (key, identity, relays, hybrid)
