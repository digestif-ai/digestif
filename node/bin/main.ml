(* The digestif binary: keys, the log, sync and the service. It holds no intelligence; behaviors
   are spawned programs that read and write through these commands. *)

open Digestif_core
open Digestif_daily
open Cmdliner
module K = Ai_digestif_digestif_relay.Kind
module Gen = Ai_digestif_digestif_node

let die fmt =
  Printf.ksprintf
    (fun s ->
      prerr_endline ("digestif: " ^ s);
      exit 1)
    fmt

let ok_or_die = function Ok v -> v | Error e -> die "%s" e
let print_json j = print_endline (Yojson.Safe.pretty_to_string j)

let data_dir_arg =
  let doc =
    "The node's data directory. Defaults to \\$DIGESTIF_HOME, else the \
     platform's application data directory."
  in
  Arg.(value & opt (some string) None & info [ "data-dir" ] ~docv:"DIR" ~doc)

let circle_arg =
  let doc =
    "The circle whose node to act on: its id, the name of its directory under \
     ~/digestif (\\$DIGESTIF_CIRCLES overrides the parent). digestif circle \
     list names each. Instead of --data-dir."
  in
  (* codegen-lint-ignore: CLI flag name --circle, not an envelope kind *)
  Arg.(value & opt (some string) None & info [ "circle" ] ~docv:"ID" ~doc)

(* The data directory a command acts on: --data-dir, else the circle --circle names (docs/design.md,
   Circles), else None for the default. [create] lets an id that names nothing yet be the directory
   a new node is set up in. *)
let resolve_data_dir ~create dir circle =
  match (dir, circle) with
  | Some _, Some _ -> die "give --data-dir or --circle, not both"
  | Some d, None -> Some d
  | None, Some id -> Some (ok_or_die (Circles.dir ~create id))
  | None, None -> None

let data_dir =
  Term.(const (resolve_data_dir ~create:false) $ data_dir_arg $ circle_arg)

(* For the commands that set a node up: init and join. *)
let data_dir_new =
  Term.(const (resolve_data_dir ~create:true) $ data_dir_arg $ circle_arg)

let with_node dir f =
  let node = Node.open_ (Option.value dir ~default:(Node.default_dir ())) in
  Fun.protect ~finally:(fun () -> Node.close node) (fun () -> f node)

(* The phrase comes from stdin, so it never sits in an argv or a shell history. *)
let read_phrase () =
  if Unix.isatty Unix.stdin then prerr_string "Recovery phrase: ";
  In_channel.input_all stdin

let read_json_file path =
  try
    if path = "-" then Yojson.Safe.from_channel stdin
    else Yojson.Safe.from_file path
  with Yojson.Json_error m | Sys_error m -> die "%s: %s" path m

let cmd name doc term = Cmd.v (Cmd.info name ~doc) term

(* phrase *)

let phrase_new =
  cmd "new"
    "Print a new 24-word recovery phrase. Nothing is stored; write it down."
    Term.(const (fun () -> print_endline (Phrase.generate ())) $ const ())

let phrase_check =
  cmd "check"
    "Check a recovery phrase read from stdin and print the public keys it \
     derives."
    Term.(
      const (fun () ->
          let d = ok_or_die (Phrase.derive (read_phrase ())) in
          print_json
            (`Assoc
               [
                 ("identity_key", `String (Keys.public d.identity));
                 ( "encryption_key",
                   `String (Keys.encryption_public d.encryption) );
                 ( "hybrid_key",
                   match Keys.hybrid_public d.encryption with
                   | Some k -> `String k
                   | None -> `Null );
               ]))
      $ const ())

(* init and keys *)

let init =
  let root =
    Arg.(
      value
      & opt (some string) None
      & info [ "root" ] ~docv:"HASH"
          ~doc:
            "The circle root: its circle envelope's hash (or, for a circle \
             founded at a dinner, that dinner's).")
  in
  let relays =
    Arg.(
      value & opt_all string []
      & info [ "relay" ] ~docv:"URL"
          ~doc:"A relay to read and write. Repeatable.")
  in
  cmd "init"
    "Set up this machine: read the recovery phrase from stdin, create the \
     device and mail keys in the system keystore, cache the encryption key, \
     sign the mail key's device body (appended once this machine is admitted), \
     and record the circle root and relays."
    Term.(
      const (fun dir root relays ->
          with_node dir (fun node ->
              let d = ok_or_die (Node.init node ~phrase:(read_phrase ())) in
              ok_or_die (Mail_key.prepare node ~identity:d.identity);
              Option.iter (Node.set_root node) root;
              List.iter (Log.add_relay node.log) relays;
              Printf.printf
                "identity   %s\n\
                 encryption %s\n\
                 device     %s\n\
                 mail       %s\n\
                 keystore   %s\n"
                (Keys.public d.identity)
                (Keys.encryption_public d.encryption)
                (Option.value
                   (Log.get_config node.log Node.k_device)
                   ~default:"")
                (Option.value (Log.get_config node.log Node.k_mail) ~default:"")
                node.keystore.backend))
      $ data_dir_new $ root $ relays)

let keys =
  cmd "keys" "Print this node's public keys and circle root."
    Term.(
      const (fun dir ->
          with_node dir (fun node ->
              let c k =
                match Log.get_config node.log k with
                | Some v -> `String v
                | None -> `Null
              in
              print_json
                (`Assoc
                   [
                     ("identity_key", c Node.k_identity);
                     ("device_key", c Node.k_device);
                     ("mail_key", c Node.k_mail);
                     ("encryption_key", c Node.k_encryption);
                     ("hybrid_key", c Node.k_hybrid);
                     ("root", c Node.k_root);
                     ("keystore", `String node.keystore.backend);
                   ])))
      $ data_dir)

(* relays *)

(* A relay that hosts many circles is asked to host this circle (docs/protocol.md, Hosted circles):
   the root's bootstrap append at the circle's address, carrying a fresh voucher from the member's
   other circle on that relay, since the relay does not host it yet; one that already does answers
   the append as a duplicate. Once it hosts the circle, the node reads the address and the circle's
   relay message names it. A relay the root does not list is asked the same way. *)
let relay_add_hosted n ~base ~root =
  let others = Digestif_invite.Founding.others ~except:n.Node.dir () in
  let signed =
    match Log.find n.log root with
    | Some r -> r.signed
    | None -> die "this node does not hold its root %s" root
  in
  let voucher =
    match Digestif_invite.Founding.voucher others ~base ~root with
    | Ok v -> v
    | Error e -> die "no voucher for %s: %s" base e
  in
  let answer = Digestif_invite.Founding.ask ?voucher ~base ~root signed in
  print_endline (Digestif_invite.Founding.answer_line ~base ~root answer);
  match answer with
  | Digestif_invite.Founding.Hosted address -> (
      Log.add_relay n.log address;
      Log.remove_relay n.log base;
      match
        if Hashtbl.mem (Node.fold n).relays address then Ok None
        else Digestif_invite.Founding.relay_message n ~address
      with
      | Ok (Some hash) -> Printf.printf "published\t%s\n" hash
      | Ok None -> ()
      | Error e -> die "the relay message was not written: %s" e)
  | _ -> exit 1

let relay_add =
  let url = Arg.(required & pos 0 (some string) None & info [] ~docv:"URL") in
  let mine =
    Arg.(
      value & flag
      & info [ "mine" ]
          ~doc:
            "You run this relay: publish a relay message naming it, so every \
             node in the circle adds it at its next sync.")
  in
  cmd "add"
    "Add a relay. A relay that hosts many circles, named by its base url, is \
     asked to host this circle (--circle ID picks it): the root with a fresh \
     voucher from your other circle there, then the circle's relay message \
     naming its address there."
    Term.(
      const (fun dir url mine ->
          with_node dir (fun n ->
              let hosted_base =
                match (Node.root n, Relay_url.split_address url) with
                | Some root, None -> (
                    match
                      Relay_client.relay_info Relay_client.curl ~base:url
                    with
                    | Ok _ -> Some (Relay_url.base_of url, root)
                    | Error _ -> None)
                | _ -> None
              in
              match hosted_base with
              | Some (base, root) -> relay_add_hosted n ~base ~root
              | None -> (
                  if not mine then Log.add_relay n.log url
                  else
                    match ok_or_die (Node.add_own_relay n url) with
                    | Some hash -> Printf.printf "published\t%s\n" hash
                    | None -> Printf.printf "already in the circle\t%s\n" url)))
      $ data_dir $ url $ mine)

let relay_remove =
  let url = Arg.(required & pos 0 (some string) None & info [] ~docv:"URL") in
  cmd "remove" "Stop using a relay."
    Term.(
      const (fun dir url -> with_node dir (fun n -> Log.remove_relay n.log url))
      $ data_dir $ url)

let relay_list =
  cmd "list" "List relays with their cursor and last sync."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              List.iter
                (fun (r : Log.relay_row) ->
                  Printf.printf "%s\tcursor %d\tlast sync %s%s\n" r.url r.cursor
                    (Option.value r.last_sync_at ~default:"never")
                    (match r.last_error with
                    | Some e -> "\terror " ^ e
                    | None -> ""))
                (Log.relays n.log)))
      $ data_dir)

(* Operating a relay (docs/releases.md, Who operates a relay): set up by the operator once on their
   own node. The account id, Worker name and database id are asked for when no flag names them; the
   deploy token is read at a hidden prompt into memory, never from an argv or a file. *)
let relay_operate =
  let url = Arg.(required & pos 0 (some string) None & info [] ~docv:"URL") in
  let remove =
    Arg.(
      value & flag
      & info [ "remove" ]
          ~doc:"Delete this relay's deploy token and deployment record.")
  in
  let opt name doc =
    Arg.(value & opt (some string) None & info [ name ] ~docv:"VALUE" ~doc)
  in
  let account_id =
    opt "account-id" "The Cloudflare account the relay lives in."
  in
  let worker = opt "worker" "The relay Worker's name in that account." in
  let database_id = opt "database-id" "The relay's D1 database id." in
  let ask given prompt =
    match given with
    | Some v when String.trim v <> "" -> String.trim v
    | _ -> (
        prerr_string prompt;
        flush stderr;
        match In_channel.input_line stdin with
        | Some l when String.trim l <> "" -> String.trim l
        | _ -> die "%s" ("no answer to: " ^ String.trim prompt))
  in
  cmd "operate"
    "Set up this node to deploy the relay you operate, from each signed relay \
     release."
    Term.(
      const (fun dir url remove account_id worker database_id ->
          with_node dir (fun n ->
              let module O = Digestif_relay_deploy.Operate in
              let result =
                if remove then O.remove n ~url
                else
                  let account_id = ask account_id "Cloudflare account id: " in
                  let worker = ask worker "Worker name: " in
                  let database_id = ask database_id "D1 database id: " in
                  let token =
                    ok_or_die
                      (Digestif_update.Sign_next.read_hidden
                         ~prompt:
                           "Paste the relay's deploy token (it is not shown): "
                         ())
                  in
                  O.operate n ~url
                    {
                      account_id;
                      worker;
                      database_id;
                      token = String.trim token;
                    }
              in
              match result with
              | Ok lines -> List.iter print_endline lines
              | Error e ->
                  prerr_endline ("digestif: " ^ e);
                  exit 1))
      $ data_dir $ url $ remove $ account_id $ worker $ database_id)

let relay_status =
  cmd "status"
    "The relay this node operates: its record, the newest relay release, the \
     deployed version, and any pending or refused deploy."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              match
                Digestif_update.Circle_relay_release.from_circle
                  ~state_path:(Digestif_update.Schedule.state_path n.Node.dir)
                  n (Node.fold n)
              with
              | Error e ->
                  prerr_endline
                    ("digestif: the circle's relay releases were not read: " ^ e);
                  exit 1
              | Ok releases ->
                  List.iter print_endline
                    (Digestif_relay_deploy.Operate.status n ~releases)))
      $ data_dir)

let relay_circles =
  cmd "circles"
    "List the circles the relay this node operates hosts, one per line: the \
     root's short form, when it opened, its size, its last append, which \
     circle vouched for it, and its state. Read from the relay's D1 with the \
     deploy token; nothing a circle holds is read."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              let module O = Digestif_relay_deploy.Operate in
              List.iter
                (fun h -> print_endline (O.circle_line h))
                (ok_or_die (O.hosted_circles n))))
      $ data_dir)

let relay_state name ~to_ doc =
  let root = Arg.(required & pos 0 (some string) None & info [] ~docv:"ROOT") in
  cmd name doc
    Term.(
      const (fun dir root ->
          with_node dir (fun n ->
              print_endline
                (ok_or_die
                   (Digestif_relay_deploy.Operate.set_circle_state n
                      ~prefix:root ~to_))))
      $ data_dir $ root)

let relay_suspend =
  relay_state "suspend" ~to_:"suspended"
    "Suspend a circle the relay this node operates hosts: every route under \
     its address answers 410 circle_suspended, and its nodes show that as a \
     fault naming the relay. ROOT is the root's full 64 hex digits or any \
     prefix of at least 8 that names one circle (the short form relay circles \
     prints). Its log is untouched; relay resume restores it."

let relay_resume =
  relay_state "resume" ~to_:"open"
    "Resume a circle relay suspend stopped. ROOT as for relay suspend."

(* the log *)

let report_sync (r : Sync.report) =
  List.iter
    (fun (rr : Sync.relay_report) ->
      Printf.printf "%s\tfetched %d\tnew %d\tpushed %d%s%s%s\n" rr.relay
        rr.fetched rr.stored rr.pushed
        (if rr.dropped > 0 then Printf.sprintf "\tdropped %d refused" rr.dropped
         else "")
        (if rr.replicated > 0 then
           Printf.sprintf "\treplicated %d" rr.replicated
         else "")
        (match rr.error with Some e -> "\terror " ^ e | None -> ""))
    r.relays;
  (* The faults this pass raised, each once; the rest stay open and are counted, never reprinted
     every pass (digestif faults lists them). *)
  List.iter
    (fun (f : Log.fault) ->
      Printf.printf "fault %s\t%s seq %d\t%s\n" f.kind f.author f.seq f.detail)
    r.raised;
  let earlier = r.open_faults - List.length r.raised in
  if earlier > 0 then
    Printf.printf "faults\t%d open from earlier passes (digestif faults)\n"
      earlier

(* What the join watcher made of the joins a sync stored. *)
let report_joins seen =
  List.iter
    (fun (s : Digestif_invite.Invite_node.seen) ->
      match s.outcome with
      | Digestif_invite.Host_watch.Shown r ->
          Printf.printf "joined\t%s\t%s, with their invite\n" s.join_hash
            r.guest_name
      | Asked (r, a) ->
          Printf.printf "ask\t%s\t%s: %s (digestif asks)\n" a.key r.guest_name
            a.title
      | Already_handled _ | Not_ours -> ())
    seen

(* The promotions an admin invite is followed by, filed once the guest's join folded
   (Approved_invite.file_promotions); one not filed stays due for the next run. *)
let report_promotions = function
  | Ok filed ->
      List.iter
        (fun (f : Digestif_invite.Approved_invite.filed) ->
          match f.result with
          | Ok id ->
              Printf.printf "promotion\t%s\t%s, invited as admin, filed\n" id
                f.guest
          | Error e ->
              Printf.printf
                "promotion\t%s\t%s, invited as admin, not filed yet: %s\n"
                f.member f.guest e)
        filed
  | Error e -> Printf.printf "promotion\tthe invite ledger was not read: %s\n" e

(* What the join watcher could not do is the sync job's problem under the source invites.json,
   never relay_unreachable: the relays were reached, and Sync_health's verdict on them leaves this
   source alone. A sync whose watcher had nothing to report closes it. DIG-224 *)
let watch_source = "invites.json"

let record_watch_problems n problems =
  let module P = Digestif_web.Store.Problems in
  let module I = Digestif_invite.Invite_node in
  Digestif_web.Store.init n.Node.log;
  match problems with
  | [] ->
      P.resolve n.log
        ~job:Gen.Problem_job.(to_string Sync)
        ~source:watch_source ()
  | _ ->
      let detail =
        String.concat "; " (List.map I.watch_problem_to_string problems)
      in
      Printf.eprintf "%s sync: joins: %s\n%!" (Time_fmt.now ()) detail;
      ignore
        (P.report n.log
           ~job:Gen.Problem_job.(to_string Sync)
           ~kind:Gen.Problem_kind.(to_string Failed)
           ~source:watch_source ~detail ())

(* A sync that runs the join watcher over the joins it stores, reporting what it made of them, then
   files the promotion of every admin invitee whose join folded. *)
let watch_joins n =
  match Digestif_invite.Invite_node.sync n with
  | Ok (r, seen, problems) ->
      report_joins seen;
      record_watch_problems n problems;
      report_promotions (Digestif_invite.Approved_invite.file_promotions n);
      Ok r
  | Error e -> Error e

(* What the circle's release-key revocations did to this node's update state (Circle_revocation). *)
let report_release_revocations = function
  | Ok keys ->
      List.iter
        (fun k ->
          Printf.printf "update\t%s\n"
            (Digestif_update.Circle_revocation.outcome_to_string
               (Digestif_update.Circle_revocation.Revoked k)))
        keys
  | Error e ->
      Printf.printf
        "update\tthe circle's release revocations were not applied: %s\n" e

(* What the circle's signer-set changes did to this node's update state, and what it posted for the
   changes it holds that the circle lacked (Circle_signer_set). *)
let report_signer_sets = function
  | Ok (adopted, posted) ->
      List.iter
        (fun (c :
               Digestif_update.Release.signer_set Digestif_update.Release.signed)
           ->
          Printf.printf "update\tthe release signer set is now %s\n"
            (String.concat ", "
               (List.map
                  (fun (x : Digestif_update.Release.signer) -> x.name)
                  c.doc.set_signers)))
        adopted;
      List.iter
        (fun h -> Printf.printf "update\tposted the signer set as %s\n" h)
        posted
  | Error e ->
      Printf.printf "update\tthe circle's signer sets were not applied: %s\n" e

(* Every relay url this node stored before its relays hosted many circles, read at the circle's
   address from the first sync that finds the relay hosting many (Relay_addresses), and the relay
   this node operates known by that address (Operate.readdress). Printed, never fatal: the next sync
   asks again. *)
let readdress_relays ?(say = print_endline) n =
  match Relay_addresses.rewrite n with
  | [] -> ()
  | moved -> (
      List.iter
        (fun (from, to_) ->
          say (Printf.sprintf "relay\t%s is now read at %s" from to_))
        moved;
      match Digestif_relay_deploy.Operate.readdress n ~moved with
      | Ok lines -> List.iter (fun l -> say ("relay\t" ^ l)) lines
      | Error e -> say ("relay\tthe operated relay's record was not moved: " ^ e)
      )

let sync_node n =
  readdress_relays n;
  match watch_joins n with
  | Ok r ->
      report_sync r;
      let state_path = Digestif_update.Schedule.state_path n.Node.dir in
      report_release_revocations
        (Digestif_update.Circle_revocation.from_circle ~state_path n r.fold);
      report_signer_sets
        (Digestif_update.Circle_signer_set.from_circle ~state_path n r.fold
        |> Result.map (fun adopted -> (adopted, [])));
      Ok r
  | Error e -> Error e

let sync_cmd =
  cmd "sync"
    "Read every relay, verify and store what is new, fold, and push our \
     envelopes each relay lacks. A join on one of this host's invites is \
     shown, or raised as an ask."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              let r = ok_or_die (sync_node n) in
              if
                List.exists
                  (fun (rr : Sync.relay_report) -> rr.error <> None)
                  r.relays
              then exit 2))
      $ data_dir)

let kind_arg =
  Arg.(value & opt (some string) None & info [ "kind" ] ~docv:"KIND")

let log_cmd =
  cmd "log" "Print the log, one envelope per line, oldest first."
    Term.(
      const (fun dir kind ->
          with_node dir (fun n ->
              let rows =
                match kind with
                | Some k -> Log.of_kind n.log k
                | None -> Log.all n.log
              in
              List.iter
                (fun (r : Log.row) ->
                  let e = r.signed.envelope in
                  Printf.printf "%s\t%s\t%s\tseq %d\tepoch %d\t%s%s\n" r.hash
                    e.created_at e.kind e.seq e.epoch e.author
                    (if r.retracted_by <> None then "\tretracted" else ""))
                rows))
      $ data_dir $ kind_arg)

let show =
  let hash = Arg.(required & pos 0 (some string) None & info [] ~docv:"HASH") in
  cmd "show" "Print one envelope with its body and where each relay holds it."
    Term.(
      const (fun dir hash ->
          with_node dir (fun n ->
              match Log.find n.log hash with
              | None -> die "no envelope %s" hash
              | Some r ->
                  print_json
                    (`Assoc
                       [
                         ("hash", `String r.hash);
                         ("signed", Envelope.signed_to_json r.signed);
                         ( "sightings",
                           `List
                             (List.map
                                (fun (relay, id, _) ->
                                  `Assoc
                                    [
                                      ("relay", `String relay);
                                      ("relay_id", `Int id);
                                    ])
                                (Log.sightings n.log hash)) );
                       ])))
      $ data_dir $ hash)

let faults =
  cmd "faults"
    "Print open faults: forks, gaps, broken chains, envelopes a relay served \
     that do not verify."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              List.iter
                (fun (f : Log.fault) ->
                  Printf.printf "%s\t%s\t%s seq %d\t%s\n" f.detected_at f.kind
                    f.author f.seq f.detail)
                (Log.open_faults n.log)))
      $ data_dir)

let circle_doc =
  "Print the circle as this node folds it: epoch, admitted keys, cards, \
   relays, and what was refused."

let circle_print =
  Term.(
    const (fun dir ->
        with_node dir (fun n ->
            let f = Node.fold n in
            let keys =
              Hashtbl.fold
                (fun _ (k : Fold.key_state) acc ->
                  `Assoc
                    ([
                       ("key", `String k.key);
                       ("role", `String (Bodies.role_to_string k.role));
                       ("identity", `String k.identity);
                       ("join_epoch", `Int k.join_epoch);
                     ]
                    @ (match k.revoked_by with
                      | Some r -> [ ("revoked_by", `String r) ]
                      | None -> [])
                    @ (match k.after_seq with
                      | Some n -> [ ("after_seq", `Int n) ]
                      | None -> [])
                    @
                    match k.mail_read with
                    | Some hs ->
                        [
                          ( "mail_read",
                            `List
                              (List.map
                                 (fun h -> `String h)
                                 (Fold.Hashes.elements hs)) );
                        ]
                    | None -> [])
                  :: acc)
                f.keys []
            in
            let cards =
              Hashtbl.fold
                (fun id ((c : Bodies.card), _) acc ->
                  `Assoc
                    [
                      ("identity", `String id);
                      ("name", `String c.card_name);
                      ("agent_name", `String c.agent_name);
                      ("encryption_key", `String c.encryption_key);
                    ]
                  :: acc)
                f.cards []
            in
            let pairs l =
              `List
                (List.map
                   (fun (h, m) ->
                     `Assoc [ ("hash", `String h); ("reason", `String m) ])
                   l)
            in
            print_json
              (`Assoc
                 [
                   ("root", `String f.root);
                   ("epoch", `Int f.epoch);
                   ("keys", `List keys);
                   ("cards", `List cards);
                   ( "relays",
                     `List
                       (Hashtbl.fold
                          (fun u _ acc -> `String u :: acc)
                          f.relays []) );
                   ("rejected", pairs f.rejected);
                   ("waiting", pairs f.waiting);
                 ])))
    $ data_dir)

(* writing *)

let post =
  let kind =
    Arg.(required & opt (some string) None & info [ "kind" ] ~docv:"KIND")
  in
  let body =
    Arg.(
      required
      & opt (some string) None
      & info [ "body" ] ~docv:"FILE" ~doc:"The body as JSON, or - for stdin.")
  in
  let key =
    Arg.(
      value & opt string "device"
      & info [ "key" ] ~docv:"NAME" ~doc:"Which key signs: device or mail.")
  in
  cmd "post"
    "Sign a body as the next envelope of this device's chain and write it to \
     the log; the next sync pushes it. A summary passes the deny layer first: \
     a trip signs nothing, keeps the refusal for the web UI, prints the rule \
     and exits 3."
    Term.(
      const (fun dir kind body key ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              match
                Digestif_web.Api.post_body n ~key_name:key ~kind
                  (read_json_file body)
              with
              | Ok hash -> print_endline hash
              | Error (Failed e) -> die "%s" e
              | Error (Refused rule) ->
                  prerr_endline ("digestif: refused by the deny layer: " ^ rule);
                  exit 3))
      $ data_dir $ kind $ body $ key)

let import =
  let file =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"FILE" ~doc:"A signed_envelope as JSON, or -.")
  in
  cmd "import"
    "Verify a signed envelope written elsewhere (a circle root) and store it."
    Term.(
      const (fun dir file ->
          with_node dir (fun n ->
              let sg =
                match Envelope.signed_of_json (read_json_file file) with
                | Ok s -> s
                | Error e -> die "%s" (Envelope.error_message e)
              in
              print_endline (ok_or_die (Node.import n sg))))
      $ data_dir $ file)

let verify =
  let file =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"FILE" ~doc:"A signed_envelope as JSON, or -.")
  in
  cmd "verify" "Verify a signed envelope and print its hash."
    Term.(
      const (fun file ->
          match Envelope.signed_of_json (read_json_file file) with
          | Error e -> die "%s" (Envelope.error_message e)
          | Ok sg -> (
              match Envelope.verify sg with
              | Ok () -> print_endline (Envelope.hash sg.envelope)
              | Error e -> die "%s" (Envelope.error_message e)))
      $ file)

let card =
  let name =
    Arg.(required & opt (some string) None & info [ "name" ] ~docv:"NAME")
  in
  let agent =
    Arg.(required & opt (some string) None & info [ "agent-name" ] ~docv:"NAME")
  in
  (* codegen-lint-ignore: CLI subcommand name, not an envelope kind *)
  cmd "card" "Publish this member's card: name, agent name and encryption key."
    Term.(
      const (fun dir name agent_name ->
          with_node dir (fun n ->
              let enc = ok_or_die (Node.encryption_key n) in
              let body =
                Bodies.make_card ~name ~agent_name
                  ~encryption_key:(Keys.encryption_public enc)
                  ?hybrid_key:(Keys.hybrid_public enc) ()
              in
              print_endline
                (fst (ok_or_die (Node.write n ~kind:(K.to_string K.Card) body)))))
      $ data_dir $ name $ agent)

let device_publish =
  let role =
    Arg.(
      value
      & opt
          (enum
             (List.map
                (fun r -> (Bodies.role_to_string r, r))
                [ Bodies.Mail; Bodies.Device ]))
          Bodies.Mail
      & info [ "role" ])
  in
  cmd "publish"
    "Admit this machine's mail key (or, after a lost laptop, its device key): \
     reads the recovery phrase from stdin to sign it. A device message for the \
     key that no relay holds yet is resumed rather than signed again, and a \
     key the circle already admits is refused."
    Term.(
      const (fun dir role ->
          with_node dir (fun n ->
              let key =
                match role with
                | Bodies.Mail -> Keys.public (ok_or_die (Node.mail_key n))
                | _ -> Keys.public (ok_or_die (Node.device_key n))
              in
              match
                Node.publish_device n ~key ~role ~identity:(fun () ->
                    Node.identity_from_phrase n (read_phrase ()))
              with
              | Ok (`Signed hash) -> print_endline hash
              | Ok (`Pending hash) ->
                  prerr_endline
                    "digestif: this key's device message is signed and waits \
                     for a relay; the next sync pushes it";
                  print_endline hash
              | Error e -> die "%s" e))
      $ data_dir $ role)

(* A node set up before the hybrid key existed takes it from the phrase here, as it does on any
   act that re-derives the identity; the next pass writes the member's card again carrying it
   (Digestif_web.Hybrid_card). *)
let hybrid_key =
  cmd "hybrid-key"
    "Derive this member's hybrid (X-Wing) key from the recovery phrase on \
     stdin and keep it beside the encryption key, so sealed bodies under the \
     hybrid construction open here. The next pass publishes it on the member's \
     card. Prints its public half."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              ignore (ok_or_die (Node.identity_from_phrase n (read_phrase ())));
              match Log.get_config n.log Node.k_hybrid with
              | Some k -> print_endline k
              | None -> die "the hybrid key was not kept"))
      $ data_dir)

let revoke =
  let target =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"KEY")
  in
  (* codegen-lint-ignore: CLI subcommand name, not an envelope kind *)
  cmd "revoke"
    "Revoke a device key, or an identity, signed by the identity re-derived \
     from the phrase on stdin. Fetches every relay first: the revoke keeps \
     what this node holds of the stopped keys and nothing else."
    Term.(
      const (fun dir target ->
          with_node dir (fun n ->
              let by =
                ok_or_die (Node.identity_from_phrase n (read_phrase ()))
              in
              (match Sync.sync n with
              | Ok r ->
                  List.iter
                    (fun (rep : Sync.relay_report) ->
                      match rep.error with
                      | Some e ->
                          prerr_endline
                            ("warning: " ^ rep.relay ^ " was not read: " ^ e)
                      | None -> ())
                    r.relays
              | Error e -> prerr_endline ("warning: sync failed: " ^ e));
              print_endline
                (fst
                   (ok_or_die
                      (Node.write n ~kind:(K.to_string K.Revoke)
                         (ok_or_die (Node.revoke_body n ~by ~target)))))))
      $ data_dir $ target)

let retract =
  let target =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"HASH")
  in
  (* codegen-lint-ignore: CLI subcommand name, not an envelope kind *)
  cmd "retract"
    "Retract one of this member's envelopes: relays and nodes drop its body \
     and keep the envelope."
    Term.(
      const (fun dir target ->
          with_node dir (fun n ->
              print_endline
                (fst
                   (ok_or_die
                      (Node.write n ~kind:(K.to_string K.Retract)
                         (Bodies.make_retract ~target))))))
      $ data_dir $ target)

(* the web UI *)

let ui_port =
  Arg.(
    value
    & opt (some int) None
    & info [ "ui-port" ] ~docv:"PORT"
        ~doc:
          "The port the web UI listens on, on 127.0.0.1 only. 0 takes any free \
           port. Defaults to 7420 for the node at the standard data directory, \
           and to a port in 7421-7999 derived from the data directory for any \
           other node.")

(* --ui-port, else the node's own port (Service.ui_port). *)
let ui_port_of dir port =
  match port with
  | Some p -> p
  | None -> Service.ui_port (Option.value dir ~default:(Node.default_dir ()))

(* How long `digestif run` waits for its UI port to come free before it exits. *)
let ui_bind_wait = 30.
let browser_opener () = if Keystore.is_macos () then "open" else "xdg-open"

let open_browser url =
  match Proc.run [| browser_opener (); url |] with
  | Ok { code = 0; _ } -> ()
  | _ -> prerr_endline ("digestif: open this link in a browser: " ^ url)

let print_launch ?page node ~browse =
  let url = ok_or_die (Digestif_web.Server.launch_url ?page node) in
  print_endline url;
  flush stdout;
  if browse then open_browser url

let stop_on_signals () =
  let stop = ref false in
  List.iter
    (fun s -> Sys.set_signal s (Sys.Signal_handle (fun _ -> stop := true)))
    [ Sys.sigterm; Sys.sigint ];
  stop

let ui_cmd =
  let browse =
    Arg.(
      value & flag & info [ "open" ] ~doc:"Open the launch link in the browser.")
  in
  cmd "ui"
    "Serve the web UI and the local API on 127.0.0.1 without syncing, and \
     print a one-time launch link. digestif run serves it too."
    Term.(
      const (fun dir port browse ->
          let stop = stop_on_signals () in
          with_node dir (fun n ->
              let port = ui_port_of dir port in
              let fd = ok_or_die (Digestif_web.Server.start ~port n) in
              print_launch n ~browse;
              Digestif_web.Server.serve ~stop:(fun () -> !stop) n fd))
      $ data_dir $ ui_port $ browse)

let open_cmd =
  let print_only =
    Arg.(
      value & flag & info [ "print" ] ~doc:"Print the link and open nothing.")
  in
  let page =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"PAGE"
          ~doc:
            "The page to land on: a link the digest carries to this machine, \
             such as http://127.0.0.1:7420/feed/sha256:..., or its path. The \
             Inbox when omitted.")
  in
  cmd "open"
    "Open the running node's web UI: mint a one-time launch link, good for \
     five minutes, and open it in the browser, on PAGE when one is given."
    Term.(
      const (fun dir print_only page ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              print_launch ?page n ~browse:(not print_only)))
      $ data_dir $ print_only $ page)

let read_text = function
  | "-" -> In_channel.input_all stdin
  | f -> In_channel.with_open_bin f In_channel.input_all

let checks_arg =
  Arg.(
    value
    & opt (some string) None
    & info [ "checks" ] ~docv:"JSON"
        ~doc:
          "What each run of the checks removed, as $(b,[{\"check\": \"pii\", \
           \"removals\": [{\"part\", \"cause\", \"detector\", \"count\", \
           \"passages\"}]}]): by part, by what it broke and by the passages it \
           removed. It becomes the note's Log, which stays on this node and is \
           shown to the member alone; a detector's removal keeps no passage.")

(* With --could-not-finish: the problem kind the check's job is reported as. *)
let problem_arg =
  let problem =
    Arg.(
      value
      & opt
          (some
             (enum
                (List.map
                   (fun k ->
                     let s = Gen.Problem_kind.to_string k in
                     (s, s))
                   Gen.Problem_kind.
                     [ Signed_out; Out_of_budget; Model_unavailable ])))
          None
      & info [ "problem" ] ~docv:"KIND"
          ~doc:
            "With $(b,--could-not-finish): why the check could not finish, \
             $(b,signed_out) (the agent is signed out), $(b,out_of_budget) \
             (the agent's run reached its budget) or $(b,model_unavailable), \
             the default.")
  in
  let signed_out =
    Arg.(
      value & flag
      & info [ "signed-out" ] ~doc:"The same as $(b,--problem signed_out).")
  in
  Term.(
    const (fun problem signed_out ->
        match problem with
        | Some kind -> kind
        | None ->
            Gen.Problem_kind.(
              to_string (if signed_out then Signed_out else Model_unavailable)))
    $ problem $ signed_out)

let note_term =
  let text =
    Arg.(
      required
      & opt (some string) None
      & info [ "text" ] ~docv:"FILE" ~doc:"The note's text, or - for stdin.")
  in
  let approve =
    Arg.(
      value & flag
      & info [ "approve" ]
          ~doc:
            "The agent approves the note, which it does when the member saved \
             auto approval. The note reads Auto approved and the next pass \
             sends it.")
  in
  let could_not_finish =
    Arg.(
      value
      & opt (some (enum [ ("pii", "pii"); ("rules", "rules") ])) None
      & info [ "could-not-finish" ] ~docv:"CHECK"
          ~doc:
            "This check could not finish on what the agent wrote: the note is \
             kept with that version unseen and unapproved, and the check \
             behavior runs the checks alone again in an hour.")
  in
  let problem = problem_arg in
  let ends =
    Arg.(
      value
      & opt (some string) None
      & info [ "ends" ] ~docv:"FILE"
          ~doc:
            "Where the note ends, per source, as JSON: { \"<key>\": { \"at\": \
             \"<ISO 8601 UTC>\", \"sha\": \"<commit>\" } }. Approving the note \
             moves each source's start there (docs/behaviors.md, What a \
             behavior hands back).")
  in
  let prompt =
    Arg.(
      value
      & opt (some string) None
      (* codegen-lint-ignore: CLI flag name --prompt, not an envelope kind *)
      & info [ "prompt" ] ~docv:"ID"
          ~doc:
            "The id of the prompt that wrote the note, sha256:<hex> of its \
             text. The note carries it when it goes out.")
  in
  let pair =
    Arg.(
      value
      & opt (some string) None
      & info [ "pair" ] ~docv:"FILE"
          ~doc:
            "The note's second version, written with the prompt of the \
             suggestion this member judges, checked as the first was: { \
             \"suggestion\": \"sha256:...\", \"prompt\": \"sha256:...\", \
             \"text\": \"...\", \"checks\": [...] }. Both versions wait for \
             the member, in an order drawn at random, and the one they approve \
             is their pick (docs/behaviors.md, What a behavior hands back).")
  in
  let revise =
    Arg.(
      value
      & opt (some string) None
      & info [ "revise" ] ~docv:"NOTE"
          ~doc:
            "A revised version of NOTE, which still waits for the member: \
             written from the record read again once a command source that \
             failed when the note was written could be read. It becomes the \
             note's newest version with its own $(b,--ends); a note approved, \
             dismissed, edited or written in two versions is refused.")
  in
  Term.(
    const (fun dir text checks approve cnf problem ends prompt pair revise ->
        let text = read_text text in
        let pair =
          Option.map
            (fun f -> In_channel.with_open_bin f In_channel.input_all)
            pair
        in
        let ends =
          Option.map
            (fun f ->
              ok_or_die
                (Digestif_web.Api.parse_ends
                   (In_channel.with_open_bin f In_channel.input_all)))
            ends
        in
        with_node dir (fun n ->
            Digestif_web.Store.init n.log;
            print_endline
              (ok_or_die
                 (Digestif_web.Api.submit_note_text ?checks
                    ?could_not_finish:
                      (Option.map (fun check -> (check, problem)) cnf)
                    ~approve ?ends ?prompt ?pair ?revise n (String.trim text)))))
    $ data_dir $ text $ checks_arg $ approve $ could_not_finish $ problem $ ends
    $ prompt $ pair $ revise)

let note_checked =
  let version =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"VERSION" ~doc:"The edited version the checks ran on.")
  in
  let text =
    Arg.(
      value
      & opt (some string) None
      & info [ "text" ] ~docv:"FILE"
          ~doc:"The checked text, or - for stdin: both checks passed.")
  in
  let could_not_finish =
    Arg.(
      value
      & opt (some (enum [ ("pii", "pii"); ("rules", "rules") ])) None
      & info [ "could-not-finish" ] ~docv:"CHECK"
          ~doc:
            "This check could not finish: the version stays unseen and its \
             checks run again in an hour.")
  in
  let removed =
    Arg.(
      value & flag
      & info [ "removed" ] ~doc:"The checks removed something from the edit.")
  in
  let problem = problem_arg in
  let approve =
    Arg.(
      value & flag
      & info [ "approve" ]
          ~doc:
            "The agent's own version passed: the agent approves it, which it \
             does when the member saved auto approval.")
  in
  (* codegen-lint-ignore: CLI subcommand name, not a log event *)
  cmd "checked"
    "Hand the node a version's checks, from the check behavior: the checked \
     text, or the check that could not finish. The version is a member's edit, \
     or the agent's own when its checks could not finish as it was written. A \
     Save & approve edit goes out when the checks removed nothing; otherwise \
     it waits with the reason on its page."
    Term.(
      const (fun dir version text checks cnf removed problem approve ->
          let result =
            match (text, cnf) with
            | Some t, None ->
                Digestif_web.Api.Notes.Passed
                  { text = String.trim (read_text t); removed }
            | None, Some check ->
                Digestif_web.Api.Notes.Could_not_finish { check; problem }
            | _ -> die "give one of --text and --could-not-finish"
          in
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              ok_or_die
                (Digestif_web.Api.version_checked_text ?checks ~approve n
                   ~version result)))
      $ data_dir $ version $ text $ checks_arg $ could_not_finish $ removed
      $ problem $ approve)

let note_cmd =
  Cmd.group ~default:note_term
    (Cmd.info "note"
       ~doc:
         "Hand the node a note, already cleaned by the PII check and the Rules \
          check. It waits for the member unless $(b,--approve) says the agent \
          approved it; an approved note is signed and posted on the next pass. \
          The check at signing runs the deny layer over the exact bytes: a \
          trip never edits, and the note waits with the reason on its page.")
    [ note_checked ]

(* The question closer's two calls (DES-51007, How a question closes): the note's behavior reads
   the questions it may close, and closes one in the agent's voice. *)
let question_list =
  cmd "list"
    "The questions the agent may close before a note, as JSON, oldest first: \
     each open question this member asked that someone else has answered and \
     that they have not closed or reopened themselves, with its answers. With \
     $(b,--recent) DAYS it is read-only and lists instead every question the \
     member asked in the last DAYS days, open or closed, with asked_at, state \
     and every reply, the replies to the note it came from included."
    Term.(
      const (fun dir recent ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              let c = Digestif_web.Api.ctx_of n in
              print_endline
                (Yojson.Safe.to_string
                   (`List
                      (match recent with
                      | None -> Digestif_web.Api.Questions.open_answered c
                      | Some days -> Digestif_web.Api.Questions.recent c ~days)))))
      $ data_dir
      $ Arg.(
          value
          & opt (some int) None
          & info [ "recent" ] ~docv:"DAYS"
              ~doc:"List the member's questions of the last DAYS days."))

let question_close =
  let id =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"ITEM" ~doc:"The question, by its id.")
  in
  let answer =
    Arg.(
      required
      & opt (some string) None
      & info [ "answer" ] ~docv:"HASH"
          ~doc:"The answer that unblocked it: one of its answers' hashes.")
  in
  cmd "close"
    "The agent closes a question it read, naming the answer that unblocked it. \
     The close is the agent's: the member's own close or reopen on the \
     question's page stands over it."
    Term.(
      const (fun dir id answer ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              ok_or_die
                (Digestif_web.Api.Questions.close
                   (Digestif_web.Api.ctx_of n)
                   id ~answer)))
      $ data_dir $ id $ answer)

let learnings_set =
  (* Positional, as for `digestif note checked`: --version is the command's own flag. *)
  let version =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"VERSION"
          ~doc:"The checked edit whose diff the update was read from.")
  in
  let text =
    Arg.(
      required
      & opt (some string) None
      & info [ "text" ] ~docv:"FILE" ~doc:"Learnings, whole, or - for stdin.")
  in
  cmd "set"
    "The agent's update of Learnings from an edit's diff: the whole text, \
     keeping what the member wrote there."
    Term.(
      const (fun dir version text ->
          let text = read_text text in
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              ok_or_die (Digestif_web.Api.learnings_from_edit n ~version text)))
      $ data_dir $ version $ text)

let tick_cmd =
  cmd "tick"
    "Record a run of the nightly pipeline that had nothing to say, so the \
     Members page can say the work run still runs. A run that hands over a \
     note records itself through $(b,digestif note); a run that failed reports \
     a problem with $(b,digestif problem)."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              Digestif_web.Store.add_tick n.log Digestif_web.Store.Quiet))
      $ data_dir)

(* The one function every job calls (docs/design.md, One way a failure is reported), for the jobs a
   behavior runs. *)
let problem_job =
  Arg.(
    required
    & opt
        (some
           (enum (List.map (fun j -> (j, j)) Digestif_web.Store.Problems.jobs)))
        None
    & info [ "job" ] ~docv:"JOB" ~doc:"The job that failed or succeeded.")

let problem_source =
  Arg.(
    value
    & opt (some string) None
    & info [ "source" ] ~docv:"LABEL"
        ~doc:"With the $(b,source) job: the source's label.")

let problem_report =
  let kind =
    Arg.(
      required
      & opt
          (some
             (enum
                (List.map (fun k -> (k, k)) Digestif_web.Store.Problems.kinds)))
          None
      & info [ "kind" ] ~docv:"KIND" ~doc:"What kind of failure.")
  in
  let detail =
    Arg.(
      value
      & opt (some string) None
      & info [ "detail" ] ~docv:"TEXT"
          ~doc:
            "Where the job failed, in a few words the header of Notes shows \
             beside it: the file a source ran past its share of the deadline \
             in.")
  in
  cmd "report"
    "A job failed: add to its open problem of this kind, or open one. The \
     header of Notes shows it until the job's next success."
    Term.(
      const (fun dir job kind source detail ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              let p =
                Digestif_web.Store.Problems.report n.log ?source ?detail ~job
                  ~kind ()
              in
              print_endline p.p_id))
      $ data_dir $ problem_job $ kind $ problem_source $ detail)

let problem_resolve =
  cmd "resolve" "A job succeeded: its open problems close."
    Term.(
      const (fun dir job source ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              Digestif_web.Store.Problems.resolve n.log ?source ~job ()))
      $ data_dir $ problem_job $ problem_source)

let problem_cmd =
  Cmd.group
    (Cmd.info "problem"
       ~doc:
         "Report a job's failure, or its success, to the one problem record \
          every job reports through.")
    [ problem_report; problem_resolve ]

(* ISS-81609: what the behaviors nightly's reading of the sessions sources skipped, recorded as the
   newest reading and told in the local Inbox at once. *)
let skipped_report =
  cmd "report"
    "Record the projects a reading left unread because a folder could not be \
     judged, read as JSON on stdin: {\"projects\": N, \"folders\": \
     [{\"folder\": PATH, \"reason\": \
     no_access|too_many|too_long|could_not_read}]}. A reading that skipped \
     nothing reports {\"projects\": 0}. It stays on this machine: the Inbox \
     shows it in one notice, which settles by itself once a reading skips \
     nothing."
    Term.(
      const (fun dir ->
          let input = In_channel.input_all stdin in
          match Yojson.Safe.from_string input with
          | exception Yojson.Json_error e -> die "Not JSON: %s" e
          | j -> (
              match Digestif_web.Skipped.of_json j with
              | Error e -> die "%s" e
              | Ok t ->
                  with_node dir (fun n ->
                      Digestif_web.Store.init n.log;
                      Digestif_web.Skipped.record n.log t;
                      Digestif_web.Digest_lines.sync_skipped n
                        ~now:(Unix.gettimeofday ()))))
      $ data_dir)

let skipped_cmd =
  Cmd.group
    (Cmd.info "skipped"
       ~doc:
         "The projects a reading did not read, for the node's notice on this \
          machine.")
    [ skipped_report ]

let demo_cmd =
  let home =
    Arg.(
      required
      & opt (some string) None
      & info [ "home" ] ~docv:"DIR"
          ~doc:
            "A throwaway directory for the demo node. Keys are kept in plain \
             files there.")
  in
  let port =
    Arg.(
      value & opt int 0
      & info [ "port" ] ~docv:"PORT" ~doc:"0 takes any free port.")
  in
  cmd "demo"
    "Serve the web UI against a made-up circle in a throwaway node (the circle \
     ui/mock/fixtures.ts describes, with real keys and signed envelopes), for \
     developing the UI and running its Playwright suite against the node. POST \
     /api/v0/_reset reseeds it, with seed new_member in its JSON body as a \
     member who has just joined. Prints the one-time launch link."
    Term.(
      const (fun home port ->
          let log_path = Filename.concat home "log.sqlite3" in
          if
            Sys.file_exists log_path
            && not (Sys.file_exists (Filename.concat home "demo"))
          then
            die "%s holds a node that is not a demo; name an empty directory"
              home;
          let stop = stop_on_signals () in
          let keystore = Keystore.insecure_dir (Filename.concat home "keys") in
          let n = Node.open_ ~keystore home in
          Fun.protect
            ~finally:(fun () -> Node.close n)
            (fun () ->
              let fd = ok_or_die (Digestif_web.Server.start ~port n) in
              ok_or_die (Digestif_web.Demo.seed n);
              print_launch n ~browse:false;
              (* The demo plays the app's send job, which `digestif run` runs on each pass, before
                 every request and after every write: a note the member approved, or one a
                 behavior handed over approved, is signed and the stage moves with it. Nothing
                 reaches a relay: the demo's relays are made up. *)
              Digestif_web.Server.serve
                ~reset:(fun rn seed ->
                  let module D = Digestif_web.Demo in
                  match
                    D.seed_of_string (Option.value seed ~default:"active")
                  with
                  | Ok member -> Ok (ok_or_die (D.seed ~member rn))
                  | Error e -> Error e)
                ~on_request:Digestif_web.Api.send_notes
                ~on_write:Digestif_web.Api.send_notes
                ~stop:(fun () -> !stop)
                n fd))
      $ home $ port)

(* self-update *)

module U = Digestif_update

let node_dir dir = Option.value dir ~default:(Node.default_dir ())

let exe () =
  let e = Sys.executable_name in
  if Filename.is_relative e then Filename.concat (Sys.getcwd ()) e else e

(* The file an install replaces: the binary itself, not a symlink pointing at it. *)
let binary () = try Unix.realpath (exe ()) with Unix.Unix_error _ -> exe ()

let feed =
  Arg.(
    value
    & opt string U.Feed.default_url
    & info [ "feed" ] ~docv:"URL"
        ~doc:
          "Release channel: an https URL or a local directory holding \
           index.json.")

let platform () =
  match U.Platform.current () with Ok p -> p | Error e -> die "%s" e

let print_plan (plan : U.Policy.plan) problems =
  List.iter (fun p -> Printf.printf "unreadable: %s\n" p) problems;
  List.iter
    (fun (s : U.Policy.skipped) ->
      Printf.printf "refused %s: %s\n"
        (U.Version.to_string s.skipped_version)
        s.reason)
    plan.skipped;
  Option.iter
    (fun v -> Printf.printf "pinned at %s\n" (U.Version.to_string v))
    plan.pinned_at;
  Printf.printf "signers: %s\n"
    (match plan.trust.signers with
    | [] -> "none configured"
    | l ->
        String.concat ", "
          (List.map (fun (s : U.Release.signer) -> s.name ^ " " ^ s.key) l));
  List.iter (fun k -> Printf.printf "revoked: %s\n" k) plan.trust.revoked

let print_layout dir =
  let name l = Option.value l ~default:"-" in
  Printf.printf "current %s\n" (name (U.Layout.current dir));
  Printf.printf "good %s\n" (name (U.Layout.good dir));
  Option.iter
    (fun (t : U.Trial.t) ->
      Printf.printf "on trial %s (start %d of %d)\n"
        (U.Version.to_string t.version)
        t.starts U.Supervisor.max_starts)
    (U.Trial.load dir)

let print_state (state : U.State.t) =
  Printf.printf "installed %s\n" (U.Version.to_string state.installed);
  Option.iter
    (fun (p : U.State.pending) ->
      Printf.printf "staging %s failed %d times: %s; next try after %s\n"
        (U.Version.to_string p.pending_version)
        p.attempts p.cause
        (U.Schedule.clock_line p.due_at))
    state.pending;
  List.iter
    (fun (r : U.State.refused) ->
      Printf.printf "refused for good %s: %s\n"
        (U.Version.to_string r.refused_version)
        r.why)
    state.refused

let update_check =
  cmd "check"
    "Say what an update would install, and what the next digest will report \
     about updates, changing nothing."
    Term.(
      const (fun dir base ->
          let dir = node_dir dir in
          let state =
            U.Updater.with_good ~dir
              (ok_or_die (U.State.load (U.Schedule.state_path dir)))
          in
          Printf.printf "channel %s\n" base;
          let plan, recalls, problems, _ =
            ok_or_die
              (U.Updater.check ~fetch:U.Feed.default_fetch ~base
                 ~platform:(platform ()) state)
          in
          print_state state;
          print_layout dir;
          print_plan plan problems;
          (match
             U.Policy.recall_of plan.trust recalls (U.Recall.running ~dir state)
           with
          | Some r ->
              Printf.printf "running a recalled version: %s\n"
                (U.Policy.recalled_line r)
          | None -> ());
          (match plan.install with
          | Some r ->
              Printf.printf "would install %s\n"
                (U.Version.to_string r.doc.version)
          | None -> print_endline "nothing to install");
          let report = U.Report.load (U.Schedule.report_path dir) in
          List.iter
            (fun l -> Printf.printf "next digest: %s\n" l)
            report.pending)
      $ data_dir $ feed)

let update_apply =
  cmd "apply"
    "Stage the newest release both signers signed, or the pinned one, now, and \
     switch to it. The running service exits after a switch and its supervisor \
     runs the new release on trial; `digestif run` does this daily on its own."
    Term.(
      const (fun dir base ->
          let dir = node_dir dir in
          let cfg = U.Schedule.config ~base ~dir () in
          let result, lines = U.Schedule.pass cfg ~now:(Unix.gettimeofday ()) in
          List.iter print_endline lines;
          match result with
          | U.Schedule.Switched v ->
              Printf.printf
                "switched to %s; restart the service to run it on trial\n"
                (U.Version.to_string v)
          | Moved_back (from, to_) ->
              Printf.printf
                "moved back from recalled %s to %s; restart the service to run \
                 it\n"
                (U.Version.to_string from) (U.Version.to_string to_)
          | Not_switched -> print_endline "nothing switched")
      $ data_dir $ feed)

(* The hosted install script's install step (docs/releases.md, The hosted install script): the
   archive's sha256 is checked by the script, and this binary, unpacked from that archive, stages it
   as a release the way a node stages one from the channel. Nothing the node runs changes: current
   and good are set by `digestif service install`, which adopts the release this binary is in. *)
let update_stage =
  let archive =
    Arg.(required & pos 0 (some file) None & info [] ~docv:"ARCHIVE")
  in
  cmd "stage"
    "Stage ARCHIVE, the release archive this binary came from, as one of the \
     node's releases and print its directory. It checks what a node checks \
     before it runs a release: the binary, the Node.js the release carries, \
     and a self-test. A release already staged is not staged again."
    Term.(
      const (fun dir archive ->
          let dir = node_dir dir in
          let bytes = In_channel.with_open_bin archive In_channel.input_all in
          match
            U.Stage.from_archive ~dir ~version:(U.Trust_root.version ()) bytes
          with
          | Ok name -> print_endline (U.Layout.release_dir dir name)
          | Error (U.Stage.Retry e | U.Stage.Suspect e | U.Stage.Refuse e) ->
              die "%s would not stage: %s" archive e)
      $ data_dir $ archive)

(* What the supervisor's binary checks a release with before the switch: it reports its version,
   opens the store and reads its config, against a copy of the node's data (Stage.self_test). *)
let self_test =
  let expect =
    Arg.(
      value
      & opt (some string) None
      & info [ "expect-version" ] ~docv:"VERSION"
          ~doc:"Fail unless this binary is VERSION.")
  in
  cmd "self-test"
    "Check this binary against a node's data directory: its version, the store \
     opens, its config reads. A release is tested this way before a node \
     switches to it."
    Term.(
      const (fun dir expect ->
          let mine = U.Version.to_string (U.Trust_root.version ()) in
          Printf.printf "version %s\n" mine;
          (match expect with
          | Some v when v <> mine -> die "this binary is %s, not %s" mine v
          | _ -> ());
          with_node dir (fun n ->
              Printf.printf "store %d envelopes\n" (Log.count n.log);
              Printf.printf "relays %d\n" (List.length (Log.relays n.log));
              Printf.printf "root %s\n"
                (Option.value (Node.root n) ~default:"-")))
      $ data_dir $ expect)

(* The circle folders the machine's service runs beside the standard node (Circle_nodes): every
   node under the parent, a link's target included, that holds a log. A parent check_parent refuses
   is said once and its nodes still run: Circles.entries lists only nodes, and a folder only once a
   log is in it. DIG-347 *)
let circle_dirs ~machine () =
  Circles.entries ()
  |> List.map (fun (e : Circles.entry) -> e.dir)
  |> List.filter (fun d -> Sys.file_exists (Node.log_path d))
  |> U.Circle_nodes.folders ~machine

let circle_folders ~said ~machine () =
  (match Circles.check_parent () with
  | Ok _ -> said := None
  | Error e ->
      if !said <> Some e then
        Printf.printf "%s supervise: %s\n%!" (Time_fmt.now ()) e;
      said := Some e);
  circle_dirs ~machine ()

(* Whether the machine's one service runs the node at [d]: a circle folder under the parent other
   than the standard node. Its service is the machine's, never one of its own. *)
let machine_runs d =
  let machine = Node.standard_dir () in
  (not (Node.is_standard d))
  && List.exists
       (fun f -> Node.canonical_dir f = Node.canonical_dir d)
       (circle_dirs ~machine ())

(* Retire every per-node service DIG-264 installed for [dir], then point it at the machine's
   release (Layout.share). *)
let prepare_circle_folder ~machine ~dir ~release =
  let c = Node.canonical_dir dir in
  let rec retire = function
    | [] -> Ok ()
    | (u : Service.unit_file) :: rest -> (
        if Option.map Node.canonical_dir u.data_dir <> Some c then retire rest
        else
          match Service.retire u with
          | Ok () ->
              Printf.printf "%s supervise: %s: retired its own service %s\n%!"
                (Time_fmt.now ()) dir u.name;
              retire rest
          | Error e ->
              Error
                (Printf.sprintf "its own service %s was not retired: %s" u.name
                   e))
  in
  match retire (Service.per_node_units ()) with
  | Error e -> Error e
  | Ok () -> (
      let exe = U.Layout.binary_in (U.Layout.release_dir machine release) in
      if not (Sys.file_exists exe) then Error (exe ^ " does not exist")
      else
        match U.Layout.share ~machine dir ~release with
        | () -> Ok ()
        | exception Unix.Unix_error (e, f, a) ->
            Error (Printf.sprintf "%s %s: %s" f a (Unix.error_message e))
        | exception Sys_error e -> Error e)

(* A circle folder's node: the machine's release, never updating itself, its output appended to
   the folder's own digestif.log as a service of its own wrote it. *)
let spawn_circle_node ~machine ~dir ~release =
  let exe = U.Layout.binary_in (U.Layout.release_dir machine release) in
  match
    Unix.openfile
      (Filename.concat dir "digestif.log")
      [ Unix.O_WRONLY; Unix.O_APPEND; Unix.O_CREAT; Unix.O_CLOEXEC ]
      0o600
  with
  | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e)
  | log ->
      Fun.protect
        ~finally:(fun () -> Unix.close log)
        (fun () ->
          match
            Unix.create_process exe
              [| exe; "run"; "--data-dir"; dir; "--no-self-update" |]
              Unix.stdin log log
          with
          | pid -> Ok pid
          | exception Unix.Unix_error (e, _, _) ->
              Error (exe ^ ": " ^ Unix.error_message e))

(* The circle folder whose node the supervisor's own child runs in the machine's place, chosen at
   each start of that child (Circle_nodes.stand_in) and prepared as every circle folder is: none
   while the standard place holds a node. A folder that cannot be prepared is passed over for the
   next; when none can be, the child runs the standard place, as before the circle folders, and
   says why. [stand_in] holds the choice, which the circle folders leave out. DIG-351 *)
let choose_stand_in ~machine ~stand_in () =
  let holds = Sys.file_exists (Node.log_path machine) in
  let rec pick previous = function
    | [] -> None
    | folders -> (
        match
          U.Circle_nodes.stand_in ~machine_holds_node:holds ~previous folders
        with
        | None -> None
        | Some d -> (
            let prepared =
              match U.Layout.good machine with
              | None -> Error "the machine has no good release"
              | Some release -> prepare_circle_folder ~machine ~dir:d ~release
            in
            match prepared with
            | Ok () -> Some d
            | Error e ->
                Printf.printf
                  "%s supervise: %s cannot run in the machine's place: %s\n%!"
                  (Time_fmt.now ()) d e;
                pick None (List.filter (( <> ) d) folders)))
  in
  let chosen = pick !stand_in (circle_dirs ~machine ()) in
  if chosen <> !stand_in then
    Printf.printf "%s supervise: %s\n%!" (Time_fmt.now ())
      (match chosen with
      | Some d ->
          Printf.sprintf
            "the standard place holds no node, so its release is judged by the \
             node of %s, run in its place"
            d
      | None -> "the node at the standard place runs");
  stand_in := chosen;
  chosen

let circle_node_ops ~machine ~stand_in (base : U.Supervisor.ops) :
    U.Circle_nodes.ops =
  let said = ref None in
  {
    folders =
      (fun () ->
        List.filter
          (fun d -> Some d <> !stand_in)
          (circle_folders ~said ~machine ()));
    release = (fun () -> U.Layout.good machine);
    prepare = prepare_circle_folder ~machine;
    spawn = spawn_circle_node ~machine;
    poll = base.poll;
    terminate = base.terminate;
    now = Unix.gettimeofday;
    log = (fun l -> Printf.printf "%s supervise: %s\n%!" (Time_fmt.now ()) l);
  }

(* This binary's launcher at the node's fixed path (Launcher), when the one there was built from
   other source. A launcher that cannot be written leaves the service starting the supervisor
   directly, as before there was one; [launcher_written] says whether it was, so a caller can try
   again. *)
let launcher_written dir =
  match U.Launcher.ensure dir with
  | Ok U.Launcher.Installed ->
      Printf.printf "%s service: installed the launcher %s\n%!"
        (Time_fmt.now ()) (U.Launcher.path dir);
      true
  | Ok (Unchanged | Not_used) -> true
  | Error e ->
      Printf.eprintf "%s service: %s\n%!" (Time_fmt.now ()) e;
      false

let ensure_launcher dir = ignore (launcher_written dir)

(* The service's process (Supervisor): the last healthy release's binary, running the current one,
   and under the machine's service every circle folder's node beside it (Circle_nodes). *)
let supervise =
  cmd "supervise"
    "Run `current/bin/digestif run` and keep a switch only once the new \
     release reports healthy; otherwise move back to the last healthy release. \
     This is what the service runs (docs/releases.md)."
    Term.(
      const (fun dir ->
          let dir = node_dir dir in
          let on_signal _ = U.Supervisor.stop_requested := true in
          Sys.set_signal Sys.sigterm (Sys.Signal_handle on_signal);
          Sys.set_signal Sys.sigint (Sys.Signal_handle on_signal);
          (* The commands on PATH name good, so they follow every release it keeps; each start
             moves an install's older link onto it (Cli_links). *)
          U.Cli_links.link_default ~dir ();
          (* The supervisor is always a release that was healthy, so it is the one that writes the
             launcher; the node's next start names it in the plist (refresh_service). *)
          ensure_launcher dir;
          let on_trial = function
            | U.Supervisor.Healthy v ->
                Printf.printf "%s supervise: %s is healthy\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v)
            | Rolled_back (v, why) ->
                Printf.printf "%s supervise: rolled back %s: %s\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v) why
            | Interrupted v ->
                Printf.printf "%s supervise: stopped during the trial of %s\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v)
            | Restarted (v, why) ->
                Printf.printf "%s supervise: starting %s again on trial: %s\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v) why
          in
          let on_crash = function
            | U.Supervisor.Crashed_back (v, to_) ->
                Printf.printf
                  "%s supervise: %s kept crashing; went back to %s\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v)
                  (U.Version.to_string to_)
            | Crashed_stayed (v, why) ->
                Printf.printf "%s supervise: %s kept crashing; stays: %s\n%!"
                  (Time_fmt.now ()) (U.Version.to_string v) why
          in
          let runs_circles = Node.is_standard dir in
          let stand_in = ref None in
          let node () =
            if runs_circles then choose_stand_in ~machine:dir ~stand_in ()
            else None
          in
          let ops = U.Supervisor.real_ops ~runs_circles ~node ~dir () in
          let circles = ref U.Circle_nodes.empty in
          let cops = circle_node_ops ~machine:dir ~stand_in ops in
          (* The supervisor looks at its child once a second; the circle folders' nodes are looked
             at on the same beat. *)
          let ops =
            if not runs_circles then ops
            else
              {
                ops with
                sleep =
                  (fun s ->
                    (circles :=
                       try U.Circle_nodes.tick cops !circles
                       with e ->
                         Printf.printf "%s supervise: circle folders: %s\n%!"
                           (Time_fmt.now ()) (Printexc.to_string e);
                         !circles);
                    ops.sleep s);
              }
          in
          let status = U.Supervisor.run ~on_trial ~on_crash ops dir in
          U.Circle_nodes.stop cops !circles;
          match status with
          | U.Supervisor.Exited n -> exit n
          | Signaled _ -> exit 1)
      $ data_dir)

let update_state dir f =
  let path = U.Schedule.state_path (node_dir dir) in
  U.State.with_lock path @@ fun () ->
  let s = ok_or_die (U.State.load path) in
  U.State.save path (ok_or_die (f s))

let update_pin =
  let v = Arg.(required & pos 0 (some string) None & info [] ~docv:"VERSION") in
  cmd "pin" "Install only VERSION from now on; nothing newer."
    Term.(
      const (fun dir v ->
          update_state dir (fun s ->
              Result.map
                (fun v -> { s with U.State.pin = Some v })
                (U.Version.of_string v)))
      $ data_dir $ v)

let update_retry =
  let v = Arg.(required & pos 0 (some string) None & info [] ~docv:"VERSION") in
  cmd "retry"
    "Take another try at VERSION: forget that the node refused it, or end the \
     wait before its next try, and check for updates. A running node checks \
     within seconds; `digestif update apply` checks from this command."
    Term.(
      const (fun dir v ->
          let dir = node_dir dir in
          let v = ok_or_die (U.Version.of_string v) in
          ok_or_die (U.Schedule.retry ~dir ~now:(Unix.gettimeofday ()) v);
          Printf.printf
            "release %s will be tried again at the next update check\n"
            (U.Version.to_string v))
      $ data_dir $ v)

let update_unpin =
  cmd "unpin" "Follow the newest release again."
    Term.(
      const (fun dir ->
          update_state dir (fun s -> Ok { s with U.State.pin = None }))
      $ data_dir)

(* the daily acts *)

let source_label : Decisions.source -> string = function
  | Decided -> "decided"
  | Lapsed -> "lapsed"
  | Answered -> "answered"

(* The relay half of a pass (docs/releases.md, Relay releases), after the update state has the
   circle's revocations: record what each relay reported (Relay_deploy.Lag), then deploy the relay
   this node operates when a newer signed relay release is announced (Relay_deploy.Deploy). *)
let relay_pass (n : Node.t) (r : Sync.report) (p : Digestif_daily.Daily.report)
    =
  Digestif_relay_deploy.Lag.record n r;
  match p.relay_releases with
  | Error e ->
      Printf.eprintf "%s relay: the circle's relay releases were not read: %s\n"
        (Time_fmt.now ()) e
  | Ok releases ->
      List.iter
        (fun o ->
          Printf.printf "%s relay: %s\n" (Time_fmt.now ())
            (Digestif_relay_deploy.Deploy.outcome_to_string o))
        (Digestif_relay_deploy.Deploy.pass ~fold:r.fold ~dir:n.dir n ~releases
           ~now:(Unix.gettimeofday ()))

let report_daily (p : Daily.report) =
  report_release_revocations p.release_revocations;
  report_signer_sets p.signer_sets;
  (match p.mail_key with
  | Mail_key.Appended h -> Printf.printf "mail key\tadmitting %s\n" h
  | Needs_phrase ->
      print_endline
        "mail key\tnot admitted; run digestif device publish --role mail"
  | Admitted | Waiting -> ());
  List.iter
    (fun (a : Decisions.ask) ->
      match a.outcome with
      | Some o ->
          Printf.printf "ask %s\t%s\t%s%s\n" a.key o.option
            (source_label o.source)
            (match a.revoke with
            | Some h -> "\trevoke " ^ h ^ "; the next sync pushes it"
            | None -> "")
      | None -> ())
    p.settled;
  List.iter
    (fun (a : Asks.t) ->
      Printf.printf
        "ask %s\tlapsed; revoking takes the phrase: digestif asks answer %s \
         revoke\n"
        a.key a.key)
    p.needs_phrase;
  (match p.digest with
  | Ok (Some { stopped = Some why; digest; relay; _ }) ->
      Printf.printf "digest %s\tmail stopped notice\tmail via %s\t%s\n" digest
        relay why
  | Ok (Some w) ->
      Printf.printf "digest %s\t%d asks\tmail via %s\n" w.digest
        (List.length w.asks) w.relay
  | Ok None -> ()
  | Error e -> Printf.printf "digest\tnot written: %s\n" e);
  List.iter
    (fun (s : Daily_digest.sent) ->
      Printf.printf "mail %s\t%s\n" s.digest
        (match s.result with
        | Ok Sent -> "sent"
        | Ok Already_sent -> "already sent"
        | Error e -> if s.kept then "kept: " ^ e else e))
    p.sent

let digest_email =
  let address =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"ADDRESS")
  in
  cmd "email"
    "Where the daily digest is mailed. Until it is set, none is written."
    Term.(
      const (fun dir address ->
          with_node dir (fun n ->
              match Daily_digest.set_email n address with
              | Ok _ -> ()
              | Error e -> die "%s" e))
      $ data_dir $ address)

let digest_hour =
  let hour = Arg.(required & pos 0 (some int) None & info [] ~docv:"HOUR") in
  cmd "hour"
    "The local hour, 0 to 23, after which the day's digest is written. \
     Defaults to 7."
    Term.(
      const (fun dir hour ->
          with_node dir (fun n ->
              match Daily_digest.set_hour n hour with
              | Ok _ -> ()
              | Error e -> die "%s" e))
      $ data_dir $ hour)

let phone_add =
  let code =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"CODE" ~doc:"The pairing code the phone shows (p2....).")
  in
  cmd "add"
    "Pair a phone: admit the key its pairing code carries, signed by the \
     identity re-derived from the phrase on stdin, with the enrollment that \
     hands the phone this member's encryption key. The next sync appends it."
    Term.(
      const (fun dir code ->
          with_node dir (fun n ->
              let hash, key =
                ok_or_die
                  (Result.map_error Phones.error_message
                     (Phones.add n ~phrase:(read_phrase ()) ~code))
              in
              Printf.printf "%s\t%s\n" hash key))
      $ data_dir $ code)

(* invites *)

module Inv = Digestif_invite

(* "Roman Cherkasov <roman@example.com>". *)
let parse_guest s =
  match (String.index_opt s '<', String.index_opt s '>') with
  | Some i, Some j
    when j > i + 1
         && String.trim (String.sub s (j + 1) (String.length s - j - 1)) = "" ->
      let name = String.trim (String.sub s 0 i) in
      let email = String.trim (String.sub s (i + 1) (j - i - 1)) in
      Ok { Inv.Dinner.name; email }
  | _ -> Error (Printf.sprintf "%S: name a guest as \"Full Name <email>\"" s)

let guest_conv =
  Arg.conv
    ( (fun s -> Result.map_error (fun e -> `Msg e) (parse_guest s)),
      fun ppf (g : Inv.Dinner.guest) ->
        Format.fprintf ppf "%s <%s>" g.name g.email )

let print_email (e : Inv.Invite_email.t) =
  Printf.printf "To: %s\nSubject: %s\n\n%s\n\n%s\n\n" e.to_ e.subject e.text
    (Inv.Invite_email.mailto e)

(* The admins as this node holds the signer set (DES-85466): the circle's own when its root names
   them (Circle_admins, DIG-265), else the set in its update state, which every adopted signer-set
   change advances (Circle_signer_set), and whether this machine's
   signer.json names one of their keys. A member is an admin when their release key is in the set,
   and only an admin starts an invite. ISS-88005 *)
let release_admins n =
  let set =
    match
      Digestif_update.Circle_admins.trust
        ~state_path:(Digestif_update.Schedule.state_path n.Node.dir)
        n
    with
    | Ok trust -> trust.signers
    | Error e -> die "the update state could not be read: %s" e
  in
  (* The circle's own admin key, which circle found made for it and keeps in the keystore beside its
     device key, or this machine's signer.json key. *)
  let own =
    (match Keystore.get_signing_key n.Node.keystore "admin" with
      | Ok (Some k) -> [ Keys.public k ]
      | _ -> [])
    @ Option.to_list (Digestif_update.Signer_halt.own_key ())
  in
  let mine =
    List.exists
      (fun (s : Digestif_update.Release.signer) -> List.mem s.key own)
      set
  in
  (mine, List.map (fun (s : Digestif_update.Release.signer) -> s.name) set)

let names_list = function
  | [] -> ""
  | [ a ] -> a
  | l ->
      let rev = List.rev l in
      String.concat ", " (List.rev (List.tl rev)) ^ " or " ^ List.hd rev

(* A circle that has a root admits a guest only with an admission every admin signed, so a later
   invite is never a dinner this node writes alone. An admin's agent fills the invite page for each
   guest, and the admin reads it, sends it and signs it with digestif-update approve like every
   other admin; a member who is not an admin is told which admins can invite. *)
let invite_by_approval n ~guests ~message ~role =
  let admin, admins = release_admins n in
  (* While a revoked key is in the signer set no admission counts, so no node starts one
     (Signer_halt). *)
  (match
     Digestif_update.Signer_halt.admission_refusal
       ~halted:
         (Digestif_update.Signer_halt.of_node
            ~state_path:(Digestif_update.Schedule.state_path n.Node.dir)
            n)
   with
  | Some why -> die "%s" why
  | None -> ());
  if not admin then
    die
      "only an admin can invite someone to this circle, since every admin \
       signs each invite; ask %s to invite %s. (An admin holds the circle's \
       admin key in its folder's keystore, or names it in signer.json as \
       public_key.)"
      (names_list admins)
      (names_list (List.map (fun (g : Inv.Dinner.guest) -> g.name) guests))
  else
    let base =
      Option.value
        (Log.get_config n.Node.log Digestif_web.Api.k_ui_url)
        ~default:"http://127.0.0.1:7420"
    in
    let approve =
      match Circles.id_of_dir n.Node.dir with
      | Some id -> "digestif-update approve --circle " ^ id
      | None -> "digestif-update approve"
    in
    Printf.printf
      "Every admin signs an invite before it is sent. Open each page, read the \
       email, and press Ask the admins; then sign it with %s like every other \
       admin. The node writes the dinner and the email's install command and \
       expiry after the last signature.\n"
      approve;
    List.iter
      (fun (g : Inv.Dinner.guest) ->
        Printf.printf "\n%s\t%s\n" g.name
          (base ^ Inv.Approved_invite.invite_page ~guest:g ~role ~message))
      guests

let invite_message =
  Arg.(
    value
    & opt (some string) None
    & info [ "message" ] ~docv:"TEXT"
        ~doc:
          "The host's own lines every guest's email opens with, below the \
           greeting and above the paragraph every invite carries. Ask the host \
           what they want to say; - reads them from stdin.")

let read_message = function
  | Some "-" -> In_channel.input_all stdin
  | Some m -> m
  | None -> ""

let invite_create =
  let role =
    Arg.(
      value
      & opt (enum [ ("member", "member"); ("admin", "admin") ]) "member"
      & info [ "role" ] ~docv:"member|admin"
          ~doc:
            "The role a guest is invited to: admin is followed by a promotion \
             every admin signs once the guest joins.")
  in
  let guests =
    Arg.(
      non_empty & opt_all guest_conv []
      & info [ "guest" ] ~docv:"\"NAME <EMAIL>\""
          ~doc:"A guest to invite. Repeatable.")
  in
  Term.(
    const (fun dir guests message role ->
        let message =
          ok_or_die (Inv.Invite_email.message_of_string (read_message message))
        in
        with_node dir (fun n ->
            if Node.root n = None then
              die
                "this node has no circle yet; found one with digestif circle \
                 found --name NAME, which can invite its first guests too"
            else invite_by_approval n ~guests ~message ~role))
    $ data_dir $ guests $ invite_message $ role)

(* FOUNDING A CIRCLE (docs/design.md, Circles; docs/protocol.md, Hosted circles). One command sets up
   the circle's folder, phrase, keys and admin key, signs the root naming every relay it asks, and
   asks each relay to host it: vouched by the founder's circle there, or, with --relay, as the home
   circle of a relay the founder operates and that has none yet. When every relay refuses it,
   everything it made is removed, so no circle exists that no relay holds; a relay that did not
   answer may hold the root, so then nothing is removed. *)

module Founding = Inv.Founding
module Operate = Digestif_relay_deploy.Operate

let admin_key_name = "admin"

(* The folder a founding sets up: --data-dir, else ~/digestif/<--circle, else the name's slug>.
   A folder already holding a circle is refused. Answers the folder and what it held before this
   run, None when it did not exist: a founding no relay took removes only what this run made. *)
let founding_dir ~data_dir ~circle ~name =
  let id () =
    match circle with
    | Some id -> id
    | None -> (
        match Circles.id_of_name name with
        | "" ->
            die
              "the name %S makes no circle id; give one with --circle ID \
               (lower-case letters, digits and hyphens)"
              name
        | id -> id)
  in
  let dir =
    match (data_dir, circle) with
    | Some _, Some _ -> die "give --data-dir or --circle, not both"
    | Some d, None -> d
    | None, _ -> ok_or_die (Circles.dir ~create:true (id ()))
  in
  (match Circles.summary dir with
  | Some { root = Some root; _ } ->
      die
        "%s already holds the circle %s; pick another id with --circle ID \
         (digestif circle list names each)"
        dir
        (Relay_url.short_root root)
  | _ -> ());
  let before =
    match Sys.readdir dir with
    | entries -> Some (Array.to_list entries)
    | exception Sys_error _ -> None
  in
  (dir, before)

(* The founder's name: --from, else their card in this node, else their card in another circle of
   theirs on this machine. *)
let card_name_in dir =
  if not (Sys.file_exists (Node.log_path dir)) then None
  else
    with_node (Some dir) (fun n ->
        match Log.get_config n.Node.log Node.k_identity with
        | None -> None
        | Some id ->
            Option.map
              (fun ((c : Bodies.card), _) -> c.card_name)
              (Hashtbl.find_opt (Node.fold n).cards id))

let founder_name ~from ~dir (others : Founding.other list) =
  match from with
  | Some f -> f
  | None -> (
      match
        List.find_map card_name_in
          (dir :: List.map (fun (o : Founding.other) -> o.dir) others)
      with
      | Some f -> f
      | None ->
          die
            "name yourself with --from NAME: the card the circle reads you by \
             and the name the invite emails are signed with")

(* What a founding made, so a founding no relay took removes exactly that. *)
type made = {
  folder : bool;  (** the folder did not hold a node before *)
  before : string list option;
      (** the folder's entries before this run, None when this run made the
          folder *)
  phrase : string option;
      (** the recovery phrase this run made, shown once the circle is founded *)
  keys : string list;  (** keystore entries this run created *)
  root : string option;  (** the root it signed *)
  ledger : Inv.Host_watch.ledger option;
      (** the invite ledger before the root, when the folder held a node *)
}

let rec remove_tree p =
  match (Unix.lstat p).st_kind with
  | Unix.S_DIR ->
      Array.iter (fun e -> remove_tree (Filename.concat p e)) (Sys.readdir p);
      Unix.rmdir p
  | _ -> Sys.remove p
  | exception Unix.Unix_error _ -> ()

let forget_root (n : Node.t) (m : made) =
  Option.iter
    (fun root ->
      Log.delete n.log root;
      Log.exec n.log "DELETE FROM config WHERE key = ?" [ Log.s Node.k_root ])
    m.root

(* Remove what a founding made and nothing else. A folder this run made goes whole; in a folder that
   already existed, only the entries this run added go, so a file that was there before is never
   touched, and a log that was there keeps its file with the root and the keys' config entries this
   run wrote taken out of it. *)
let unmake (n : Node.t) (m : made) =
  List.iter (fun k -> ignore (n.keystore.delete k)) m.keys;
  if m.folder then begin
    let log_name = Filename.basename (Node.log_path n.dir) in
    let had_log =
      match m.before with Some b -> List.mem log_name b | None -> false
    in
    if had_log then begin
      forget_root n m;
      List.iter
        (fun k -> Log.exec n.log "DELETE FROM config WHERE key = ?" [ Log.s k ])
        Node.[ k_identity; k_device; k_mail; k_encryption; k_hybrid ]
    end;
    Node.close n;
    match m.before with
    | None -> remove_tree n.dir
    | Some before ->
        let kept e =
          List.mem e before || (had_log && String.starts_with ~prefix:log_name e)
        in
        Array.iter
          (fun e -> if not (kept e) then remove_tree (Filename.concat n.dir e))
          (try Sys.readdir n.dir with Sys_error _ -> [||])
  end
  else begin
    forget_root n m;
    Option.iter (fun l -> ignore (Inv.Host_watch.save n.dir l)) m.ledger
  end

(* Set up the folder's node: a new recovery phrase, the device and mail keys, and the circle's own
   admin key unless [admin_key] names one the founder holds. A folder already set up (digestif init)
   keeps its keys. The phrase is shown once the circle is founded, never for one no relay took. *)
let set_up (n : Node.t) ~admin_key =
  let folder = Log.get_config n.Node.log Node.k_identity = None in
  let phrase, keys =
    if not folder then (None, [])
    else begin
      let phrase = Phrase.generate () in
      let d = ok_or_die (Node.init n ~phrase) in
      ok_or_die (Mail_key.prepare n ~identity:d.identity);
      (* codegen-lint-ignore: keystore key names (encryption, hybrid included), not key roles *)
      (Some phrase, [ "device"; "mail"; "encryption"; "hybrid" ])
    end
  in
  let admin, keys =
    match admin_key with
    | Some k -> (
        match Keys.parse_ed25519 (String.trim k) with
        | Ok k -> (k, keys)
        | Error e -> die "--admin-key: %s" e)
    | None -> (
        match Keystore.get_signing_key n.keystore admin_key_name with
        | Ok (Some k) -> (Keys.public k, keys)
        | Ok None ->
            let k = Crypto.generate_signing_key () in
            ok_or_die (Keystore.put_signing_key n.keystore admin_key_name k);
            (Keys.public k, keys @ [ admin_key_name ])
        | Error e -> die "the keystore: %s" e)
  in
  (folder, phrase, keys, admin)

let show_phrase ~name = function
  | None -> ()
  | Some phrase ->
      Printf.printf
        "\n\
         The recovery phrase of %s, shown this once. Write it down: it is this \
         circle's identity, and nothing else restores it.\n\n\
         %s\n\n"
        name phrase

(* Each guest's code names a relay that hosts the circle, the first one: the guest's app reads the
   root there. A code is not signed into the root, so it is chosen once the relays answered. *)
let codes_on (d : Inv.Dinner.t) relay =
  {
    d with
    invites =
      List.map
        (fun (i : Inv.Dinner.invite) -> { i with code = { i.code with relay } })
        d.invites;
  }

(* A relay that answered for the circle, as the founding prints it. *)
let report_answers ~root answers =
  List.iter
    (fun (base, a) -> print_endline (Founding.answer_line ~base ~root a))
    answers

(* The rest of a founding once at least one relay hosts the circle: the node reads each address,
   the relay messages, the founder's card, the lines to run for each refused relay, and the guests'
   emails. *)
let finish_founding (n : Node.t) ~id ~from ~carded ~relay_messages ~phrase
    (inv : Inv.Invite_node.invited) answers =
  let hosted = Founding.hosted answers in
  List.iter (fun (_, addr) -> Log.add_relay n.log addr) hosted;
  if relay_messages then
    List.iter
      (fun (_, address) ->
        match Founding.relay_message n ~address with
        | Ok _ -> ()
        | Error e ->
            Printf.eprintf
              "digestif: the relay message for %s was not written: %s\n" address
              e)
      hosted;
  if not carded then
    ignore
      (ok_or_die
         (Inv.Invite_node.write_card n ~name:from
            ~agent_name:(Inv.Invite_node.default_agent_name from)));
  Printf.printf "\nHosted on %d of %d relays.\n" (List.length hosted)
    (List.length answers);
  List.iter
    (fun (base, a) ->
      match a with
      | Founding.Hosted _ -> ()
      | _ ->
          Printf.printf "Once it clears: digestif relay add %s --circle %s\n"
            base id)
    answers;
  show_phrase ~name:inv.dinner.label phrase;
  Printf.printf "\ncircle %s\nid %s\nroot %s\nfolder %s\n\n" inv.dinner.label id
    (Relay_url.short_root inv.dinner_hash)
    n.dir;
  let dinner =
    match hosted with
    | (base, _) :: _ -> codes_on inv.dinner base
    | [] -> inv.dinner
  in
  List.iter
    (fun i ->
      print_email
        (Inv.Invite_email.render ~host_name:from ~message:inv.message ~dinner i))
    dinner.invites;
  match sync_node n with
  | Ok _ -> ()
  | Error e ->
      Printf.eprintf
        "digestif: the circle is founded; its node sends the rest at its next \
         sync: %s\n"
        e

let nothing_founded () =
  prerr_endline "digestif: No relay hosts this circle; nothing was founded";
  exit 1

(* No relay said it hosts the circle, but [unknown] relays did not answer, so each may hold the root:
   nothing is removed, since the folder's keys may be all that is left of a hosted circle. The
   recovery phrase is shown, and the line that asks each relay again, which a relay holding the root
   answers as hosted. *)
let founding_unknown ~id ~name ~dir ~phrase unknown =
  show_phrase ~name phrase;
  Printf.eprintf
    "digestif: the circle %s may be hosted: %d relay(s) did not answer, so its \
     folder %s and its keys are kept.\n"
    name (List.length unknown) dir;
  List.iter
    (fun (base, _) ->
      Printf.eprintf
        "Ask again once it answers: digestif relay add %s --circle %s\n" base id)
    unknown;
  exit 1

(* The relay's Cloudflare details and deploy token, asked for when no flag names them; the token at
   a hidden prompt, never from an argv or a file. *)
let ask given prompt =
  match given with
  | Some v when String.trim v <> "" -> String.trim v
  | _ -> (
      prerr_string prompt;
      flush stderr;
      match In_channel.input_line stdin with
      | Some l when String.trim l <> "" -> String.trim l
      | _ -> die "%s" ("no answer to: " ^ String.trim prompt))

let ask_setup ~account_id ~worker ~database_id : Operate.setup =
  let account_id = ask account_id "Cloudflare account id: " in
  let worker = ask worker "Worker name: " in
  let database_id = ask database_id "D1 database id: " in
  let token =
    ok_or_die
      (Digestif_update.Sign_next.read_hidden
         ~prompt:"Paste the relay's deploy token (it is not shown): " ())
  in
  { account_id; worker; database_id; token = String.trim token }

(* Sign the root in the folder's node: the founder's admin key as the circle's admins, [relays] as
   the relays it lists. Answers the invited root, its signed envelope, and what was made so far. *)
let sign_root (n : Node.t) ~before ~admin_key ~name ~from ~relays ~message ~ttl
    guests =
  let ledger =
    if Log.get_config n.Node.log Node.k_identity = None then None
    else Result.to_option (Inv.Host_watch.load n.dir)
  in
  let folder, phrase, keys, admin = set_up n ~admin_key in
  let made = { folder; before; phrase; keys; root = None; ledger } in
  (* The founder's admin key, bound to the founder's identity (docs/protocol.md, circle). *)
  let admins =
    [
      {
        Approval.name = from;
        key = admin;
        identity = Log.get_config n.Node.log Node.k_identity;
      };
    ]
  in
  match
    Inv.Invite_node.found n ~add_relays:false ~admins ~name ~relays ~message
      ~ttl guests
  with
  | Error e ->
      unmake n made;
      die "%s" e
  | Ok inv -> (
      let made = { made with root = Some inv.dinner_hash } in
      match Log.find n.log inv.dinner_hash with
      | Some row -> (inv, row.signed, made)
      | None ->
          unmake n made;
          die "the root %s is not in the log it was written to" inv.dinner_hash)

(* Found against the relays the founder's other circles use: each asked with a voucher from the
   founder's circle there. *)
let found_hosted ~dir ~before ~id ~name ~guests ~from ~message ~ttl ~admin_key
    ~others ~relays =
  with_node (Some dir) (fun n ->
      let inv, signed, made =
        sign_root n ~before ~admin_key ~name ~from ~relays ~message ~ttl guests
      in
      let answers =
        Founding.ask_all others ~root:inv.dinner_hash signed relays
      in
      report_answers ~root:inv.dinner_hash answers;
      if Founding.hosted answers = [] then
        begin match Founding.unknown answers with
        | [] ->
            unmake n made;
            nothing_founded ()
        | unknown ->
            founding_unknown ~id ~name:inv.dinner.label ~dir:n.dir
              ~phrase:made.phrase unknown
        end
      else
        finish_founding n ~id ~from ~carded:false ~relay_messages:true
          ~phrase:made.phrase inv answers)

(* Found a first circle on the relay the founder operates (docs/design.md, Who may found a circle on
   a relay): the relay must have no home; its Cloudflare details and token are checked before
   anything is stored; the new root becomes its HOME_ROOT and is appended with no voucher; then the
   token and relay-deploy.json are stored in the new folder, and the circle's relay message makes
   this node its operator. A failure removes what was made and clears a HOME_ROOT it wrote. *)
let found_home ~dir ~before ~id ~name ~guests ~from ~message ~ttl ~admin_key
    ~url ~account_id ~worker ~database_id =
  let base = Relay_url.base_of url in
  let info = ok_or_die (Operate.homeless ~url:base ()) in
  let setup = ask_setup ~account_id ~worker ~database_id in
  let checked =
    ok_or_die (Operate.check_token Digestif_relay_deploy.Cloudflare.curl setup)
  in
  with_node (Some dir) (fun n ->
      let inv, signed, made =
        sign_root n ~before ~admin_key ~name ~from ~relays:[ base ] ~message
          ~ttl guests
      in
      let root = inv.dinner_hash in
      let fail ~home why =
        (if home then
           match Operate.write_home ~url:base setup None with
           | Ok () -> ()
           | Error e ->
               Printf.eprintf
                 "digestif: HOME_ROOT on %s was not cleared (%s); clear it in \
                  the Worker's settings\n"
                 base e);
        unmake n made;
        prerr_endline ("digestif: " ^ why);
        nothing_founded ()
      in
      (match Operate.write_home ~url:base setup (Some root) with
      | Ok () -> ()
      | Error e -> fail ~home:true ("HOME_ROOT was not written: " ^ e));
      let answer = Founding.ask ~base ~root signed in
      report_answers ~root [ (base, answer) ];
      match answer with
      | Founding.Hosted address ->
          (* Writing HOME_ROOT served a new Worker version: that one is the first rollback target. *)
          let serving =
            match
              Digestif_relay_deploy.Cloudflare.serving_version
                Digestif_relay_deploy.Cloudflare.curl ~token:setup.token
                ~account_id:setup.account_id ~worker:setup.worker
            with
            | Ok v -> v
            | Error _ -> checked
          in
          (match
             Operate.store n ~url:address ~existing:None ~serving
               ~reported:info.relay_version setup
           with
          | Ok () -> ()
          | Error e -> fail ~home:true ("the deploy token was not stored: " ^ e));
          finish_founding n ~id ~from ~carded:false ~relay_messages:true
            ~phrase:made.phrase inv
            [ (base, answer) ];
          Printf.printf "This node deploys %s from each signed relay release.\n"
            address
      | Founding.Failed e ->
          (* The relay may hold the root as its home: HOME_ROOT stays, and the token is stored so
             this node deploys the relay once a repeat of the append finds the circle hosted. *)
          (match
             Operate.store n
               ~url:(Relay_url.address ~base ~root)
               ~existing:None ~serving:checked ~reported:info.relay_version
               setup
           with
          | Ok () -> ()
          | Error e ->
              Printf.eprintf "digestif: the deploy token was not stored: %s\n" e);
          founding_unknown ~id ~name:inv.dinner.label ~dir:n.dir
            ~phrase:made.phrase
            [ (base, e) ]
      | _ -> fail ~home:true "the relay did not take the root")

let circle_found =
  let name =
    Arg.(
      required
      & opt (some string) None
      & info [ "name" ] ~docv:"NAME"
          ~doc:"The circle's name, which every invite email's subject names.")
  in
  let guests =
    Arg.(
      value & opt_all guest_conv []
      & info [ "guest" ] ~docv:"\"NAME <EMAIL>\""
          ~doc:
            "A first guest to invite in the root; repeatable. With none, the \
             circle starts with its founder alone.")
  in
  let relays =
    Arg.(
      value & opt_all string []
      & info [ "ask" ] ~docv:"URL"
          ~doc:
            "A relay to ask to host the circle, by its base url; repeatable. \
             Defaults to every relay your other circles on this machine use.")
  in
  let relay =
    Arg.(
      value
      & opt (some string) None
      & info [ "relay" ] ~docv:"URL"
          ~doc:
            "Found your first circle on the relay you operate at URL, which \
             has no home circle yet: take its Cloudflare details and deploy \
             token, make the new circle its home (HOME_ROOT), and set this \
             node up to deploy it.")
  in
  let from =
    Arg.(
      value
      & opt (some string) None
      & info [ "from" ] ~docv:"NAME"
          ~doc:
            "The founder's name: the card the circle reads them by, and the \
             name the emails are signed with. Defaults to your card in another \
             circle of yours.")
  in
  let hours =
    Arg.(
      value & opt int 72
      & info [ "expires-in" ] ~docv:"HOURS"
          ~doc:"How long each invite code works.")
  in
  let admin_key =
    Arg.(
      value
      & opt (some string) None
      & info [ "admin-key" ] ~docv:"ED25519_KEY"
          ~doc:
            "An admin key you already hold, the ed25519:... public half, to \
             name as the circle's first admin. Defaults to an admin key made \
             for this circle and kept in the keystore beside its device key.")
  in
  let opt name doc =
    Arg.(value & opt (some string) None & info [ name ] ~docv:"VALUE" ~doc)
  in
  let account_id =
    opt "account-id" "With --relay: the Cloudflare account the relay lives in."
  in
  let worker = opt "worker" "With --relay: the relay Worker's name." in
  let database_id =
    opt "database-id" "With --relay: the relay's D1 database id."
  in
  cmd "found"
    "Found a circle in one command: set up its folder under ~/digestif (its id \
     is --circle, else the name's slug), a recovery phrase shown once, its \
     keys and an admin key of its own; sign the root, naming you as founder \
     and admin, any first guests, and every relay it asks; and ask each relay \
     to host it at the circle's address there, vouched by your other circle on \
     that relay. Each refusal is printed with what it means, and digestif \
     relay add URL --circle ID asks a refused relay again once it clears. When \
     every relay refuses the circle, everything this made is removed, and \
     nothing that was in its folder before; when a relay did not answer, it \
     may hold the circle, so nothing is removed and the recovery phrase is \
     shown. The machine's Digestif service starts the new circle's node. With \
     --relay URL, a person in no circle founds their first on the relay they \
     operate."
    Term.(
      const
        (fun
          data_dir
          circle
          name
          guests
          relays
          relay
          from
          message
          hours
          admin_key
          account_id
          worker
          database_id
        ->
          let message = read_message message in
          (* The message is checked before anything is made. *)
          let _ =
            if guests = [] then ()
            else ignore (ok_or_die (Inv.Invite_email.message_of_string message))
          in
          let dir, before = founding_dir ~data_dir ~circle ~name in
          let id =
            Option.value (Circles.id_of_dir dir)
              ~default:
                (match circle with
                | Some c -> c
                | None -> Circles.id_of_name name)
          in
          let others = Founding.others ~except:dir () in
          let from = founder_name ~from ~dir others in
          let ttl = Ptime.Span.of_int_s (hours * 3600) in
          match relay with
          | Some url ->
              found_home ~dir ~before ~id ~name ~guests ~from ~message ~ttl
                ~admin_key ~url ~account_id ~worker ~database_id
          | None ->
              let relays =
                match relays with
                | [] -> Founding.default_relays others
                | rs -> List.map Relay_url.base_of rs
              in
              if relays = [] then
                die
                  "no relay to ask: none of your circles on this machine uses \
                   one. Found your first circle on a relay you operate with \
                   digestif circle found --relay URL, or be invited into a \
                   circle and found from it";
              found_hosted ~dir ~before ~id ~name ~guests ~from ~message ~ttl
                ~admin_key ~others ~relays)
      $ data_dir_arg $ circle_arg $ name $ guests $ relays $ relay $ from
      $ invite_message $ hours $ admin_key $ account_id $ worker $ database_id)

(* Every circle's node on this machine (docs/design.md, Circles): each id under ~/digestif, and the
   default node when no id names it. *)
let circle_list =
  cmd "list"
    "List every circle's node on this machine, one per line: its id (the name \
     --circle takes), the circle's name, its root's short form (its first 12 \
     hex digits; digestif circle --circle ID prints it whole), its web UI's \
     address, its last sync, and its data directory. The default node \
     (\\$DIGESTIF_HOME, else the platform's application data directory) is \
     listed as default until an id links it. Anything under ~/digestif that is \
     not a node or a link is left out, and named on stderr."
    Term.(
      const (fun () ->
          let line id dir =
            match Circles.summary dir with
            | None -> Printf.printf "%s\t\t\t\t\t%s (no node set up)\n" id dir
            | Some s ->
                let ui =
                  match s.ui_url with
                  | Some u -> u
                  | None ->
                      Printf.sprintf "http://127.0.0.1:%d"
                        (ui_port_of (Some dir) None)
                in
                Printf.printf "%s\t%s\t%s\t%s\t%s\t%s\n" id
                  (if s.name = "" then "-" else s.name)
                  (Option.fold ~none:"-" ~some:Relay_url.short_root s.root)
                  ui
                  (Option.value s.last_sync ~default:"never")
                  dir
          in
          (match Circles.check_parent () with
          | Ok _ -> ()
          | Error e -> Printf.eprintf "digestif: %s\n%!" e);
          let entries = Circles.entries () in
          List.iter (fun (e : Circles.entry) -> line e.id e.dir) entries;
          let default = Node.default_dir () in
          if
            Sys.file_exists (Node.log_path default)
            && not
                 (List.exists
                    (fun (e : Circles.entry) -> e.dir = default)
                    entries)
          then line "default" default)
      $ const ())

let circle_link =
  let id =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"ID"
          ~doc:
            "The id to link it as. Defaults to the slug of the circle's name.")
  in
  cmd "link"
    "Make ~/digestif/ID a link to this node (--data-dir, else the default \
     node), so --circle ID selects it and digestif circle list names it. The \
     node stays where it is: its keys, its service and its join link name its \
     path. Linking the same node again changes nothing."
    Term.(
      const (fun dir id ->
          let dir = node_dir dir in
          let id =
            match id with
            | Some id -> id
            | None -> (
                match Circles.summary dir with
                | None -> die "no node is set up in %s" dir
                | Some { name = ""; _ } ->
                    die "this node holds no named circle yet; give the ID"
                | Some { name; _ } -> Circles.id_of_name name)
          in
          let path = ok_or_die (Circles.link ~id ~target:dir) in
          Printf.printf "%s\t%s -> %s\n" id path dir)
      $ data_dir $ id)

let circle =
  Cmd.group ~default:circle_print
    (* codegen-lint-ignore: CLI command group name, not an envelope kind *)
    (Cmd.info "circle" ~doc:circle_doc)
    [ circle_found; circle_list; circle_link ]

let invite_email =
  let guest =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"GUEST")
  in
  cmd "email"
    "Print the email of an invite the admins signed, its install command and \
     expiry filled in, with its mailto: link, to send to the guest. GUEST is \
     their name or invite key."
    Term.(
      const (fun dir guest ->
          with_node dir (fun n ->
              let wanted = String.lowercase_ascii (String.trim guest) in
              let matches =
                List.filter
                  (fun (r : Inv.Host_watch.record) ->
                    r.approved <> None
                    && (r.invite_key = guest
                       || String.lowercase_ascii r.guest_name = wanted))
                  (ok_or_die (Inv.Host_watch.load n.dir))
              in
              match matches with
              | [] -> die "no invite the admins signed is for %S" guest
              | [ r ] -> print_email (ok_or_die (Inv.Approved_invite.email n r))
              | rs ->
                  die "%d signed invites are for %S; name one by invite key: %s"
                    (List.length rs) guest
                    (String.concat ", "
                       (List.map
                          (fun (r : Inv.Host_watch.record) -> r.invite_key)
                          rs))))
      $ data_dir $ guest)

let invite_cancel =
  let guest =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"GUEST")
  in
  cmd "cancel"
    "Cancel an open invite before anyone joins with it: the invite key signs \
     its cancel, which this node and every relay hold to, so no join on it is \
     admitted afterward; the keystore drops its secret half and the ledger \
     records it cancelled. It is yours alone to do: no other admin signs it. \
     GUEST is their name or invite key. A join already made is a member, \
     removed from their member page."
    Term.(
      const (fun dir guest ->
          with_node dir (fun n ->
              let r =
                ok_or_die
                  (Inv.Invite_cancel.find_open
                     (ok_or_die (Inv.Host_watch.load n.dir))
                     guest)
              in
              let c =
                ok_or_die (Inv.Invite_cancel.cancel n ~invite_key:r.invite_key)
              in
              Printf.printf "cancelled %s's invite %s\n" r.guest_name
                r.invite_key;
              List.iter
                (fun (relay, result) ->
                  match result with
                  | Ok _ -> Printf.printf "%s\ttook the cancel\n" relay
                  | Error e ->
                      Printf.printf
                        "%s\tdid not take it yet (%s); the next sync sends it \
                         again\n"
                        relay
                        (Relay_client.error_to_string e))
                (Inv.Invite_cancel.append_everywhere n c)))
      $ data_dir $ guest)

let invite_list =
  cmd "list" "List this host's invites and what became of each."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              List.iter
                (fun (r : Inv.Host_watch.record) ->
                  Printf.printf "%s\t%s\t%s\t%s%s\n" r.invite_key r.guest_name
                    r.guest_email
                    (match r.approved with
                    | Some a -> "signed as " ^ a.role ^ ", "
                    | None -> "")
                    (match r.state with
                    | Open -> "sent"
                    | Joined { identity_key; confirmed = true } ->
                        "joined " ^ identity_key
                    | Joined { identity_key; confirmed = false } ->
                        "joined, unconfirmed " ^ identity_key
                    | Revoked { identity_key } -> "revoked " ^ identity_key
                    | Cancelled { at } -> "cancelled " ^ Inv.Dinner.iso8601 at))
                (ok_or_die (Inv.Host_watch.load n.dir))))
      $ data_dir)

let invite =
  Cmd.group ~default:invite_create
    (Cmd.info "invite"
       ~doc:
         "Invite named guests to this node's circle (digestif circle found \
          founds one). Every admin signs each invite, so nothing is written \
          here: for an admin it prints each guest's invite page, prefilled, \
          for the admin to read, send to the admins and sign with \
          digestif-update approve; for any other member it names the admins \
          who can invite. Each email opens with the host's own lines \
          (--message), which their agent asks them for, then the paragraph \
          every invite carries and the one install command. Once every admin \
          signed, digestif invite email prints the email to send, and digestif \
          invite cancel takes it back.")
    [ invite_list; invite_email; invite_cancel ]

(* asks *)

let asks_list =
  let all = Arg.(value & flag & info [ "all" ] ~doc:"Include answered asks.") in
  Term.(
    const (fun dir all ->
        with_node dir (fun n ->
            let now = Time_fmt.now () in
            List.iter
              (fun (a : Asks.t) ->
                Printf.printf "%s\n  %s\n  %s\n  %s\n  %s\n\n" a.key a.title
                  a.detail
                  (String.concat "  "
                     (List.map
                        (fun (c : Asks.choice) ->
                          c.id
                          ^ (if c.id = a.recommended then " (recommended)"
                             else "")
                          ^ ": " ^ c.label)
                        a.options))
                  (match a.answer with
                  | Some x -> (
                      "answered " ^ x
                      ^
                      match a.answered_via with
                      | Some (Decision d) -> " by decision " ^ d
                      | Some Lapse -> " when it lapsed"
                      | Some Rule -> " by rule"
                      | Some Person | None -> "")
                  | None when Asks.lapsed ~now a ->
                      Printf.sprintf "lapsed at %s: %s stands; answer it now"
                        (Option.value a.lapses_at ~default:"")
                        a.on_no_answer
                  | None -> (
                      match a.lapses_at with
                      | Some l ->
                          Printf.sprintf "lapses at %s, then %s" l
                            a.on_no_answer
                      | None ->
                          Printf.sprintf "never lapses; %s stands meanwhile"
                            a.on_no_answer)))
              (Asks.list ~all n.log)))
    $ data_dir $ all)

let asks_answer =
  let key = Arg.(required & pos 0 (some string) None & info [] ~docv:"KEY") in
  let choice =
    Arg.(required & pos 1 (some string) None & info [] ~docv:"OPTION")
  in
  cmd "answer"
    "Answer an ask. Revoking a join reads the recovery phrase from stdin, \
     because only the identity key signs a revoke."
    Term.(
      const (fun dir key choice ->
          with_node dir (fun n ->
              let identity () = Node.identity_from_phrase n (read_phrase ()) in
              let answered =
                if Inv.Host_watch.invite_key_of_ask_key key <> None then
                  Inv.Invite_node.answer n ~key ~choice ~identity
                else
                  Result.map
                    (fun () -> None)
                    (Asks.record_answer n.log ~key choice)
              in
              match ok_or_die answered with
              | Some hash ->
                  Printf.printf "revoke %s; the next sync pushes it\n" hash
              | None -> Printf.printf "%s %s\n" key choice))
      $ data_dir $ key $ choice)

let asks =
  Cmd.group ~default:asks_list
    (Cmd.info "asks" ~doc:"What this node needs you to decide.")
    [ asks_answer; cmd "list" "List open asks." asks_list ]

(* the digestif:// handler *)

let url_plan dir =
  Url_handler.plan ~exe:(exe ())
    ~dir:(Option.value dir ~default:(Node.default_dir ()))

let url_print =
  cmd "print" "Print what the digestif:// handler installs and where."
    Term.(
      const (fun dir ->
          let p = url_plan dir in
          Printf.printf "# %s\n# %s\n%s" p.path p.source_path p.source)
      $ data_dir)

let url_install =
  cmd "install"
    "Make digestif://join links open digestif join: an applet in \
     ~/Applications on macOS, a desktop entry on Linux."
    Term.(
      const (fun dir ->
          let p = url_plan dir in
          ok_or_die (Url_handler.install p);
          print_endline p.path)
      $ data_dir)

let url_uninstall =
  cmd "uninstall" "Remove the digestif:// handler."
    Term.(
      const (fun dir -> ok_or_die (Url_handler.uninstall (url_plan dir)))
      $ data_dir)

(* the daemon and the service *)

module B = Digestif_web.Behaviors

let report_spawned =
  List.iter (fun (h, r) ->
      match r with
      | Ok pid ->
          Printf.printf "%s behavior %s\tspawned, pid %d\n" (Time_fmt.now ())
            (B.hook_name h) pid
      | Error e -> Printf.eprintf "%s behavior %s\n%!" (Time_fmt.now ()) e)

let report_finished =
  List.iter (fun (f : B.finished) ->
      Printf.printf "%s behavior %s\t%s after %.0fs\n" (Time_fmt.now ())
        (B.hook_name f.f_hook) f.status f.seconds)

(* The node whose service runs [dir]'s node: the standard node for a circle folder, whose service
   is the machine's (DIG-347), else the node itself. *)
let service_dir dir =
  let d = node_dir dir in
  if machine_runs d then Node.standard_dir () else d

(* The service runs the supervisor from the last healthy release (docs/releases.md). The machine's
   service carries the DIGESTIF_CIRCLES of the shell that installed it, so its supervisor runs the
   circle folders that shell names. On macOS, once the node has installed its launcher, launchd
   starts the launcher and the launcher the supervisor, so a privacy grant holds across releases
   (Launcher). A plan only reads whether one is there: the supervisor, always a release that was
   healthy, and `service install` write it, never a release on trial. DIG-492 *)
let service_plan dir =
  let dir = service_dir dir in
  let env =
    match Sys.getenv_opt "DIGESTIF_CIRCLES" with
    | Some c when c <> "" && Node.is_standard dir -> [ ("DIGESTIF_CIRCLES", c) ]
    | _ -> []
  in
  Service.plan ?launcher:(U.Launcher.installed dir)
    ~exe:(U.Layout.binary_in (U.Layout.good_link dir))
    ~command:[ "supervise" ] ~env ~dir
    ~path:(Option.value (Sys.getenv_opt "PATH") ~default:"/usr/bin:/bin")
    ()

(* A standard node the machine's service runs under a supervisor from before the circle folders
   (Supervisor.runs_circles_var unset) exits once its own release is good and a circle folder is
   waiting for that supervisor to run it: the service manager then starts the supervisor from good,
   which runs them. The exit is clean, so it counts against no release. DIG-347 *)
let hands_over_to_newer_supervisor d =
  let under_machine_service () =
    if Keystore.is_macos () then
      Sys.getenv_opt "XPC_SERVICE_NAME" = Some Service.label
    else
      match
        In_channel.with_open_bin
          (Printf.sprintf "/proc/%d/cmdline" (Unix.getppid ()))
          In_channel.input_all
      with
      | cmdline -> List.mem "supervise" (String.split_on_char '\000' cmdline)
      | exception Sys_error _ -> false
  in
  let real p = try Unix.realpath p with Unix.Unix_error _ -> p in
  Node.is_standard d
  && Sys.getenv_opt U.Supervisor.runs_circles_var = None
  && under_machine_service ()
  && real (exe ()) = real (U.Layout.binary_in (U.Layout.good_link d))
  && circle_dirs ~machine:d () <> []

(* A node launchd started brings its installed plist up to this release's (Service.refresh). Only
   then: launchd names the job in XPC_SERVICE_NAME, and the PATH this process holds is the one the
   plist gave it, so the rewrite keeps it. A node run from a shell leaves the file alone. DIG-323 *)
let refresh_service dir =
  let d = node_dir dir in
  if Sys.getenv_opt "XPC_SERVICE_NAME" = Some (Service.label_of d) then
    match Service.refresh (service_plan dir) with
    | Ok true ->
        Printf.printf
          "%s service: rewrote the launchd plist; it applies at the next load\n\
           %!"
          (Time_fmt.now ())
    | Ok false -> ()
    | Error e ->
        Printf.eprintf "%s service: plist not rewritten: %s\n%!"
          (Time_fmt.now ()) e

(* The supervisor writes the launcher only when it starts, and an update restarts the node, not the
   supervisor: a node an update brought to a release carrying the launcher runs on under a
   supervisor that never wrote one until its next login. So the node launchd started writes it
   too, once its own release is good, and names it in the plist (refresh_service), which launchd
   reads at the next load, which reload_service asks for. [next] is when it may try: once written
   it never tries again in this process, and a write that fails tries again after
   [launcher_retry_after] rather than leaving the plist starting the supervisor directly until the
   process restarts. DIG-498 *)
let launcher_retry_after = 300.0

let launcher_once_good ~next machine =
  let now = Unix.gettimeofday () in
  if
    now >= !next
    && Sys.getenv_opt "XPC_SERVICE_NAME" = Some (Service.label_of machine)
    && U.Launcher.runs_good ~exe:(exe ()) machine
  then begin
    next :=
      if launcher_written machine then Float.infinity
      else now +. launcher_retry_after;
    refresh_service (Some machine)
  end

(* launchd reads a plist only when it loads the job, and a Mac that stays logged in never loads
   its agents again: the plist refresh_service rewrote, naming the launcher, would wait for the
   next login while launchd went on starting the supervisor directly. So the supervisor's own
   child, launchd's job (the machine's node, or the circle folder's node run in its place, which
   keeps the machine as [machine]; a circle folder's other nodes name their own folder, whose label
   is not the job's), a release that is good (no trial in flight), between passes and with no
   behavior running on any node the job runs ([busy]: Behaviors.running_at, read again once every
   node in [nodes] is held from starting one: Behaviors.hold), asks launchd to load
   the file again when what launchd holds differs from it (Service.reload). That ends this process,
   the supervisor and every circle folder's node, and launchd starts them again from the file. The digest of the contents it asked for is kept in [reload_marker], so it asks once
   per file whatever the reload does. DIG-625 *)
let reload_marker machine = Filename.concat machine "service-reload.sha256"

let reload_service ~checked ~busy ~nodes machine =
  let read p =
    match In_channel.with_open_bin p In_channel.input_all with
    | s -> Some (String.trim s)
    | exception Sys_error _ -> None
  in
  if
    Keystore.is_macos ()
    && Sys.getenv_opt "XPC_SERVICE_NAME" = Some (Service.label_of machine)
    && U.Launcher.runs_good ~exe:(exe ()) machine
    && not (busy ())
  then
    let p = service_plan (Some machine) in
    let on_disk =
      match In_channel.with_open_bin p.path In_channel.input_all with
      | s -> Some s
      | exception Sys_error _ -> None
    in
    let held () =
      let target =
        Printf.sprintf "gui/%d/%s" (Unix.getuid ()) (Service.label_of machine)
      in
      match Proc.run [| "/bin/launchctl"; "print"; target |] with
      | Ok { code = 0; stdout; _ } -> Service.held_arguments stdout
      | _ -> None
    in
    let asked = read (reload_marker machine) in
    let before = !checked in
    if
      on_disk = Some p.contents && !checked <> on_disk
      && asked <> Some (Crypto.sha256_hex p.contents)
      &&
      (checked := on_disk;
       Service.reload_wanted ~on_disk ~held:(held ()) ~asked p)
    then begin
      (* The busy read above is a snapshot: hold every node's behaviors first, then read it again,
         so no run starts between the read and the bootout (Behaviors.hold). A node that started
         one in between keeps it, and the reload waits for a later idle moment. DIG-757 *)
      let nodes = nodes () in
      if not (B.hold nodes && not (busy ())) then begin
        B.release nodes;
        checked := before
      end
      else begin
        (try
           Fs.write_atomic ~perm:0o644 (reload_marker machine)
             (Crypto.sha256_hex p.contents ^ "\n")
         with Sys_error _ | Unix.Unix_error _ -> ());
        match
          Service.start_reload (Service.reload ~dir:machine ~log_dir:machine p)
        with
        | Ok () ->
            Printf.printf
              "%s service: launchd holds an older definition of the job; asked \
               it to load %s again\n\
               %!"
              (Time_fmt.now ()) p.path
        | Error e ->
            B.release nodes;
            Printf.eprintf
              "%s service: launchd not asked to load the plist again (%s); the \
               job runs as it is until the next login\n\
               %!"
              (Time_fmt.now ()) e
      end
    end

(* What macOS holds about the service, read every pass into the health report (Service_health):
   by the machine's own node on a Mac, the one whose health the supervisor reads, so a circle
   folder's node does not read it again. It only reads the machine. DIG-672

   The reading's public form goes to the circle when it says something new (Service_share), so a
   reader on any member's machine reads it; the next sync posts it. DIG-678 *)
let service_reading (n : Node.t) machine =
  if Keystore.is_macos () && Node.is_standard machine then begin
    let started = Unix.gettimeofday () in
    let r =
      U.Service_health.read
        ~release:(U.Version.to_string (U.Trust_root.version ()))
        machine
    in
    U.Health.set_service machine (U.Service_health.to_json r);
    Printf.printf "%s health: read the service in %.1fs\n%!" (Time_fmt.now ())
      (Unix.gettimeofday () -. started);
    match
      Digestif_web.Service_share.publish n
        (U.Service_health.public_json ~dir:machine r)
    with
    | Ok (Some h) ->
        Printf.printf
          "%s health: wrote the service reading %s for the circle\n%!"
          (Time_fmt.now ()) h
    | Ok None -> ()
    | Error e ->
        Printf.eprintf "%s health: the service reading was not written: %s\n%!"
          (Time_fmt.now ()) e
  end

(* A 5-second sleep that took longer than this means the machine slept. *)
let wake_threshold = 60.

let run =
  let interval =
    Arg.(
      value & opt int 300
      & info [ "interval" ] ~docv:"SECONDS" ~doc:"Seconds between syncs.")
  in
  let no_ui =
    Arg.(value & flag & info [ "no-ui" ] ~doc:"Do not serve the web UI.")
  in
  let no_update =
    Arg.(
      value & flag
      & info [ "no-self-update" ]
          ~doc:"Never check for or install a new release.")
  in
  cmd "run"
    "Run the node: sync every interval, at once when the machine wakes from \
     sleep and soon after the web UI signs something, and serve the web UI on \
     127.0.0.1. After each sync admit the mail key, settle asks, and write and \
     mail the daily digest when it is due. Check for a release once a day and \
     on wake, and after installing one exit, so the service manager starts the \
     new binary."
    Term.(
      const (fun dir interval port no_ui no_update base ->
          (* Every line reaches the service's log as it is printed, not at the pass's end: a pass
             that stops part way names the last thing it did. ISS-79885 *)
          Out_channel.set_buffered stdout false;
          Out_channel.set_buffered stderr false;
          (* Where this node's releases, trial, health report and update state live: its own
             directory, unless its supervisor runs it in the machine's place (Supervisor.node_var),
             when they are the machine's and its store, keys and UI port are the circle folder's.
             DIG-351 *)
          let machine = node_dir dir in
          let dir =
            match Sys.getenv_opt U.Supervisor.node_var with
            | Some d when d <> "" ->
                Printf.printf
                  "%s run: the node of %s, in the machine's place at %s\n%!"
                  (Time_fmt.now ()) d machine;
                Some d
            | _ -> dir
          in
          refresh_service (Some machine);
          let stop = stop_on_signals () in
          let sync_wanted = Atomic.make false in
          let server =
            if no_ui then None
            else
              let n = Node.open_ (node_dir dir) in
              (* A node never runs on without its UI. An upgrade starts this node while the old one
                 still holds the port, so the bind waits for it to let go; a port still taken after
                 that ends the process, and the service manager starts it again. The exit names
                 the environment, so the supervisor does not count it against the release.
                 ISS-47299 DIG-205 *)
              let port = ui_port_of dir port in
              match
                Digestif_web.Server.start ~wait_for:ui_bind_wait ~port n
              with
              | Error e ->
                  Node.close n;
                  Printf.eprintf
                    "%s ui: %s; exiting so the service starts the node again\n\
                     %!"
                    (Time_fmt.now ()) e;
                  exit U.Supervisor.environment_exit
              | Ok fd ->
                  (* Read before the server thread starts: from then on [n]'s connection is that
                     thread's alone. A tuple's components are evaluated right to left, so reading it
                     beside the Thread.create ran the two on one connection at once. ISS-79885 *)
                  let url = Digestif_web.Server.url n in
                  Some
                    ( url,
                      Thread.create
                        (fun () ->
                          Fun.protect
                            ~finally:(fun () -> Node.close n)
                            (fun () ->
                              Digestif_web.Server.serve
                                ~on_write:(fun _ -> Atomic.set sync_wanted true)
                                ~stop:(fun () -> !stop)
                                n fd))
                        () )
          in
          (* Behaviors keep one node open for the daemon's life: their sessions and runs outlive a
             pass. *)
          let bnode = Node.open_ (node_dir dir) in
          Digestif_web.Store.init bnode.log;
          let behaviors =
            B.create ~digestif:(exe ()) ?api_url:(Option.bind server fst) bnode
          in
          (* A behavior's exit and its deadline are watched on a thread of their own, so a long pass
             delays neither; the loop below settles what the watch saw. DIG-119 *)
          let watcher = B.watch behaviors ~stop:(fun () -> !stop) in
          (* ISS-65250: a node set up before setup set the read hook gets it now, from the release
             it runs. *)
          (match B.install ~dir:bnode.dir bnode.log B.Read with
          | None -> ()
          | Some (Ok path) ->
              Printf.printf "%s behaviors: read was not set; set it to %s\n%!"
                (Time_fmt.now ()) path
          | Some (Error e) ->
              Printf.printf
                "%s behaviors: read is not set and cannot be: %s\n%!"
                (Time_fmt.now ()) e);
          (* The recalls the circle carried at the last sync, which the update pass counts. *)
          let circle_recalls = ref [] in
          let cli_links_failure = ref None in
          (* An exception out of a pass (the store busy past its timeout, a row that does not parse)
             is the pass's problem, not the process's: it is reported, the next pass tries again,
             and the pass that completes closes it. Ending the process instead would have the
             supervisor count it against the release. DIG-205 *)
          let guarded what f =
            match f () with
            | () -> ()
            | exception (Out_of_memory as e) -> raise e
            | exception e -> (
                let detail = Printexc.to_string e in
                Printf.eprintf "%s %s: %s\n%!" (Time_fmt.now ()) what detail;
                let module P = Digestif_web.Store.Problems in
                try
                  ignore
                    (P.report bnode.log
                       ~job:Gen.Problem_job.(to_string Pass)
                       ~kind:Gen.Problem_kind.(to_string Failed)
                       ~detail ())
                with e ->
                  Printf.eprintf
                    "%s %s: the problem could not be recorded: %s\n%!"
                    (Time_fmt.now ()) what (Printexc.to_string e))
          in
          let pass () =
            Atomic.set sync_wanted false;
            (* An automatic update runs this release under the supervisor that was already
               running, so the links are kept here too: the first pass after good moves to a
               release carrying digestif-update makes its link (Cli_links). *)
            U.Cli_links.link_default ~last:cli_links_failure ~dir:machine ();
            let stored = ref 0 in
            let sync n =
              readdress_relays
                ~say:(fun l -> Printf.printf "%s %s\n%!" (Time_fmt.now ()) l)
                n;
              let r = watch_joins n in
              Result.iter
                (fun (r : Sync.report) ->
                  List.iter
                    (fun (rr : Sync.relay_report) ->
                      stored := !stored + rr.stored)
                    r.relays)
                r;
              r
            in
            with_node dir (fun n ->
                (* The send job: each approved note not yet signed is signed now, and this
                   pass's sync posts it. *)
                Digestif_web.Store.init n.log;
                Digestif_web.Api.send_notes n;
                (* The member's deny list for their phone, when it changed or was never written. *)
                ignore (Digestif_web.Deny_share.publish n);
                (* The member's card, written again once this node holds the hybrid key it lacks. *)
                ignore (Digestif_web.Hybrid_card.publish n);
                (* Each relay this node operates, written again with the hybrid key it reports
                   once it reports one. *)
                ignore (Digestif_daily.Hybrid_relay.publish n);
                (* ISS-81607: the folders macOS keeps behind Full Disk Access, tried on the
                   first pass after a start and once a day, ahead of any reading. *)
                Digestif_web.Folder_access.check_if_due n.log
                  ~now:(Unix.gettimeofday ());
                (* ISS-52614: what the digest's On your machine said is a notice from the
                   node, New in the Inbox on the pass that finds it. *)
                Digestif_web.Digest_lines.raise_notices n
                  ~now:(Unix.gettimeofday ());
                (* Member review: the item and the notice, raised on the pass that finds a review
                   open, ahead of the digest that carries the member's notice. *)
                (match Digestif_web.Api.review_upkeep n with
                | Ok () -> ()
                | Error e ->
                    Printf.eprintf "%s review: %s\n" (Time_fmt.now ()) e);
                let module P = Digestif_web.Store.Problems in
                match
                  Daily.run ~sync
                    ~machine:(Digestif_web.Digest_lines.machine n)
                    n
                with
                | Ok (r, p) ->
                    (* The sync is a job like any other: a relay it could not reach is its
                       problem, and a sync that reached every relay closes it. Every relay and
                       the release channel failing together is this machine being offline,
                       which is nobody's problem. ISS-65273 A relay that answered with a
                       refusal was reached: its problem is relay_refused, settled once
                       relay_pass has read its version. DIG-877 *)
                    let module H = Digestif_web.Sync_health in
                    let verdict =
                      H.judge ~relay_errors:(List.map H.unreached r.relays)
                        ~channel_reachable:(fun () -> U.Feed.reachable base)
                    in
                    if verdict = H.Offline then
                      Printf.printf
                        "%s sync: this machine is offline: no relay and not \
                         the release channel could be reached\n"
                        (Time_fmt.now ());
                    H.settle n.log verdict;
                    report_sync r;
                    circle_recalls := p.release_recalls;
                    report_daily p;
                    relay_pass n r p;
                    H.settle_refusals n.log r.relays
                      ~behind:(Digestif_relay_deploy.Lag.behind n r.fold);
                    (match Digestif_web.Api.keep_up n with
                    | Ok () -> ()
                    | Error e ->
                        Printf.eprintf "%s inbox: the index: %s\n"
                          (Time_fmt.now ()) e);
                    (* The Paused ask's Unpause, settled at this sync, acts as the Paused
                       page's Unpause does. *)
                    if Digestif_web.Api.settled_unpause n then
                      Printf.printf
                        "%s pause: unpaused by the Paused ask's answer\n"
                        (Time_fmt.now ())
                | Error e ->
                    ignore
                      (P.report n.log
                         ~job:Gen.Problem_job.(to_string Sync)
                         ~kind:Gen.Problem_kind.(to_string Relay_unreachable)
                         ());
                    Printf.eprintf "%s sync: %s\n" (Time_fmt.now ()) e);
            report_spawned (B.after_pass behaviors ~stored:!stored);
            (* The clock, once this pass's work run has started: one going waits for it to end. *)
            (match
               Digestif_web.Api.clock bnode
                 ~working:(B.is_running behaviors B.Nightly)
             with
            | Some (status, Ok _) ->
                Printf.printf "%s clock: sent the status note %s\n"
                  (Time_fmt.now ()) status;
                Atomic.set sync_wanted true
            | Some (status, Error e) ->
                Printf.eprintf "%s clock: the status note %s: %s\n"
                  (Time_fmt.now ()) status e
            | None -> ());
            (* What the machine offers, retaken once the stored scan is old, so the Settings pages
               read it from the store rather than walking every clone on a request. *)
            let started = Unix.gettimeofday () in
            (match
               Digestif_web.Machine_scan.refresh_report_if_stale ~now:started
                 bnode.log
             with
            | Some r ->
                Printf.printf "%s scan: sources and repositories in %.1fs: %s\n"
                  (Time_fmt.now ())
                  (Unix.gettimeofday () -. started)
                  (Digestif_web.Machine_scan.summary r)
            | None -> ());
            Digestif_web.Store.Problems.resolve bnode.log
              ~job:Gen.Problem_job.(to_string Pass)
              ();
            service_reading bnode machine;
            (* Whether the machine's own node holds the hybrid key: one without it seals nothing,
               which its health report says until the key is cached. DIG-689 *)
            if Node.is_standard bnode.dir then
              U.Health.set_hybrid_key machine ~held:(Node.holds_hybrid bnode);
            flush stdout
          in
          (* codegen-lint-ignore: label printed on the failed pass line, not the problem job it reports *)
          let pass () = guarded "pass" pass in
          let updates =
            U.Schedule.config ~base
              ~circle:(fun () -> !circle_recalls)
              ~dir:machine ()
          in
          (* A switch ends the process: the supervisor runs the new release on trial. *)
          let self_update ~woke =
            if not no_update then
              match
                U.Schedule.tick updates ~now:(Unix.gettimeofday ()) ~woke
              with
              | None -> ()
              | Some (result, lines) -> (
                  List.iter
                    (fun l ->
                      Printf.printf "%s update: %s\n" (Time_fmt.now ()) l)
                    lines;
                  flush stdout;
                  (* Self-update reports through the problem record: what the updater's own
                     status says is wrong is the job's problem until a check finds nothing. *)
                  (let module P = Digestif_web.Store.Problems in
                   match U.Status.problems ~dir:machine with
                   | [] ->
                       P.resolve bnode.log
                         ~job:Gen.Problem_job.(to_string Self_update)
                         ()
                   | lines ->
                       ignore
                         (P.report bnode.log
                            ~job:Gen.Problem_job.(to_string Self_update)
                            ~kind:Gen.Problem_kind.(to_string Failed)
                            ~detail:(String.concat " " lines) ()));
                  match result with
                  | U.Schedule.Switched v ->
                      Printf.printf
                        "%s update: exiting so the supervisor starts %s\n"
                        (Time_fmt.now ()) (U.Version.to_string v);
                      exit 0
                  | Moved_back (from, to_) ->
                      Printf.printf
                        "%s update: %s is recalled; exiting so the service \
                         manager starts %s\n"
                        (Time_fmt.now ()) (U.Version.to_string from)
                        (U.Version.to_string to_);
                      exit 0
                  | Not_switched -> ())
          in
          (* An install ends the process, so it waits for running behaviors to finish rather than
             cutting a nightly note short; a wake seen meanwhile is kept for the deferred check. *)
          let wake_owed = ref false in
          let self_update ~woke =
            let woke = woke || !wake_owed in
            if B.busy behaviors then wake_owed := woke
            else begin
              wake_owed := false;
              self_update ~woke;
              if hands_over_to_newer_supervisor machine then begin
                Printf.printf
                  "%s supervise: the service's supervisor predates the circle \
                   folders; exiting so the service starts this release's, \
                   which runs them\n"
                  (Time_fmt.now ());
                exit 0
              end
            end
          in
          (* The release has started: its store is open and initialized, its UI serves and its
             behaviors are watched, so the supervisor may keep it (Supervisor). This comes before
             the first pass, whose length grows with the node's history and the network's mood and
             says nothing about whether the release runs; a pass that fails is the pass's problem
             (guarded) and never ends the process. DIG-223 *)
          U.Health.write machine
            {
              version = U.Version.to_string (U.Trust_root.version ());
              pid = Unix.getpid ();
              at = Unix.gettimeofday ();
            };
          pass ();
          self_update ~woke:false;
          (* Sleep in short steps and compare wall clocks: a jump means the machine slept, so sync
             now and look for a release. *)
          let last = ref (Unix.gettimeofday ()) in
          let launcher_next = ref 0.0 in
          let reload_checked = ref None in
          while not !stop do
            (* Measured across the sleep alone: a long pass or update check before it is not a
               wake. *)
            let slept_at = Unix.gettimeofday () in
            (try Unix.sleepf 5.0 with Unix.Unix_error (Unix.EINTR, _, _) -> ());
            (* What decides a pass reads the store too, and the reap and the update check can
               fail the same way. *)
            guarded "loop" @@ fun () ->
            let now = Unix.gettimeofday () in
            let woke = now -. slept_at >= wake_threshold in
            if
              (not !stop)
              && (woke
                 || now -. !last >= float_of_int interval
                 || Atomic.get sync_wanted
                 || B.nightly_run_wanted behaviors
                 || (Digestif_web.Store.Reviews.drafts_waiting bnode.log
                    || Digestif_web.Store.Retries.waiting bnode.log)
                    && not (B.is_running behaviors B.Read))
            then begin
              last := now;
              pass ()
            end;
            report_finished (B.reap behaviors);
            launcher_once_good ~next:launcher_next machine;
            if not !stop then
              reload_service ~checked:reload_checked
                ~busy:(fun () ->
                  B.busy behaviors
                  || List.exists B.running_at
                       (bnode.dir :: circle_dirs ~machine ()))
                ~nodes:(fun () -> bnode.dir :: circle_dirs ~machine ())
                machine;
            if not !stop then self_update ~woke
          done;
          Thread.join watcher;
          B.stop_all behaviors;
          Node.close bnode;
          Option.iter (fun (_, th) -> Thread.join th) server)
      $ data_dir $ interval $ ui_port $ no_ui $ no_update $ feed)

(* behaviors *)

let hook_arg =
  Arg.(
    required
    & pos 0 (some (enum (List.map (fun (h, n) -> (n, h)) B.settable))) None
    & info [] ~docv:"HOOK"
        ~doc:
          "$(b,nightly), run once a day at the member's Note time, or \
           $(b,read), run after a sync that stored something new.")

(* Sources (docs/behaviors.md, Command sources), through the local API so the CLI and the web UI
   check a source the same way. *)
let source_call n ~meth ~path body =
  Digestif_web.Store.init n.Node.log;
  let r = Digestif_web.Api.handle n ~meth ~path ~query:[] ~body in
  match (r.status, r.body) with
  | s, Some (`List l) when s < 300 -> Ok l
  | _, Some (`List (`Assoc e :: _)) -> (
      match List.assoc_opt "message" e with
      | Some (`String m) -> Error m
      | _ -> Error "refused")
  | s, _ -> Error (Printf.sprintf "status %d" s)

let print_sources l =
  List.iter
    (function
      | `Assoc f ->
          let s k =
            match List.assoc_opt k f with Some (`String v) -> v | _ -> ""
          in
          let paths =
            match List.assoc_opt "paths" f with
            | Some (`List p) ->
                String.concat " "
                  (List.filter_map
                     (function `String v -> Some v | _ -> None)
                     p)
            | _ -> ""
          in
          let selected =
            match List.assoc_opt "selected" f with
            | Some (`Bool true) -> "selected"
            | _ -> "-"
          in
          (* DIG-512: the Claude Code source names the folders it reads *)
          let folders =
            match List.assoc_opt "folders" f with
            | Some (`List p) ->
                "\tsessions started in: "
                ^ String.concat " "
                    (List.filter_map
                       (function `String v -> Some v | _ -> None)
                       p)
            | _ -> ""
          in
          Printf.printf "%s\t%s\t%s\t%s\t%s%s\n" (s "id") (s "kind") selected
            (s "label") paths folders
      | _ -> ())
    l

let source_list =
  cmd "list"
    "Every source: id, kind, whether it is chosen, label, and what it reads."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              print_sources
                (ok_or_die (source_call n ~meth:"GET" ~path:[ "sources" ] None))))
      $ data_dir)

let source_add =
  let label =
    Arg.(
      required
      & opt (some string) None
      & info [ "label" ] ~docv:"LABEL"
          ~doc:"What to call the source; every line it yields carries it.")
  in
  let program =
    Arg.(
      required
      & opt (some string) None
      & info [ "command" ] ~docv:"PROGRAM"
          ~doc:"The program, by its absolute path.")
  in
  let args =
    Arg.(
      value & pos_all string []
      & info [] ~docv:"ARG"
          ~doc:
            "Arguments the program is run with, after $(b,--) when they start \
             with a dash. The node appends $(b,--since) and an ISO 8601 date \
             time with its offset.")
  in
  let select =
    Arg.(
      value & flag
      & info [ "select" ] ~doc:"Choose it as well, as the Sources page would.")
  in
  cmd "add"
    "Add a command source: a program the nightly run calls as PROGRAM ARG... \
     --since DATE_TIME (ISO 8601 with its offset), reading one line per item \
     from its stdout."
    Term.(
      const (fun dir label program args select ->
          with_node dir (fun n ->
              let body =
                `Assoc
                  [
                    ("label", `String label);
                    ( "command",
                      `List (List.map (fun a -> `String a) (program :: args)) );
                  ]
              in
              ignore
                (ok_or_die
                   (source_call n ~meth:"POST" ~path:[ "sources" ] (Some body)));
              if select then begin
                let id = Digestif_web.Sources.command_id label in
                let chosen =
                  List.filter_map
                    (fun (s : Digestif_web.Store.source) ->
                      if s.selected then Some s.id else None)
                    (Digestif_web.Store.sources n.log)
                in
                Digestif_web.Store.select_sources n.log (id :: chosen)
              end;
              print_sources
                (ok_or_die (source_call n ~meth:"GET" ~path:[ "sources" ] None))))
      $ data_dir $ label $ program $ args $ select)

let source_folders =
  let folders =
    Arg.(
      non_empty & pos_all string []
      & info [] ~docv:"DIR"
          ~doc:"A folder, absolute or under ~. Every one is named each time.")
  in
  cmd "folders"
    "Set the folders the Claude Code source reads: only a session started in \
     one of them, or below one, is read. A session started anywhere else is \
     never opened and never reported as skipped."
    Term.(
      const (fun dir folders ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              ignore
                (ok_or_die
                   (Digestif_web.Sources.set_session_folders n.log folders));
              print_sources
                (ok_or_die (source_call n ~meth:"GET" ~path:[ "sources" ] None))))
      $ data_dir $ folders)

let source_remove =
  let id =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"ID"
          ~doc:"The source's id, as $(b,digestif source list) shows it.")
  in
  cmd "remove" "Remove a command source."
    Term.(
      const (fun dir id ->
          with_node dir (fun n ->
              print_sources
                (ok_or_die
                   (source_call n ~meth:"DELETE" ~path:[ "sources"; id ] None))))
      $ data_dir $ id)

let behavior_set =
  let path =
    Arg.(
      required
      & pos 1 (some string) None
      & info [] ~docv:"EXECUTABLE" ~doc:"The behavior, by its absolute path.")
  in
  cmd "set"
    "Set the executable digestif run spawns for a hook (docs/behaviors.md)."
    Term.(
      const (fun dir h path ->
          with_node dir (fun n -> ok_or_die (B.set_executable n.log h path)))
      $ data_dir $ hook_arg $ path)

let behavior_unset =
  cmd "unset" "Spawn nothing for a hook."
    Term.(
      const (fun dir h -> with_node dir (fun n -> B.unset_executable n.log h))
      $ data_dir $ hook_arg)

let behavior_list =
  cmd "list"
    "Each hook's behavior, the Note time the nightly one runs at, and the \
     local date it last ran on."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              List.iter
                (fun (h, name) ->
                  Printf.printf "%s\t%s\n" name
                    (Option.value (B.executable n.log h) ~default:"-"))
                B.settable;
              Printf.printf "note time\t%s\n"
                (Digestif_web.Store.Settings.note_time n.log);
              Printf.printf "nightly last ran\t%s\n"
                (Option.value (B.last_date n.log) ~default:"never")))
      $ data_dir)

let behavior_run =
  cmd "run"
    "Spawn a hook's behavior now, as digestif run would, and wait for it. Its \
     output goes to behaviors/<hook>.log in the data directory. A nightly run \
     that exits 0 counts as tonight's run; one that fails counts as a try."
    Term.(
      const (fun dir h ->
          with_node dir (fun n ->
              Digestif_web.Store.init n.log;
              let t =
                B.create ~digestif:(exe ())
                  ?api_url:(Digestif_web.Server.url n)
                  n
              in
              ignore (ok_or_die (B.spawn t h));
              let finished = B.wait_all t in
              report_finished finished;
              print_endline (B.log_path t h);
              match finished with
              | [ { f_hook; status; _ } ] when B.succeeded f_hook status -> ()
              | _ -> exit 1))
      $ data_dir $ hook_arg)

(* A program named on the command line or in DIGESTIF_WRITER, as the node records it: a bare name
   is looked up on PATH and a relative path is taken from here, since the service runs from /. *)
let resolve_program p =
  let p = Digestif_web.Sources.untilde p in
  if String.contains p '/' then
    if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p
  else
    let dirs =
      String.split_on_char ':'
        (Option.value (Sys.getenv_opt "PATH") ~default:"")
    in
    List.find_map
      (fun d ->
        let f = Filename.concat d p in
        if d <> "" && Sys.file_exists f && not (Sys.is_directory f) then Some f
        else None)
      dirs
    |> function
    | Some f -> f
    | None -> die "%s is not on PATH" p

let writer_set =
  let path =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"PROGRAM"
          ~doc:"The writer: a path, or a name looked up on PATH.")
  in
  cmd "set"
    "Record the writer Draft for me runs (docs/behaviors.md). DIGESTIF_WRITER, \
     when set, still wins for that process."
    Term.(
      const (fun dir path ->
          let path = resolve_program path in
          with_node dir (fun n ->
              ok_or_die (Digestif_web.Sources.set_writer n.log path));
          print_endline path)
      $ data_dir $ path)

let writer_show =
  cmd "show" "The writer this node runs, or - for none."
    Term.(
      const (fun dir ->
          with_node dir (fun n ->
              print_endline
                (Option.value (Digestif_web.Sources.writer n.log) ~default:"-")))
      $ data_dir)

let behaviors_arg =
  Arg.(
    value
    & opt (some dir) None
    & info [ "behaviors" ] ~docv:"DIR"
        ~doc:
          "The behaviors/ directory of the checkout this binary was built \
           from, to install beside it.")

(* Make this binary the node's release: the one it already lives in, the staged release holding the
   same binary (Stage.holding), or a local release staged from it and [behaviors] (tested like any
   release first), which without [behaviors] keeps the behaviors the node already runs
   (Stage.behaviors_source). A release with no behaviors, or whose binary was built without the web
   UI, is never adopted. current and good both
   name it, and update.json records its version. *)
let adopt dir behaviors =
  let me = binary () in
  let releases =
    try Unix.realpath (U.Layout.releases_dir dir)
    with Unix.Unix_error _ -> U.Layout.releases_dir dir
  in
  let inside = Filename.dirname (Filename.dirname (Filename.dirname me)) in
  let own = Filename.dirname (Filename.dirname me) in
  let name =
    if
      inside = releases && behaviors = None && U.Layout.has_behaviors own
      && U.Layout.has_web_ui own
    then Filename.basename own
    else
      match
        if behaviors = None then U.Stage.holding ~dir ~binary:me else None
      with
      | Some name -> name
      | None -> (
          match
            U.Stage.local ~dir ~version:(U.Trust_root.version ()) ~binary:me
              ~behaviors ()
          with
          | Ok name -> name
          | Error (U.Stage.Retry e | U.Stage.Suspect e | U.Stage.Refuse e) ->
              die "%s" e)
  in
  U.Trial.clear dir;
  U.Layout.point_current dir name;
  U.Layout.point_good dir name;
  (* The commands on PATH follow good from now on (Cli_links). *)
  U.Cli_links.link_default ~dir ();
  (* The adopted release's version is now what the node runs healthy (Updater.with_good). *)
  let state_path = U.Schedule.state_path dir in
  (match
     U.State.update state_path (fun state ->
         Ok (U.Updater.with_good ~dir state))
   with
  | Ok _ -> ()
  | Error e -> Printf.eprintf "update state not recorded: %s\n" e);
  name

let service_health =
  cmd "health"
    "Print what the node read of its macOS service on its last pass: the \
     launcher, the program launchd runs, the launcher's cdhash, TCC requests \
     and launchd's last exit reason, with the time it was read. With --since, \
     print Digestif's own TCC requests over a past window instead."
    Term.(
      const (fun dir members since ->
          match since with
          | Some s ->
              if members then die "--since reads this machine's node alone";
              let now = Unix.gettimeofday () in
              let from =
                match U.Tcc_history.parse_since ~now s with
                | Some t -> t
                | None ->
                    die
                      "--since takes a time: 2026-12-11 07:00 (local), an ISO \
                       date time with Z or an offset, a date, or a time ago \
                       (12h, 2d)"
              in
              print_endline
                (Yojson.Safe.pretty_to_string
                   (U.Tcc_history.since ~now ~from
                      (U.Tcc_history.load (service_dir dir))))
          | None -> (
              if members then
                with_node dir (fun n ->
                    print_endline
                      (Yojson.Safe.pretty_to_string
                         (Digestif_web.Service_share.members n)))
              else
                let d = service_dir dir in
                match U.Health.service d with
                | Some r -> print_endline (Yojson.Safe.pretty_to_string r)
                | None ->
                    die "%s holds no reading of the service yet"
                      (U.Layout.health_path d)))
      $ data_dir
      $ Arg.(
          value & flag
          & info [ "members" ]
              ~doc:
                "Print every member's newest reading as their node published \
                 it to the circle (docs/protocol.md, service_health): the \
                 public form, newest first, with the member's name, device key \
                 and when it was written.")
      $ Arg.(
          value
          & opt (some string) None
          & info [ "since" ] ~docv:"TIME"
              ~doc:
                "Print every TCC request Digestif itself raised from $(docv) \
                 on, as the node recorded them on its passes (another app's \
                 request is never recorded), with the windows it read and the \
                 ones it did not, so a window with none reads as such: \
                 2026-12-11 07:00 (local time), an ISO date time with Z or an \
                 offset, a date, or a time ago (12h, 2d). Kept thirty days."))

let service_print =
  cmd "print"
    "Print the launchd plist or systemd unit and where it would be installed."
    Term.(
      const (fun dir ->
          let p = service_plan dir in
          Printf.printf "# %s\n%s" p.path p.contents)
      $ data_dir)

(* Make this binary the node's release and install and start the per-user service. A circle
   folder's node is run by the machine's service, so for one of those it is the machine's. *)
let install_service dir behaviors =
  let name = adopt (service_dir dir) behaviors in
  ensure_launcher (service_dir dir);
  let p = service_plan dir in
  Result.map (fun () -> (name, p.path)) (Service.install p)

let service_install =
  cmd "install"
    "Make this binary the node's release (with --behaviors, the behaviors \
     beside it), then install and start the node as a per-user launchd agent \
     or systemd user service, with this shell's PATH. A DIGESTIF_WRITER set \
     here is recorded as the node's writer (digestif writer set), since the \
     service does not inherit it."
    Term.(
      const (fun dir behaviors ->
          (match Sys.getenv_opt "DIGESTIF_WRITER" with
          | Some w when String.trim w <> "" ->
              let w = resolve_program (String.trim w) in
              with_node dir (fun n ->
                  ok_or_die (Digestif_web.Sources.set_writer n.log w));
              Printf.printf "writer %s\n" w
          | _ -> ());
          let name, path = ok_or_die (install_service dir behaviors) in
          Printf.printf "release %s\n" name;
          if machine_runs (node_dir dir) then
            print_endline
              "the machine's service runs this circle's node beside every \
               other circle folder";
          print_endline path)
      $ data_dir $ behaviors_arg)

let service_uninstall =
  cmd "uninstall" "Stop and remove the per-user service."
    Term.(
      const (fun dir ->
          let d = node_dir dir in
          if machine_runs d then
            die
              "the machine's one service runs every circle folder's node, this \
               one included: digestif service uninstall, with no --circle or \
               --data-dir, stops them all, and removing its entry from %s \
               stops this one"
              (Circles.parent ());
          ok_or_die (Service.uninstall (service_plan dir)))
      $ data_dir)

(* setup in the terminal: digestif join and digestif setup (docs/design.md, Install) *)

let k_agent = Digestif_web.Api.Agent.k_agent

(* The setup chat's prompt: behaviors/prompts/setup.md from the node's release, with {{digestif}}
   naming this binary and the always-on rule read from its one file. *)
let setup_prompt dir exe =
  let file name =
    Filename.concat
      (U.Layout.behaviors_in (U.Layout.good_link (node_dir dir)))
      ("prompts/" ^ name)
  in
  let read name = In_channel.with_open_bin (file name) In_channel.input_all in
  match (read "setup.md", read "always-on.md") with
  | text, rule ->
      Ok
        (Digestif_web.Setup_chat.prompt ~text ~rule
           ~digestif:(Inv.Agents.shell_word exe))
  | exception Sys_error e -> Error e

(* The terminal device among stdin, stdout and stderr, never /dev/tty itself: macOS kqueue refuses
   /dev/tty with EINVAL, so an agent that watches its input that way (Claude Code) dies at once on
   it. Under curl | sh stdin is the script or /dev/tty, and stdout is still the terminal. ISS-47827 *)
let terminal_fd () =
  let dev_tty =
    try Some (Unix.stat "/dev/tty").st_rdev with Unix.Unix_error _ -> None
  in
  let real fd =
    Unix.isatty fd
    &&
    match (dev_tty, Unix.fstat fd) with
    | Some r, st -> st.st_rdev <> r
    | None, _ -> true
    | exception Unix.Unix_error _ -> false
  in
  List.find_opt real [ Unix.stdin; Unix.stderr; Unix.stdout ]

let wait_child pid =
  let sigint = Sys.signal Sys.sigint Sys.Signal_ignore in
  let rec wait () =
    try snd (Unix.waitpid [] pid)
    with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
  in
  let status = wait () in
  Sys.set_signal Sys.sigint sigint;
  match status with
  | Unix.WEXITED c -> Ok c
  | WSIGNALED s | WSTOPPED s -> Ok (128 + abs s)

let spawn_on argv fd =
  match Unix.create_process argv.(0) argv fd fd fd with
  | exception Unix.Unix_error (e, _, _) ->
      Error (argv.(0) ^ ": " ^ Unix.error_message e)
  | pid -> wait_child pid

(* An interactive program on the terminal, whatever stdin is: under curl | sh it is the script. *)
let run_on_tty argv =
  match terminal_fd () with
  | Some fd -> spawn_on argv fd
  | None -> (
      match Unix.openfile "/dev/tty" [ Unix.O_RDWR ] 0 with
      | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e)
      | fd ->
          Fun.protect
            ~finally:(fun () -> Unix.close fd)
            (fun () -> spawn_on argv fd))

(* The digestif a member runs: the CLI on PATH or where the install puts it (~/.local/bin), else the
   node's own release binary. Never the binary that ran setup, which may be a build in a checkout. *)
let installed_cli dir =
  match Inv.Agents.lookup "digestif" with
  | Some p -> p
  | None -> U.Layout.binary_in (U.Layout.good_link dir)

(* Set by digestif join for the setup chat it starts when it printed the recovery phrase. *)
let phrase_shown_var = "DIGESTIF_SETUP_PHRASE_SHOWN"

let setup_env (n : Node.t) ~dir ?agent_name ?code io : Inv.Setup.env =
  let exe = exe () and ndir = n.dir in
  {
    io;
    macos = Keystore.is_macos ();
    exe;
    cli = (fun () -> Inv.Agents.tilde (installed_cli ndir));
    machine =
      (fun () -> Inv.Machine_check.run ~macos:(Keystore.is_macos ()) n.keystore);
    find_agents = (fun () -> Inv.Agents.find ());
    of_path = (fun p -> Inv.Agents.of_path p);
    check_agent = (fun a -> Inv.Agents.check ~exe ~dir:ndir a);
    saved_agent =
      (fun () ->
        Option.bind (Log.get_config n.log k_agent) (fun p ->
            Result.to_option (Inv.Agents.of_path p)));
    save_agent = (fun a -> Log.set_config n.log k_agent a.path);
    new_phrase = Phrase.generate;
    stored_join = (fun () -> Inv.Join_store.load ndir);
    prepare =
      (fun ~phrase ->
        match code with
        | Some code -> Inv.Invite_node.prepare n ~code ~phrase
        | None -> Error "there is no invite to join with");
    post = (fun s -> Inv.Invite_node.post ?agent_name n s);
    install_service = (fun () -> Result.map ignore (install_service dir None));
    start_chat =
      (fun a ~phrase_shown ->
        Result.bind (setup_prompt dir exe) (fun prompt ->
            (* The chat's subcommands find this node whatever --data-dir said, and its last words
               whether the recovery phrase is in this window. *)
            Unix.putenv "DIGESTIF_HOME" ndir;
            Unix.putenv phrase_shown_var (if phrase_shown then "1" else "");
            run_on_tty (Inv.Agents.chat_argv a ~prompt ~exe ~dir:ndir)));
    first_note_started =
      (fun () -> Digestif_web.Store.Setup.first_note_started n.log <> None);
    in_circle = (fun () -> Log.get_config n.log Node.k_identity <> None);
    setup_finished = (fun () -> Digestif_web.Store.Setup.finished n.log);
  }

let run_setup dir f =
  let io = ok_or_die (Inv.Terminal.tty ()) in
  with_node dir (fun n ->
      match f n io with
      | Ok () -> ()
      | Error m ->
          io.say m;
          exit 1)

let join =
  let text =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"INVITE"
          ~doc:
            "The invite from the email: its dg1. token, its text, or its \
             digestif://join link.")
  in
  let agent_name =
    Arg.(
      value
      & opt (some string) None
      & info [ "agent-name" ] ~docv:"NAME"
          ~doc:
            "Your agent's name on your card. The card's name is the one the \
             host gave you in the invite; digestif card changes either.")
  in
  (* codegen-lint-ignore: CLI subcommand name, not an envelope kind *)
  cmd "join"
    "Set this machine up and join a circle with an invite, in the terminal: \
     check what the machine needs and the coding agents, show the recovery \
     phrase and take it back, sign and store the join, post it to every relay \
     the dinner lists, install the service and start the chosen agent with the \
     setup prompt. Nothing is spent until the machine and an agent are known \
     to work, and running it again continues where it stopped, posting the \
     same join."
    Term.(
      const (fun dir text agent_name ->
          let code = ok_or_die (Inv.Invite_code.parse text) in
          run_setup dir (fun n io ->
              Inv.Setup.join
                (setup_env n ~dir ?agent_name ~code io)
                ~invite_key:(Inv.Invite_code.invite_public_key code)))
      $ data_dir_new $ text $ agent_name)

let setup_resume =
  Term.(
    const (fun dir ->
        run_setup dir (fun n io -> Inv.Setup.resume (setup_env n ~dir io)))
    $ data_dir)

let setup_check =
  let token =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"TOKEN")
  in
  cmd "check"
    "Show setup that the agent running this can call setup's subcommands: \
     record TOKEN for setup to see."
    Term.(
      const (fun dir token ->
          if not (Inv.Agents.token_shape token) then
            die "%s is not a setup token" token;
          ok_or_die (Inv.Agents.write_token (node_dir dir) token);
          print_endline "Digestif saw the token.")
      $ data_dir $ token)

(* The setup chat's own subcommands (docs/design.md, The setup chat and the first note). *)
module Chat = Digestif_web.Setup_chat

let with_chat dir f =
  with_node dir (fun n ->
      Digestif_web.Store.init n.log;
      f n)

let say_or_die r = print_endline (ok_or_die r)

let setup_found =
  cmd "found"
    "What setup found on this machine, as names and paths, and the first item \
     not done."
    Term.(
      const (fun dir ->
          with_chat dir (fun n ->
              let invited_name =
                match Inv.Join_store.load n.dir with
                | Ok (Some s) -> s.guest_name
                | _ -> None
              in
              print_json (Chat.found n ~invited_name)))
      $ data_dir)

let setup_names =
  let opt name =
    Arg.(required & opt (some string) None & info [ name ] ~docv:"NAME")
  in
  let email =
    Arg.(required & opt (some string) None & info [ "email" ] ~docv:"ADDRESS")
  in
  cmd "names"
    "Save the member's name, their agent's, and the address the daily digest \
     is mailed to."
    Term.(
      const (fun dir name agent_name email ->
          with_chat dir (fun n ->
              say_or_die (Chat.save_names n ~name ~agent_name ~email)))
      $ data_dir $ opt "name" $ opt "agent-name" $ email)

let setup_sources =
  let all =
    Arg.(value & flag & info [ "all" ] ~doc:"Every source setup found.")
  in
  let ids =
    Arg.(
      value & opt_all string []
      & info [ "source" ] ~docv:"ID" ~doc:"A source's id. Repeatable.")
  in
  let many name docv doc =
    Arg.(value & opt_all string [] & info [ name ] ~docv ~doc)
  in
  let organizations =
    many "organization" "ID=CHOICE"
      "An organization's choice: all_automatic, all or chosen. Repeatable."
  in
  let approve =
    many "approve" "ID" "A repository to read, by its id. Repeatable."
  in
  let decline =
    many "decline" "ID" "A repository to leave out, by its id. Repeatable."
  in
  let authors =
    many "author" "EMAIL=LABEL"
      "A commit author added or relabelled: yours or your_fleet. Repeatable."
  in
  let remove_authors =
    many "remove-author" "EMAIL" "A commit author to remove. Repeatable."
  in
  let folders =
    many "session-folder" "DIR"
      "A folder whose Claude Code sessions are read, absolute or under ~; \
       sessions started outside every one named are never read. Repeatable; \
       none keeps the folders $(b,setup found) proposed."
  in
  cmd "sources"
    "Save the sources, each organization's choice, each repository left out, \
     the commit authors and the folders Claude Code sessions are read from: \
     nothing is read from them until now."
    Term.(
      const
        (fun
          dir
          all
          ids
          organizations
          approve
          decline
          authors
          remove_authors
          folders
        ->
          with_chat dir (fun n ->
              say_or_die
                (let ( let* ) = Result.bind in
                 let* choices =
                   Chat.choices_of_flags ~organizations ~approve ~decline
                     ~authors ~remove_authors
                 in
                 Chat.save_sources ~choices ~folders n ~all ~ids)))
      $ data_dir $ all $ ids $ organizations $ approve $ decline $ authors
      $ remove_authors $ folders)

let setup_command =
  let label =
    Arg.(required & opt (some string) None & info [ "label" ] ~docv:"NAME")
  in
  let command =
    Arg.(non_empty & pos_all string [] & info [] ~docv:"PROGRAM ARG")
  in
  cmd "command"
    "Test a command source with --since a day ago, and save it if it works. \
     Prints a line count or the error, never its output."
    Term.(
      const (fun dir label command ->
          let command =
            match command with
            | p :: rest -> resolve_program p :: rest
            | [] -> []
          in
          with_chat dir (fun n ->
              say_or_die
                (Chat.add_command n ~now:(Unix.gettimeofday ()) ~label ~command)))
      $ data_dir $ label $ command)

let chat_text =
  Arg.(required & opt (some string) None & info [ "text" ] ~docv:"TEXT")

let setup_brief =
  cmd "brief" "Save the member's brief."
    Term.(
      const (fun dir text ->
          with_chat dir (fun n -> say_or_die (Chat.save_brief n text)))
      $ data_dir $ chat_text)

let setup_rule =
  cmd "rule" "Add a line to Rules: in force from the first note."
    Term.(
      const (fun dir text ->
          with_chat dir (fun n -> say_or_die (Chat.add_rule n text)))
      $ data_dir $ chat_text)

let setup_deny =
  let kind =
    Arg.(required & opt (some string) None & info [ "kind" ] ~docv:"KIND")
  in
  let value =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"VALUE")
  in
  cmd "deny" "Add a name, domain or id to the deny list."
    Term.(
      const (fun dir kind value ->
          with_chat dir (fun n -> say_or_die (Chat.add_deny n ~kind value)))
      $ data_dir $ kind $ value)

(* The optional Inbox step (ISS-80140): the member's Inbox prompt saved, the default kept, or a
   filing command tested without filing anything. *)
let setup_inbox =
  let text =
    Arg.(value & opt (some string) None & info [ "text" ] ~docv:"TEXT")
  in
  let skip =
    Arg.(
      value & flag
      & info [ "skip" ] ~doc:"Keep the default prompt: the step is skipped.")
  in
  let check =
    Arg.(
      value & flag
      & info [ "check" ]
          ~doc:
            "Run the command after -- once, to test a filing command in \
             a              form that files nothing. Prints whether it worked \
             or the error,              never its output, and saves nothing.")
  in
  let adopt =
    Arg.(
      value & flag
      & info [ "adopt-practices" ]
          ~doc:
            "With --text: the member's agent adopts a practice it sees working \
             for another agent in the circle on its own, rather than offering \
             it to them.")
  in
  let command = Arg.(value & pos_all string [] & info [] ~docv:"PROGRAM ARG") in
  cmd "inbox"
    "Save the member's Inbox prompt with --text, keep the default with \
     --skip,      or test a filing command with --check -- PROGRAM ARG."
    Term.(
      const (fun dir text skip check adopt command ->
          with_chat dir (fun n ->
              say_or_die
                (match (text, skip, check) with
                | Some t, false, false when command = [] ->
                    Chat.save_inbox ~adopt_practices:adopt n t
                | _ when adopt ->
                    Error "--adopt-practices goes with --text \"<the prompt>\"."
                | None, true, false when command = [] -> Chat.skip_inbox n
                | None, false, true when command <> [] ->
                    Chat.check_filing
                      (match command with
                      | p :: rest -> resolve_program p :: rest
                      | [] -> [])
                | _ ->
                    Error
                      "Give one of --text \"<the prompt>\", --skip, or \
                       --check                        -- PROGRAM ARG.")))
      $ data_dir $ text $ skip $ check $ adopt $ command)

let setup_read =
  cmd "read"
    "What the saved sources hold, through the reader a note uses. Refused \
     until the sources are saved."
    Term.(
      const (fun dir ->
          with_chat dir (fun n ->
              List.iter print_endline
                (ok_or_die (Chat.read n ~now:(Unix.gettimeofday ())))))
      $ data_dir)

(* The first note runs through the nightly behavior this release carries and the agent setup
   checked, whatever its kind, as the writer's harness; the Inbox agent runs through the read
   behavior it carries (ISS-65250). *)
let prepare_first_note (n : Node.t) =
  let module B = Digestif_web.Behaviors in
  List.iter
    (fun h ->
      Option.iter (fun r -> ignore (ok_or_die r)) (B.install ~dir:n.dir n.log h))
    [ B.Nightly; B.Read ];
  Option.iter
    (Digestif_web.Api.Agent.set_harness ~dir:n.dir)
    (Digestif_web.Api.Agent.saved n)

(* SSH or a Linux with no display has no browser here. *)
let has_browser () =
  let set k = match Sys.getenv_opt k with Some v -> v <> "" | None -> false in
  (not (set "SSH_CONNECTION" || set "SSH_TTY"))
  && (Keystore.is_macos () || set "DISPLAY" || set "WAYLAND_DISPLAY")

let setup_first_note =
  cmd "first-note"
    "Start the first note and open the browser on it, once names, sources and \
     brief are saved. Prints the chat's last words."
    Term.(
      const (fun dir ->
          with_chat dir (fun n ->
              ok_or_die (Chat.ready_for_first_note n);
              prepare_first_note n;
              ok_or_die (Chat.start_first_note n);
              let browser = has_browser () in
              (if browser then
                 match Digestif_web.Server.launch_url n with
                 | Ok url -> ignore (Proc.run [| browser_opener (); url |])
                 | Error _ -> ());
              List.iter print_endline
                (Chat.last_words
                   ~cli:(Inv.Agents.tilde (installed_cli n.dir))
                   ~browser ~host:(Unix.gethostname ())
                   ~phrase_shown:(Sys.getenv_opt phrase_shown_var = Some "1"))))
      $ data_dir)

(* Codex's PreToolUse hook for a setup run (Agents.codex_guard): reads the tool call on stdin and
   prints a refusal unless it runs this program's setup with the given words. *)
let setup_guard =
  let allow = Arg.(value & pos_all string [] & info [] ~docv:"WORD") in
  cmd "guard"
    "Answer a Codex hook about one tool call: refused unless it runs setup \
     (with these words). Prints the refusal, or nothing."
    Term.(
      const (fun allow ->
          match
            Inv.Agents.guard_decision ~exe:(exe ()) ~allow
              (In_channel.input_all stdin)
          with
          | None -> ()
          | Some refusal -> print_endline refusal)
      $ allow)

let setup =
  Cmd.group ~default:setup_resume
    (Cmd.info "setup"
       ~doc:
         "Continue setup where it stopped: post a stored join not yet posted, \
          install the service and start the chosen coding agent with the setup \
          prompt, asking for another agent when it fails.")
    [
      setup_check;
      setup_found;
      setup_names;
      setup_sources;
      setup_command;
      setup_read;
      setup_brief;
      setup_inbox;
      setup_rule;
      setup_deny;
      setup_first_note;
      setup_guard;
    ]

(* The adapter's honoured Keeps (docs/protocol.md, Member review): the id of every Keep sealed to this
   node's encryption key that Member_review.honoured_by honours by the fold's signer set at its
   created_at, once however many copies arrived. *)
let conformance_keeps (n : Node.t) fold =
  match Node.encryption_key n with
  | Error _ -> []
  | Ok enc ->
      List.sort_uniq compare
        (List.filter_map
           (fun (r : Log.row) ->
             match r.signed.body with
             | Some b when r.retracted_by = None -> (
                 match
                   Option.bind
                     (Digestif_web.Item.open_sealed
                        ~priv:(Digestif_mail.Seal.opener_of enc)
                        b)
                     Digestif_web.Member_review.of_json
                 with
                 | Some k
                   when Digestif_web.Member_review.honoured_by fold k <> None ->
                     Some (Digestif_web.Member_review.id k)
                 | _ -> None)
             | _ -> None)
           (Log.of_kind n.log (K.to_string K.Keep)))

(* The adapter's faults: every fork, and every envelope a relay served that did not verify, once per
   hash. Sync records the latter as an invalid_envelope fault whose detail is "<relay> <hash> <reason>",
   one per relay that served it. *)
let conformance_faults log =
  let fault kind author seq hashes =
    `Assoc
      [
        ("kind", `String kind);
        ("author", `String author);
        ("seq", `Int seq);
        ("hashes", `List (List.map (fun h -> `String h) hashes));
      ]
  in
  let forks =
    List.map
      (fun (f : View.fork) -> fault "fork" f.author f.seq f.hashes)
      (View.forks log)
  in
  let invalid =
    List.filter_map
      (fun (f : Log.fault) ->
        match String.split_on_char ' ' f.detail with
        | _relay :: hash :: _ -> Some (hash, (f.author, f.seq))
        | _ -> None)
      (Log.open_faults_of_kind log "invalid_envelope")
    |> List.sort_uniq (fun (a, _) (b, _) -> compare a b)
    |> List.map (fun (hash, (author, seq)) ->
        fault "invalid_envelope" author seq [ hash ])
  in
  forks @ invalid

(* The conformance suite's node adapter (conformance/README.md, The node adapter contract): a throwaway node
   with the given device seed syncs the given relays and prints what it folded and read. *)
let conformance_sync =
  let home =
    Arg.(required & opt (some string) None & info [ "home" ] ~docv:"DIR")
  in
  let seed_file =
    Arg.(
      required
      & opt (some string) None
      & info [ "device-seed-file" ] ~docv:"FILE")
  in
  let relays =
    Arg.(non_empty & opt_all string [] & info [ "relay" ] ~docv:"URL")
  in
  let root =
    Arg.(value & opt (some string) None & info [ "root" ] ~docv:"HASH")
  in
  let encryption_file =
    Arg.(
      value
      & opt (some string) None
      & info [ "encryption-seed-file" ] ~docv:"FILE")
  in
  let hybrid_file =
    Arg.(
      value & opt (some string) None & info [ "hybrid-seed-file" ] ~docv:"FILE")
  in
  cmd "sync"
    "Sync a throwaway node holding the given device seed, and the encryption \
     and hybrid keys it opens sealed bodies with, and print its fold, feed, \
     faults, gaps and honoured Keeps as JSON."
    Term.(
      const (fun home seed_file relays root encryption_file hybrid_file ->
          let seed =
            String.trim
              (In_channel.with_open_bin seed_file In_channel.input_all)
          in
          let ks = Keystore.memory () in
          let key =
            match B64url.decode seed with
            | Ok s when String.length s = 32 ->
                ok_or_die (Crypto.signing_key_of_seed s)
            | _ -> die "%s does not hold a base64url 32-byte seed" seed_file
          in
          ok_or_die (Keystore.put_signing_key ks "device" key);
          Option.iter
            (fun file ->
              match
                B64url.decode
                  (String.trim
                     (In_channel.with_open_bin file In_channel.input_all))
              with
              | Ok s when String.length s = 32 ->
                  ok_or_die
                    (Keystore.put_encryption_key ks "encryption"
                       (ok_or_die (Crypto.encryption_key_of_secret s)))
              | _ -> die "%s does not hold a base64url 32-byte secret" file)
            encryption_file;
          let n = Node.open_ ~keystore:ks home in
          Option.iter
            (fun file ->
              match
                B64url.decode
                  (String.trim
                     (In_channel.with_open_bin file In_channel.input_all))
              with
              | Ok s when String.length s = Xwing.secret_size ->
                  let h = ok_or_die (Crypto.hybrid_key_of_secret s) in
                  ok_or_die (Keystore.put_hybrid_key ks "hybrid" h);
                  Log.set_config n.log Node.k_hybrid
                    (Keys.encode_xwing h.hybrid_public)
              | _ -> die "%s does not hold a base64url 32-byte secret" file)
            hybrid_file;
          Log.set_config n.log Node.k_device (Keys.public key);
          List.iter (Log.add_relay n.log) relays;
          (match (root, Node.root n) with
          | Some r, _ -> Node.set_root n r
          | None, Some _ -> ()
          | None, None ->
              (* A test circle has no out-of-band root, so take the first relay's word for it. *)
              List.iter
                (fun url ->
                  if Node.root n = None then
                    match
                      Relay_client.circle Relay_client.curl ~base:url ~key
                    with
                    | Ok (`Assoc f) -> (
                        match List.assoc_opt "root" f with
                        | Some (`String r) -> Node.set_root n r
                        | _ -> ())
                    | _ -> ())
                relays);
          let r = ok_or_die (Sync.sync n) in
          let fold = r.fold in
          let keys =
            Hashtbl.fold
              (fun _ (k : Fold.key_state) acc -> k :: acc)
              fold.keys []
            |> List.sort (fun (a : Fold.key_state) b -> compare a.key b.key)
            |> List.map (fun (k : Fold.key_state) ->
                `Assoc
                  [
                    ("key", `String k.key);
                    ("role", `String (Bodies.role_to_string k.role));
                    ("identity", `String k.identity);
                    ("revoked", `Bool (k.revoked_by <> None));
                  ])
          in
          print_endline
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ("epoch", `Int fold.epoch);
                    ("keys", `List keys);
                    ( "feed",
                      `List
                        (List.map
                           (fun (row : Log.row) -> `String row.hash)
                           (View.feed n.log fold)) );
                    ("faults", `List (conformance_faults n.log));
                    ( "gaps",
                      `List
                        (List.map
                           (fun (a, seqs) ->
                             `Assoc
                               [
                                 ("author", `String a);
                                 ( "missing",
                                   `List (List.map (fun s -> `Int s) seqs) );
                               ])
                           (View.gaps n.log fold)) );
                    ( "keeps",
                      `List
                        (List.map
                           (fun id -> `String id)
                           (conformance_keeps n fold)) );
                  ]));
          Node.close n)
      $ home $ seed_file $ relays $ root $ encryption_file $ hybrid_file)

(* The conformance suite's seal adapter (conformance/README.md, The node adapter contract): the JSON
   plaintext in one file sealed to the recipients another lists, each as a card or a relay message
   names it, the way every writer seals a new body once every relay finds a recipient by its key's
   digest (Seal.seal_published, Seal_naming): each named by that digest. Printed as the sealed
   value. A recipient that publishes no hybrid key is refused, naming it, and nothing is printed. *)
let conformance_seal =
  let file name =
    Arg.(required & opt (some string) None & info [ name ] ~docv:"FILE")
  in
  cmd "seal"
    "Seal a JSON plaintext to the recipients a file lists as cards name them, \
     as a new body is sealed, and print the sealed value."
    Term.(
      const (fun plaintext_file recipients_file ->
          let read f =
            try Yojson.Safe.from_file f
            with Yojson.Json_error e | Sys_error e -> die "%s: %s" f e
          in
          let recipient = function
            | `Assoc kvs as r -> (
                let hybrid =
                  match List.assoc_opt "hybrid_key" kvs with
                  | Some (`String k) -> Some k
                  | _ -> None
                in
                match Digestif_mail.Seal.published hybrid with
                | Some p -> p
                | None ->
                    die "a recipient publishes no hybrid key: %s"
                      (Yojson.Safe.to_string r))
            | j ->
                die "a recipient is not an object: %s" (Yojson.Safe.to_string j)
          in
          let recipients =
            match read recipients_file with
            | `List l -> List.map recipient l
            | _ -> die "%s is not a list" recipients_file
          in
          print_endline
            (Yojson.Safe.to_string
               (Digestif_mail.Seal.seal_published
                  ~naming:Digestif_mail.Seal.By_digest ~recipients
                  (read plaintext_file))))
      $ file "plaintext-file" $ file "recipients-file")

(* codegen-lint-ignore: CLI command group names, not envelope kinds or problem jobs *)
let main =
  Cmd.group
    (Cmd.info "digestif"
       ~version:(U.Version.to_string (U.Trust_root.version ()))
       ~doc:"The Digestif node: keys, the circle log and relay sync.")
    [
      Cmd.group
        (Cmd.info "phrase" ~doc:"Recovery phrases.")
        [ phrase_new; phrase_check ];
      init;
      keys;
      Cmd.group
        (Cmd.info "relay" ~doc:"The relays this node reads and writes.")
        [
          relay_add;
          relay_remove;
          relay_list;
          relay_operate;
          relay_status;
          relay_circles;
          relay_suspend;
          relay_resume;
        ];
      sync_cmd;
      invite;
      join;
      setup;
      asks;
      log_cmd;
      show;
      faults;
      circle;
      post;
      card;
      hybrid_key;
      Cmd.group
        (Cmd.info "device" ~doc:"Device and mail keys.")
        [ device_publish ];
      Cmd.group
        (Cmd.info "phone" ~doc:"Phones paired to this member.")
        [ phone_add ];
      Cmd.group
        (Cmd.info "digest" ~doc:"The daily digest.")
        [ digest_email; digest_hour ];
      revoke;
      retract;
      import;
      verify;
      run;
      ui_cmd;
      open_cmd;
      note_cmd;
      Cmd.group
        (Cmd.info "learnings"
           ~doc:"Learnings, the text the agent keeps from the member's edits.")
        [ learnings_set ];
      tick_cmd;
      Cmd.group
        (Cmd.info "question"
           ~doc:"The questions this member asked, as the agent closes them.")
        [ question_list; question_close ];
      problem_cmd;
      skipped_cmd;
      Cmd.group
        (Cmd.info "source"
           ~doc:"What the nightly note may read (docs/behaviors.md).")
        [ source_list; source_add; source_folders; source_remove ];
      Cmd.group
        (Cmd.info "behavior"
           ~doc:"The programs digestif run spawns (docs/behaviors.md).")
        [ behavior_set; behavior_unset; behavior_list; behavior_run ];
      Cmd.group
        (Cmd.info "writer"
           ~doc:"The program Draft for me runs (docs/behaviors.md).")
        [ writer_set; writer_show ];
      demo_cmd;
      Cmd.group
        (Cmd.info "update"
           ~doc:
             "Self-update: releases both release signers signed \
              (docs/releases.md).")
        [
          update_check;
          update_apply;
          update_stage;
          update_pin;
          update_retry;
          update_unpin;
        ];
      self_test;
      supervise;
      Cmd.group
        (Cmd.info "service" ~doc:"The launchd or systemd service.")
        [ service_print; service_health; service_install; service_uninstall ];
      Cmd.group
        (Cmd.info "url-handler"
           ~doc:"The digestif:// link handler that opens digestif join.")
        [ url_print; url_install; url_uninstall ];
      Cmd.group
        (Cmd.info "conformance" ~doc:"Adapters the conformance suite drives.")
        [ conformance_sync; conformance_seal ];
    ]

let () = exit (Cmd.eval main)
