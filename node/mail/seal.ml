(* The sealing construction (docs/protocol.md, Sealing): a random content key encrypts the canonical
   plaintext with AES-256-GCM, and each recipient gets that key wrapped under HKDF-SHA256 of a
   shared secret of its own. The recipient's key type names how that secret is made: an `x25519:`
   key's is an X25519 exchange with an ephemeral key, an `xwing:` key's an X-Wing encapsulation
   (Digestif_core.Xwing). The sealed value's alg is the hybrid one only when every recipient is an
   X-Wing key, so a reader on a release that knows X25519 alone still opens a body that is sealed to
   it beside a hybrid recipient. *)

open Digestif_core

let alg = "x25519-hkdf-sha256-a256gcm"
let hybrid_alg = "xwing-hkdf-sha256-a256gcm"
let content_adata = "digestif-v0 sealed"
let wrap_info = "digestif-v0 seal"
let zero_nonce = String.make 12 '\000'
let ( let* ) = Result.bind

(* A recipient by its raw public key: 32 bytes for X25519, 1216 for X-Wing. *)
type recipient = X25519 of string | Xwing of string

(* The keys a reader opens with: its X25519 private key and, when it holds one, its X-Wing key. *)
type opener = { x25519 : string; xwing : Crypto.hybrid_key option }

let opener_of (k : Crypto.encryption_key) =
  { x25519 = k.secret; xwing = k.hybrid }

let wrap_key ~shared ~salt =
  Mail_crypto.hkdf ~salt ~info:wrap_info ~ikm:shared 32

let wrapped ~w content_key =
  B64url.encode
    (Mail_crypto.aes_gcm_encrypt ~key:w ~nonce:zero_nonce content_key)

(* One recipient entry. [eph] is the entry's randomness: a 32-byte ephemeral X25519 secret, or the
   64-byte X-Wing encapsulation seed. *)
let entry ~content_key recipient eph =
  match recipient with
  | X25519 r -> (
      let ephemeral_pub = Mail_crypto.X25519.public eph in
      match Mail_crypto.X25519.shared ~priv:eph ~public:r with
      | Error e -> invalid_arg ("Seal: " ^ e)
      | Ok shared ->
          `Assoc
            [
              ("key", `String (Keys.encode_x25519 r));
              ("ephemeral", `String (Keys.encode_x25519 ephemeral_pub));
              ( "wrapped",
                `String
                  (wrapped
                     ~w:(wrap_key ~shared ~salt:(ephemeral_pub ^ r))
                     content_key) );
            ])
  | Xwing r -> (
      match Xwing.encapsulate_derand ~public:r ~eseed:eph with
      | Error e -> invalid_arg ("Seal: " ^ e)
      | Ok (shared, ct) ->
          `Assoc
            [
              ("key", `String (Keys.encode_xwing r));
              ("encapsulation", `String (B64url.encode ct));
              ( "wrapped",
                `String
                  (wrapped ~w:(wrap_key ~shared ~salt:(ct ^ r)) content_key) );
            ])

let alg_of recipients =
  if
    recipients <> []
    && List.for_all (function Xwing _ -> true | X25519 _ -> false) recipients
  then hybrid_alg
  else alg

(* [ephemerals] supplies each recipient's randomness (see [entry]). Only the test vectors pass fixed
   values; everything else lets them be drawn. *)
let seal_to_with ~content_key ~nonce ~ephemerals ~recipients
    (plaintext : Yojson.Safe.t) =
  if List.length ephemerals <> List.length recipients then
    invalid_arg "Seal.seal_to_with";
  let ciphertext =
    Mail_crypto.aes_gcm_encrypt ~key:content_key ~nonce ~adata:content_adata
      (Jcs.encode plaintext)
  in
  `Assoc
    [
      ("alg", `String (alg_of recipients));
      ( "recipients",
        `List (List.map2 (entry ~content_key) recipients ephemerals) );
      ("nonce", `String (B64url.encode nonce));
      ("ciphertext", `String (B64url.encode ciphertext));
    ]

let draw = function
  | X25519 _ -> Mail_crypto.X25519.generate ()
  | Xwing _ -> Mail_crypto.random 64

(* Seal [plaintext] to [recipients], each by its own construction. *)
let seal_to ~recipients plaintext =
  seal_to_with ~content_key:(Mail_crypto.random 32)
    ~nonce:(Mail_crypto.random 12) ~ephemerals:(List.map draw recipients)
    ~recipients plaintext

let seal_with ~content_key ~nonce ~ephemerals ~recipients plaintext =
  seal_to_with ~content_key ~nonce ~ephemerals
    ~recipients:(List.map (fun r -> X25519 r) recipients)
    plaintext

(* Seal [plaintext] to the raw 32-byte X25519 public keys [recipients]. *)
let seal ~recipients plaintext =
  seal_to ~recipients:(List.map (fun r -> X25519 r) recipients) plaintext

(* A recipient as its holder publishes it (docs/protocol.md, Sealing, Moving sealing to the hybrid
   construction): the raw X25519 key always, and the raw X-Wing key once the holder publishes one
   (a member's card hybrid_key, a relay's, a phone's p2 code). *)
type published = { x25519_public : string; xwing_public : string option }

(* [hybrid] is the published `xwing:` text, when there is one; one that does not decode reads as
   absent, as a card's does (Bodies.parse_hybrid). *)
let published ~x25519 ?hybrid () =
  {
    x25519_public = x25519;
    xwing_public =
      Option.bind hybrid (fun k -> Result.to_option (Keys.decode_xwing k));
  }

(* The holder of [k] as a recipient: its X-Wing key when it holds one, else its X25519 key. *)
let published_of_key (k : Crypto.encryption_key) =
  {
    x25519_public = k.public;
    xwing_public =
      Option.map (fun (h : Crypto.hybrid_key) -> h.hybrid_public) k.hybrid;
  }

let preferred p =
  match p.xwing_public with Some k -> Xwing k | None -> X25519 p.x25519_public

(* The most a sealed value may encode to under the hybrid construction. Each X-Wing entry is about
   3.2 KB of JSON (a 1622-character key and a 1494-character encapsulation), and a relay takes 64 KiB
   of envelope and body (Relay limits), so past this a body sealed to a large reader list would be
   refused too_large for good. The rest of the 64 KiB is the envelope and the body's other fields. *)
let max_hybrid_bytes = 57_344

(* Seal [plaintext] to each of [recipients] by the key it publishes (preferred): a recipient
   publishing an X-Wing key gets an X-Wing entry, any other an X25519 one, so the alg is the hybrid
   one only when every recipient publishes an X-Wing key. A value that would encode past
   [max_hybrid_bytes] that way is sealed to every recipient's X25519 key instead, which a relay
   takes and every reader opens. *)
let seal_published ?(max_bytes = max_hybrid_bytes) ~recipients plaintext =
  let rs = List.map preferred recipients in
  if List.for_all (function X25519 _ -> true | Xwing _ -> false) rs then
    seal_to ~recipients:rs plaintext
  else
    let sealed = seal_to ~recipients:rs plaintext in
    if String.length (Yojson.Safe.to_string sealed) <= max_bytes then sealed
    else
      seal
        ~recipients:(List.map (fun p -> p.x25519_public) recipients)
        plaintext

let member name = function
  | `Assoc kvs -> (
      match List.assoc_opt name kvs with
      | Some v -> Ok v
      | None -> Error ("missing " ^ name))
  | _ -> Error ("not an object, looking for " ^ name)

let string_member name j =
  let* v = member name j in
  match v with `String s -> Ok s | _ -> Error (name ^ " is not a string")

let b64_member name j =
  let* s = string_member name j in
  B64url.decode s

let recipient_of_text k =
  match Keys.decode_x25519 k with
  | Ok raw -> Ok (X25519 raw)
  | Error _ -> (
      match Keys.decode_xwing k with
      | Ok raw -> Ok (Xwing raw)
      | Error _ -> Error ("not an x25519 or xwing key: " ^ k))

(* The recipients a sealed value names, in order. *)
let recipients_to sealed =
  let* l = member "recipients" sealed in
  match l with
  | `List entries ->
      List.fold_right
        (fun e acc ->
          let* acc = acc in
          let* k = string_member "key" e in
          let* r = recipient_of_text k in
          Ok (r :: acc))
        entries (Ok [])
  | _ -> Error "recipients is not a list"

(* The raw X25519 recipient keys a sealed value names, in order. *)
let recipients sealed =
  let* rs = recipients_to sealed in
  Ok (List.filter_map (function X25519 r -> Some r | Xwing _ -> None) rs)

let find_entry entries key =
  match entries with
  | `List l -> List.find_opt (fun e -> string_member "key" e = Ok key) l
  | _ -> None

(* The content key from the entry for one of [o]'s keys. An X-Wing entry is preferred, so a body
   sealed to both of a reader's keys is opened by the hybrid one. Under the hybrid alg an X25519
   entry is refused: that alg says every recipient is an X-Wing key. *)
let content_key ~alg:a (o : opener) entries =
  let hybrid_entry =
    Option.bind o.xwing (fun (h : Crypto.hybrid_key) ->
        Option.map
          (fun e -> (h, e))
          (find_entry entries (Keys.encode_xwing h.hybrid_public)))
  in
  let x25519_pub = Mail_crypto.X25519.public o.x25519 in
  let* w, entry =
    match hybrid_entry with
    | Some (h, e) ->
        let* ct = b64_member "encapsulation" e in
        let* shared = Xwing.decapsulate ~secret:h.hybrid_secret ct in
        Ok (wrap_key ~shared ~salt:(ct ^ h.hybrid_public), e)
    | None -> (
        match find_entry entries (Keys.encode_x25519 x25519_pub) with
        | None -> Error "not sealed to this key"
        | Some _ when a = hybrid_alg ->
            Error "an x25519 recipient under the hybrid alg"
        | Some e ->
            let* eph_text = string_member "ephemeral" e in
            let* ephemeral_pub = Keys.decode_x25519 eph_text in
            let* shared =
              Mail_crypto.X25519.shared ~priv:o.x25519 ~public:ephemeral_pub
            in
            Ok (wrap_key ~shared ~salt:(ephemeral_pub ^ x25519_pub), e))
  in
  let* wrapped = b64_member "wrapped" entry in
  Option.to_result ~none:"wrapped key does not open"
    (Mail_crypto.aes_gcm_decrypt ~key:w ~nonce:zero_nonce wrapped)

(* Open [sealed] with the keys of [o]. *)
let open_with (o : opener) sealed =
  let* a = string_member "alg" sealed in
  let* () =
    if a = alg || a = hybrid_alg then Ok () else Error ("unknown alg " ^ a)
  in
  let* entries = member "recipients" sealed in
  let* content_key = content_key ~alg:a o entries in
  let* nonce = b64_member "nonce" sealed in
  let* ciphertext = b64_member "ciphertext" sealed in
  let* plaintext =
    Option.to_result ~none:"ciphertext does not open"
      (Mail_crypto.aes_gcm_decrypt ~key:content_key ~nonce ~adata:content_adata
         ciphertext)
  in
  try Ok (Yojson.Safe.from_string plaintext)
  with Yojson.Json_error e -> Error e

(* Open [sealed] with the raw X25519 private key [priv] and, when given, the X-Wing key [hybrid]. *)
let open_ ?hybrid ~priv sealed =
  open_with { x25519 = priv; xwing = hybrid } sealed
