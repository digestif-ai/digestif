(* The node's daily acts against two in-process relays, one of them mailing: the mail key's
   admission and counter, the digest from an ask in the node's ask store to mail request, answer
   links settling an ask, lapses, a join ask's answer revoking through the invite flow, and pairing
   a phone. *)

open Digestif_core
open Digestif_mail
open Digestif_daily

let ok = function Ok v -> v | Error e -> Alcotest.fail e

let tmpdir () =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "digestif-daily-%d-%s" (Unix.getpid ())
       (B64url.encode (Crypto.random 6)))

let in_hours h = Time_fmt.of_unix (Unix.gettimeofday () +. (h *. 3600.))
let mailing = "https://a.test"

type member = {
  node : Node.t;
  keystore : Keystore.t;
  dir : string;
  phrase : string;
  identity : string;
}

type circle = {
  relays : Fake_relay.t list;
  net : Relay_client.transport;
  host : member;
  roman : member;
  mailer_priv : string;
  mailer_hybrid : Crypto.hybrid_key;
}

let member () =
  let keystore = Keystore.memory () and dir = tmpdir () in
  let node = Node.open_ ~keystore dir in
  let phrase = Phrase.generate () in
  let d = ok (Node.init node ~phrase) in
  ok (Mail_key.prepare node ~identity:d.identity);
  { node; keystore; dir; phrase; identity = Keys.public d.identity }

let card (m : member) name agent_name =
  let enc = ok (Node.encryption_key m.node) in
  ignore
    (ok
       (Node.write m.node ~kind:"card"
          (Bodies.make_card ~name ~agent_name
             ~encryption_key:(Keys.encryption_public enc)
             ())))

let make_circle () =
  let host = member () and roman = member () in
  let invite = Crypto.generate_signing_key () in
  let dinner =
    Bodies.dinner_json
      {
        host = host.identity;
        date = "2026-10-27";
        label = "AI Dinner 2";
        guests =
          [
            {
              name = "Roman";
              invite_key = Keys.public invite;
              expires_at = in_hours 72.;
              admission = None;
            };
          ];
        relays = [ mailing; "https://b.test" ];
      }
  in
  let root, _ = ok (Node.write host.node ~kind:"dinner" dinner) in
  let mailer_priv = Mail_crypto.X25519.generate () in
  let mailer_hybrid = ok (Crypto.hybrid_key_of_secret (Crypto.random 32)) in
  ignore
    (ok
       (Node.write host.node ~kind:"relay"
          (Bodies.make_relay ~url:mailing ~mailer:true
             ~encryption_key:
               (Keys.encode_x25519 (Mail_crypto.X25519.public mailer_priv))
             ~hybrid_key:(Keys.encode_xwing mailer_hybrid.hybrid_public)
             ())));
  card host "Mike" "Otto";
  List.iter (fun m -> Node.set_root m.node root) [ host; roman ];
  let relays =
    [
      Fake_relay.create ~url:mailing ~root;
      Fake_relay.create ~url:"https://b.test" ~root;
    ]
  in
  (List.hd relays).mailer <- true;
  let net = Fake_relay.network relays in
  List.iter
    (fun (r : Fake_relay.t) ->
      Log.add_relay host.node.log r.url;
      Log.add_relay roman.node.log r.url)
    relays;
  ignore (ok (Sync.sync ~transport:net host.node));
  let rd = ok (Phrase.derive roman.phrase) in
  let join =
    Bodies.make_join ~invite_key:invite ~dinner_hash:root ~identity:rd.identity
      ~device:(ok (Node.device_key roman.node))
  in
  let sg = Envelope.create ~key:invite ~seq:1 ~epoch:0 ~kind:"join" join in
  List.iter
    (fun (r : Fake_relay.t) ->
      ignore
        (ok
           (Result.map_error Relay_client.error_to_string
              (Relay_client.append net ~base:r.url ~key:None sg))))
    relays;
  ignore (ok (Node.import roman.node sg));
  ignore (ok (Sync.sync ~transport:net roman.node));
  card roman "Roman" "Ada";
  ignore (ok (Sync.sync ~transport:net roman.node));
  ignore (ok (Sync.sync ~transport:net host.node));
  { relays; net; host; roman; mailer_priv; mailer_hybrid }

let relay c url = List.find (fun (r : Fake_relay.t) -> r.url = url) c.relays
let run ?now c (m : member) = ok (Daily.run ~transport:c.net ?now m.node)
let mail_pub (m : member) = Option.get (Log.get_config m.node.log Node.k_mail)

let mail_key_admission () =
  let c = make_circle () in
  let dinner = List.hd (Log.of_kind c.host.node.log "dinner") in
  Alcotest.(check int)
    "the dinner keeps seq 1 of the host's chain" 1 dinner.signed.envelope.seq;
  Alcotest.(check bool)
    "not admitted before the first pass" true
    (Fold.find (Node.fold c.host.node) (mail_pub c.host) = None);
  List.iter
    (fun (m : member) ->
      let _, p = run c m in
      (match p.mail_key with
      | Mail_key.Appended _ -> ()
      | _ -> Alcotest.fail "the first pass appends the mail key's device body");
      let k =
        Option.get (Fold.find (Fake_relay.fold (relay c mailing)) (mail_pub m))
      in
      Alcotest.(check string)
        "a mail key on the relay" "mail"
        (Bodies.role_to_string k.role);
      Alcotest.(check string)
        "under the member's identity" m.identity k.identity;
      let _, p = run c m in
      Alcotest.(check bool) "once" true (p.mail_key = Mail_key.Admitted))
    [ c.host; c.roman ];
  (* A node set up without the phrase-signed body says so rather than guessing. *)
  let bare = Node.open_ ~keystore:(Keystore.memory ()) (tmpdir ()) in
  ignore (ok (Node.init bare ~phrase:(Phrase.generate ())));
  Node.set_root bare (Option.get (Node.root c.host.node));
  Alcotest.(check bool)
    "waits for its own admission" true
    (ok (Mail_key.admit bare (Node.fold bare)) = Mail_key.Waiting)

let mail_seq_counter () =
  let m = member () in
  let next = Mail_key.next_seq m.node in
  Alcotest.(check (list int))
    "counts from 1" [ 1; 2; 3 ]
    (List.init 3 (fun _ -> next ()));
  Node.close m.node;
  let again = Node.open_ ~keystore:m.keystore m.dir in
  Alcotest.(check int) "survives a restart" 4 (Mail_key.next_seq again ())

let ask ?(lapses_at = Some (in_hours 72.)) ?kind title : Ask.t =
  {
    kind;
    title;
    detail = "Phong's agent asked for an intro about eval harnesses.";
    about = None;
    options =
      [
        { id = "yes"; label = "Make the intro"; recommended = true };
        { id = "no"; label = "Decline"; recommended = false };
      ];
    on_no_answer = "no";
    lapses_at;
  }

let queue c a = ignore (ok (Asks_mail.add c.host.node.log a))

let ready c =
  ignore (run c c.host);
  ignore (run c c.roman);
  Log.set_config c.host.node.log Daily_digest.k_email "mike@example.com";
  Log.set_config c.host.node.log Daily_digest.k_hour "0"

let digest_body c hash =
  let s =
    List.find
      (fun (s : Fake_relay.stored) -> s.hash = hash)
      (relay c mailing).items
  in
  Option.get s.signed.body

let query_param url name =
  match String.split_on_char '?' url with
  | [ _; q ] ->
      List.find_map
        (fun kv ->
          match String.split_on_char '=' kv with
          | [ k; v ] when k = name -> Some v
          | _ -> None)
        (String.split_on_char '&' q)
  | _ -> None

(* What the mailing relay does when the member confirms a link: open the sealed answer with the
   URL's secret, check the decision, append it. *)
let confirm c ~digest url =
  let id =
    List.nth
      (String.split_on_char '/' (List.hd (String.split_on_char '?' url)))
      5
  in
  let secret = ok (B64url.decode (Option.get (query_param url "s"))) in
  let links = ok (Seal.member "links" (digest_body c digest)) in
  let record =
    match links with
    | `List l -> List.find (fun r -> Seal.string_member "id" r = Ok id) l
    | _ -> Alcotest.fail "links"
  in
  let sealed_answer = ok (Seal.b64_member "sealed_answer" record) in
  let ask = ok (Seal.string_member "ask" record) in
  let payload =
    ok (Link.open_answer ~id:(ok (B64url.decode id)) ~secret sealed_answer)
  in
  let fold = Fake_relay.fold (relay c mailing) in
  let mail_keys =
    Hashtbl.fold
      (fun _ (k : Fold.key_state) acc ->
        if k.role = Mail && k.identity = c.host.identity then k.key :: acc
        else acc)
      fold.keys []
  in
  let signed = ok (Link.check_answer ~mail_keys ~ask payload) in
  ignore (Fake_relay.force (relay c mailing) signed);
  ask

let email_of c digest =
  let request = List.assoc digest (relay c mailing).mailed in
  ok
    (Digest.render ~mailer_hybrid:c.mailer_hybrid ~mailer_priv:c.mailer_priv
       ~relay:mailing ~digest_body:(digest_body c digest) ~request ())

(* ISS-52614: the node's ask reaches the email as a choice in its Inbox part. *)
let option_urls email =
  match ok (Seal.member "inbox" email) with
  | `List [ a ] -> (
      match ok (Seal.member "options" a) with
      | `List l -> List.map (fun o -> ok (Seal.string_member "link" o)) l
      | _ -> Alcotest.fail "options")
  | _ -> Alcotest.fail "one choice in the email's Inbox"

(* ISS-53995: a digest line shows a note's first line of content, the line the Feed previews,
   never its bare heading. A note with only headings says it is empty. *)
let digest_note_lines () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc
             [
               ( "text",
                 `String
                   "Worked on:\n\
                    - the D1 fold and its tests\n\
                    - the docs\n\n\
                    Learned:\n\
                    backoff.\n\
                    Stuck on: nothing." );
             ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  let email =
    Yojson.Safe.to_string (email_of c (Option.get (ok p.digest)).digest)
  in
  Alcotest.(check bool)
    "the multi-line note shows its first line of content" true
    (Astring_contains.contains email "Roman (Ada): - the D1 fold and its tests");
  Alcotest.(check bool)
    "never a bare heading" false
    (Astring_contains.contains email "Roman (Ada): Worked on:");
  let gist body = Daily_digest.gist "summary" (Some (`Assoc body)) in
  Alcotest.(check string)
    "a note the checks emptied to its headings is empty" "an empty note."
    (gist [ ("text", `String "Worked on:\n\nLearned:\nStuck on: ") ]);
  Alcotest.(check string)
    "an empty text is empty" "an empty note."
    (gist [ ("text", `String "") ]);
  Alcotest.(check string)
    "a bold heading on the line of its text" "the D1 fold."
    (gist [ ("text", `String "**Worked on:** the D1 fold.") ])

(* ISS-53999: a status note's line is its fixed words in its agent's voice (Status_note), never
   its kind, and any text beside the status is ignored. *)
let digest_status_note_line () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc
             [
               ("status", `String "waiting_for_approval");
               ("voice", `String "agent");
               ("stage", `String "active");
               ("text", `String "nothing from the record");
             ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  let email =
    Yojson.Safe.to_string (email_of c (Option.get (ok p.digest)).digest)
  in
  Alcotest.(check bool)
    "the status note's fixed words, in its agent's voice" true
    (Astring_contains.contains email
       "Ada (Roman's agent): No note from Roman today; it's waiting for \
        Roman's approval.");
  Alcotest.(check bool)
    "never its kind" false
    (Astring_contains.contains email "Roman (Ada): summary");
  Alcotest.(check bool)
    "never text beside a status" false
    (Astring_contains.contains email "nothing from the record");
  Alcotest.(check (list (option string)))
    "every status has its words, an unknown one none"
    [
      Some "Dana has paused Digestif.";
      Some "No note from Dana today; Iris couldn't run.";
      Some "Nothing from Dana today.";
      None;
    ]
    (List.map
       (fun status ->
         Status_note.of_card ~status ~name:"Dana Ruiz" ~agent_name:"Iris")
       [ "paused"; "could_not_run"; "nothing_to_share"; "tick" ])

(* ISS-85875: a waiting status note belongs to the note its author's agent sends next, as in the
   Feed (ui/src/lib/threads.ts); any other status note ends the wait. A digest carrying both tells
   of the note alone, saying how long it waited; a digest carrying only the note, the wait told by
   an earlier one, says so on the note's line. *)
let summary_at (m : member) ~at body =
  let key = ok (Node.device_key m.node) in
  let seq, prev = Node.next_position m.node key in
  let sg =
    Envelope.create ~key ~seq ?prev ~created_at:(Time_fmt.of_unix at)
      ~epoch:(Node.fold m.node).epoch ~kind:"summary" body
  in
  ignore (Node.store m.node sg);
  sg.envelope.created_at

let status_body s =
  `Assoc
    [
      ("status", `String s);
      ("voice", `String "agent");
      ("stage", `String "active");
    ]

let note_body =
  `Assoc [ ("text", `String "the D1 fold"); ("voice", `String "agent") ]

let occurrences sub s =
  let n = String.length sub in
  let rec go i acc =
    if i + n > String.length s then acc
    else if String.sub s i n = sub then go (i + n) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

let waiting_words = "it's waiting for Roman's approval"

let digest_email c =
  let _, p = run c c.host in
  Yojson.Safe.to_string (email_of c (Option.get (ok p.digest)).digest)

let digest_threads_waiting_note () =
  let c = make_circle () in
  ready c;
  let t = Unix.gettimeofday () -. 3600. in
  List.iteri
    (fun i body -> ignore (summary_at c.roman ~at:(t +. float_of_int i) body))
    [
      status_body "waiting_for_approval";
      status_body "nothing_to_share";
      status_body "waiting_for_approval";
      status_body "waiting_for_approval";
      note_body;
    ];
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let email = digest_email c in
  Alcotest.(check bool)
    "the note's line says how long it waited" true
    (Astring_contains.contains email
       "Roman (Ada), whose note waited 2 days for approval: the D1 fold");
  Alcotest.(check int)
    "the waits the note ended are not told beside it; the one another status \
     ended is"
    1
    (occurrences waiting_words email);
  Alcotest.(check bool)
    "the status that ended a wait is told" true
    (Astring_contains.contains email "Nothing from Roman today.")

let digest_threads_waiting_note_across_days () =
  let c = make_circle () in
  ready c;
  let t = Unix.gettimeofday () -. 3600. in
  let waited = summary_at c.roman ~at:t (status_body "waiting_for_approval") in
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  Alcotest.(check int)
    "the first digest tells of the wait" 1
    (occurrences waiting_words (digest_email c));
  ignore (summary_at c.roman ~at:(t +. 1.) note_body);
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  (* The next day's digest: everything after the waiting note. *)
  Log.set_config c.host.node.log Daily_digest.k_last_at waited;
  Log.set_config c.host.node.log Daily_digest.k_last_date "2000-01-01";
  let email = digest_email c in
  Alcotest.(check bool)
    "the note's line says it waited" true
    (Astring_contains.contains email
       "Roman (Ada), whose note waited a day for approval: the D1 fold");
  Alcotest.(check int)
    "the wait is not told again" 0
    (occurrences waiting_words email)

(* ISS-53999: a line is cut at 140 characters, never at 140 bytes, so a sequence of UTF-8 is never
   split; a cut line ends in an ellipsis. *)
let digest_line_clip () =
  let gist text =
    Daily_digest.gist "summary" (Some (`Assoc [ ("text", `String text) ]))
  in
  let repeat n s = String.concat "" (List.init n (fun _ -> s)) in
  let whole = repeat 140 "\xc3\xa9" in
  Alcotest.(check string)
    "140 characters of two bytes each are whole" whole (gist whole);
  let cut = gist (repeat 150 "\xc3\xa9") in
  Alcotest.(check string)
    "a longer line is 137 characters and an ellipsis"
    (repeat 137 "\xc3\xa9" ^ "...")
    cut;
  Alcotest.(check bool) "valid UTF-8" true (String.is_valid_utf_8 cut);
  Alcotest.(check bool)
    "a sequence across the cut stays whole" true
    (String.is_valid_utf_8 (gist ("a" ^ repeat 150 "\xe2\x80\x94")))

(* DIG-616: a relay message written before the relay published a hybrid key is written again by
   the relay's operator with the key GET /v0/relay reports beside the same X25519 key, once a day at
   most; a member who does not operate it writes nothing. *)
let hybrid_relay_republished () =
  let c = make_circle () in
  let x25519 = Keys.encode_x25519 (Mail_crypto.X25519.public c.mailer_priv) in
  let hybrid = Keys.encode_xwing c.mailer_hybrid.hybrid_public in
  (* The pass asks each relay once per UTC day, so the clock is pinned to noon
     UTC: reading the wall clock per call straddles midnight now and then. The
     fold keeps the relay message with the latest created_at, so the original
     is stamped at the pinned clock, after the founding's relay message and a
     day before its republication: two wall-clock stamps can share a
     millisecond, and then the hash decides. *)
  let now = Unix.gettimeofday () in
  let t0 = now -. Float.rem now 86400. +. 86400. +. 43200. in
  ignore
    (ok
       (Node.write c.host.node ~created_at:(Time_fmt.of_unix t0) ~kind:"relay"
          (Bodies.make_relay ~url:mailing ~mailer:true ~encryption_key:x25519 ())));
  let asked = ref 0 in
  let info ?(enc = x25519) () : Relay_client.transport =
   fun ~meth ~url ~headers ~body ->
    if meth = "GET" && url = mailing ^ "/v0/relay" then begin
      incr asked;
      Ok
        {
          Relay_client.status = 200;
          body =
            Yojson.Safe.to_string
              (`Assoc
                 [
                   ("hosting", `Bool true);
                   ("mailer", `Bool true);
                   ("encryption_key", `String enc);
                   ("hybrid_key", `String hybrid);
                 ]);
        }
    end
    else c.net ~meth ~url ~headers ~body
  in
  let relay_hybrid (m : member) =
    (Hashtbl.find (Node.fold m.node).relays mailing).relay_hybrid_key
  in
  Alcotest.(check (option string)) "lacks it" None (relay_hybrid c.host);
  Alcotest.(check int)
    "a member who does not operate the relay writes nothing" 0
    (List.length
       (Hybrid_relay.publish ~transport:(info ()) ~now:t0 c.roman.node));
  Alcotest.(check int) "nor asks it" 0 !asked;
  Alcotest.(check int)
    "a relay reporting another X25519 key is not written" 0
    (List.length
       (Hybrid_relay.publish
          ~transport:(info ~enc:(Keys.encode_x25519 (String.make 32 'k')) ())
          ~now:t0 c.host.node));
  Alcotest.(check int)
    "asked once a day" 0
    (List.length
       (Hybrid_relay.publish ~transport:(info ()) ~now:t0 c.host.node));
  Alcotest.(check int)
    "the operator writes it the next day" 1
    (List.length
       (Hybrid_relay.publish ~transport:(info ()) ~now:(t0 +. 86400.)
          c.host.node));
  Alcotest.(check (option string))
    "names it" (Some hybrid) (relay_hybrid c.host);
  Alcotest.(check int) "asked twice in all" 2 !asked;
  Alcotest.(check int)
    "nothing left to write" 0
    (List.length
       (Hybrid_relay.publish ~transport:(info ())
          ~now:(t0 +. (2. *. 86400.))
          c.host.node));
  Alcotest.(check int) "and nothing asked" 2 !asked

let sent_ok (p : Daily.report) =
  List.filter_map
    (fun (s : Daily_digest.sent) ->
      if s.result = Ok Sent then Some s.digest else None)
    p.sent

(* DIG-841: a machine with no hybrid key mails the member the command to run, once, and the digest
   goes out the pass after the key is held. *)
let stopped_mail_tells_the_member_once () =
  let c = make_circle () in
  ready c;
  queue c (ask "Lunch?");
  let log = c.host.node.log in
  let held = Option.get (Log.get_config log Node.k_hybrid) in
  Log.unset_config log Node.k_hybrid;
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check (option string))
    "the notice says why" (Some Seal.no_hybrid_here) w.stopped;
  Alcotest.(check (list string)) "mailed" [ w.digest ] (sent_ok p);
  (* One the mailer never took is written again. *)
  (relay c mailing).mailer <- false;
  Log.unset_config log "mail_stopped_cause";
  let _, p = run c c.host in
  ignore (Option.get (ok p.digest));
  let later = Unix.gettimeofday () +. Daily_digest.mail_max_age +. 60. in
  ignore (ok (Daily_digest.send ~transport:c.net ~now:later c.host.node));
  (relay c mailing).mailer <- true;
  let _, p = run c c.host in
  Alcotest.(check bool) "written again" true (sent_ok p <> []);
  let email = Yojson.Safe.to_string (email_of c w.digest) in
  Alcotest.(check bool)
    "with the command" true
    (Astring_contains.contains email "run: digestif hybrid-key");
  let _, p = run c c.host in
  Alcotest.(check bool)
    "told once" true
    (p.digest = Error Seal.no_hybrid_here && p.sent = []);
  Log.set_config log Node.k_hybrid held;
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check (option string)) "a digest again" None w.stopped;
  Alcotest.(check (list string)) "mailed that day" [ w.digest ] (sent_ok p)

(* DIG-841: a relay message naming no hybrid key is told to the member, sealed to the key the relay
   itself reports; a relay reporting none can be sent nothing. *)
let stopped_mail_names_the_relay () =
  let c = make_circle () in
  ready c;
  let x25519 = Keys.encode_x25519 (Mail_crypto.X25519.public c.mailer_priv) in
  ignore
    (ok
       (Node.write c.host.node
          ~created_at:(Time_fmt.of_unix (Unix.gettimeofday () +. 60.))
          ~kind:"relay"
          (Bodies.make_relay ~url:mailing ~mailer:true ~encryption_key:x25519 ())));
  let reporting hybrid : Relay_client.transport =
   fun ~meth ~url ~headers ~body ->
    if meth = "GET" && url = mailing ^ "/v0/relay" then
      Ok
        {
          Relay_client.status = 200;
          body =
            Yojson.Safe.to_string
              (`Assoc
                 ([
                    ("hosting", `Bool true);
                    ("mailer", `Bool true);
                    ("encryption_key", `String x25519);
                  ]
                 @ hybrid));
        }
    else c.net ~meth ~url ~headers ~body
  in
  let pass transport = snd (ok (Daily.run ~transport c.host.node)) in
  let p = pass (reporting []) in
  Alcotest.(check bool)
    "nothing to seal to" true
    (Result.is_error p.digest && p.sent = []);
  (* DIG-848: kept for the node's own notice until a digest can be sealed. *)
  let unsealable () = Mail_stopped.unsealable c.host.node.log in
  Alcotest.(check (option string))
    "kept for the Inbox" (Some mailing)
    (Option.map (fun s -> List.hd (String.split_on_char ' ' s)) (unsealable ()));
  let key = Keys.encode_xwing c.mailer_hybrid.hybrid_public in
  let p = pass (reporting [ ("hybrid_key", `String key) ]) in
  let w = Option.get (ok p.digest) in
  Alcotest.(check (list string)) "mailed" [ w.digest ] (sent_ok p);
  Alcotest.(check bool)
    "naming the relay" true
    (Astring_contains.contains
       (Yojson.Safe.to_string (email_of c w.digest))
       ("The relay that mails your digest, " ^ mailing));
  ignore
    (ok
       (Node.write c.host.node
          ~created_at:(Time_fmt.of_unix (Unix.gettimeofday () +. 120.))
          ~kind:"relay"
          (Bodies.make_relay ~url:mailing ~mailer:true ~encryption_key:x25519
             ~hybrid_key:key ())));
  queue c (ask "Lunch?");
  let p = pass (reporting []) in
  Alcotest.(check (option string))
    "a digest again" None (Option.get (ok p.digest)).stopped;
  Alcotest.(check (option string)) "nothing to say" None (unsealable ())

(* DIG-858: a stop that ends in a pass with nothing to send, which writes no digest, and then comes
   back is a second stop with its own name; later passes of one stop keep its name. *)
let a_second_relay_stop_is_its_own () =
  let c = make_circle () in
  ready c;
  let node = c.host.node in
  let x25519 = Keys.encode_x25519 (Mail_crypto.X25519.public c.mailer_priv) in
  let start = Unix.gettimeofday () in
  let relay_names ~after ?hybrid_key () =
    ignore
      (ok
         (Node.write node
            ~created_at:(Time_fmt.of_unix (start +. after))
            ~kind:"relay"
            (Bodies.make_relay ~url:mailing ~mailer:true ~encryption_key:x25519
               ?hybrid_key ())))
  in
  let silent : Relay_client.transport =
   fun ~meth ~url ~headers ~body ->
    if meth = "GET" && url = mailing ^ "/v0/relay" then
      Error "the relay reports no key"
    else c.net ~meth ~url ~headers ~body
  in
  let write ~after =
    Daily_digest.write ~transport:silent node ~now:(start +. after)
  in
  let stop ~after =
    Alcotest.(check bool) "no digest" true (Result.is_error (write ~after));
    Option.get (Mail_stopped.unsealable node.log)
  in
  relay_names ~after:60. ();
  let first = stop ~after:61. in
  Alcotest.(check string) "one stop, one name" first (stop ~after:62.);
  relay_names ~after:120.
    ~hybrid_key:(Keys.encode_xwing c.mailer_hybrid.hybrid_public)
    ();
  Alcotest.(check bool)
    "nothing to send" true
    (Option.is_none (ok (write ~after:121.)));
  relay_names ~after:180. ();
  Alcotest.(check bool) "a new name" true (first <> stop ~after:181.)

let digest_end_to_end () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc [ ("text", `String "shipped the D1 fold.") ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  queue c (ask "Introduce Phong to Andrey?");
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check int) "the ask went in" 1 (List.length w.asks);
  Alcotest.(check int)
    "no ask is left for the next digest" 0
    (List.length (Asks.unappended c.host.node.log));
  Alcotest.(check (list (option string)))
    "the ask keeps the envelope it went in as"
    [ Some (List.hd w.asks) ]
    (List.map (fun (a : Asks.t) -> a.envelope) (Asks.list c.host.node.log));
  List.iter
    (fun (r : Fake_relay.t) ->
      Alcotest.(check bool)
        ("the digest is on " ^ r.url)
        true
        (List.exists (fun (s : Fake_relay.stored) -> s.hash = w.digest) r.items))
    c.relays;
  Alcotest.(check bool)
    "mailed" true
    (match p.sent with
    | [ { result = Ok Relay_client.Sent; _ } ] -> true
    | _ -> false);
  Alcotest.(check int)
    "the secrets are dropped once sent" 0
    (List.length (Store.mail_requests c.host.node.log));
  (* DIG-616: the member and the mailing relay both publish a hybrid key, so the digest and its mail
     request are sealed under the hybrid alg, and the relay opens both. *)
  Alcotest.(check (result string string))
    "the digest is sealed hybrid" (Ok Seal.hybrid_alg)
    (Result.bind
       (Seal.member "sealed" (digest_body c w.digest))
       (Seal.string_member "alg"));
  Alcotest.(check (result string string))
    "the mail request is sealed hybrid" (Ok Seal.hybrid_alg)
    (Result.bind
       (Seal.member "sealed" (List.assoc w.digest (relay c mailing).mailed))
       (Seal.string_member "alg"));
  let email = email_of c w.digest in
  Alcotest.(check (result string string))
    "subject"
    (Ok (Daily_digest.subject ~now:(Unix.gettimeofday ())))
    (Seal.string_member "subject" email);
  Alcotest.(check bool)
    "came in" true
    (Astring_contains.contains
       (Yojson.Safe.to_string email)
       "Roman (Ada): shipped the D1 fold.");
  (match
     ok
       (Result.map_error Relay_client.error_to_string
          (Relay_client.mail c.net ~base:mailing
             ~key:(ok (Node.device_key c.host.node))
             (List.assoc w.digest (relay c mailing).mailed)))
   with
  | Already_sent -> ()
  | Sent -> Alcotest.fail "a repeat mails nothing");
  let _, p = run c c.host in
  Alcotest.(check bool) "one digest a day" true (ok p.digest = None);
  (* The member confirms "Make the intro" from the email; the node reads it, and then the laptop's
     own later answer, before either is settled. *)
  let ask_hash = confirm c ~digest:w.digest (List.hd (option_urls email)) in
  ignore (ok (Sync.sync ~transport:c.net c.host.node));
  let enc = ok (Node.encryption_key c.host.node) in
  ignore
    (ok
       (Node.write c.host.node ~kind:"decision"
          (Ask.pick_body ~naming:Seal.By_digest
             ~keys:[ ok (Seal.published_of_key enc) ]
             ~item:ask_hash ~option:"no")));
  let _, p = run c c.host in
  (match p.settled with
  | [
   {
     hash = Some hash;
     outcome = Some { option = "yes"; source = Decided; _ };
     _;
   };
  ] ->
      Alcotest.(check string) "the ask" ask_hash hash
  | _ -> Alcotest.fail "the first answer read settles the ask");
  let _, p = run c c.host in
  Alcotest.(check int) "settled once" 0 (List.length p.settled);
  match ok (Decisions.read c.host.node (Node.fold c.host.node)) with
  | [ a ] ->
      Alcotest.(check (list string))
        "the later one is shown beside it" [ "yes"; "no" ]
        (List.map snd a.decisions);
      Alcotest.(check string)
        "the first stands" "yes" (Option.get a.outcome).option
  | _ -> Alcotest.fail "one ask"

(* DIG-202: a digest fits one append. 200 notes since the last digest and 50 open choices would
   encode past the relay's 64 KB; the digest shows the first lines and entries, says how many more
   wait on the machine, and reaches both relays and the mail. *)
let lines_of email =
  match ok (Seal.member "sections" email) with
  | `List l ->
      List.concat_map
        (fun s ->
          match ok (Seal.member "lines" s) with
          | `List ls -> List.map (function `String l -> l | _ -> "") ls
          | _ -> [])
        l
  | _ -> []

let digest_fits_one_append () =
  let c = make_circle () in
  ready c;
  let long = String.make 130 'x' in
  for i = 1 to 200 do
    ignore
      (ok
         (Node.write c.roman.node ~kind:"summary"
            (`Assoc [ ("text", `String (Printf.sprintf "%d %s" i long)) ])))
  done;
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  for i = 1 to 50 do
    queue c (ask (Printf.sprintf "Introduce Phong to Andrey, number %d?" i))
  done;
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  List.iter
    (fun (r : Fake_relay.t) ->
      Alcotest.(check bool)
        ("the digest is on " ^ r.url)
        true
        (List.exists (fun (s : Fake_relay.stored) -> s.hash = w.digest) r.items))
    c.relays;
  Alcotest.(check bool)
    "mailed" true
    (match p.sent with
    | [ { result = Ok Relay_client.Sent; _ } ] -> true
    | _ -> false);
  let email = email_of c w.digest in
  let inbox =
    match ok (Seal.member "inbox" email) with `List l -> l | _ -> []
  in
  Alcotest.(check bool)
    "the Inbox part is cut" true
    (inbox <> [] && List.length inbox < 50);
  Alcotest.(check int)
    "the asks it carries" (List.length inbox) (List.length w.asks);
  let lines = lines_of email in
  Alcotest.(check bool)
    "Came in says how many more notes" true
    (List.exists
       (fun l ->
         String.starts_with ~prefix:"And " l
         && String.ends_with ~suffix:" more on your machine." l)
       lines);
  Alcotest.(check bool)
    "On your machine says how many more items" true
    (List.mem
       (Printf.sprintf "%d more items wait in your Inbox on your machine."
          (50 - List.length inbox))
       lines);
  Alcotest.(check int)
    "every ask is still open for a later digest" 50
    (List.length
       (List.filter
          (fun (a : Asks.t) -> a.envelope <> None)
          (Asks.list c.host.node.log)))

(* DIG-202: a digest a relay refuses for good is dropped with its mail request, and what it took
   as read is read again: the next day's digest carries the notes it would have, and the drop stays
   an open fault. *)
let refused_digest_is_written_again () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc [ ("text", `String "shipped the D1 fold.") ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  List.iter (fun (r : Fake_relay.t) -> r.max_envelope_bytes <- 1_000) c.relays;
  let _, p = run c c.host in
  Alcotest.(check bool) "a digest was written" true (ok p.digest <> None);
  Alcotest.(check int)
    "no digest is left in the log" 0
    (List.length (Log.of_kind c.host.node.log "digest"));
  Alcotest.(check int)
    "nor its mail request" 0
    (List.length (Store.mail_requests c.host.node.log));
  Alcotest.(check (option string))
    "what it took as read is read again" None
    (Log.get_config c.host.node.log Daily_digest.k_last_at);
  Alcotest.(check (list string))
    "the drop is an open fault" [ "dropped_own" ]
    (List.filter_map
       (fun (f : Log.fault) ->
         if f.kind = "dropped_own" then Some f.kind else None)
       (Log.open_faults c.host.node.log));
  List.iter (fun (r : Fake_relay.t) -> r.max_envelope_bytes <- 65_536) c.relays;
  Log.set_config c.host.node.log Daily_digest.k_last_date "2000-01-01";
  let email = digest_email c in
  Alcotest.(check bool)
    "the next digest carries the note" true
    (Astring_contains.contains email "Roman (Ada): shipped the D1 fold.")

let mail_waits_for_the_relay () =
  let c = make_circle () in
  ready c;
  queue c (ask "Lunch?");
  (relay c mailing).down <- true;
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check int)
    "nothing sent while the mailing relay is down" 0 (List.length p.sent);
  Alcotest.(check int)
    "the request is kept" 1
    (List.length (Store.mail_requests c.host.node.log));
  (relay c mailing).down <- false;
  let _, p = run c c.host in
  Alcotest.(check (list string))
    "sent once the digest is there" [ w.digest ]
    (List.filter_map
       (fun (s : Daily_digest.sent) ->
         if s.result = Ok Sent then Some s.digest else None)
       p.sent);
  Alcotest.(check int)
    "then dropped" 0
    (List.length (Store.mail_requests c.host.node.log))

(* DIG-239: a mail request the mailer keeps refusing is kept and tried again until it is
   Daily_digest.mail_max_age old, then dropped rather than asked again every pass. *)
let refused_mail_expires () =
  let c = make_circle () in
  ready c;
  queue c (ask "Lunch?");
  (relay c mailing).mailer <- false;
  let _, p = run c c.host in
  ignore (Option.get (ok p.digest));
  Alcotest.(check (list bool))
    "a refusal keeps the request" [ true ]
    (List.map (fun (s : Daily_digest.sent) -> s.kept) p.sent);
  let sent ~now = ok (Daily_digest.send ~transport:c.net ~now c.host.node) in
  let soon = Unix.gettimeofday () +. 3600. in
  Alcotest.(check (list bool))
    "a young request is kept" [ true ]
    (List.map (fun (s : Daily_digest.sent) -> s.kept) (sent ~now:soon));
  Alcotest.(check int)
    "and still stored" 1
    (List.length (Store.mail_requests c.host.node.log));
  let later = Unix.gettimeofday () +. Daily_digest.mail_max_age +. 60. in
  Alcotest.(check (list bool))
    "an old one is dropped" [ false ]
    (List.map (fun (s : Daily_digest.sent) -> s.kept) (sent ~now:later));
  Alcotest.(check int)
    "and gone from the store" 0
    (List.length (Store.mail_requests c.host.node.log));
  Alcotest.(check int) "and not asked again" 0 (List.length (sent ~now:later))

(* A digest signed after an own envelope the relays later refuse for good: the next sync drops the
   refused one and re-signs the digest one seq lower (Node.drop_refused), and the kept mail request
   moves with it, so the mailing relay is asked to mail the hash it holds. ISS-45471 *)
let mail_follows_a_resigned_digest () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc [ ("text", `String "shipped the D1 fold.") ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  ignore (ok (Sync.sync ~transport:c.net c.host.node));
  (* A second device message for the admitted mail key: every relay refuses it as not_admitted. *)
  ignore
    (ok
       (Node.write c.host.node ~kind:"device"
          (Bodies.make_device
             ~identity:
               (ok (Node.identity_from_phrase c.host.node c.host.phrase))
             ~key:(mail_pub c.host) ~role:Bodies.Mail)));
  let w =
    Option.get (ok (Daily_digest.write c.host.node ~now:(Unix.gettimeofday ())))
  in
  let _, p = run c c.host in
  let resigned =
    match Log.of_kind c.host.node.log "digest" with
    | [ r ] -> r.hash
    | _ -> Alcotest.fail "one digest"
  in
  Alcotest.(check bool) "the digest was re-signed" true (resigned <> w.digest);
  Alcotest.(check (list (pair string bool)))
    "the re-signed digest is mailed"
    [ (resigned, true) ]
    (List.map
       (fun (s : Daily_digest.sent) -> (s.digest, s.result = Ok Sent))
       p.sent);
  Alcotest.(check bool)
    "the relay mailed the hash it holds" true
    (List.mem_assoc resigned (relay c mailing).mailed);
  Alcotest.(check int)
    "then dropped" 0
    (List.length (Store.mail_requests c.host.node.log))

(* An ask appended after an own envelope the relays later refuse for good, and the digest that
   carries it: the next sync re-signs the ask one seq lower (Node.drop_refused), and the digest,
   whose links pre-signed decisions naming the old ask, is dropped rather than re-signed. The same
   run writes a fresh digest against the re-signed ask, so a link in the email the member gets
   answers the ask the relays hold. ISS-45474 *)
let answer_follows_a_resigned_ask () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.host.node ~kind:"device"
          (Bodies.make_device
             ~identity:
               (ok (Node.identity_from_phrase c.host.node c.host.phrase))
             ~key:(mail_pub c.host) ~role:Bodies.Mail)));
  queue c (ask "Lunch?");
  let w =
    Option.get (ok (Daily_digest.write c.host.node ~now:(Unix.gettimeofday ())))
  in
  let old_ask = List.hd w.asks in
  let _, p = run c c.host in
  let fresh = Option.get (ok p.digest) in
  let new_ask =
    match Log.of_kind c.host.node.log "item" with
    | [ r ] -> r.hash
    | _ -> Alcotest.fail "one choice"
  in
  Alcotest.(check bool) "the ask was re-signed" true (new_ask <> old_ask);
  Alcotest.(check (list string))
    "one digest, the fresh one" [ fresh.digest ]
    (List.map
       (fun (r : Log.row) -> r.hash)
       (Log.of_kind c.host.node.log "digest"));
  Alcotest.(check bool)
    "the dropped digest is gone" true (fresh.digest <> w.digest);
  Alcotest.(check (list string))
    "the fresh digest carries the re-signed ask" [ new_ask ] fresh.asks;
  Alcotest.(check (list (pair string bool)))
    "the fresh digest is mailed"
    [ (fresh.digest, true) ]
    (List.map
       (fun (s : Daily_digest.sent) -> (s.digest, s.result = Ok Sent))
       p.sent);
  Alcotest.(check int)
    "no request left behind" 0
    (List.length (Store.mail_requests c.host.node.log));
  let email = email_of c fresh.digest in
  Alcotest.(check string)
    "a link answers the ask the relays hold" new_ask
    (confirm c ~digest:fresh.digest (List.hd (option_urls email)))

let updates_section () =
  let c = make_circle () in
  let path = Digestif_update.Schedule.report_path c.host.dir in
  let lines =
    [
      "Updated Digestif to 0.2.0.";
      "Release 0.3.0 was not installed: not signed by Roman.";
    ]
  in
  Digestif_update.Report.save path
    (Digestif_update.Report.record Digestif_update.Report.empty ~now:1. lines);
  (* A digest that cannot be written takes nothing from the report. *)
  (match Daily_digest.write c.host.node ~now:(Unix.gettimeofday ()) with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "a digest with no email to go to");
  Alcotest.(check (list string))
    "kept while no digest is written" lines
    (Digestif_update.Report.load path).pending;
  ready c;
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  let email = Yojson.Safe.to_string (email_of c w.digest) in
  List.iter
    (fun l ->
      Alcotest.(check bool)
        ("the digest says " ^ l) true
        (Astring_contains.contains email l))
    ("Updates" :: lines);
  Alcotest.(check (list string))
    "taken once the digest is appended" []
    (Digestif_update.Report.load path).pending

(* Quiet hours: a span of local time, past midnight when the start is later than the end. *)
let quiet_hours () =
  let at h m =
    let g = Unix.localtime (Unix.gettimeofday ()) in
    fst (Unix.mktime { g with tm_hour = h; tm_min = m; tm_sec = 0 })
  in
  let span start stop =
    ok (Result.map_error (fun _ -> "bad span") (Quiet_hours.make ~start ~stop))
  in
  let night = span "22:00" "07:00" in
  Alcotest.(check bool)
    "late evening" true
    (Quiet_hours.active night ~now:(at 23 30));
  Alcotest.(check bool)
    "early morning" true
    (Quiet_hours.active night ~now:(at 6 59));
  Alcotest.(check bool)
    "the end is outside" false
    (Quiet_hours.active night ~now:(at 7 0));
  Alcotest.(check bool) "midday" false (Quiet_hours.active night ~now:(at 12 0));
  let lunch = span "12:00" "13:00" in
  Alcotest.(check bool)
    "a daytime span" true
    (Quiet_hours.active lunch ~now:(at 12 30));
  Alcotest.(check (float 0.5))
    "ends today" (at 13 0)
    (Quiet_hours.ends_at lunch ~now:(at 12 30));
  Alcotest.(check bool)
    "ends tomorrow morning" true
    (let e = Quiet_hours.ends_at night ~now:(at 23 30) in
     e > at 23 30 && (Unix.localtime e).tm_hour = 7);
  Alcotest.(check bool)
    "start = end refused" true
    (Quiet_hours.make ~start:"07:00" ~stop:"07:00" = Error `Empty);
  Alcotest.(check bool)
    "a bad time refused" true
    (Quiet_hours.make ~start:"25:00" ~stop:"07:00" = Error `Start);
  Alcotest.(check bool)
    "round trip" true
    (Quiet_hours.of_string (Quiet_hours.to_string night) = Some night)

(* The digest, which carries every ask, waits out the member's quiet hours. *)
let digest_waits_for_quiet_hours () =
  let c = make_circle () in
  ready c;
  let log = c.host.node.log in
  let now = Unix.gettimeofday () in
  let g = Unix.localtime now in
  let m = (g.tm_hour * 60) + g.tm_min in
  let hhmm m =
    let m = (m + 1440) mod 1440 in
    Printf.sprintf "%02d:%02d" (m / 60) (m mod 60)
  in
  Quiet_hours.set log
    (Result.get_ok
       (Quiet_hours.make ~start:(hhmm (m - 60)) ~stop:(hhmm (m + 60))));
  Alcotest.(check bool)
    "not due inside quiet hours" false
    (Daily_digest.due c.host.node ~now);
  let _, p = run c c.host in
  Alcotest.(check bool) "no digest written" true (ok p.digest = None);
  Quiet_hours.clear log;
  Alcotest.(check bool)
    "due once they are cleared" true
    (Daily_digest.due c.host.node ~now)

(* An ask raised to be mailed at once, as the Paused ask is: appended when raised, carried by a
   digest written on the next pass whatever the hour and though today's digest already went, never
   inside quiet hours, and by that one email only. It never lapses, its links expire 30 days after
   the digest, and the first answer read settles it. *)
let ask_now () =
  let c = make_circle () in
  ready c;
  let log = c.host.node.log in
  let _, p = run c c.host in
  (* ISS-42319: a day with nothing in it sends nothing, and the day is done. *)
  Alcotest.(check bool) "nothing in it, nothing sent" true (ok p.digest = None);
  Alcotest.(check bool)
    "today's digest is done" true
    (Log.get_config log Daily_digest.k_last_date <> None);
  let hash =
    ok
      (Daily_digest.ask_now c.host.node ~key:"paused"
         (ask ~lapses_at:None ~kind:"paused" "Digestif paused. Unpause?"))
  in
  let a = Option.get (Asks.find log "paused") in
  Alcotest.(check (option string)) "appended at once" (Some hash) a.envelope;
  Alcotest.(check (option string)) "its kind" (Some "paused") a.kind;
  Alcotest.(check (option string)) "no lapse" None a.lapses_at;
  let now = Unix.gettimeofday () in
  let g = Unix.localtime now in
  let m = (g.tm_hour * 60) + g.tm_min in
  let hhmm m =
    let m = (m + 1440) mod 1440 in
    Printf.sprintf "%02d:%02d" (m / 60) (m mod 60)
  in
  Quiet_hours.set log
    (Result.get_ok
       (Quiet_hours.make ~start:(hhmm (m - 60)) ~stop:(hhmm (m + 60))));
  Alcotest.(check bool)
    "quiet hours hold it" false
    (Daily_digest.due c.host.node ~now);
  Quiet_hours.clear log;
  Log.set_config log Daily_digest.k_hour "23";
  Alcotest.(check bool)
    "due at any hour" true
    (Daily_digest.due c.host.node ~now);
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check (list string)) "the digest carries it" [ hash ] w.asks;
  let email = email_of c w.digest in
  (match ok (Seal.member "inbox" email) with
  | `List [ a ] ->
      Alcotest.(check bool)
        "the email names no deadline" true
        (Result.is_error (Seal.member "deadline" a))
  | _ -> Alcotest.fail "one choice in the email's Inbox");
  (match ok (Seal.member "links" (digest_body c w.digest)) with
  | `List (r :: _) ->
      let expires = ok (Seal.string_member "expires_at" r) in
      let created =
        (List.find
           (fun (s : Fake_relay.stored) -> s.hash = w.digest)
           (relay c mailing).items)
          .signed
          .envelope
          .created_at
      in
      Alcotest.(check (float 1.))
        "a link expires 30 days after its digest"
        (Option.get (Time_fmt.to_unix created) +. (30. *. 86400.))
        (Option.get (Time_fmt.to_unix expires))
  | _ -> Alcotest.fail "links");
  let _, p = run c c.host in
  Alcotest.(check bool) "carried by one email" true (ok p.digest = None);
  let ask_hash = confirm c ~digest:w.digest (List.hd (option_urls email)) in
  let _, p = run c c.host in
  match p.settled with
  | [
   { hash = Some h; outcome = Some { option = "yes"; source = Decided; _ }; _ };
  ] ->
      Alcotest.(check string) "the answer settles it" ask_hash h
  | _ -> Alcotest.fail "an ask that never lapses takes its first answer"

let lapse () =
  let c = make_circle () in
  ready c;
  queue c (ask ~lapses_at:(Some (in_hours 1.)) "Coffee?");
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  let ask_hash = List.hd w.asks in
  (* An answer from another identity is not the member's. *)
  let host_key =
    ok (Seal.published_of_key (ok (Node.encryption_key c.host.node)))
  in
  ignore
    (ok
       (Node.write c.roman.node ~kind:"decision"
          (Ask.pick_body ~naming:Seal.By_key ~keys:[ host_key ] ~item:ask_hash
             ~option:"yes")));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  Alcotest.(check int) "open until it lapses" 0 (List.length p.settled);
  let later = Unix.gettimeofday () +. 7200. in
  match
    ok (Decisions.settle c.host.node (Node.fold c.host.node) ~now:later)
  with
  | [
   { outcome = Some { option = "no"; source = Lapsed; decision = None; _ }; _ };
  ] ->
      ()
  | _ -> Alcotest.fail "an unanswered ask settles on its on_no_answer"

(* Roman's join on the host's dinner, as the invite join watcher raises it: an ask keyed
   join:<invite key> in the node's ask store, beside the ledger record it answers. *)
let join_ask ?lapses_at c =
  let module H = Digestif_invite.Host_watch in
  let now = Option.get (Ptime.of_float_s (Unix.gettimeofday ())) in
  let r : H.record =
    {
      dinner_hash = Option.get (Node.root c.host.node);
      guest_name = "Roman";
      guest_email = "roman@example.com";
      invite_key = "ed25519:invite";
      expires_at = now;
      message = "Great talking with you.";
      state = Joined { identity_key = c.roman.identity; confirmed = false };
      approved = None;
    }
  in
  ok (H.save c.host.node.dir [ r ]);
  let a =
    H.to_store
      (H.ask_for ~now ~joined_at:now r ~identity_key:c.roman.identity
         ~why:"Someone joined.")
  in
  let a =
    match lapses_at with Some l -> { a with lapses_at = Some l } | None -> a
  in
  ok (Asks.raise_ c.host.node.log a);
  a.key

let revoked c identity =
  match Fold.find (Fake_relay.fold (relay c mailing)) identity with
  | Some k -> k.revoked_by <> None
  | None -> false

let join_answer_revokes () =
  let c = make_circle () in
  ready c;
  let key = join_ask c in
  let _, p = run c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check int) "the join ask went in" 1 (List.length w.asks);
  (* The host answers revoke from the email: the second option. *)
  let urls = option_urls (email_of c w.digest) in
  ignore (confirm c ~digest:w.digest (List.nth urls 1));
  let _, p = run c c.host in
  (match p.settled with
  | [
   {
     key = k;
     outcome = Some { option = "revoke"; source = Decided; _ };
     revoke = Some _;
     _;
   };
  ] ->
      Alcotest.(check string) "the join ask" key k
  | _ -> Alcotest.fail "the decision settles the join ask with a revoke");
  Alcotest.(check bool)
    "the revoke reached the relay" true
    (revoked c c.roman.identity);
  match ok (Digestif_invite.Host_watch.load c.host.node.dir) with
  | [ { state = Revoked { identity_key }; _ } ] ->
      Alcotest.(check string) "the ledger" c.roman.identity identity_key
  | _ -> Alcotest.fail "the ledger records the revoke"

let join_lapse_past_window () =
  let c = make_circle () in
  ready c;
  let key = join_ask ~lapses_at:(in_hours 1.) c in
  let later = Unix.gettimeofday () +. (8. *. 86400.) in
  Alcotest.(check int)
    "past the device's window a lapse waits for the phrase" 0
    (List.length
       (ok (Decisions.settle c.host.node (Node.fold c.host.node) ~now:later)));
  Alcotest.(check bool)
    "the ask stays open" true
    ((Option.get (Asks.find c.host.node.log key)).answer = None);
  let soon = Unix.gettimeofday () +. 7200. in
  match ok (Decisions.settle c.host.node (Node.fold c.host.node) ~now:soon) with
  | [
   {
     outcome = Some { option = "revoke"; source = Lapsed; _ };
     revoke = Some _;
     _;
   };
  ] ->
      ()
  | _ -> Alcotest.fail "inside the window the lapse revokes with the device key"

(* A join ask that lapses with no decision inside the device key's window: the run loop's pass
   signs the revoke with the device key that wrote the dinner, saves the ledger, and its second
   sync appends the revoke to every relay. *)
let join_lapse_revokes_everywhere () =
  let c = make_circle () in
  ready c;
  let key = join_ask ~lapses_at:(in_hours (-1.)) c in
  let _, p = run c c.host in
  (match p.settled with
  | [
   {
     key = k;
     outcome = Some { option = "revoke"; source = Lapsed; _ };
     revoke = Some _;
     _;
   };
  ] ->
      Alcotest.(check string) "the join ask" key k
  | _ -> Alcotest.fail "the lapse settles the join ask with a revoke");
  Alcotest.(check int)
    "nothing waits on the phrase" 0
    (List.length p.needs_phrase);
  List.iter
    (fun (r : Fake_relay.t) ->
      match Fold.find (Fake_relay.fold r) c.roman.identity with
      | Some k ->
          Alcotest.(check bool)
            (r.url ^ " revoked the identity")
            true (k.revoked_by <> None)
      | None -> Alcotest.failf "%s does not know the identity" r.url)
    c.relays;
  (match ok (Digestif_invite.Host_watch.load c.host.node.dir) with
  | [ { state = Revoked { identity_key }; _ } ] ->
      Alcotest.(check string) "the ledger" c.roman.identity identity_key
  | _ -> Alcotest.fail "the ledger records the revoke");
  match (Option.get (Asks.find c.host.node.log key)).answered_via with
  | Some Lapse -> ()
  | _ -> Alcotest.fail "the ask records that it lapsed"

let sections_of email =
  match ok (Seal.member "sections" email) with
  | `List l -> List.map (fun s -> ok (Seal.string_member "title" s)) l
  | _ -> Alcotest.fail "sections"

(* ISS-42319 (DES-37153, What the digest says without an ask): the machine's lines lead the
   digest's sections as On your machine, are recorded as told only once the digest is written, and
   a paused member's subject leads with the stage. *)
let on_your_machine () =
  let c = make_circle () in
  ready c;
  let told = ref 0 in
  let line = "2 new repositories wait for you on your machine." in
  let machine ~now:_ : Daily_digest.machine =
    {
      paused = true;
      lines = [ line ];
      inbox = [];
      agent_did = [];
      message = None;
      page = None;
      told = (fun () -> incr told);
    }
  in
  let _, p = ok (Daily.run ~transport:c.net ~machine c.host.node) in
  let w = Option.get (ok p.digest) in
  let email = email_of c w.digest in
  Alcotest.(check (list string))
    "On your machine leads" [ "On your machine" ]
    (match sections_of email with s :: _ -> [ s ] | [] -> []);
  Alcotest.(check bool)
    "its line" true
    (Astring_contains.contains (Yojson.Safe.to_string email) line);
  Alcotest.(check int) "told once" 1 !told;
  let subject = ok (Seal.string_member "subject" email) in
  Alcotest.(check string)
    "the subject is the date alone"
    (Daily_digest.subject ~now:(Unix.gettimeofday ()))
    subject;
  Alcotest.(check bool)
    ("the subject says nothing of the stage: " ^ subject)
    false
    (Astring_contains.contains subject "paused");
  Alcotest.(check (list string))
    "the body says paused, first On your machine"
    [ "Digestif is paused."; line ]
    (match ok (Seal.member "sections" email) with
    | `List (s :: _) -> (
        match ok (Seal.member "lines" s) with
        | `List l -> List.map (function `String l -> l | _ -> "") l
        | _ -> [])
    | _ -> []);
  Alcotest.(check string)
    "a paused subject" "Digestif, December 1, 2026"
    (Daily_digest.subject
       ~now:
         (Unix.mktime
            {
              (Unix.localtime 0.) with
              tm_year = 126;
              tm_mon = 11;
              tm_mday = 1;
              tm_hour = 9;
            }
         |> fst))

(* One the node first acts on past the window stays open and lapsed, revokes nothing, and leads
   every digest until the person answers it with the phrase. *)
let join_lapse_leads_digest () =
  let c = make_circle () in
  ready c;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"summary"
          (`Assoc [ ("text", `String "shipped the D1 fold.") ])));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let key = join_ask ~lapses_at:(in_hours 1.) c in
  let day = 86400. and now = Unix.gettimeofday () in
  let _, p = run ~now:(now +. (8. *. day)) c c.host in
  Alcotest.(check int) "nothing settles" 0 (List.length p.settled);
  (match p.needs_phrase with
  | [ a ] -> Alcotest.(check string) "the join ask waits" key a.key
  | _ -> Alcotest.fail "the lapsed join ask waits on the phrase");
  Alcotest.(check bool)
    "the ask stays open" true
    ((Option.get (Asks.find c.host.node.log key)).answer = None);
  Alcotest.(check bool)
    "nothing is revoked" false
    (List.exists
       (fun (r : Fake_relay.t) ->
         match Fold.find (Fake_relay.fold r) c.roman.identity with
         | Some k -> k.revoked_by <> None
         | None -> false)
       c.relays);
  let leads (w : Daily_digest.written) =
    let email = email_of c w.digest in
    match sections_of email with
    | "Waiting on your recovery phrase" :: _ ->
        Alcotest.(check bool)
          "it names the command" true
          (Astring_contains.contains
             (Yojson.Safe.to_string email)
             ("digestif asks answer " ^ key ^ " revoke"))
    | titles ->
        Alcotest.failf "the digest leads with %s" (String.concat ", " titles)
  in
  leads (Option.get (ok p.digest));
  let _, p = run ~now:(now +. (9. *. day)) c c.host in
  let w = Option.get (ok p.digest) in
  Alcotest.(check int) "the ask is not appended twice" 0 (List.length w.asks);
  leads w

let phone_pairing () =
  let c = make_circle () in
  let phone = Crypto.generate_signing_key () in
  let phone_x_priv = Mail_crypto.X25519.generate () in
  let phone_xwing =
    Result.get_ok (Crypto.hybrid_key_of_secret (Crypto.random 32))
  in
  let code =
    Phone.pairing_code ~xwing:phone_xwing.hybrid_public ~ed25519:phone.pub
      ~x25519:(Mail_crypto.X25519.public phone_x_priv)
  in
  (match Phones.add c.host.node ~phrase:c.roman.phrase ~code with
  | Error (Phones.Recovery_phrase _) -> ()
  | _ -> Alcotest.fail "another member's phrase is refused, naming the phrase");
  (match Phones.add c.host.node ~phrase:c.host.phrase ~code:(code ^ "x") with
  | Error (Phones.Pairing_code _) -> ()
  | _ -> Alcotest.fail "a code whose check does not match names the code");
  let _, key =
    ok
      (Result.map_error Phones.error_message
         (Phones.add c.host.node ~phrase:c.host.phrase ~code))
  in
  ignore (ok (Sync.sync ~transport:c.net c.host.node));
  let k = Option.get (Fold.find (Fake_relay.fold (relay c mailing)) key) in
  Alcotest.(check string) "a device of the member" c.host.identity k.identity;
  Alcotest.(check string) "role" "device" (Bodies.role_to_string k.role);
  let row =
    List.find
      (fun (r : Log.row) ->
        match r.signed.body with
        | Some b ->
            Bodies.parse_device b
            |> Result.map (fun (d : Bodies.device) -> d.key = key)
            = Ok true
        | None -> false)
      (Log.of_kind c.host.node.log "device")
  in
  let secret, identity, relays, hybrid =
    ok
      (Phone.open_enrollment ~phone_xwing ~phone_x25519_priv:phone_x_priv
         (Option.get row.signed.body))
  in
  let enc = ok (Node.encryption_key c.host.node) in
  Alcotest.(check string) "the member's encryption key" enc.secret secret;
  Alcotest.(check (option string))
    "the member's hybrid key, to a p2 phone"
    (Option.map (fun (h : Crypto.hybrid_key) -> h.hybrid_secret) enc.hybrid)
    hybrid;
  Alcotest.(check bool) "the node holds one" true (enc.hybrid <> None);
  Alcotest.(check string) "identity" c.host.identity identity;
  Alcotest.(check (list string)) "relays" [ mailing; "https://b.test" ] relays

(* A release-key revocation posted on the circle (docs/protocol.md, release_revocation) reaches a
   running node's update state through its daily pass, with no release channel involved. *)
module U = Digestif_update

let release_secret n =
  Crypto.signing_key_of_seed_exn (String.make 32 (Char.chr n))

let signer_a = release_secret 1
let signer_b = release_secret 2
let outsider = release_secret 5

let release_revocation ~by target =
  let bytes =
    Yojson.Safe.to_string
      (`Assoc
         [
           ("format", `String "digestif-revocation-v0");
           ("key", `String (Keys.public target));
           ("reason", `String "leaked");
           ("revoked_at", `String "2026-10-29T00:00:00.000Z");
         ])
  in
  let doc = ok (U.Release.revocation_of_string bytes) in
  let signatures =
    List.fold_left
      (fun sigs secret ->
        U.Release.add_signature ~domain:U.Release.revocation_domain ~secret
          bytes sigs)
      [] by
  in
  U.Circle_revocation.to_body { bytes; doc; signatures }

(* The member's node trusts the two test signers rather than the shipped set. *)
let trust_test_signers (m : member) =
  U.State.save
    (U.Schedule.state_path m.dir)
    {
      (U.State.initial ()) with
      trust =
        {
          signers =
            [
              { name = "A"; key = Keys.public signer_a };
              { name = "B"; key = Keys.public signer_b };
            ];
          revoked = [];
        };
    }

let revoked_in (m : member) =
  (ok (U.State.load (U.Schedule.state_path m.dir))).trust.revoked

let circle_revocation_halts_a_running_node () =
  let c = make_circle () in
  trust_test_signers c.host;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"release_revocation"
          (release_revocation ~by:[ signer_a ] signer_b)));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  Alcotest.(check (list string))
    "the pass reports the newly revoked key"
    [ Keys.public signer_b ]
    (ok p.release_revocations);
  Alcotest.(check (list string))
    "and the update state keeps it"
    [ Keys.public signer_b ]
    (revoked_in c.host);
  let _, again = run c c.host in
  Alcotest.(check (list string))
    "a later pass revokes nothing new" []
    (ok again.release_revocations);
  Alcotest.(check (list string))
    "and the state is unchanged"
    [ Keys.public signer_b ]
    (revoked_in c.host)

let circle_revocation_by_an_outsider_is_a_fault () =
  let c = make_circle () in
  trust_test_signers c.host;
  let hash, _ =
    ok
      (Node.write c.roman.node ~kind:"release_revocation"
         (release_revocation ~by:[ outsider ] signer_b))
  in
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  Alcotest.(check (list string))
    "nothing is revoked" [] (ok p.release_revocations);
  Alcotest.(check (list string)) "state untouched" [] (revoked_in c.host);
  Alcotest.(check bool)
    "the member is shown a fault naming the message" true
    (List.exists
       (fun (f : Log.fault) ->
         f.kind = "release_revocation"
         && String.length f.detail >= String.length hash
         && String.sub f.detail 0 (String.length hash) = hash)
       (Log.open_faults c.host.node.log))

let circle_revocation_needs_both_fields () =
  let c = make_circle () in
  trust_test_signers c.host;
  let hash, _ =
    ok
      (Node.write c.roman.node ~kind:"release_revocation"
         (`Assoc [ ("document", `String "x") ]))
  in
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  Alcotest.(check (list string))
    "nothing is revoked" [] (ok p.release_revocations);
  Alcotest.(check bool)
    "the fold rejects it" true
    (List.mem_assoc hash (Node.fold c.host.node).rejected)

(* A signer-set change on the circle (docs/protocol.md, signer_set): the daily pass adopts it into
   the update state when every current and every new key signed it, and posts a change the node
   holds that the circle lacks. *)
let signer_c = release_secret 3

let signer_set_doc keys =
  Yojson.Safe.to_string
    (`Assoc
       [
         ("format", `String "digestif-signers-v0");
         ("created_at", `String "2026-11-14T15:00:00.000Z");
         ( "signers",
           `List
             (List.map
                (fun (name, k) ->
                  `Assoc
                    [ ("name", `String name); ("key", `String (Keys.public k)) ])
                keys) );
       ])

let signer_set ~by keys : U.Release.signer_set U.Release.signed =
  let bytes = signer_set_doc keys in
  {
    bytes;
    doc = ok (U.Release.signer_set_of_string bytes);
    signatures =
      List.fold_left
        (fun sigs secret ->
          U.Release.add_signature ~domain:U.Release.signer_set_domain ~secret
            bytes sigs)
        [] by;
  }

let signers_in (m : member) =
  List.map
    (fun (s : U.Release.signer) -> s.name)
    (ok (U.State.load (U.Schedule.state_path m.dir))).trust.signers

let three = [ ("A", signer_a); ("B", signer_b); ("C", signer_c) ]

let circle_signer_set_is_adopted () =
  let c = make_circle () in
  trust_test_signers c.host;
  ignore
    (ok
       (Node.write c.roman.node ~kind:"signer_set"
          (U.Circle_signer_set.to_body
             (signer_set ~by:[ signer_a; signer_b; signer_c ] three))));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  let adopted, posted = ok p.signer_sets in
  Alcotest.(check int) "the pass adopts the promotion" 1 (List.length adopted);
  Alcotest.(check (list string))
    "posts nothing the circle already carries" [] posted;
  Alcotest.(check (list string))
    "the update state holds the new set" [ "A"; "B"; "C" ] (signers_in c.host);
  let _, again = run c c.host in
  Alcotest.(check int)
    "a later pass adopts nothing new" 0
    (List.length (fst (ok again.signer_sets)))

(* DIG-265: a circle founded on its own names its admins in its root, and they judge its approvals
   and admissions. Its signer_set changes their set and never the release signer set in the update
   state, and nothing of the release set is posted into it. *)
let own_admins_judge_their_circle () =
  let m = member () in
  trust_test_signers m;
  let root, _ =
    ok
      (Node.write m.node ~kind:"circle"
         (Bodies.circle_json
            ~admins:
              [
                {
                  Approval.name = "Founder";
                  key = Keys.public signer_c;
                  identity = None;
                };
              ]
            ~host:m.identity ~name:"Auto dealership roll-up" ~guests:[]
            ~relays:[ mailing ] ()))
  in
  Node.set_root m.node root;
  let state_path = U.Schedule.state_path m.dir in
  let names (t : U.Policy.trust) =
    List.map (fun (s : U.Release.signer) -> s.name) t.signers
  in
  Alcotest.(check (list string))
    "the root's admins judge the circle, not the release signers" [ "Founder" ]
    (names (ok (U.Circle_admins.trust ~state_path m.node)));
  let promotion = [ ("Founder", signer_c); ("A", signer_a) ] in
  ignore
    (ok
       (Node.write m.node ~kind:"signer_set"
          (U.Circle_signer_set.to_body
             (signer_set ~by:[ signer_c; signer_a ] promotion))));
  Alcotest.(check (list string))
    "the circle's own signer_set promotes its second admin" [ "Founder"; "A" ]
    (names (ok (U.Circle_admins.trust ~state_path m.node)));
  let fold = Node.fold m.node in
  Alcotest.(check int)
    "nothing reaches the update state" 0
    (List.length (ok (U.Circle_signer_set.from_circle ~state_path m.node fold)));
  Alcotest.(check (list string))
    "the release signer set is untouched" [ "A"; "B" ] (signers_in m);
  Alcotest.(check int)
    "no release signer-set change is posted into the circle" 0
    (List.length
       (ok (U.Circle_signer_set.post_missing ~state_path m.node fold)))

let circle_signer_set_needs_every_key () =
  let c = make_circle () in
  trust_test_signers c.host;
  let hash, _ =
    ok
      (Node.write c.roman.node ~kind:"signer_set"
         (U.Circle_signer_set.to_body
            (signer_set ~by:[ signer_a; signer_c ] three)))
  in
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  Alcotest.(check int)
    "nothing is adopted" 0
    (List.length (fst (ok p.signer_sets)));
  Alcotest.(check (list string))
    "the set stays" [ "A"; "B" ] (signers_in c.host);
  Alcotest.(check bool)
    "the member is shown a fault naming the message" true
    (List.exists
       (fun (f : Log.fault) ->
         f.kind = "signer_set"
         && String.length f.detail >= String.length hash
         && String.sub f.detail 0 (String.length hash) = hash)
       (Log.open_faults c.host.node.log))

let held_signer_set_is_posted () =
  let c = make_circle () in
  trust_test_signers c.host;
  let path = U.Schedule.state_path c.host.dir in
  let st = ok (U.State.load path) in
  let change = signer_set ~by:[ signer_a; signer_b; signer_c ] three in
  let st, _ = U.State.adopt_sets st ~revocations:[] [ change ] in
  U.State.save path st;
  let _, p = run c c.host in
  Alcotest.(check int)
    "a change adopted from the channel is posted to the circle" 1
    (List.length (snd (ok p.signer_sets)));
  Alcotest.(check int)
    "and the circle then carries it" 1
    (List.length
       (U.Circle_signer_set.on_circle c.host.node (Node.fold c.host.node)));
  let _, again = run c c.host in
  Alcotest.(check (list string)) "posted once" [] (snd (ok again.signer_sets))

let removal_lifts_the_halt () =
  let c = make_circle () in
  let path = U.Schedule.state_path c.host.dir in
  U.State.save path
    {
      (U.State.initial ()) with
      trust =
        {
          signers =
            List.map
              (fun (name, k) : U.Release.signer ->
                { name; key = Keys.public k })
              three;
          revoked = [];
        };
    };
  ignore
    (ok
       (Node.write c.roman.node ~kind:"release_revocation"
          (release_revocation ~by:[ signer_a ] signer_b)));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _ = run c c.host in
  Alcotest.(check (list string))
    "the revocation halts admissions" [ "B" ]
    (List.map
       (fun (s : U.Release.signer) -> s.name)
       (U.Signer_halt.of_state_path path));
  ignore
    (ok
       (Node.write c.roman.node ~kind:"signer_set"
          (U.Circle_signer_set.to_body
             (signer_set
                ~by:[ signer_a; signer_b; signer_c ]
                [ ("A", signer_a); ("C", signer_c) ]))));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _ = run c c.host in
  Alcotest.(check (list string))
    "the removal is adopted" [ "A"; "C" ] (signers_in c.host);
  Alcotest.(check int)
    "and the halt lifts" 0
    (List.length (U.Signer_halt.of_state_path path))

(* A recall posted on the circle (docs/protocol.md, release_recall) reaches a running node's next
   update pass through its daily pass, with no release channel involved. *)
let circle_recall_reaches_the_update_pass () =
  let c = make_circle () in
  let bytes =
    U.Release.recall_to_string
      {
        recalled_version = ok (U.Version.of_string "0.1.7");
        reason = "it loses mail";
        recalled_at = "2026-11-01T00:00:00.000Z";
      }
  in
  let doc = ok (U.Release.recall_of_string bytes) in
  let signatures =
    U.Release.add_signature ~domain:U.Release.recall_domain ~secret:signer_a
      bytes []
  in
  ignore
    (ok
       (Node.write c.roman.node ~kind:"release_recall"
          (U.Circle_recall.to_body { bytes; doc; signatures })));
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  match p.release_recalls with
  | [ r ] ->
      Alcotest.(check string) "the document's exact bytes" bytes r.bytes;
      Alcotest.(check int) "its signature" 1 (List.length r.signatures)
  | l -> Alcotest.failf "expected one recall, got %d" (List.length l)

(* A relay release announced by [author] on the circle, signed by [by]. *)
let announce_relay_release (author : member) ~by version =
  let doc : U.Release.relay_manifest =
    {
      relay_version = ok (U.Version.of_string version);
      relay_published_at = "2026-11-12T18:00:00.000Z";
      relay_notes = "";
      bundle =
        {
          bundle_url = "https://example.test/digestif-relay.tar.gz";
          bundle_sha256 = Keys.hash_of_bytes version;
          bundle_size = 1;
        };
      migrations =
        [
          {
            migration = "0001_init.sql";
            migration_sha256 = Keys.hash_of_bytes "init";
          };
        ];
      compatible_with = ok (U.Version.of_string version);
    }
  in
  let bytes = U.Release.relay_manifest_to_string doc in
  let signatures =
    List.fold_left
      (fun sigs secret ->
        U.Release.add_signature ~domain:U.Release.relay_release_domain ~secret
          bytes sigs)
      [] by
  in
  fst
    (ok
       (Node.write author.node ~kind:"relay_release"
          (U.Circle_relay_release.to_body { bytes; doc; signatures })))

(* A relay release announced on the circle (docs/protocol.md, relay_release) is folded on the next
   daily pass against the node's own signer set: both signers' announcement counts, and one short of
   a signer is a fault the member is shown. *)
let circle_relay_release_is_folded () =
  let c = make_circle () in
  trust_test_signers c.host;
  let announce ~by version =
    let doc : U.Release.relay_manifest =
      {
        relay_version = ok (U.Version.of_string version);
        relay_published_at = "2026-11-12T18:00:00.000Z";
        relay_notes = "";
        bundle =
          {
            bundle_url = "https://example.test/digestif-relay.tar.gz";
            bundle_sha256 = Keys.hash_of_bytes version;
            bundle_size = 1;
          };
        migrations =
          [
            {
              migration = "0001_init.sql";
              migration_sha256 = Keys.hash_of_bytes "init";
            };
          ];
        compatible_with = ok (U.Version.of_string version);
      }
    in
    let bytes = U.Release.relay_manifest_to_string doc in
    let signatures =
      List.fold_left
        (fun sigs secret ->
          U.Release.add_signature ~domain:U.Release.relay_release_domain ~secret
            bytes sigs)
        [] by
    in
    fst
      (ok
         (Node.write c.roman.node ~kind:"relay_release"
            (U.Circle_relay_release.to_body { bytes; doc; signatures })))
  in
  ignore (announce ~by:[ signer_a; signer_b ] "0.2.0");
  let short = announce ~by:[ signer_a ] "0.3.0" in
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  let _, p = run c c.host in
  let t = ok p.relay_releases in
  Alcotest.(check (option string))
    "the newest relay release both signed" (Some "0.2.0")
    (Option.map
       (fun (r : U.Release.relay_manifest U.Release.signed) ->
         U.Version.to_string r.doc.relay_version)
       t.newest);
  Alcotest.(check bool)
    "the one short of a signer is a fault naming it" true
    (List.exists
       (fun (f : Log.fault) ->
         f.kind = "relay_release"
         && String.starts_with ~prefix:(short ^ " relay release 0.3.0") f.detail)
       (Log.open_faults c.host.node.log))

(* docs/releases.md, A relay left behind is named. *)
module Lag = Digestif_relay_deploy.Lag

(* Each record runs past the last one's re-read window, as syncs hours apart would. *)
let lag_clock = ref (Unix.gettimeofday ())

let sync_and_record ?now c (m : member) =
  let r = ok (Sync.sync ~transport:c.net m.node) in
  let now =
    match now with
    | Some n -> n
    | None ->
        lag_clock := !lag_clock +. Lag.reread +. 1.;
        !lag_clock
  in
  Lag.record ~transport:c.net ~now m.node r

let lag_texts ?(is_signer = false) (m : member) ~days =
  let now = Unix.gettimeofday () +. (days *. 86400.) in
  Lag.digest_lines ~is_signer:(fun () -> is_signer) m.node ~now

let tell_all = List.iter (fun (l : Digestif_relay_deploy.Line.t) -> l.tell ())
let texts = List.map (fun (l : Digestif_relay_deploy.Line.t) -> l.text)

(* Every sync records what each relay reports on GET /v0/circle, and none when it reports none. *)
let relay_versions_are_recorded () =
  let c = make_circle () in
  (relay c "https://b.test").relay_version <- Some "0.2.0";
  sync_and_record c c.host;
  Alcotest.(check (option (option string)))
    "the version b reports" (Some (Some "0.2.0"))
    (Lag.reported c.host.node.log "https://b.test");
  Alcotest.(check (option (option string)))
    "a reports none" (Some None)
    (Lag.reported c.host.node.log mailing);
  (relay c "https://b.test").down <- true;
  sync_and_record c c.host;
  Alcotest.(check (option (option string)))
    "a relay this sync could not read keeps what it reported"
    (Some (Some "0.2.0"))
    (Lag.reported c.host.node.log "https://b.test");
  (* A version read within the re-read window is not asked for again. *)
  (relay c "https://b.test").down <- false;
  (relay c "https://b.test").relay_version <- Some "0.3.0";
  let now = Unix.gettimeofday () in
  sync_and_record ~now c c.host;
  Alcotest.(check (option (option string)))
    "a version read in the window is not read again" (Some (Some "0.2.0"))
    (Lag.reported c.host.node.log "https://b.test");
  sync_and_record ~now:(now +. Lag.reread +. 1.) c c.host;
  Alcotest.(check (option (option string)))
    "past it the relay is asked again" (Some (Some "0.3.0"))
    (Lag.reported c.host.node.log "https://b.test")

(* DIG-697: an answer link is a sealed pick, about 1.6 KB shorter per recipient named by digest, so
   a digest of fifty open asks carries more Inbox entries once every relay finds a digest; the cut
   (Daily_digest.fit) finds the most that fit rather than halving past them. *)
let digest_naming_carries_more_answer_links () =
  let carried version =
    let c = make_circle () in
    ready c;
    List.iter (fun (r : Fake_relay.t) -> r.relay_version <- version) c.relays;
    sync_and_record ~now:(Unix.gettimeofday () +. (2. *. Lag.reread)) c c.host;
    for i = 1 to 50 do
      queue c (ask (Printf.sprintf "Introduce Phong to Andrey, number %d?" i))
    done;
    let w =
      Option.get
        (ok (Daily_digest.write c.host.node ~now:(Unix.gettimeofday ())))
    in
    let row =
      List.find
        (fun (r : Log.row) -> r.hash = w.digest)
        (Log.of_kind c.host.node.log "digest")
    in
    Alcotest.(check bool)
      "the digest fits one append" true
      (Node.encoded_bytes row.signed <= Digest.max_bytes);
    List.length w.asks
  in
  let by_key = carried None in
  let by_digest = carried (Some Seal_naming.first_relay) in
  Alcotest.(check bool)
    (Printf.sprintf "by digest (%d entries) carries more than by key (%d)"
       by_digest by_key)
    true (by_digest > by_key)

(* DIG-746: past the entries whose answer links fit, a digest carries each further open ask as its
   page on the member's machine alone, up to the Inbox cap, and the asks behind those entries stay
   open: no link of theirs went out. *)
let digest_links_the_rest_to_their_page () =
  let c = make_circle () in
  ready c;
  for i = 1 to 50 do
    queue c (ask (Printf.sprintf "Introduce Phong to Andrey, number %d?" i))
  done;
  let base = "http://127.0.0.1:7070/inbox/" in
  let member_key =
    ok (Seal.published_of_key (ok (Node.encryption_key c.host.node)))
  in
  let machine ~now : Daily_digest.machine =
    {
      paused = false;
      lines = [];
      inbox = Daily_digest.asks_inbox c.host.node ~now ~member_key;
      agent_did = [];
      message = None;
      page = Some (fun id -> base ^ id);
      told = ignore;
    }
  in
  let _, p = ok (Daily.run ~transport:c.net ~machine c.host.node) in
  let w = Option.get (ok p.digest) in
  let row =
    List.find
      (fun (r : Log.row) -> r.hash = w.digest)
      (Log.of_kind c.host.node.log "digest")
  in
  Alcotest.(check bool)
    "the digest fits one append" true
    (Node.encoded_bytes row.signed <= Digest.max_bytes);
  let entries =
    match ok (Seal.member "inbox" (email_of c w.digest)) with
    | `List l -> l
    | _ -> Alcotest.fail "inbox"
  in
  let has k e = match e with `Assoc kv -> List.mem_assoc k kv | _ -> false in
  let linked = List.filter (has "options") entries in
  let paged = List.filter (has "page") entries in
  Alcotest.(check int)
    "the Inbox lists as many entries as its cap" Daily_digest.max_inbox_entries
    (List.length entries);
  Alcotest.(check bool)
    (Printf.sprintf "more entries (%d) than carry links (%d)"
       (List.length entries) (List.length linked))
    true
    (List.length linked > 0 && List.length linked < List.length entries);
  Alcotest.(check int)
    "every other entry is its page" (List.length entries)
    (List.length linked + List.length paged);
  List.iter
    (fun e ->
      let item = ok (Seal.string_member "item" e) in
      let page = ok (Seal.member "page" e) in
      Alcotest.(check string)
        "a linkless entry points at its page" (base ^ item)
        (ok (Seal.string_member "url" page)))
    paged;
  Alcotest.(check int)
    "the digest carries the linked asks alone" (List.length linked)
    (List.length w.asks);
  let paged_items =
    List.map (fun e -> ok (Seal.string_member "item" e)) paged
  in
  List.iter
    (fun (a : Asks.t) ->
      match a.envelope with
      | Some h when List.mem h paged_items ->
          Alcotest.(check (option string))
            "the ask behind a linkless entry stays open" None a.answer;
          Alcotest.(check bool)
            "nor is it recorded as carried" false (List.mem h w.asks)
      | _ -> ())
    (Asks.list c.host.node.log);
  Alcotest.(check int)
    "every linkless entry is an open ask" (List.length paged)
    (List.length
       (List.filter
          (fun (a : Asks.t) ->
            match a.envelope with
            | Some h -> List.mem h paged_items && a.answer = None
            | None -> false)
          (Asks.list c.host.node.log)))

(* DIG-697: the node names each X-Wing recipient by its key's digest once every relay it syncs with
   reports a relay release whose Worker and phone app find one (Seal_naming.first_relay), and by the
   key until then: the digest, its mail request and the node's choice for an ask alike. The mailing
   relay opens either and mails the digest. *)
let recipient_names (sealed : Yojson.Safe.t) =
  match ok (Seal.member "recipients" sealed) with
  | `List l -> List.map (fun e -> ok (Seal.string_member "key" e)) l
  | _ -> Alcotest.fail "recipients is not a list"

let named_by prefix sealed =
  List.for_all (String.starts_with ~prefix) (recipient_names sealed)

let writers_name_by_digest_once_every_relay_finds_it () =
  let check_naming what named = Alcotest.(check bool) what true named in
  let written c =
    let w =
      Option.get
        (ok (Daily_digest.write c.host.node ~now:(Unix.gettimeofday ())))
    in
    let digest =
      match
        List.find_opt
          (fun (r : Log.row) -> r.hash = w.digest)
          (Log.of_kind c.host.node.log "digest")
      with
      | Some { signed = { body = Some b; _ }; _ } -> ok (Seal.member "sealed" b)
      | _ -> Alcotest.fail "the digest is stored"
    in
    let request =
      match
        List.find_opt
          (fun (r : Store.mail_request) -> r.digest = w.digest)
          (Store.mail_requests c.host.node.log)
      with
      | Some r -> ok (Seal.member "sealed" r.request)
      | None -> Alcotest.fail "the mail request is kept"
    in
    let item =
      match Log.of_kind c.host.node.log "item" with
      | { signed = { body = Some b; _ }; _ } :: _ -> ok (Seal.member "sealed" b)
      | _ -> Alcotest.fail "the ask is appended as a choice"
    in
    (digest, request, item)
  in
  let set c v =
    List.iter (fun (r : Fake_relay.t) -> r.relay_version <- v) c.relays;
    sync_and_record ~now:(Unix.gettimeofday () +. (2. *. Lag.reread)) c c.host
  in
  (* A relay before the release that finds a digest: every entry is named by its key. *)
  let c = make_circle () in
  ready c;
  set c (Some "0.2.7");
  Alcotest.(check bool)
    "named by key while a relay is older" true
    (Seal_naming.of_log c.host.node.log = Seal.By_key);
  queue c (ask "Lunch?");
  let digest, request, item = written c in
  check_naming "the digest names its recipients by key"
    (named_by "xwing:" digest);
  check_naming "the mail request names the relay by key"
    (named_by "xwing:" request);
  check_naming "the choice names the member by key" (named_by "xwing:" item);
  (* Every relay at the release that finds a digest: every entry is named by its digest. *)
  let c = make_circle () in
  ready c;
  set c (Some Seal_naming.first_relay);
  Alcotest.(check bool)
    "named by digest once every relay finds it" true
    (Seal_naming.of_log c.host.node.log = Seal.By_digest);
  queue c (ask "Lunch?");
  let digest, request, item = written c in
  check_naming "the digest names its recipients by digest"
    (named_by "xwing-sha256:" digest);
  check_naming "the mail request names the relay by digest"
    (named_by "xwing-sha256:" request);
  check_naming "the choice names the member by digest"
    (named_by "xwing-sha256:" item);
  let _, p = run c c.host in
  Alcotest.(check bool)
    "the mailing relay opens it and mails the digest" true
    (List.exists (fun (s : Daily_digest.sent) -> s.result = Ok Sent) p.sent);
  (* One relay reporting none holds every writer at the key. *)
  (relay c "https://b.test").relay_version <- None;
  sync_and_record ~now:(Unix.gettimeofday () +. (4. *. Lag.reread)) c c.host;
  Alcotest.(check bool)
    "a relay that reports no version holds the key" true
    (Seal_naming.of_log c.host.node.log = Seal.By_key)

(* The host posted a.test's relay message, so the host operates it: 2 days behind names it in the
   host's digest, once per release; b.test, whose operator the circle does not name, reaches only a
   release signer's digest, after 7 days. *)
let lag_lines () =
  let c = make_circle () in
  trust_test_signers c.host;
  List.iter (fun (r : Fake_relay.t) -> r.relay_version <- Some "0.1.0") c.relays;
  ignore (announce_relay_release c.roman ~by:[ signer_a; signer_b ] "0.2.0");
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  sync_and_record c c.host;
  Alcotest.(check (list string))
    "a day behind names nothing" []
    (texts (lag_texts c.host ~days:1.));
  let two = lag_texts c.host ~days:2.1 in
  Alcotest.(check (list string))
    "2 days behind names the operator's own relay"
    [
      "Your relay a.test is behind: it runs 0.1.0 and the newest relay release \
       is 0.2.0, announced 2 days ago. Run digestif relay status on your \
       machine to see why.";
    ]
    (texts two);
  tell_all two;
  Alcotest.(check (list string))
    "told once per release" []
    (texts (lag_texts c.host ~days:3.));
  Alcotest.(check (list string))
    "no signer line on a node that is not one" []
    (texts (lag_texts c.host ~days:8.));
  let seven = lag_texts ~is_signer:true c.host ~days:8. in
  Alcotest.(check (list string))
    "7 days behind names the other relay to a signer"
    [
      "The relay b.test, whose operator the circle does not name, is behind: \
       it runs 0.1.0 and the newest relay release is 0.2.0, announced 8 days \
       ago.";
    ]
    (texts seven);
  tell_all seven;
  Alcotest.(check (list string))
    "the signer line is told once too" []
    (texts (lag_texts ~is_signer:true c.host ~days:9.));
  Alcotest.(check (list string))
    "the roman node operates nothing and is no signer" []
    (texts (lag_texts c.roman ~days:9.));
  (relay c mailing).relay_version <- None;
  ignore (announce_relay_release c.roman ~by:[ signer_a; signer_b ] "0.3.0");
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  sync_and_record c c.host;
  Alcotest.(check (list string))
    "a newer release that leaves it behind names it again"
    [
      "Your relay a.test is behind: it reports no relay version and the newest \
       relay release is 0.3.0, announced 2 days ago. Run digestif relay status \
       on your machine to see why.";
    ]
    (texts (lag_texts c.host ~days:2.1));
  (relay c mailing).relay_version <- Some "0.3.0";
  sync_and_record c c.host;
  Alcotest.(check (list string))
    "a current relay is not behind" []
    (texts (lag_texts c.host ~days:2.1))

(* A relay reporting a version no counting announcement carries is a fault while it does. *)
let relay_ahead_is_a_fault () =
  let c = make_circle () in
  trust_test_signers c.host;
  ignore (announce_relay_release c.roman ~by:[ signer_a; signer_b ] "0.2.0");
  ignore (ok (Sync.sync ~transport:c.net c.roman.node));
  (relay c "https://b.test").relay_version <- Some "0.9.0";
  sync_and_record c c.host;
  let open_ () =
    List.filter
      (fun (f : Log.fault) -> f.kind = "relay_version")
      (Log.open_faults c.host.node.log)
  in
  Alcotest.(check (list string))
    "the fault names the relay and its version"
    [
      "https://b.test reports relay version 0.9.0, which no relay release this \
       node counts announced";
    ]
    (List.map (fun (f : Log.fault) -> f.detail) (open_ ()));
  (relay c "https://b.test").relay_version <- Some "0.2.0";
  sync_and_record c c.host;
  Alcotest.(check int)
    "resolved once it reports a counted one" 0
    (List.length (open_ ()))

let () =
  (* Hermetic: nothing reads the machine's own ~/.config/digestif/signer.json, whose release key
     would make the test node an admin (Signer_halt.own_key). *)
  Unix.putenv "XDG_CONFIG_HOME" (Filename.temp_dir "digestif-test-config" "");
  Ci_alcotest.run "digestif-daily"
    [
      ( "release revocation",
        [
          Alcotest.test_case "halts a running node" `Quick
            circle_revocation_halts_a_running_node;
          Alcotest.test_case "an outsider's is a fault" `Quick
            circle_revocation_by_an_outsider_is_a_fault;
          Alcotest.test_case "needs both fields" `Quick
            circle_revocation_needs_both_fields;
          Alcotest.test_case "a recall reaches the update pass" `Quick
            circle_recall_reaches_the_update_pass;
          Alcotest.test_case "a relay release is folded" `Quick
            circle_relay_release_is_folded;
        ] );
      ( "signer set",
        [
          Alcotest.test_case "a circle's change is adopted" `Quick
            circle_signer_set_is_adopted;
          Alcotest.test_case "every key signs it" `Quick
            circle_signer_set_needs_every_key;
          Alcotest.test_case "a circle's own admins judge it" `Quick
            own_admins_judge_their_circle;
          Alcotest.test_case "a held change is posted" `Quick
            held_signer_set_is_posted;
          Alcotest.test_case "a removal lifts the halt" `Quick
            removal_lifts_the_halt;
        ] );
      ( "relay lag",
        [
          Alcotest.test_case "relay versions are recorded" `Quick
            relay_versions_are_recorded;
          Alcotest.test_case "the 2-day and 7-day lines" `Quick lag_lines;
          Alcotest.test_case "a relay ahead is a fault" `Quick
            relay_ahead_is_a_fault;
          Alcotest.test_case "writers name by digest once every relay finds it"
            `Quick writers_name_by_digest_once_every_relay_finds_it;
        ] );
      ( "mail key",
        [
          Alcotest.test_case "admitted once the device is" `Quick
            mail_key_admission;
          Alcotest.test_case "sequence counter" `Quick mail_seq_counter;
        ] );
      ( "digest",
        [
          Alcotest.test_case "end to end" `Quick digest_end_to_end;
          Alcotest.test_case "no hybrid key mails the command once" `Quick
            stopped_mail_tells_the_member_once;
          Alcotest.test_case "a relay with no hybrid key is named" `Quick
            stopped_mail_names_the_relay;
          Alcotest.test_case "a second relay stop is its own" `Quick
            a_second_relay_stop_is_its_own;
          Alcotest.test_case "a relay's hybrid key is republished" `Quick
            hybrid_relay_republished;
          Alcotest.test_case "a note's line is its content" `Quick
            digest_note_lines;
          Alcotest.test_case "a status note's line is its words" `Quick
            digest_status_note_line;
          Alcotest.test_case "a waiting note is one thread with its note" `Quick
            digest_threads_waiting_note;
          Alcotest.test_case "a note that waited says so on a later day" `Quick
            digest_threads_waiting_note_across_days;
          Alcotest.test_case "a line is cut by characters" `Quick
            digest_line_clip;
          Alcotest.test_case "fits one append" `Quick digest_fits_one_append;
          Alcotest.test_case "naming by digest carries more answer links" `Quick
            digest_naming_carries_more_answer_links;
          Alcotest.test_case "the rest link to their page" `Quick
            digest_links_the_rest_to_their_page;
          Alcotest.test_case "a refused digest is written again" `Quick
            refused_digest_is_written_again;
          Alcotest.test_case "mail waits for the relay" `Quick
            mail_waits_for_the_relay;
          Alcotest.test_case "a refused mail request expires" `Quick
            refused_mail_expires;
          Alcotest.test_case "mail follows a re-signed digest" `Quick
            mail_follows_a_resigned_digest;
          Alcotest.test_case "an answer follows a re-signed ask" `Quick
            answer_follows_a_resigned_ask;
          Alcotest.test_case "updates section" `Quick updates_section;
          Alcotest.test_case "on your machine" `Quick on_your_machine;
          Alcotest.test_case "lapse" `Quick lapse;
          Alcotest.test_case "quiet hours" `Quick quiet_hours;
          Alcotest.test_case "waits for quiet hours" `Quick
            digest_waits_for_quiet_hours;
          Alcotest.test_case "an ask mailed at once" `Quick ask_now;
        ] );
      ( "join ask",
        [
          Alcotest.test_case "a decision revokes" `Quick join_answer_revokes;
          Alcotest.test_case "a lapse past the window waits" `Quick
            join_lapse_past_window;
          Alcotest.test_case "a lapse revokes on every relay" `Quick
            join_lapse_revokes_everywhere;
          Alcotest.test_case "a lapse past the window leads the digest" `Quick
            join_lapse_leads_digest;
        ] );
      ("phone", [ Alcotest.test_case "pairing" `Quick phone_pairing ]);
    ]
