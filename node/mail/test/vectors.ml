(* Fixed-input vectors for the mail constructions, checked in as vectors.json. The WebCrypto
   reference (../webcrypto/mail.test.mjs) opens every one of them, which is the proof that a Worker
   or a phone reads exactly what the node writes. The bodies under the X25519 alg are what a release
   before the hybrid key wrote, which every reader still opens. Regenerate with: dune build @runtest --auto-promote *)

open Digestif_core
open Digestif_mail

let bytes n c = String.make n (Char.chr c)
let b64 = B64url.encode

let () =
  let r1 = bytes 32 0x05 and r2 = bytes 32 0x06 in
  let plaintext =
    `Assoc
      [ ("hello", `String "digestif"); ("n", `Int 1); ("émoji", `String "🍷") ]
  in
  let sealed =
    Seal.seal_to_with ~content_key:(bytes 32 0x01) ~nonce:(bytes 12 0x02)
      ~ephemerals:[ bytes 32 0x03; bytes 32 0x04 ]
      ~recipients:
        [
          Seal.X25519 (Mail_crypto.X25519.public r1);
          Seal.X25519 (Mail_crypto.X25519.public r2);
        ]
      plaintext
  in
  let member_priv = bytes 32 0x0d in
  let mail_key = Crypto.signing_key_of_seed_exn (bytes 32 0x0a) in
  let decision =
    `Assoc
      [
        ("item", `String ("sha256:" ^ String.make 64 'a'));
        ( "sealed",
          Seal.seal_to_with ~content_key:(bytes 32 0x0e) ~nonce:(bytes 12 0x0f)
            ~ephemerals:[ bytes 32 0x10 ]
            ~recipients:[ Seal.X25519 (Mail_crypto.X25519.public member_priv) ]
            (`Assoc [ ("option", `String "yes") ]) );
      ]
  in
  let signed =
    Envelope.create ~key:mail_key ~seq:3
      ~prev:("sha256:" ^ String.make 64 'a')
      ~created_at:"2026-10-29T03:17:00.000Z" ~epoch:6 ~kind:"decision" decision
  in
  let hash = Envelope.hash signed.envelope in
  let signed = Envelope.signed_to_json signed in
  let payload =
    Link.payload ~ask_title:"Introduce Phong to Andrey?" ~label:"Make the intro"
      signed
  in
  let id = bytes 16 0x07 and secret = bytes 32 0x08 in
  let sealed_answer =
    Link.seal_answer_with ~nonce:(bytes 12 0x09) ~id ~secret payload
  in
  let phone_ed = (Crypto.signing_key_of_seed_exn (bytes 32 0x0b)).pub in
  let phone_x = Mail_crypto.X25519.public (bytes 32 0x0c) in
  (* The hybrid construction: one body sealed to two X-Wing keys (the hybrid alg), and one sealed
     to an X-Wing key beside an X25519 key (the X25519 alg, which a reader on the last release
     opens). *)
  let h1 = bytes 32 0x12 and h2 = bytes 32 0x13 in
  let hybrid_sealed =
    Seal.seal_to_with ~content_key:(bytes 32 0x14) ~nonce:(bytes 12 0x15)
      ~ephemerals:[ bytes 64 0x16; bytes 64 0x17 ]
      ~recipients:[ Seal.Xwing (Xwing.public h1); Seal.Xwing (Xwing.public h2) ]
      plaintext
  in
  let mixed_sealed =
    Seal.seal_to_with ~content_key:(bytes 32 0x18) ~nonce:(bytes 12 0x19)
      ~ephemerals:[ bytes 64 0x1a; bytes 32 0x1b ]
      ~recipients:
        [
          Seal.Xwing (Xwing.public h1);
          Seal.X25519 (Mail_crypto.X25519.public r1);
        ]
      plaintext
  in
  (* The hybrid body again with each entry naming its recipient by the key's digest. *)
  let digest_sealed =
    Seal.seal_to_with ~naming:Seal.By_digest ~content_key:(bytes 32 0x14)
      ~nonce:(bytes 12 0x15)
      ~ephemerals:[ bytes 64 0x16; bytes 64 0x17 ]
      ~recipients:[ Seal.Xwing (Xwing.public h1); Seal.Xwing (Xwing.public h2) ]
      plaintext
  in
  let phone_xwing = Xwing.public (bytes 32 0x1c) in
  let h priv =
    `Assoc
      [
        ("private", `String (b64 priv));
        ("public", `String (b64 (Xwing.public priv)));
      ]
  in
  let x priv =
    `Assoc
      [
        ("private", `String (b64 priv));
        ("public", `String (b64 (Mail_crypto.X25519.public priv)));
      ]
  in
  let out =
    `Assoc
      [
        ( "seal",
          `Assoc
            [
              ("recipients", `List [ x r1; x r2 ]);
              ("sealed", sealed);
              ("plaintext_jcs", `String (Jcs.encode plaintext));
            ] );
        ( "hybrid",
          `Assoc
            [
              ("recipients", `List [ h h1; h h2 ]);
              ("sealed", hybrid_sealed);
              ("mixed", mixed_sealed);
              ("by_digest", digest_sealed);
              ("plaintext_jcs", `String (Jcs.encode plaintext));
            ] );
        ( "link",
          `Assoc
            [
              ("id", `String (b64 id));
              ("secret", `String (b64 secret));
              ("sealed_answer", `String (b64 sealed_answer));
              ( "url",
                `String (Link.url ~relay:"https://relay-1.example" ~id ~secret)
              );
              ("payload_jcs", `String (Jcs.encode payload));
              ("envelope_hash", `String hash);
              ("member", x member_priv);
              ("option", `String "yes");
            ] );
        ( "request",
          let timestamp = "2026-10-29T03:17:00.000Z"
          and nonce = b64 (bytes 16 0x11)
          and body = {|{"a":1}|} in
          let headers =
            Request_sign.headers ~key:mail_key ~timestamp ~nonce ~meth:"POST"
              ~path:"/v0/envelopes" ~body ()
          in
          `Assoc
            ([
               ("seed", `String (b64 mail_key.seed));
               ("method", `String "POST");
               ("path", `String "/v0/envelopes");
               ("timestamp", `String timestamp);
               ("nonce", `String nonce);
               ("body", `String body);
             ]
            @ List.map (fun (k, v) -> (k, `String v)) headers) );
        ( "pairing",
          `Assoc
            [
              ("ed25519", `String (b64 phone_ed));
              ("x25519", `String (b64 phone_x));
              ("xwing", `String (b64 phone_xwing));
              ( "code",
                `String
                  (Phone.pairing_code ~ed25519:phone_ed ~x25519:phone_x
                     ~xwing:phone_xwing) );
            ] );
      ]
  in
  print_string (Yojson.Safe.pretty_to_string out);
  print_newline ()
