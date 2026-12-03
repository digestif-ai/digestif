(* The sealing construction (docs/protocol.md, Sealing): a random content key encrypts the canonical
   plaintext with AES-256-GCM, and each recipient gets that key wrapped under HKDF-SHA256 of a
   shared secret of its own. The recipient's key type names how that secret is made: an `x25519:`
   key's is an X25519 exchange with an ephemeral key, an `xwing:` key's an X-Wing encapsulation
   (Digestif_core.Xwing). A new body is sealed to X-Wing keys alone, under the hybrid alg
   (seal_published); a reader still opens a body sealed under the X25519 alg, since bodies sealed
   before every holder published a hybrid key exist. An X-Wing entry names its recipient by the key
   itself or by the key's digest (Keys.xwing_digest), and a reader finds its entry by either. *)

open Digestif_core

let alg = "x25519-hkdf-sha256-a256gcm"
let hybrid_alg = "xwing-hkdf-sha256-a256gcm"
let content_adata = "digestif-v0 sealed"
let wrap_info = "digestif-v0 seal"
let zero_nonce = String.make 12 '\000'
let ( let* ) = Result.bind

(* A recipient by its raw public key: 32 bytes for X25519, 1216 for X-Wing. *)
type recipient = X25519 of string | Xwing of string

(* How an X-Wing entry names its recipient: by its `xwing:` key, or by its `xwing-sha256:` digest,
   about 1.6 KB shorter. A writer names by the digest once every reader finds its entry by it
   (docs/protocol.md, Sealing, Naming a recipient by its digest), and by the key until then; an
   X25519 entry is named by its key either way. *)
type naming = By_key | By_digest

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
let entry ~naming ~content_key recipient eph =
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
              ( "key",
                `String
                  (match naming with
                  | By_key -> Keys.encode_xwing r
                  | By_digest -> Keys.xwing_digest r) );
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

(* [ephemerals] supplies each recipient's randomness (see [entry]). Only the test vectors and the
   tests pass fixed values, and only they name an X25519 recipient: a writer seals through
   [seal_published], which takes X-Wing keys alone. *)
let seal_to_with ?(naming = By_key) ~content_key ~nonce ~ephemerals ~recipients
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
        `List (List.map2 (entry ~naming ~content_key) recipients ephemerals) );
      ("nonce", `String (B64url.encode nonce));
      ("ciphertext", `String (B64url.encode ciphertext));
    ]

(* A recipient as its holder publishes it (docs/protocol.md, Sealing, Moving sealing to the hybrid
   construction): its raw X-Wing key, a member's card hybrid_key, a relay's, this machine's own or a
   phone's p2 code. A holder that publishes no X-Wing key is no recipient of a new body: the writer
   refuses it and names the member or relay that has to upgrade. *)
type published = { xwing_public : string }

(* [hybrid] is the published `xwing:` text. One that is absent or does not decode is no recipient,
   as a card's reads as absent (Bodies.parse_hybrid). *)
let published hybrid =
  Option.bind hybrid (fun k ->
      Result.to_option
        (Result.map (fun raw -> { xwing_public = raw }) (Keys.decode_xwing k)))

(* Why this machine's own key is no recipient: it holds no hybrid key yet. *)
let no_hybrid_here =
  "this machine holds no hybrid key yet: run digestif hybrid-key with the \
   recovery phrase on stdin"

(* The holder of [k] as a recipient: its X-Wing key, or [no_hybrid_here]. *)
let published_of_key (k : Crypto.encryption_key) =
  match k.hybrid with
  | Some h -> Ok { xwing_public = h.hybrid_public }
  | None -> Error no_hybrid_here

(* The most X-Wing recipients a body names under [naming]. A relay takes 64 KiB of envelope and body
   (Relay limits). An entry naming its recipient by key is about 3.2 KB of JSON (a 1622-character
   key and a 1494-character encapsulation), so sixteen leave the envelope and the body's own fields
   about 14 KB; one naming it by digest is about 1.6 KB (a 56-character name), so thirty-two leave
   about 12 KB. A body to more readers would be refused too_large for good, so its writer refuses it
   first. A body within the count can still pass the limit on a long plaintext: Node.write refuses
   the envelope before it is stored, so the writer keeps its draft. *)
let max_recipients = function By_key -> 16 | By_digest -> 32
let draw_xwing () = Mail_crypto.random 64

(* Seal [plaintext] to [recipients] under the hybrid alg: one X-Wing entry each, named by [naming]
   (the writer's choice, Seal_naming in the node). *)
let seal_published ?(naming = By_key) ~recipients plaintext =
  let rs = List.map (fun p -> Xwing p.xwing_public) recipients in
  seal_to_with ~naming ~content_key:(Mail_crypto.random 32)
    ~nonce:(Mail_crypto.random 12)
    ~ephemerals:(List.map (fun _ -> draw_xwing ()) rs)
    ~recipients:rs plaintext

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

(* A recipient entry's name: a key, or an X-Wing key's digest, which names no key it can be read
   back to. *)
type named = Key of recipient | Xwing_digest of string

let named_of_text k =
  match Keys.decode_x25519 k with
  | Ok raw -> Ok (Key (X25519 raw))
  | Error _ -> (
      match Keys.decode_xwing k with
      | Ok raw -> Ok (Key (Xwing raw))
      | Error _ -> (
          match Keys.strip Keys.xwing_digest_prefix k with
          | Some d -> (
              match B64url.decode d with
              | Ok raw when String.length raw = 32 -> Ok (Xwing_digest k)
              | _ -> Error ("not a 32-byte xwing-sha256 digest: " ^ k))
          | None -> Error ("not an x25519, xwing or xwing-sha256 name: " ^ k)))

(* The recipients a sealed value names, in order. *)
let recipients_to sealed =
  let* l = member "recipients" sealed in
  match l with
  | `List entries ->
      List.fold_right
        (fun e acc ->
          let* acc = acc in
          let* k = string_member "key" e in
          let* r = named_of_text k in
          Ok (r :: acc))
        entries (Ok [])
  | _ -> Error "recipients is not a list"

(* The first entry named by one of [names]. *)
let find_entry entries names =
  match entries with
  | `List l ->
      List.find_opt
        (fun e ->
          match string_member "key" e with
          | Ok k -> List.mem k names
          | Error _ -> false)
        l
  | _ -> None

(* The content key from the entry for one of [o]'s keys. An X-Wing entry, named by the key or by its
   digest, is preferred, so a body sealed to both of a reader's keys is opened by the hybrid one. Under the hybrid alg an X25519
   entry is refused: that alg says every recipient is an X-Wing key. *)
let content_key ~alg:a (o : opener) entries =
  let hybrid_entry =
    Option.bind o.xwing (fun (h : Crypto.hybrid_key) ->
        Option.map
          (fun e -> (h, e))
          (find_entry entries
             [
               Keys.encode_xwing h.hybrid_public;
               Keys.xwing_digest h.hybrid_public;
             ]))
  in
  let x25519_pub = Mail_crypto.X25519.public o.x25519 in
  let* w, entry =
    match hybrid_entry with
    | Some (h, e) ->
        let* ct = b64_member "encapsulation" e in
        let* shared = Xwing.decapsulate ~secret:h.hybrid_secret ct in
        Ok (wrap_key ~shared ~salt:(ct ^ h.hybrid_public), e)
    | None -> (
        match find_entry entries [ Keys.encode_x25519 x25519_pub ] with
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
