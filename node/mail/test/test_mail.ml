open Digestif_core
open Digestif_mail

let ok = function Ok v -> v | Error e -> Alcotest.fail e

let is_error what = function
  | Ok _ -> Alcotest.failf "%s should have been refused" what
  | Error _ -> ()

let json = Alcotest.testable Yojson.Safe.pp Yojson.Safe.equal

let contains hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let x_pair () =
  let p = Mail_crypto.X25519.generate () in
  (p, Mail_crypto.X25519.public p)

let hybrid_pair () =
  let secret = Crypto.random 32 in
  ok (Crypto.hybrid_key_of_secret secret)

(* A reader holding an X-Wing key: what it opens with, and the key a writer seals to. *)
let h_reader () =
  let h = hybrid_pair () in
  ( { Seal.x25519 = Mail_crypto.X25519.generate (); xwing = Some h },
    { Seal.xwing_public = h.hybrid_public } )

(* A body as a release before the hybrid key was required sealed it, by each recipient's key type:
   the tests' route to an X25519 entry, which every reader still opens. *)
let seal_any ?naming ~recipients plaintext =
  Seal.seal_to_with ?naming ~content_key:(Mail_crypto.random 32)
    ~nonce:(Mail_crypto.random 12)
    ~ephemerals:
      (List.map
         (function
           | Seal.X25519 _ -> Mail_crypto.X25519.generate ()
           | Seal.Xwing _ -> Mail_crypto.random 64)
         recipients)
    ~recipients plaintext

let seal_x25519 ~recipients =
  seal_any ~recipients:(List.map (fun r -> Seal.X25519 r) recipients)

let x25519_recipients sealed =
  Result.map
    (List.filter_map (function
      | Seal.Key (Seal.X25519 r) -> Some r
      | Seal.Key (Seal.Xwing _) | Seal.Xwing_digest _ -> None))
    (Seal.recipients_to sealed)

let test_hkdf () =
  (* RFC 5869, test case 1. *)
  let hex s =
    String.init
      (String.length s / 2)
      (fun i -> Char.chr (int_of_string ("0x" ^ String.sub s (2 * i) 2)))
  in
  let okm =
    Mail_crypto.hkdf
      ~salt:(hex "000102030405060708090a0b0c")
      ~info:(hex "f0f1f2f3f4f5f6f7f8f9")
      ~ikm:(String.make 22 '\x0b') 42
  in
  Alcotest.(check string)
    "okm"
    (hex
       "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    okm

let test_seal_two_recipients () =
  let p1, k1 = x_pair () and p2, k2 = x_pair () and p3, _ = x_pair () in
  let plaintext =
    `Assoc [ ("to", `String "mike@example.com"); ("n", `Int 7) ]
  in
  let sealed = seal_x25519 ~recipients:[ k1; k2 ] plaintext in
  Alcotest.check json "member opens" plaintext (ok (Seal.open_ ~priv:p1 sealed));
  Alcotest.check json "mailer opens" plaintext (ok (Seal.open_ ~priv:p2 sealed));
  is_error "a third key" (Seal.open_ ~priv:p3 sealed);
  Alcotest.(check (list string))
    "recipients" [ k1; k2 ]
    (ok (x25519_recipients sealed))

let test_seal_tamper () =
  let p1, k1 = x_pair () in
  let sealed = seal_x25519 ~recipients:[ k1 ] (`Assoc [ ("a", `Int 1) ]) in
  let tampered =
    match sealed with
    | `Assoc kvs ->
        `Assoc
          (List.map
             (fun (k, v) ->
               if k = "ciphertext" then
                 match v with
                 | `String s ->
                     ( k,
                       `String
                         ((if s.[0] = 'A' then "B" else "A")
                         ^ String.sub s 1 (String.length s - 1)) )
                 | v -> (k, v)
               else (k, v))
             kvs)
    | j -> j
  in
  is_error "a tampered ciphertext" (Seal.open_ ~priv:p1 tampered)

let options : Ask.choice list =
  [
    { id = "admit"; label = "Admit"; recommended = true };
    { id = "revoke"; label = "Revoke"; recommended = false };
  ]

(* One counter per mail key, never reused. *)
let counter () =
  let n = ref 0 in
  fun () ->
    incr n;
    !n

let presign ?deadline ?(note = fun _ -> None) ~mail_key ~next ~keys ~item
    options =
  List.map
    (fun (c : Ask.choice) ->
      Link.presign_pick ~mail_key ~next_mail_seq:next ~keys
        ~created_at:"2026-10-29T03:17:00.000Z" ~epoch:6 ~item ?deadline
        ?note:(note c) ~title:"Let Phong join?" ~label:c.label c.id)
    options

(* A choice with no deadline: its links expire 30 days after the digest, and the Paused choice's
   Unpause says on its confirm page when it acts. *)
let test_pick_links_expire () =
  let _, k = h_reader () in
  let paused : Ask.t =
    {
      kind = Some "paused";
      title = "Digestif paused. Unpause?";
      detail = "";
      about = None;
      options =
        [
          { id = "unpause"; label = "Unpause"; recommended = true };
          { id = "stay_paused"; label = "Stay paused"; recommended = false };
        ];
      on_no_answer = "stay_paused";
      lapses_at = None;
    }
  in
  let links =
    presign ~note:(Ask.confirm_note paused)
      ~mail_key:(Crypto.generate_signing_key ())
      ~next:(counter ()) ~keys:[ k ]
      ~item:("sha256:" ^ String.make 64 'c')
      paused.options
  in
  List.iter
    (fun (l : Link.t) ->
      Alcotest.(check string)
        "30 days after the digest" "2026-11-28T03:17:00.000Z" l.expires_at)
    links;
  let notes =
    List.map
      (fun (l : Link.t) ->
        Result.to_option
          (Seal.string_member "note"
             (ok (Link.open_answer ~id:l.id ~secret:l.secret l.sealed_answer))))
      links
  in
  Alcotest.(check (list (option string)))
    "Unpause says when the machine acts"
    [ Some "Your machine unpauses when it next syncs, or when it wakes."; None ]
    notes;
  let deadline = "2026-11-01T15:00:00.000Z" in
  Alcotest.(check (list string))
    "a choice's links expire at its deadline" [ deadline; deadline ]
    (List.map
       (fun (l : Link.t) -> l.expires_at)
       (presign ~deadline
          ~mail_key:(Crypto.generate_signing_key ())
          ~next:(counter ()) ~keys:[ k ]
          ~item:("sha256:" ^ String.make 64 'c')
          options))

let test_links () =
  let member, member_key = h_reader () in
  let mail_key = Crypto.generate_signing_key () in
  let mail_text = Keys.public mail_key in
  let item = "sha256:" ^ String.make 64 'c' in
  let next = counter () in
  let links = presign ~mail_key ~next ~keys:[ member_key ] ~item options in
  List.iteri
    (fun i (l : Link.t) ->
      let payload =
        ok (Link.open_answer ~id:l.id ~secret:l.secret l.sealed_answer)
      in
      let signed =
        ok (Link.check_answer ~mail_keys:[ mail_text ] ~ask:item payload)
      in
      let envelope = signed.envelope and body = Option.get signed.body in
      Alcotest.(check (option string))
        "prev is the choice" (Some item) envelope.prev;
      Alcotest.(check int) "chainless seq" (i + 1) envelope.seq;
      Alcotest.(check bool)
        "a pick names no ask" true
        (Result.is_error (Seal.string_member "ask" body));
      Alcotest.(check (result string string))
        "the pick is sealed under the hybrid alg" (Ok Seal.hybrid_alg)
        (Result.bind (Seal.member "sealed" body) (Seal.string_member "alg"));
      let named, option = ok (Ask.decision_of_body ~priv:member body) in
      Alcotest.(check string) "names the choice" item named;
      Alcotest.(check string) "option" (List.nth options i).id option;
      Alcotest.(check (result string string))
        "label" (Ok (List.nth options i).label)
        (Seal.string_member "label" payload);
      is_error "a wrong secret"
        (Link.open_answer ~id:l.id ~secret:(Mail_crypto.random 32)
           l.sealed_answer);
      is_error "another link's id"
        (Link.open_answer ~id:(Mail_crypto.random 16) ~secret:l.secret
           l.sealed_answer);
      is_error "a key of another identity"
        (Link.check_answer ~mail_keys:[] ~ask:item payload);
      is_error "a different item"
        (Link.check_answer ~mail_keys:[ mail_text ]
           ~ask:("sha256:" ^ String.make 64 'd')
           payload))
    links;
  Alcotest.(check int) "one seq per option" 3 (next ());
  is_error "a decision naming an ask"
    (Ask.decision_of_body ~priv:member
       (`Assoc
          [
            ("ask", `String item);
            ( "sealed",
              Seal.seal_published ~recipients:[ member_key ]
                (`Assoc [ ("option", `String "admit") ]) );
          ]))

let test_digest_end_to_end () =
  let member, member_key = h_reader () and mailer, mailer_key = h_reader () in
  let device_key = Crypto.generate_signing_key ()
  and mail_key = Crypto.generate_signing_key () in
  let item = "sha256:" ^ String.make 64 'e' in
  let w =
    Digest.write ~device_key ~seq:12
      ~prev:("sha256:" ^ String.make 64 'f')
      ~epoch:6 ~created_at:"2026-10-29T03:20:00.000Z" ~date:"2026-10-29"
      ~to_:"mike@example.com" ~subject:"Digestif, October 29"
      ~sections:
        [
          {
            title = "Came in";
            lines = [ "Roman (Ada): shipped the D1 fold." ];
            urls = [];
          };
          {
            title = "Your agent did";
            lines =
              [ "Roman's note: drafted a reply."; "Phong's question: read." ];
            urls = [ Some "http://127.0.0.1:7420/feed/sha256:abc"; None ];
          };
        ]
      ~inbox:
        [
          {
            item;
            hash = Some item;
            kind = "choice";
            subject = Some "join";
            title = "Let Phong join?";
            line = "Choice from your node";
            action =
              Pick
                {
                  keys = [ member_key ];
                  options;
                  default = Some "revoke";
                  deadline = None;
                };
          };
        ]
      ~mail_key ~next_mail_seq:(counter ()) ~member_key ~mailer_key ()
  in
  ok (Result.map_error Envelope.error_message (Envelope.verify w.signed));
  let body = Option.get w.signed.body in
  Alcotest.(check string) "hash" w.hash (Envelope.hash w.signed.envelope);
  Alcotest.(check string) "kind" "digest" w.signed.envelope.kind;
  let stored = Yojson.Safe.to_string body in
  List.iter
    (fun (l : Link.t) ->
      let s = B64url.encode l.secret in
      if contains stored s then
        Alcotest.fail "a link secret is in the stored digest")
    w.links;
  (* The member's own devices read the email too. *)
  let sealed = ok (Seal.member "sealed" body) in
  Alcotest.(check (result string string))
    "the digest is sealed under the hybrid alg" (Ok Seal.hybrid_alg)
    (Seal.string_member "alg" sealed);
  ignore (ok (Seal.open_with member sealed));
  let request = Digest.mail_request ~mailer_key w in
  Alcotest.(check (result string string))
    "the mail request is sealed under the hybrid alg" (Ok Seal.hybrid_alg)
    (Result.bind (Seal.member "sealed" request) (Seal.string_member "alg"));
  let email =
    ok
      (Digest.render ?mailer_hybrid:mailer.xwing ~mailer_priv:mailer.x25519
         ~relay:"https://relay-1.example/" ~digest_body:body ~request ())
  in
  Alcotest.(check bool)
    "no asks list" true
    (Result.is_error (Seal.member "asks" email));
  let options =
    match ok (Seal.member "inbox" email) with
    | `List [ e ] -> ok (Seal.member "options" e)
    | _ -> Alcotest.fail "one Inbox entry"
  in
  let urls =
    match options with
    | `List l -> List.map (fun o -> ok (Seal.string_member "link" o)) l
    | _ -> Alcotest.fail "options"
  in
  Alcotest.(check int) "a link per option" 2 (List.length urls);
  List.iter2
    (fun url (l : Link.t) ->
      Alcotest.(check string)
        "url"
        (Link.url ~relay:"https://relay-1.example" ~id:l.id ~secret:l.secret)
        url)
    urls w.links;
  (* ISS-78222: a section links its lines to the member's machine by position, and one with no
     linked line carries no urls. *)
  (match ok (Seal.member "sections" email) with
  | `List [ came_in; did ] ->
      Alcotest.(check bool)
        "no urls without a link" true
        (Result.is_error (Seal.member "urls" came_in));
      Alcotest.(check string)
        "a url per line, null where none"
        {|["http://127.0.0.1:7420/feed/sha256:abc",null]|}
        (Yojson.Safe.to_string (ok (Seal.member "urls" did)))
  | _ -> Alcotest.fail "two sections");
  is_error "a relay that is not the mailer"
    (Digest.render ?mailer_hybrid:member.xwing ~mailer_priv:member.x25519
       ~relay:"x" ~digest_body:body ~request ())

let test_device_bodies () =
  let identity_key = Crypto.generate_signing_key () in
  let mail_pub = (Crypto.generate_signing_key ()).pub in
  let b = Device.body ~identity_key ~key:mail_pub ~role:Bodies.Mail () in
  let _, key, role = ok (Device.verify b) in
  Alcotest.(check string) "key" (Keys.encode_ed25519 mail_pub) key;
  Alcotest.(check string) "role" "mail" role

let test_phone_pairing () =
  let identity_key = Crypto.generate_signing_key () in
  let phone_ed = (Crypto.generate_signing_key ()).pub in
  let phone_x_priv, phone_x = x_pair () in
  let phone_hybrid = hybrid_pair () in
  let encryption =
    ok
      (Crypto.encryption_key_of_secret ~hybrid:(hybrid_pair ())
         (Mail_crypto.X25519.generate ()))
  in
  let code =
    Phone.pairing_code ~ed25519:phone_ed ~x25519:phone_x
      ~xwing:phone_hybrid.hybrid_public
  in
  Alcotest.(check string) "p2" "p2." (String.sub code 0 3);
  let k = ok (Phone.parse_pairing_code ("  " ^ code ^ "\n")) in
  Alcotest.(check string) "ed" phone_ed k.ed25519;
  Alcotest.(check string) "x" phone_x k.x25519;
  Alcotest.(check string) "x-wing key" phone_hybrid.hybrid_public k.xwing;
  let broken =
    String.mapi
      (fun i c -> if i = 10 then if c = 'A' then 'B' else 'A' else c)
      code
  in
  (* The sentences the UI's mock answers (ui/mock/node.ts), which the Playwright suite reads. *)
  let refused what expected r =
    match r with
    | Ok _ -> Alcotest.failf "%s should have been refused" what
    | Error m -> Alcotest.(check string) what expected m
  in
  refused "a mistyped code"
    "The pairing code's check does not match; retype it."
    (Phone.parse_pairing_code broken);
  refused "not a code"
    "Not a pairing code: it starts with p2. and comes from the phone."
    (Phone.parse_pairing_code "hello");
  refused "keys of the wrong length"
    "Not a pairing code: it starts with p2. and comes from the phone."
    (Phone.parse_pairing_code "p2.AAAA.AAAA");
  (* A p1 code, from a phone app before the hybrid key, carries no X-Wing key: nothing would seal the
     enrollment under the hybrid alg, so it is refused, and the phone app shows a p2 code once it is
     reloaded. *)
  let p1 =
    let keys = phone_ed ^ phone_x in
    "p1." ^ B64url.encode keys ^ "." ^ Phone.check_of keys
  in
  refused "a p1 code"
    "This code is from an older phone app, which holds no hybrid key. Reload \
     the app on the phone and paste the code it shows then, which starts with \
     p2."
    (Phone.parse_pairing_code p1);
  refused "a p1 code with p2's keys" Phone.not_a_code
    (Phone.parse_pairing_code ("p2" ^ String.sub p1 2 (String.length p1 - 2)));
  let relays = [ "https://relay-1.example"; "https://relay-2.example" ] in
  let wrapped =
    String.concat "\n"
      (List.init
         ((String.length code + 63) / 64)
         (fun i ->
           String.sub code (i * 64) (min 64 (String.length code - (i * 64)))))
  in
  Alcotest.(check string)
    "a wrapped paste" phone_hybrid.hybrid_public
    (ok (Phone.parse_pairing_code wrapped)).xwing;
  let body = ok (Phone.device_body ~identity_key ~encryption ~relays code) in
  let _, key, role = ok (Device.verify body) in
  Alcotest.(check string) "phone key" (Keys.encode_ed25519 phone_ed) key;
  Alcotest.(check string) "role" "device" role;
  let enrollment = ok (Seal.member "enrollment" body) in
  Alcotest.(check string)
    "sealed under the hybrid alg" Seal.hybrid_alg
    (ok (Seal.string_member "alg" enrollment));
  is_error "the phone's X25519 key alone"
    (Phone.open_enrollment ~phone_x25519_priv:phone_x_priv body);
  let k, identity, rs, hybrid =
    ok
      (Phone.open_enrollment ~phone_xwing:phone_hybrid
         ~phone_x25519_priv:phone_x_priv body)
  in
  Alcotest.(check string) "encryption key" encryption.secret k;
  Alcotest.(check string) "identity" (Keys.public identity_key) identity;
  Alcotest.(check (list string)) "relays" relays rs;
  Alcotest.(check (option string))
    "the member's hybrid key"
    (Option.map
       (fun (h : Crypto.hybrid_key) -> h.hybrid_secret)
       encryption.hybrid)
    hybrid;
  is_error "another phone"
    (Phone.open_enrollment ~phone_xwing:(hybrid_pair ())
       ~phone_x25519_priv:phone_x_priv body);
  (* A machine that holds no hybrid key enrolls no phone. *)
  let no_hybrid =
    ok (Crypto.encryption_key_of_secret (Mail_crypto.X25519.generate ()))
  in
  refused "no hybrid key on this machine" Seal.no_hybrid_here
    (Phone.device_body ~identity_key ~encryption:no_hybrid ~relays code)

let hex s =
  String.init
    (String.length s / 2)
    (fun i -> Char.chr (int_of_string ("0x" ^ String.sub s (2 * i) 2)))

(* The draft's own vectors (draft-connolly-cfrg-xwing-kem, Appendix C), which the WebCrypto side
   and the conformance suite run too. *)
let test_xwing_vectors () =
  let vectors =
    match Yojson.Safe.from_file "xwing_vectors.json" with
    | `List l -> l
    | _ -> Alcotest.fail "xwing_vectors.json is a list"
  in
  Alcotest.(check int) "three vectors" 3 (List.length vectors);
  List.iter
    (fun v ->
      let f name = hex (ok (Seal.string_member name v)) in
      let pk = Xwing.public (f "seed") in
      Alcotest.(check string) "pk" (f "pk") pk;
      let ss, ct =
        ok (Xwing.encapsulate_derand ~public:pk ~eseed:(f "eseed"))
      in
      Alcotest.(check string) "ct" (f "ct") ct;
      Alcotest.(check string) "ss" (f "ss") ss;
      Alcotest.(check string)
        "decapsulated" (f "ss")
        (ok (Xwing.decapsulate ~secret:(f "seed") (f "ct"))))
    vectors

(* DIG-617: a new body is sealed to X-Wing keys alone, under the hybrid alg. A holder that publishes
   no X-Wing key (a card without one, or one that does not decode, or this machine before
   digestif hybrid-key) is no recipient. *)
let test_seal_published () =
  let enc_of () =
    ok
      (Crypto.encryption_key_of_secret ~hybrid:(hybrid_pair ())
         (Mail_crypto.X25519.generate ()))
  in
  let a = enc_of () and b = enc_of () in
  let plaintext = `Assoc [ ("q", `String "quantum") ] in
  let alg_of sealed = ok (Seal.string_member "alg" sealed) in
  let both =
    Seal.seal_published
      ~recipients:[ ok (Seal.published_of_key a); ok (Seal.published_of_key b) ]
      plaintext
  in
  Alcotest.(check string) "both hybrid" Seal.hybrid_alg (alg_of both);
  Alcotest.(check int)
    "no x25519 entry" 0
    (List.length (ok (x25519_recipients both)));
  Alcotest.check json "a opens" plaintext
    (ok (Seal.open_with (Seal.opener_of a) both));
  Alcotest.check json "b opens" plaintext
    (ok (Seal.open_with (Seal.opener_of b) both));
  is_error "a's X25519 key alone opens nothing" (Seal.open_ ~priv:a.secret both);
  (* By the published text, as a card names it. *)
  let card_of (k : Crypto.encryption_key) =
    Option.get (Seal.published (Keys.hybrid_public k))
  in
  Alcotest.(check string)
    "by card" Seal.hybrid_alg
    (alg_of
       (Seal.seal_published ~recipients:[ card_of a; card_of b ] plaintext));
  Alcotest.(check bool)
    "a card naming no hybrid key is no recipient" true
    (Seal.published None = None);
  Alcotest.(check bool)
    "a hybrid key that does not decode is no recipient" true
    (Seal.published (Some "xwing:nope") = None);
  Alcotest.(check bool)
    "an x25519 key is no hybrid key" true
    (Seal.published (Some (Keys.encode_x25519 a.public)) = None);
  is_error "this machine before its hybrid key"
    (Seal.published_of_key
       (ok (Crypto.encryption_key_of_secret (Mail_crypto.X25519.generate ()))));
  List.iter
    (fun (naming, name) ->
      Alcotest.(check bool)
        ("the most recipients a body names " ^ name ^ " fit a relay's limit")
        true
        (String.length
           (Yojson.Safe.to_string
              (Seal.seal_published ~naming
                 ~recipients:
                   (List.init (Seal.max_recipients naming) (fun _ ->
                        snd (h_reader ())))
                 plaintext))
        <= 57_344))
    [ (Seal.By_key, "by key"); (Seal.By_digest, "by digest") ]

let test_seal_hybrid () =
  let h1 = hybrid_pair () and h2 = hybrid_pair () in
  let p3, k3 = x_pair () in
  let plaintext = `Assoc [ ("q", `String "quantum") ] in
  let opener (h : Crypto.hybrid_key) =
    { Seal.x25519 = Mail_crypto.X25519.generate (); xwing = Some h }
  in
  (* Every recipient hybrid: the hybrid alg. *)
  let sealed =
    seal_any
      ~recipients:[ Seal.Xwing h1.hybrid_public; Seal.Xwing h2.hybrid_public ]
      plaintext
  in
  Alcotest.(check string)
    "alg" Seal.hybrid_alg
    (ok (Seal.string_member "alg" sealed));
  Alcotest.check json "first opens" plaintext
    (ok (Seal.open_with (opener h1) sealed));
  Alcotest.check json "second opens" plaintext
    (ok (Seal.open_with (opener h2) sealed));
  is_error "an x25519 key" (Seal.open_ ~priv:p3 sealed);
  is_error "another x-wing key"
    (Seal.open_with (opener (hybrid_pair ())) sealed);
  (* A hybrid recipient beside an X25519 one: the X25519 alg, so a reader on the last release opens
     its own entry and passes over the other. *)
  let mixed =
    seal_any
      ~recipients:[ Seal.Xwing h1.hybrid_public; Seal.X25519 k3 ]
      plaintext
  in
  Alcotest.(check string)
    "mixed alg" Seal.alg
    (ok (Seal.string_member "alg" mixed));
  Alcotest.check json "the x25519 reader" plaintext
    (ok (Seal.open_ ~priv:p3 mixed));
  Alcotest.check json "the hybrid reader" plaintext
    (ok (Seal.open_with (opener h1) mixed));
  (* The hybrid alg names every recipient an X-Wing key: an X25519 entry under it is refused. *)
  let relabelled =
    match mixed with
    | `Assoc kvs ->
        `Assoc
          (List.map
             (fun (k, v) ->
               if k = "alg" then (k, `String Seal.hybrid_alg) else (k, v))
             kvs)
    | j -> j
  in
  is_error "an x25519 entry under the hybrid alg"
    (Seal.open_ ~priv:p3 relabelled);
  (* A tampered encapsulation opens nothing (ML-KEM's implicit rejection yields another secret). *)
  let tampered =
    let flip s =
      String.mapi
        (fun i c -> if i = 5 then Char.chr (Char.code c lxor 1) else c)
        s
    in
    match sealed with
    | `Assoc kvs ->
        `Assoc
          (List.map
             (fun (k, v) ->
               match (k, v) with
               | "recipients", `List (`Assoc e :: rest) ->
                   ( k,
                     `List
                       (`Assoc
                          (List.map
                             (fun (ek, ev) ->
                               match (ek, ev) with
                               | "encapsulation", `String c ->
                                   let raw = ok (B64url.decode c) in
                                   (ek, `String (B64url.encode (flip raw)))
                               | _ -> (ek, ev))
                             e)
                       :: rest) )
               | _ -> (k, v))
             kvs)
    | j -> j
  in
  is_error "a tampered encapsulation" (Seal.open_with (opener h1) tampered);
  Alcotest.(check int)
    "recipients_to" 2
    (List.length (ok (Seal.recipients_to sealed)))

(* DIG-688: an X-Wing entry may name its recipient by the key's digest, and a reader finds its entry
   by either name; an entry naming another key's digest opens nothing for it. *)
let test_seal_by_digest () =
  let h1 = hybrid_pair () and h2 = hybrid_pair () in
  let p3, k3 = x_pair () in
  let plaintext = `Assoc [ ("q", `String "digest") ] in
  let opener (h : Crypto.hybrid_key) =
    { Seal.x25519 = Mail_crypto.X25519.generate (); xwing = Some h }
  in
  let recipients =
    [ Seal.Xwing h1.hybrid_public; Seal.Xwing h2.hybrid_public ]
  in
  let by_digest = seal_any ~naming:Seal.By_digest ~recipients plaintext in
  let by_key = seal_any ~recipients plaintext in
  Alcotest.(check string)
    "alg" Seal.hybrid_alg
    (ok (Seal.string_member "alg" by_digest));
  Alcotest.(check bool)
    "each entry names its key's digest" true
    (ok (Seal.recipients_to by_digest)
    = [
        Seal.Xwing_digest (Keys.xwing_digest h1.hybrid_public);
        Seal.Xwing_digest (Keys.xwing_digest h2.hybrid_public);
      ]);
  Alcotest.check json "first opens" plaintext
    (ok (Seal.open_with (opener h1) by_digest));
  Alcotest.check json "second opens" plaintext
    (ok (Seal.open_with (opener h2) by_digest));
  is_error "another x-wing key"
    (Seal.open_with (opener (hybrid_pair ())) by_digest);
  is_error "an x25519 key" (Seal.open_ ~priv:p3 by_digest);
  let size j = String.length (Yojson.Safe.to_string j) in
  Alcotest.(check bool)
    "each entry is at least 1.5 KB shorter" true
    (size by_key - size by_digest >= 2 * 1_500);
  (* A digest-named X-Wing entry beside an X25519 one: the X25519 alg, and both readers open it. *)
  let mixed =
    seal_any ~naming:Seal.By_digest
      ~recipients:[ Seal.Xwing h1.hybrid_public; Seal.X25519 k3 ]
      plaintext
  in
  Alcotest.(check string)
    "mixed alg" Seal.alg
    (ok (Seal.string_member "alg" mixed));
  Alcotest.check json "the x25519 reader" plaintext
    (ok (Seal.open_ ~priv:p3 mixed));
  Alcotest.check json "the hybrid reader" plaintext
    (ok (Seal.open_with (opener h1) mixed));
  is_error "a digest that is not 32 bytes"
    (Seal.recipients_to
       (`Assoc
          [
            ( "recipients",
              `List [ `Assoc [ ("key", `String "xwing-sha256:AAAA") ] ] );
          ]))

let () =
  Ci_alcotest.run "digestif_mail"
    [
      ("primitives", [ Alcotest.test_case "hkdf" `Quick test_hkdf ]);
      ( "seal",
        [
          Alcotest.test_case "two recipients" `Quick test_seal_two_recipients;
          Alcotest.test_case "tamper" `Quick test_seal_tamper;
          Alcotest.test_case "x-wing vectors" `Quick test_xwing_vectors;
          Alcotest.test_case "hybrid recipients" `Quick test_seal_hybrid;
          Alcotest.test_case "published keys" `Quick test_seal_published;
          Alcotest.test_case "named by digest" `Quick test_seal_by_digest;
        ] );
      ( "links",
        [
          Alcotest.test_case "presign and open" `Quick test_links;
          Alcotest.test_case "expiry and notes" `Quick test_pick_links_expire;
        ] );
      ( "digest",
        [ Alcotest.test_case "end to end" `Quick test_digest_end_to_end ] );
      ( "devices",
        [
          Alcotest.test_case "mail key" `Quick test_device_bodies;
          Alcotest.test_case "phone pairing" `Quick test_phone_pairing;
        ] );
    ]
