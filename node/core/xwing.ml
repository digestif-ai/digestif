(* X-Wing, the X25519 plus ML-KEM-768 hybrid KEM of draft-connolly-cfrg-xwing-kem, as published:
   a 32-byte decapsulation key expands under SHAKE256 to an ML-KEM-768 seed and an X25519 secret,
   and the shared secret is SHA3-256 over both component secrets, the X25519 ciphertext and public
   key, and the X-Wing label. A body sealed to an X-Wing key stays closed to a reader who breaks
   X25519 alone (docs/protocol.md, Sealing). ML-KEM-768 is the [mlkem] package's; SHAKE256 is that
   package's Keccak, SHA3-256 digestif's. Nothing here draws randomness, so Crypto can hold a key. *)

module M = Mlkem.Mlkem768
module X = Mirage_crypto_ec.X25519

let secret_size = 32
let public_size = 1216
let ciphertext_size = 1120
let label = "\\.//^\\"
let ( let* ) = Result.bind

(* The decapsulation key is its 32-byte seed; everything else is derived. *)
type expanded = {
  sk_m : M.decapsulation_key;
  sk_x : string;
  pk_m : string;
  pk_x : string;
}

let x25519_public sk_x =
  match X.secret_of_octets sk_x with
  | Ok (_, pub) -> pub
  | Error _ -> invalid_arg "Xwing: x25519 secret"

let x25519 ~secret ~public =
  match X.secret_of_octets secret with
  | Error _ -> Error "bad x25519 secret"
  | Ok (s, _) -> (
      match X.key_exchange s public with
      (* The draft combines whatever the exchange yields; WebCrypto refuses an all-zero secret, so
         both sides refuse it, which only a ciphertext built to be refused can reach. *)
      | Ok ss when ss <> String.make 32 '\000' -> Ok ss
      | Ok _ -> Error "x25519 shared secret is all zero"
      | Error _ -> Error "bad x25519 public key")

let expand secret =
  if String.length secret <> secret_size then
    invalid_arg "Xwing: a decapsulation key is 32 bytes";
  let e = Mlkem.Fips202.shake256 ~output_length:96 secret in
  let sk_m =
    match M.decapsulation_key_of_seed (String.sub e 0 64) with
    | Ok k -> k
    | Error _ -> invalid_arg "Xwing: ml-kem seed"
  in
  let sk_x = String.sub e 64 32 in
  {
    sk_m;
    sk_x;
    pk_m =
      M.encapsulation_key_to_octets
        (M.encapsulation_key_of_decapsulation_key sk_m);
    pk_x = x25519_public sk_x;
  }

let combiner ~ss_m ~ss_x ~ct_x ~pk_x =
  Digestif.SHA3_256.(
    to_raw_string (digest_string (ss_m ^ ss_x ^ ct_x ^ pk_x ^ label)))

(* The 1216-byte encapsulation key of a 32-byte decapsulation key. *)
let public secret =
  let e = expand secret in
  e.pk_m ^ e.pk_x

(* [eseed] is 64 random bytes, drawn by the caller (Digestif_mail.Seal): the ML-KEM randomness, then
   the ephemeral X25519 secret. Only the test vectors pass a fixed one. Returns the 32-byte shared secret and the 1120-byte ciphertext. *)
let encapsulate_derand ~public:pk ~eseed =
  if String.length pk <> public_size then Error "an x-wing key is 1216 bytes"
  else if String.length eseed <> 64 then invalid_arg "Xwing: eseed is 64 bytes"
  else
    let pk_x = String.sub pk 1184 32 in
    let* pk_m =
      Result.map_error
        (fun _ -> "bad ml-kem encapsulation key")
        (M.encapsulation_key_of_octets (String.sub pk 0 1184))
    in
    let ek_x = String.sub eseed 32 32 in
    let ct_x = x25519_public ek_x in
    let* ss_x = x25519 ~secret:ek_x ~public:pk_x in
    let ct_m, ss_m =
      M.encapsulate ~random:(fun _ -> String.sub eseed 0 32) pk_m
    in
    let ss_m = M.shared_secret_to_octets ss_m in
    Ok (combiner ~ss_m ~ss_x ~ct_x ~pk_x, M.ciphertext_to_octets ct_m ^ ct_x)

let decapsulate ~secret ct =
  if String.length ct <> ciphertext_size then
    Error "an x-wing ciphertext is 1120 bytes"
  else
    let e = expand secret in
    let ct_x = String.sub ct 1088 32 in
    let* ct_m =
      Result.map_error
        (fun _ -> "bad ml-kem ciphertext")
        (M.ciphertext_of_octets (String.sub ct 0 1088))
    in
    let ss_m = M.shared_secret_to_octets (M.decapsulate e.sk_m ct_m) in
    let* ss_x = x25519 ~secret:e.sk_x ~public:ct_x in
    Ok (combiner ~ss_m ~ss_x ~ct_x ~pk_x:e.pk_x)
