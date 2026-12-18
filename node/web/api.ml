(* The node's local API, spec/digestif-node.json: every operation the web UI calls, answered from
   the log, the fold and the local store. Nothing here is wire format. A write that signs an envelope
   puts it in the log and asks for a sync, which pushes it to every relay. *)

open Digestif_core
module K = Ai_digestif_digestif_relay.Kind
module Subject = Ai_digestif_digestif_node.Item_subject
module Gen = Ai_digestif_digestif_node

type ctx = {
  node : Node.t;
  fold : Fold.t;
  now : float;
  on_write : unit -> unit;  (** a new envelope of ours wants a sync *)
  upkeep_waits : bool;
      (** whether this is a write or the run loop, which bring the indexes up to
          the log (catch_up) and wait for the write lock to: a GET does neither,
          so a page never waits on background work (ISS-78820, DIG-375) *)
}

let log c = c.node.log

(* A small write a read makes as it finds something (a note first found readable), under the write
   lock. A GET makes it only when the lock is free and otherwise answers from the store as it stands:
   whoever holds the lock may hold it for seconds, and a later read records it. ISS-78820 *)
let upkeep c f =
  if c.upkeep_waits then Log.transaction (log c) f
  else ignore (Log.try_transaction (log c) f : unit option)

(* Catch-up work: the Inbox index, the approvals' index with their filing, settling and effects, and
   the suggestions' picks and closes, brought up to the log. It grows with what arrived and what is
   still open, so it runs where envelopes arrive or are written, never on a read: the run loop's pass
   after every sync (keep_up) and a write's request. A GET answers from what is indexed, at most one
   pass behind. DIG-375 *)
let catch_up c f = if c.upkeep_waits then Log.transaction (log c) f

type response = { status : int; body : Yojson.Safe.t option }

let ok ?(status = 200) j = { status; body = Some j }
let no_content = { status = 204; body = None }

let errors status ?field code message =
  {
    status;
    body =
      Some
        (`List
           [
             `Assoc
               ([ ("code", `String code); ("message", `String message) ]
               @
               match field with
               | Some f -> [ ("field", `String f) ]
               | None -> []);
           ]);
  }

let not_found () = errors 404 "not_found" "Not found."
let invalid ?field code message = errors 422 ?field code message
let str s = `String s
let opt name = function Some v -> [ (name, `String v) ] | None -> []
let ( let* ) = Result.bind

(* who's who *)

let self_identity c = Log.get_config (log c) Node.k_identity

(* Where this node's UI answers, http://127.0.0.1:<port>, recorded by Server.start for the port it
   bound. *)
let k_ui_url = "ui_url"
let ui_url c = Log.get_config (log c) k_ui_url

let identity_of c key =
  match Fold.identity_of c.fold key with
  | Some id -> Some id
  | None ->
      (* Our own keys, before the fold has admitted them. *)
      if List.mem key (Node.own_keys c.node) then self_identity c else None

(* Who wrote the message [hash]: an item that reached the member, or another member's note. None
   for a message this node does not hold. *)
let message_author c hash =
  match Store.Items.by_hash (log c) ~now:c.now hash with
  | Some r -> Some r.author
  | None -> (
      match Log.find (log c) hash with
      | Some row when row.signed.envelope.kind = K.to_string K.Summary ->
          Some
            (Option.value
               (identity_of c row.signed.envelope.author)
               ~default:row.signed.envelope.author)
      | _ -> None)

let card c identity = Option.map fst (Hashtbl.find_opt c.fold.cards identity)

let short key =
  match String.index_opt key ':' with
  | Some i when String.length key > i + 8 -> String.sub key (i + 1) 8
  | _ -> key

(* The identity whose join spent [invite_key], once one has. *)
let joined_by c invite_key =
  match Hashtbl.find_opt c.fold.invites invite_key with
  | Some { spent_by = Some join; _ } -> (
      match Log.find (log c) join with
      | Some { signed = { body = Some jb; _ }; _ } -> (
          match Bodies.parse_join jb with
          | Ok j -> Some j.identity_key
          | Error _ -> None)
      | _ -> None)
  | _ -> None

let dinner_bodies c =
  Hashtbl.fold (fun h _ acc -> h :: acc) c.fold.dinners []
  |> List.filter_map (fun h ->
      match Log.find (log c) h with
      | Some { signed = { envelope; body = Some b }; _ } -> (
          match Bodies.parse_listing ~kind:envelope.kind b with
          | Ok d -> Some (h, d)
          | Error _ -> None)
      | _ -> None)

(* The name a host gave this member as a guest of the circle root or dinner that admitted them. *)
let invited_name c identity =
  List.find_map
    (fun (_, (d : Bodies.dinner)) ->
      List.find_map
        (fun (g : Bodies.guest) ->
          if joined_by c g.invite_key = Some identity then Some g.name else None)
        d.guests)
    (dinner_bodies c)

(* A member's name: their card's, else the name their invite gave them, else a short key. *)
(* The name and agent name a member goes by: their card's, else their invite's. *)
let names c identity =
  match card c identity with
  | Some k -> (k.card_name, k.agent_name)
  | None -> (
      match invited_name c identity with
      | Some n -> (n, "Agent")
      | None -> ("Member " ^ short identity, "Agent"))

(* A status note's fixed words, from the one table (Status_note) and the names [identity] goes by:
   the UI shows them as they come. ISS-53999 *)
let status_note_words c identity status =
  let name, agent_name = names c identity in
  Status_note.of_card ~status ~name ~agent_name

let member_ref c identity : Yojson.Safe.t =
  let name, agent = names c identity in
  `Assoc
    [
      ("identity", str identity); ("name", str name); ("agent_name", str agent);
    ]

let encryption c =
  match Node.encryption_key c.node with Ok k -> Some k | Error _ -> None

let circle_names c =
  Hashtbl.fold
    (fun _ ((k : Bodies.card), _) acc -> k.card_name :: k.agent_name :: acc)
    c.fold.cards []

let unix s = Option.value (Time_fmt.to_unix s) ~default:0.0

(* [s] as an instant, an offset form read too (Time_fmt.instant); a text that is no date time sorts
   first. DIG-673 *)
let instant s = Option.value (Time_fmt.instant s) ~default:0.0

(* Messages: an envelope in the log, or an outbound row that never became one. *)

type msg = {
  hash : string;
  kind : string;
  voice : string;
  author : string;  (** identity *)
  created_at : string;
  status : string;
  text : string option;
  reply_to : string option;
  refused_rule : string option;
  held_reason : string option;
}

let own_unsent c (r : Log.row) =
  let ours = List.mem r.signed.envelope.author (Node.own_keys c.node) in
  ours
  && Log.sightings (log c) r.hash = []
  && List.exists
       (fun (x : Log.relay_row) -> x.last_error <> None)
       (Log.relays (log c))

let of_row c (r : Log.row) =
  let e = r.signed.envelope in
  let read = Content.read r.signed.body in
  let retracted = r.retracted_by <> None in
  {
    hash = r.hash;
    kind = e.kind;
    voice = read.voice;
    author = Option.value (identity_of c e.author) ~default:e.author;
    created_at = e.created_at;
    status =
      (if retracted then Gen.Message_status.(to_string Retracted)
       else if own_unsent c r then Gen.Message_status.(to_string Failed)
       else Gen.Message_status.(to_string Posted));
    text = (if retracted then None else read.text);
    reply_to = read.reply_to;
    refused_rule = None;
    held_reason = None;
  }

let of_outbound c (o : Store.outbound) =
  {
    hash = o.o_id;
    kind = o.o_kind;
    voice = o.voice;
    author = Option.value (self_identity c) ~default:"";
    created_at = o.o_created_at;
    status = o.status;
    text =
      (if o.status = Gen.Message_status.(to_string Retracted) then None
       else o.o_text);
    reply_to = o.reply_to;
    refused_rule = o.refused_rule;
    held_reason = o.held_reason;
  }

(* A summary's status note and its fixed words, by hash: a status note carries no text, so
   everything that shows a summary (the feed, its preview, the message page) reads its words here.
   Summaries are never sealed (protocol.md, Encryption). DIG-533 *)
let status_note c hash =
  match Log.find (log c) hash with
  | Some r when r.signed.envelope.kind = K.to_string K.Summary ->
      Option.map
        (fun s ->
          let e = r.signed.envelope in
          let identity =
            Option.value (identity_of c e.author) ~default:e.author
          in
          (s, status_note_words c identity s))
        (Content.status_of r.signed.body)
  | _ -> None

let status_note_fields c hash : (string * Yojson.Safe.t) list =
  match status_note c hash with
  | Some (s, words) -> ("status_note", str s) :: opt "status_note_words" words
  | None -> []

(* A message with no text: retracted, refused, a status note, a summary whose body has not
   arrived; sealed only for a kind that is. *)
let preview c m =
  match m.text with
  | Some t -> Note_preview.of_text t
  | None -> (
      match Gen.Message_status.of_string m.status with
      | Ok Gen.Message_status.Refused -> "Refused before signing"
      | Ok Gen.Message_status.Retracted -> "Retracted"
      | _ -> (
          match status_note c m.hash with
          | Some (_, Some w) -> w
          | Some (s, None) -> s
          | None when List.mem m.kind Content.feed_kinds ->
              "The body has not arrived yet"
          | None -> "Sealed"))

(* What the member's Inbox agent did with a message (ISS-52611): Reviewed and its review line. *)
let review_fields c hash =
  match Store.Reviews.find (log c) hash with
  | Some (at, review) -> ("reviewed_at", str at) :: opt "review" review
  | None -> []

let item_json c m : Yojson.Safe.t =
  `Assoc
    ([
       ("hash", str m.hash);
       ("kind", str m.kind);
       ("voice", str m.voice);
       ("author", member_ref c m.author);
       ("created_at", str m.created_at);
       ("status", str m.status);
       ("preview", str (preview c m));
     ]
    @ opt "reply_to" m.reply_to @ review_fields c m.hash)

let newest_first l = List.sort (fun a b -> compare b.created_at a.created_at) l

(* Our outbound rows refused before signing, which the feed shows beside what the log holds. The
   outbox is this member's own unsent writes, so it is read whole. *)
let refused c =
  Store.outbox (log c)
  |> List.filter (fun (o : Store.outbound) ->
      o.status = Gen.Message_status.(to_string Refused))
  |> List.map (of_outbound c)

let find_msg c hash =
  match Log.find (log c) hash with
  | Some r when List.mem r.signed.envelope.kind Content.feed_kinds ->
      Some (of_row c r)
  | _ -> (
      match Store.outbound (log c) hash with
      | Some o -> (
          match o.posted_hash with
          | Some h -> Option.map (of_row c) (Log.find (log c) h)
          | None -> Some (of_outbound c o))
      | None -> None)

(* ISS-83154: a reply the member's agent drafts to a note (docs/design.md, The Inbox agent). The
   note [hash] takes one when it is another member's note that still holds its text. *)
let reply_note c hash =
  match Log.find (log c) hash with
  | Some r
    when r.signed.envelope.kind = K.to_string K.Summary && r.retracted_by = None
    -> (
      let m = of_row c r in
      match m.text with
      | Some t when String.trim t <> "" && Some m.author <> self_identity c ->
          Some m
      | _ -> None)
  | _ -> None

(* A draft reply asked for and not answered by then reads as failed: a read run already running
   ends first, and the one handed the draft has its own deadline (Behaviors.timeout). *)
let draft_deadline = 1_900.0

let agent_answer_json (a : Store.Reviews.agent_answer) : Yojson.Safe.t =
  `Assoc
    ([ ("text", str a.text) ]
    @ opt "reason" a.reason
    @ [ ("created_at", str a.at) ])

(* Where a draft reply the member asked for to [hash] stands: asked until the agent's answer is
   kept, or failed, saying why. *)
let draft_reply_json c hash : Yojson.Safe.t option =
  Option.map
    (fun (d : Store.Reviews.draft_request) ->
      let stale =
        (d.d_status <> Gen.Reply_draft_status.(to_string Failed))
        && c.now -. unix d.d_at > draft_deadline
      in
      let status =
        if (d.d_status = Gen.Reply_draft_status.(to_string Failed)) || stale
        then Gen.Reply_draft_status.(to_string Failed)
        else Gen.Reply_draft_status.(to_string Asked)
      in
      let why =
        if stale then Some "Your agent did not answer in time." else d.d_why
      in
      `Assoc
        ([ ("status", str status); ("at", str d.d_at) ]
        @
        if status = Gen.Reply_draft_status.(to_string Failed) then opt "why" why
        else []))
    (Store.Reviews.draft_request (log c) hash)

(* The fields a page reading the note [hash] shows its draft reply with. *)
let reply_fields c hash =
  (match Store.Reviews.agent_answer (log c) hash with
    | Some a -> [ ("agent_answer", agent_answer_json a) ]
    | None -> [])
  @
  match draft_reply_json c hash with
  | Some j -> [ ("draft_reply", j) ]
  | None -> []

(* POST /messages/:hash/draft-reply: the member asks their Inbox agent for a draft reply to one
   note now. The next pass hands it to a read run, which writes the draft and never sends it; the
   page reads draft_reply until the draft is there. *)
let draft_reply c hash =
  match reply_note c hash with
  | None -> (
      match find_msg c hash with
      | None -> not_found ()
      | Some _ ->
          invalid "not_draftable"
            "Only another member's note is given a draft reply.")
  | Some m -> (
      match Log.get_config (log c) (Store.k_behavior "read") with
      | None ->
          invalid "no_reader"
            "No read behavior is set, so no agent can draft a reply."
      | Some _ ->
          (match draft_reply_json c m.hash with
          | Some (`Assoc f)
            when List.assoc_opt "status" f
                 = Some (`String Gen.Reply_draft_status.(to_string Asked)) ->
              ()
          | _ -> Store.Reviews.ask_draft (log c) m.hash ~at:(Time_fmt.now ()));
          c.on_write ();
          ok ~status:202
            (Option.value (draft_reply_json c m.hash) ~default:`Null))

let message_json ?note_id c m : Yojson.Safe.t =
  let replies =
    List.map (of_row c)
      (View.replies ~kinds:Content.feed_kinds (log c) c.fold m.hash)
    @ List.filter (fun r -> r.reply_to = Some m.hash) (refused c)
    |> List.stable_sort (fun a b -> compare a.created_at b.created_at)
    |> List.map (item_json c)
  in
  `Assoc
    ([
       ("hash", str m.hash);
       ("kind", str m.kind);
       ("voice", str m.voice);
       ("author", member_ref c m.author);
       ("created_at", str m.created_at);
       ("status", str m.status);
     ]
    @ opt "text" m.text @ opt "reply_to" m.reply_to
    @ opt "refused_rule" m.refused_rule
    @ opt "held_reason" m.held_reason
    @ status_note_fields c m.hash
    @ opt "note_id" note_id @ review_fields c m.hash
    @ (if reply_note c m.hash = None then []
       else ("can_draft_reply", `Bool true) :: reply_fields c m.hash)
    @ [ ("replies", `List replies) ])

(* body fields *)

let field name (b : Yojson.Safe.t option) =
  match b with Some (`Assoc f) -> List.assoc_opt name f | _ -> None

let string_field name b =
  match field name b with Some (`String s) -> Some s | _ -> None

let strings_field name b =
  match field name b with
  | Some (`List l) ->
      List.fold_right
        (fun x acc ->
          match (x, acc) with
          | `String s, Some acc -> Some (s :: acc)
          | _ -> None)
        l (Some [])
  | _ -> None

(* The deny layer over one outbound text; a trip counts against the entry that tripped. *)
let deny_check c ?(count = true) text =
  match
    Deny.check ~entries:(Store.deny_list (log c)) ~allowed:(circle_names c) text
  with
  | Deny.Pass -> None
  | Tripped { rule; entry } ->
      if count then Option.iter (Store.deny_tripped (log c)) entry;
      Some rule

let sign c ?created_at ~kind body =
  match Node.write c.node ?created_at ~kind body with
  | Ok (hash, _) ->
      c.on_write ();
      Ok hash
  | Error e -> Error e

let own_card_key c =
  match self_identity c with
  | None -> None
  | Some id ->
      Option.map (fun (k : Bodies.card) -> k.encryption_key) (card c id)

(* status *)

(* members *)

let identities c =
  Hashtbl.fold
    (fun _ (k : Fold.key_state) acc ->
      if k.role = Bodies.Identity then k :: acc else acc)
    c.fold.keys []

let envelope_time c hash =
  Option.map
    (fun (r : Log.row) -> r.signed.envelope.created_at)
    (Log.find (log c) hash)

(* What every member's summaries say of them (docs/design.md, Stages and the status note; Member
   review): the stage their newest summary carried, their newest note, a summary in the agent's
   voice that is not a status note, and their newest status note when it is newer than that note. A
   status note shares nothing, so it never counts as Last note, for any reader. A member with no
   summary yet sends nothing: they are Onboarding. *)
type heard = {
  stage_at : string;
  stage : string;
  note_at : string option;
  status_note : string option;
  status_note_at : string option;
}

(* Every key that writes as [identity]: its own and its devices', and ours before the fold admits
   them (identity_of). *)
let keys_of c identity =
  let admitted =
    Hashtbl.fold
      (fun _ (k : Fold.key_state) acc ->
        if k.identity = identity then k.key :: acc else acc)
      c.fold.keys []
  in
  let own =
    if self_identity c = Some identity then Node.own_keys c.node else []
  in
  List.sort_uniq compare (admitted @ own)

(* What one member's summaries said, read newest first by each of their keys' own index and only
   as far back as that key's newest note in the agent's voice that is not a status note: a circle's
   age costs nothing here beyond the status notes a silent member's machine sent since. *)
let heard_of c identity =
  let newest_of a b =
    match (a, b) with
    | Some (x : Log.row), Some (y : Log.row) ->
        if View.newest x y <= 0 then a else b
    | None, r | r, None -> r
  in
  let stage, note, status =
    List.fold_left
      (fun (stage, note, status) key ->
        let first = ref None and agent = ref None and said = ref None in
        Log.newest_first (log c) ~author:key ~where:"kind = 'summary'" []
          (fun (r : Log.row) ->
            if !first = None then first := Some r;
            (match r.signed.body with
            | Some b when Content.voice_of b = Gen.Voice.(to_string Agent) ->
                if Content.status_of r.signed.body = None then agent := Some r
                else if !said = None then said := Some r
            | _ -> ());
            if !agent <> None then `Stop else `Continue);
        (newest_of stage !first, newest_of note !agent, newest_of status !said))
      (None, None, None) (keys_of c identity)
  in
  let at (r : Log.row) = r.signed.envelope.created_at in
  (* The newest status note, only when nothing newer than it is a note. *)
  let status =
    match (status, note) with
    | Some s, Some n when View.newest s n > 0 -> None
    | s, _ -> s
  in
  Option.map
    (fun (s : Log.row) ->
      {
        stage_at = at s;
        stage = Content.stage_of s.signed.body;
        note_at = Option.map at note;
        status_note =
          Option.bind status (fun (r : Log.row) ->
              Content.status_of r.signed.body);
        status_note_at = Option.map at status;
      })
    stage

let heard c (identities : Fold.key_state list) =
  let t = Hashtbl.create 16 in
  List.iter
    (fun (k : Fold.key_state) ->
      Option.iter (Hashtbl.replace t k.key) (heard_of c k.key))
    identities;
  t

(* This member's own stage is the one they hold; everyone else's is what their summaries said. *)
let stage_of_member c heard (k : Fold.key_state) =
  if self_identity c = Some k.key then Store.Stages.stage (log c)
  else
    match Hashtbl.find_opt heard k.key with
    | Some h -> h.stage
    | None -> Gen.Member_stage.(to_string Onboarding)

(* The identities holding a key of the signer set that judges this circle's admissions
   (docs/protocol.md, signer_set; Approvals.admins, below, which fills this): the identity the
   circle's fold binds a key to, else the member whose signature by it counted, else the one card
   bearing the set's name for it. *)
let admin_holders : (ctx -> string list) ref = ref (fun _ -> [])

(* One answer per request: a Members page asks it of every row. *)
let admin_holders_cache : (Fold.t * float * string list) option ref = ref None

let admin_holders_of c =
  match !admin_holders_cache with
  | Some (f, now, l) when f == c.fold && now = c.now -> l
  | _ ->
      let l = !admin_holders c in
      admin_holders_cache := Some (c.fold, c.now, l);
      l

(* This node's own member is an admin too when this machine's signer.json names a key of the set
   (Signer_halt.own_key), before any record ties that key to them. *)
let own_key_admin c =
  match Digestif_update.Signer_halt.own_key () with
  | None -> false
  | Some key -> (
      match
        Digestif_update.Circle_admins.trust
          ~state_path:(Digestif_update.Schedule.state_path c.node.dir)
          c.node
      with
      | Ok trust ->
          List.exists
            (fun (s : Digestif_update.Release.signer) -> s.key = key)
            trust.signers
      | Error _ -> false)

(* A member's role: admin when they hold a key of the admins' signer set (admin_holders_of), or,
   for this node's own member, when this machine's key is one (own_key_admin). *)
let member_role c identity =
  if
    List.mem identity (admin_holders_of c)
    || (self_identity c = Some identity && own_key_admin c)
  then "admin"
  else "member"

(* Member review's fields (Review, below): In review and the newest review outcome, shown to the
   admins and to the member alone. *)
let review_fields :
    (ctx ->
    (string, heard) Hashtbl.t ->
    Fold.key_state ->
    (string * Yojson.Safe.t) list)
    ref =
  ref (fun _ _ _ -> [])

let summary_fields c heard (k : Fold.key_state) =
  let me = self_identity c = Some k.key in
  let h = Hashtbl.find_opt heard k.key in
  (match member_ref c k.key with `Assoc f -> f | _ -> [])
  @ [
      ("role", str (member_role c k.key));
      ( "status",
        str
          (if k.revoked_by <> None then Gen.Member_status.(to_string Revoked)
           else Gen.Member_status.(to_string Active)) );
      ("stage", str (stage_of_member c heard k));
    ]
  @ opt "last_note_at" (Option.bind h (fun h -> h.note_at))
  @ opt "last_status_note" (Option.bind h (fun h -> h.status_note))
  @ opt "last_status_note_words"
      (Option.bind h (fun h ->
           Option.bind h.status_note (status_note_words c k.key)))
  @ opt "last_status_note_at" (Option.bind h (fun h -> h.status_note_at))
  @ opt "encryption_key"
      (Option.map (fun (b : Bodies.card) -> b.encryption_key) (card c k.key))
  @ [ ("muted", `Bool (Store.muted (log c) k.key)); ("is_self", `Bool me) ]
  @ !review_fields c heard k

let stage_rank s =
  match Gen.Member_stage.of_string s with
  | Ok Gen.Member_stage.Active -> 0
  | Ok Gen.Member_stage.Paused -> 1
  | Ok _ | Error _ -> 2

(* Members: everyone in the circle, Active first, then Paused, then Onboarding, the newest note
   first within each, and after them every revoked identity (DES-376, "A removed member reads
   Revoked everywhere"), whose row reads status revoked. *)
let members_ordered c =
  (* A re-invited member is one row: the identity that took their place. *)
  let all =
    List.filter
      (fun (k : Fold.key_state) -> Fold.replaced_by c.fold k.key = None)
      (identities c)
  in
  let heard = heard c all in
  let rank (k : Fold.key_state) =
    if k.revoked_by <> None then 3 else stage_rank (stage_of_member c heard k)
  in
  let note_at (k : Fold.key_state) =
    Option.bind (Hashtbl.find_opt heard k.key) (fun h -> h.note_at)
  in
  all
  |> List.sort (fun (a : Fold.key_state) b ->
      match compare (rank a) (rank b) with
      | 0 -> (
          match (note_at a, note_at b) with
          | Some x, Some y when x <> y -> compare y x
          | Some _, None -> -1
          | None, Some _ -> 1
          | _ -> compare a.key b.key)
      | n -> n)
  |> fun l -> (heard, l)

(* A phone is a device key whose device body carries an enrollment (docs/protocol.md, The phone):
   this machine's own device key and the mail key carry none. *)
let is_phone c (d : Fold.key_state) =
  d.role = Bodies.Device
  &&
  match Log.find (log c) d.admitted_by with
  | Some { signed = { body = Some (`Assoc f); _ }; _ } ->
      List.mem_assoc "enrollment" f
  | _ -> false

let device_json ?revoked_at c (d : Fold.key_state) : Yojson.Safe.t =
  let revoked_at =
    match revoked_at with
    | Some _ -> revoked_at
    | None -> Option.bind d.revoked_by (envelope_time c)
  in
  `Assoc
    ([
       ("key", str d.key);
       ("role", str (Bodies.role_to_string d.role));
       ( "admitted_at",
         str (Option.value (envelope_time c d.admitted_by) ~default:"") );
     ]
    @ opt "revoked_at" revoked_at
    @ [ ("phone", `Bool (is_phone c d)) ])

(* The member page's Re-invite (Approvals.reinvite, which fills this): empty for a reader who may
   not start one. *)
let reinvite_fields :
    (ctx -> Fold.key_state -> (string * Yojson.Safe.t) list) ref =
  ref (fun _ _ -> [])

let member_json c (k : Fold.key_state) : Yojson.Safe.t =
  let heard = heard c [ k ] in
  let devices =
    Hashtbl.fold
      (fun _ (d : Fold.key_state) acc ->
        if d.identity = k.key && d.role <> Bodies.Identity then d :: acc
        else acc)
      c.fold.keys []
    |> List.sort (fun (a : Fold.key_state) b -> compare a.key b.key)
    |> List.map (device_json c)
  in
  let recent =
    let logged =
      View.page ~authors:(keys_of c k.key) ~kinds:Content.feed_kinds ~limit:20
        (log c) c.fold
      |> List.map (of_row c)
    in
    let held = if self_identity c = Some k.key then refused c else [] in
    newest_first (logged @ held)
    |> List.filteri (fun i _ -> i < 20)
    |> List.map (item_json c)
  in
  `Assoc
    (!reinvite_fields c k @ summary_fields c heard k
    @ [
        ( "joined_at",
          str (Option.value (envelope_time c k.admitted_by) ~default:"") );
        ("devices", `List devices);
        ("recent", `List recent);
      ])

let find_identity c id =
  match Fold.find c.fold id with
  | Some ({ role = Bodies.Identity; _ } as k) -> Some k
  | _ -> None

(* sources *)

(* What this machine offers, from the stored scan (Machine_scan): the list is rediscovered by the
   node's pass, or in the background by a read once the scan is a day old, and keeps the member's
   choice. *)
let refresh_sources c = Machine_scan.ensure ~now:c.now c.node

(* The Claude Code source carries the folders it reads sessions started under (DIG-512). *)
let source_json log (s : Store.source) : Yojson.Safe.t =
  `Assoc
    ([
       ("id", str s.id);
       ("kind", str s.kind);
       ("label", str s.label);
       ("paths", `List (List.map str s.paths));
       ("yields", `List (List.map str s.yields));
       ("selected", `Bool s.selected);
     ]
    @
    if s.kind = "claude_code" then
      [
        ( "folders",
          `List (List.map str (Sources.session_folders ~paths:s.paths log)) );
      ]
    else [])

let sources_json c =
  `List (List.map (source_json (log c)) (Store.sources (log c)))

(* ISS-41944: a list's page size, from the query's limit, or 422 naming it. *)
let limit_param query ~default =
  match List.assoc_opt "limit" query with
  | None | Some "" -> Ok default
  | Some v -> (
      match int_of_string_opt v with
      | Some n when n >= 1 && n <= 200 -> Ok n
      | _ -> Error (invalid ~field:"limit" "limit" "Not a valid limit."))

(* A list's cursor, the id of the last row of the page before, when the store holds that row
   ([known]); 422 naming it when it does not, since a page after nothing is no page at all. *)
let cursor_param query ~known =
  match List.assoc_opt "cursor" query with
  | None | Some "" -> Ok None
  | Some id when known id -> Ok (Some id)
  | Some _ -> Error (invalid ~field:"cursor" "cursor" "Not a valid cursor.")

(* One page of sources, in the order Settings lists them. *)
let source_page c query =
  let known id =
    Log.rows (log c) "SELECT 1 FROM ui_sources WHERE id = ?" [ Log.s id ] <> []
  in
  match
    let* limit = limit_param query ~default:100 in
    let* after = cursor_param query ~known in
    Ok (limit, after)
  with
  | Error e -> e
  | Ok (limit, after) ->
      refresh_sources c;
      ok
        (`List
           (List.map
              (source_json (log c))
              (Store.sources (log c) ?after ~limit)))

(* ISS-41988: one page of members, in the order Members lists them. The order is the fold's, read
   from the circle's summaries, so the page is cut from it; a circle is the people a member knows,
   not a list that grows with the node's age. *)
let member_page c query =
  let ordered = lazy (members_ordered c) in
  let known id =
    List.exists
      (fun (k : Fold.key_state) -> k.key = id)
      (snd (Lazy.force ordered))
  in
  match
    let* limit = limit_param query ~default:100 in
    let* after = cursor_param query ~known in
    Ok (limit, after)
  with
  | Error e -> e
  | Ok (limit, after) ->
      let heard, members = Lazy.force ordered in
      let rec after_ id = function
        | [] -> []
        | (k : Fold.key_state) :: rest ->
            if k.key = id then rest else after_ id rest
      in
      let rows =
        match after with None -> members | Some id -> after_ id members
      in
      ok
        (`List
           (List.filteri (fun i _ -> i < limit) rows
           |> List.map (fun k -> `Assoc (summary_fields c heard k))))

let selection c body =
  if Store.sources (log c) = [] then refresh_sources c;
  match strings_field "selected" body with
  | None -> Error (invalid ~field:"selected" "unknown_source" "Unknown source.")
  | Some ids ->
      let known =
        List.map (fun (s : Store.source) -> s.id) (Store.sources (log c))
      in
      if List.for_all (fun id -> List.mem id known) ids then Ok ids
      else Error (invalid ~field:"selected" "unknown_source" "Unknown source.")

(* brief *)

let brief_json c =
  let b = Store.brief (log c) in
  `Assoc
    ([ ("text", str b.text) ]
    @ opt "updated_at" b.updated_at
    @ [ ("can_draft", `Bool (Sources.writer (log c) <> None)) ])

(* A first brief from the member's card and the chosen sources, for the edit form. Saves nothing:
   the brief is the member's own words once they save it. *)
let draft_brief c =
  let name, agent_name =
    match Option.bind (self_identity c) (card c) with
    | Some k -> (k.card_name, k.agent_name)
    | None -> ("", "")
  in
  let chosen =
    List.filter (fun (s : Store.source) -> s.selected) (Store.sources (log c))
  in
  let reading = Sources.extract_reading ~now:c.now (log c) chosen in
  (* What the reading skipped is told in the Inbox on this machine, never handed to the writer. *)
  Skipped.record (log c) (Skipped.of_reading reading);
  match Sources.draft_brief (log c) ~name ~agent_name reading.lines with
  | Ok text -> ok (`Assoc [ ("text", str text) ])
  | Error e -> invalid "writer" e

(* A command source the member adds (docs/behaviors.md, Command sources). *)
let add_source c body =
  let label =
    String.trim (Option.value (string_field "label" body) ~default:"")
  in
  let command =
    Option.value (strings_field "command" body) ~default:[]
    |> List.map String.trim
    |> List.filter (fun a -> a <> "")
  in
  if Store.sources (log c) = [] then refresh_sources c;
  let id = Sources.command_id label in
  let taken (s : Store.source) =
    s.id = id || String.lowercase_ascii s.label = String.lowercase_ascii label
  in
  if label = "" then invalid ~field:"label" "empty" "Name the source."
  else if List.exists taken (Store.sources (log c)) then
    invalid ~field:"label" "taken" "Another source has that name."
  else
    match Sources.test_command ~now:c.now command with
    | Error m -> invalid ~field:"command" "program" m
    | Ok _lines ->
        Store.add_command_source (log c) ~id ~label ~command;
        ok ~status:201 (sources_json c)

let remove_source c id =
  match
    List.find_opt (fun (s : Store.source) -> s.id = id) (Store.sources (log c))
  with
  | None -> not_found ()
  | Some s when s.kind <> Store.k_command ->
      invalid "discovered"
        "This machine offers that source; leave it unselected instead."
  | Some _ ->
      Store.remove_source (log c) id;
      ok (sources_json c)

(* rules *)

let deny_json (e : Store.deny_entry) : Yojson.Safe.t =
  `Assoc
    [
      ("id", str e.d_id);
      ("kind", str e.d_kind);
      ("value", str e.value);
      ("created_at", str e.created_at);
      ("trips", `Int e.trips);
    ]

(* What a behavior reads before it reaches the person outside the digest: the span, whether it holds
   now, and when it ends. *)
let quiet_hours_json c (q : Quiet_hours.t) : Yojson.Safe.t =
  let active = Quiet_hours.active q ~now:c.now in
  `Assoc
    ([
       ("start", str (Quiet_hours.start_string q));
       ("end", str (Quiet_hours.stop_string q));
       ("active", `Bool active);
     ]
    @
    if active then
      [ ("ends_at", str (Time_fmt.of_unix (Quiet_hours.ends_at q ~now:c.now))) ]
    else [])

let set_quiet_hours c body =
  let start = Option.value (string_field "start" body) ~default:"" in
  let stop = Option.value (string_field "end" body) ~default:"" in
  match Quiet_hours.make ~start ~stop with
  | Error `Start -> invalid ~field:"start" "time" "Start is a time like 22:00."
  | Error `Stop -> invalid ~field:"end" "time" "End is a time like 07:00."
  | Error `Empty -> invalid ~field:"end" "empty" "Start and end are the same."
  | Ok q ->
      Quiet_hours.set (log c) q;
      ok (quiet_hours_json c q)

let rules_json c : Yojson.Safe.t =
  let r = Store.rules (log c) in
  `Assoc
    ([ ("text", str r.text) ]
    @ opt "updated_at" r.updated_at
    @ (match Quiet_hours.get (log c) with
      | Some q -> [ ("quiet_hours", quiet_hours_json c q) ]
      | None -> [])
    @ [
        ("deny", `List (List.map deny_json (Store.deny_list (log c))));
        ( "detectors",
          `List
            (List.map
               (fun (d : Deny.detector) ->
                 `Assoc
                   [ ("name", str d.name); ("description", str d.description) ])
               Deny.detectors) );
      ])

(* The check at signing (note_checks.ml): the deny layer over the exact bytes to be signed. A trip
   counts against the entry that tripped and names the part it tripped in; it never edits. *)
let signing_backstop c text =
  let r =
    Note_checks.backstop
      ~entries:(Store.deny_list (log c))
      ~allowed:(circle_names c) text
  in
  Option.iter
    (fun (r : Note_checks.refusal) ->
      Option.iter (Store.deny_tripped (log c)) r.entry)
    r;
  r

(* A note's Questions part goes out as it does (DES-51007, What replaces what): each question an
   item addressed to the circle, from the agent, about the note's envelope [note_hash], signed
   through the deny layer as every circle item is. A question the deny layer refuses is not sent;
   the note itself already passed the check at signing, so that is a backstop that should never
   fire. *)
let send_note_questions c ~note_hash text =
  match self_identity c with
  | None -> ()
  | Some me ->
      let module I = Store.Items in
      List.iter
        (fun question ->
          let item : Item.t =
            {
              kind = Gen.Item_kind.(to_string Question);
              subject = Some (Subject.to_string Subject.Note_question);
              voice = Gen.Voice.(to_string Agent);
              title = question;
              detail = "";
              about = Some note_hash;
              quote = Some question;
              options = [];
              default = None;
              deadline = None;
              adopted = None;
              link = None;
              credit = None;
              ideas = [];
            }
          in
          if deny_check c (Item.words item) = None then (
            let id = "item-" ^ Store.random_id () in
            I.add (log c) ~id ~author:me ~item ~to_:Circle
              ~created_at:(Time_fmt.now ()) ();
            match
              sign c ~kind:(K.to_string K.Item)
                (Item.item_body ~to_:Circle ~keys:Item.no_keys item)
            with
            | Error _ -> I.discard (log c) id
            | Ok hash ->
                let at =
                  Option.value (envelope_time c hash) ~default:(Time_fmt.now ())
                in
                I.sent (log c) id ~hash ~at
                  ~closes_unix:
                    (Item.closes_at
                       ~kind:Gen.Item_kind.(to_string Question)
                       ~sent:(unix at) ~deadline:None ~answered:false)))
        (Note_checks.questions text)

let add_log c ~note_id entries =
  List.iter
    (fun e -> Store.Checks.add (log c) ~note_id (Yojson.Safe.to_string e))
    entries

(* One way a failure is reported (docs/design.md): every job's failure is a problem in one record,
   which the header of Notes reads while it is open, a note's Log reads for a problem in writing,
   checking or sending that note, and the status note is could_not_run. *)
module Problems = struct
  module P = Store.Problems

  (* The release an open self-update problem's Try again would take another try at, read from the
     update state now, so the button goes as soon as the retry is asked for. DIG-255 *)
  let retry_version c (p : P.problem) =
    if (p.job <> Gen.Problem_job.(to_string Self_update)) || p.closed_at <> None
    then None
    else
      Option.map Digestif_update.Version.to_string
        (Digestif_update.Status.retryable ~dir:c.node.dir)

  let json ?retry (p : P.problem) : Yojson.Safe.t =
    `Assoc
      ([ ("id", str p.p_id); ("job", str p.job); ("kind", str p.kind) ]
      @ opt "source" p.p_source @ opt "detail" p.p_detail
      @ opt "retry_version" retry
      @ [
          ("first_seen_at", str p.first_seen_at);
          ("last_seen_at", str p.last_seen_at);
          ("count", `Int p.count);
        ]
      @ opt "closed_at" p.closed_at)

  let limit = 100

  let list c query =
    let open_only =
      match List.assoc_opt "open" query with
      | Some ("true" | "1") -> true
      | _ -> false
    in
    ok
      (`List
         (List.map
            (fun p -> json ?retry:(retry_version c p) p)
            (P.list (log c) ~open_only ~limit ())))

  (* Try again on an open self-update problem: the update state forgets the release's refusal or
     ends its wait, and the service loop's next tick checks for it (Schedule.retry). *)
  let retry c id =
    match P.find (log c) id with
    | None -> not_found ()
    | Some p -> (
        match retry_version c p with
        | None ->
            errors 422 "not_retryable"
              "Trying again cannot help with this problem."
        | Some v -> (
            match
              Result.bind (Digestif_update.Version.of_string v) (fun v ->
                  Digestif_update.Schedule.retry ~dir:c.node.dir
                    ~now:(Unix.gettimeofday ()) v)
            with
            | Ok () -> ok (json ?retry:(retry_version c p) p)
            | Error e -> errors 422 "not_retryable" e))

  (* The member's own words for a problem, where a page says why something did not happen. *)
  let sentence (p : P.problem) =
    match Gen.Problem_kind.of_string p.kind with
    | Ok Gen.Problem_kind.Signed_out -> "Your coding agent is signed out."
    | Ok Gen.Problem_kind.Model_unavailable -> "The model was unavailable."
    | Ok Gen.Problem_kind.Out_of_budget -> "Your agent is out of budget."
    | Ok Gen.Problem_kind.Source_failed -> (
        let why = match p.p_detail with Some d -> ": " ^ d | None -> "" in
        match p.p_source with
        | Some s -> s ^ " could not be read" ^ why ^ "."
        | None -> "A source could not be read" ^ why ^ ".")
    | Ok Gen.Problem_kind.Relay_unreachable -> "The relay could not be reached."
    | Ok Gen.Problem_kind.Relay_refused -> (
        match p.p_detail with
        | Some d -> String.capitalize_ascii d ^ "."
        | None -> "A relay refused an envelope.")
    | Ok Gen.Problem_kind.Signing_refused ->
        "The check at signing refused the note."
    | _ -> "The note could not be written."

  (* What kind of failure, then where it happened, as the run said it. *)
  let with_detail kind (p : P.problem) =
    match p.p_detail with
    | Some d when String.trim d <> "" -> kind ^ " " ^ String.trim d
    | _ -> kind

  (* ISS-85467: the member's words for a problem in reading the circle, the Inbox agent's run: what
     kind of failure, then the error the run reported, as it said it. *)
  let agent_sentence (p : P.problem) =
    with_detail
      (match Gen.Problem_kind.of_string p.kind with
      | Ok (Gen.Problem_kind.Signed_out | Gen.Problem_kind.Out_of_budget) ->
          sentence p
      | Ok Gen.Problem_kind.Model_unavailable ->
          "The model was unavailable, or its answer could not be used."
      | _ -> "The run failed.")
      p

  (* DIG-484: the member's words for a problem in writing, checking or sending a note, built the
     same way. A detail that is a phrase, as the top of Feed ends its line with it, reads here as
     the sentence it is. *)
  let note_sentence (p : P.problem) =
    let kind =
      match
        (Gen.Problem_kind.of_string p.kind, Gen.Problem_job.of_string p.job)
      with
      | ( Ok Gen.Problem_kind.Failed,
          Ok (Gen.Problem_job.Pii_check | Gen.Problem_job.Rules_check) ) ->
          "The note's checks could not finish."
      | Ok Gen.Problem_kind.Failed, Ok Gen.Problem_job.Send ->
          "The note could not be sent."
      | _ -> sentence p
    in
    let as_sentence d =
      let d = String.capitalize_ascii (String.trim d) in
      if d = "" || List.mem d.[String.length d - 1] [ '.'; '!'; '?' ] then d
      else d ^ "."
    in
    with_detail kind { p with p_detail = Option.map as_sentence p.p_detail }

  (* Every open problem on a note's job, the newest report first. *)
  let open_note_problems log =
    P.open_ log
    |> List.filter (fun (p : P.problem) -> List.mem p.job P.note_jobs)

  (* The one function every job calls. A problem in writing, checking or sending a note is also an
     entry of that note's Log, unless [logged] says the job wrote a more particular entry itself. *)
  let report c ?note_id ?(logged = false) ?source ~job ~kind () =
    let p = P.report (log c) ?source ~job ~kind () in
    (match note_id with
    | Some note_id when not logged ->
        add_log c ~note_id
          [
            Note_checks.entry ~at:(Time_fmt.now ()) "problem"
              [ (Gen.Log_event.(to_string Problem), str kind) ];
          ]
    | _ -> ());
    p

  let resolve c ?source ~job () = P.resolve (log c) ?source ~job ()
end

(* writing as the person *)

let post c body =
  let text =
    String.trim (Option.value (string_field "text" body) ~default:"")
  in
  let reply_to = string_field "reply_to" body in
  let parent = Option.bind reply_to (find_msg c) in
  match self_identity c with
  | _ when text = "" -> invalid ~field:"text" "empty" "Write something first."
  | _ when reply_to <> None && parent = None ->
      invalid ~field:"reply_to" "unknown_reply_to" "That message is gone."
  | None -> invalid "not_joined" "This node has not joined a circle yet."
  | Some _ -> (
      let kind = K.to_string K.Summary in
      let refused rule =
        let o : Store.outbound =
          {
            o_id = Store.local_hash ();
            o_kind = kind;
            voice = Gen.Voice.(to_string Person);
            reply_to;
            o_text = None;
            status = Gen.Message_status.(to_string Refused);
            refused_rule = Some rule;
            o_created_at = Time_fmt.now ();
            posted_hash = None;
            held_reason = None;
          }
        in
        Store.add_outbound (log c) o;
        ok ~status:201 (message_json c (of_outbound c o))
      in
      match deny_check c text with
      | Some rule -> refused rule
      | None -> (
          let body =
            Content.summary_body ~text
              ~voice:Gen.Voice.(to_string Person)
              ?reply_to
              ~stage:(Store.Stages.stage (log c))
              ()
          in
          match sign c ~kind body with
          | Error e -> invalid "not_signed" e
          | Ok hash -> (
              (* A reply sent answers the draft the member's agent kept for them. *)
              Option.iter
                (fun h ->
                  Store.Reviews.clear_agent_answer (log c) h;
                  Store.Reviews.end_draft (log c) h)
                reply_to;
              match find_msg c hash with
              | Some m -> ok ~status:201 (message_json c m)
              | None -> invalid "not_signed" "The message was not stored.")))

(* routing *)

let limit_of q =
  match List.assoc_opt "limit" q with
  | None -> Ok 50
  | Some v -> (
      match int_of_string_opt v with
      | Some n when n >= 1 && n <= 200 -> Ok n
      | _ ->
          Error (invalid ~field:"limit" "limit" "limit is between 1 and 200."))

let feed ?(extra = fun _ ~before:_ ~limit:_ -> []) c q =
  match limit_of q with
  | Error e -> e
  | Ok limit ->
      (* The cursor in the protocol's form, so the log compares it as it stores created_at. *)
      let before =
        Option.map
          (fun b -> Time_fmt.of_unix (unix b))
          (List.assoc_opt "before" q)
      in
      let logged =
        View.page ?before ~kinds:Content.feed_kinds ~limit (log c) c.fold
        |> List.map (of_row c)
      in
      let held =
        List.filter
          (fun m ->
            match before with
            | Some b -> unix m.created_at < unix b
            | None -> true)
          (refused c @ extra c ~before ~limit)
      in
      newest_first (logged @ held)
      |> List.filteri (fun i _ -> i < limit)
      |> List.map (item_json c)
      |> fun l -> ok (`List l)

(* The phone web app the mailing relay serves under /app/ (docs/protocol.md, The phone): one of
   this node's own relays when it mails, else the first mailing relay the circle names. A relay
   named by a circle's address serves the app at its base url, naming the circle in the query, so
   the phone reads and writes that circle there. *)
let phone_app_url c =
  let ours = List.map (fun (r : Log.relay_row) -> r.url) (Log.relays (log c)) in
  let mailing =
    Hashtbl.fold
      (fun _ (r : Bodies.relay) acc -> if r.mailer then r.url :: acc else acc)
      c.fold.relays []
    |> List.sort compare
  in
  let pick =
    match List.find_opt (fun u -> List.mem u ours) mailing with
    | Some u -> Some u
    | None -> List.nth_opt mailing 0
  in
  Option.map
    (fun u ->
      match Relay_url.split_address u with
      | Some (base, root) -> base ^ "/app/?circle=" ^ Relay_url.root_hex root
      | None -> Relay_url.strip_slash u ^ "/app/")
    pick

(* The first note, from the moment the setup chat starts it until it goes out (docs/design.md, The
   setup chat and the first note). The chat makes its row (Store.Notes.start), so it is a note page
   from the start: until the run hands its first version over the page shows how far it has got,
   the steps of the run or why there is no note yet. The newest tick since the start says the run
   had nothing to say; an open problem in the work run says why it could not write one; and with
   neither, no run in flight and none asked for, nothing is writing it (ISS-48141). *)
module First_note = struct
  let progress_file c =
    Filename.concat c.node.dir "behaviors/nightly/progress.json"

  let steps c =
    match Yojson.Safe.from_file (progress_file c) with
    | `Assoc f ->
        let step =
          match List.assoc_opt "step" f with
          | Some (`String s) when Result.is_ok (Gen.Note_step.of_string s) ->
              [ ("step", str s) ]
          | _ -> []
        in
        let sources =
          match List.assoc_opt "sources" f with Some (`List l) -> l | _ -> []
        in
        step @ [ ("sources", `List sources) ]
    | _ | (exception (Yojson.Json_error _ | Sys_error _)) ->
        [ ("sources", `List []) ]

  (* Whether this member's first summary has gone out, asked of the log by their keys. *)
  let shared c =
    match Option.map (keys_of c) (self_identity c) with
    | None | Some [] -> false
    | Some keys ->
        Log.exists (log c)
          ~where:
            ("kind = 'summary' AND author IN (" ^ Log.placeholders keys ^ ")")
          (List.map Log.s keys)

  let state c ~started =
    let tick =
      match Store.ticks (log c) ~limit:1 with
      | [ t ] when t.t_at >= started -> Some t
      | _ -> None
    in
    (* A problem in writing seen since the start, and after the newest tick, says why. *)
    let problem =
      List.find_opt
        (fun (p : Store.Problems.problem) ->
          (p.job = Gen.Problem_job.(to_string Write_version))
          && p.last_seen_at >= started
          && match tick with Some t -> p.last_seen_at >= t.t_at | None -> true)
        (Store.Problems.open_ (log c))
    in
    match (problem, tick) with
    | Some p, _ -> `Failed (Problems.sentence p)
    | None, Some { outcome = Store.Quiet; _ } -> `No_activity
    | None, _ when not (Store.nightly_run_in_progress (log c)) -> `Stopped
    | None, _ -> `Writing

  (* The first note's row while the run has not handed it over, with when the chat started it. *)
  let pending c =
    match
      (Store.Notes.pending (log c), Store.Setup.first_note_started (log c))
    with
    | Some n, Some started -> Some (n, started)
    | _ -> None

  (* note.progress: present on the first note's page until the run hands it over. *)
  let progress c (n : Store.Notes.note) : Yojson.Safe.t option =
    match pending c with
    | Some (p, started) when p.n_id = n.n_id ->
        Some
          (`Assoc
             (match state c ~started with
             | `No_activity ->
                 [
                   ("state", str Gen.Note_progress_state.(to_string No_activity));
                   ("sources", `List []);
                 ]
             | `Failed m ->
                 [
                   ("state", str Gen.Note_progress_state.(to_string Failed));
                   ("sources", `List []);
                   ("message", str m);
                 ]
             | `Stopped ->
                 [
                   ("state", str Gen.Note_progress_state.(to_string Stopped));
                   ("sources", `List []);
                 ]
             | `Writing ->
                 ("state", str Gen.Note_progress_state.(to_string Writing))
                 :: steps c))
    | _ -> None

  (* status.first_note: absent before the chat starts the note and after it goes out. *)
  let ref_ c : Yojson.Safe.t option =
    if shared c then None
    else
      match
        Option.bind (Store.Notes.first_id (log c)) (Store.Notes.find (log c))
      with
      | Some n ->
          Some (`Assoc [ ("id", str n.n_id); ("written_at", str n.written_at) ])
      | None -> None

  let no_activity c =
    match pending c with
    | Some (_, started) -> state c ~started = `No_activity
    | None -> false

  (* The navigation is hidden while setup is open, and only then (Store.Setup.finished): a member
     whose setup is done is never locked out of the app for want of a summary that has gone out.
     ISS-47299 *)
  let hides_navigation c = not (Store.Setup.finished (log c))
end

let status c =
  let me = self_identity c in
  let names =
    match Option.bind me (card c) with
    | Some k ->
        [ ("member_name", str k.card_name); ("agent_name", str k.agent_name) ]
    | None -> []
  in
  (* The circle's name, so the invite composer's subject reads as Invite_email.template's. *)
  let circle =
    match Digestif_invite.Approved_invite.circle_label c.node with
    | "" -> []
    | l -> [ ("circle_label", str l) ]
  in
  ok
    (`Assoc
       (names @ circle
       @ [
           ("first_run", `Bool (First_note.hides_navigation c));
           (* The running binary's own version, what `digestif --version` prints (DIG-523). *)
           ( "version",
             str
               (Digestif_update.Version.to_string
                  (Digestif_update.Trust_root.version ())) );
           ( "notes_awaiting_approval",
             `Int (List.length (Store.Notes.waiting (log c))) );
         ]
       (* The banner while this node seals nothing for want of the hybrid key, from the time it
          holds an identity until the member enters the phrase. DIG-689 *)
       @ (if
            Log.get_config (log c) Node.k_identity <> None
            && not (Node.holds_hybrid c.node)
          then [ ("no_hybrid_key", `Bool true) ]
          else [])
       @ (match First_note.ref_ c with
         | Some j -> [ ("first_note", j) ]
         | None -> [])
       @
       match phone_app_url c with
       | Some u -> [ ("phone_app_url", str u) ]
       | None -> []))

(* The deny list changed: write it for the member's phone, which the next sync posts. A list the
   node cannot write yet (not admitted, a keystore that will not answer) is written by a later pass. *)
let share_deny c =
  match Deny_share.publish c.node with
  | Ok (Some _) -> c.on_write ()
  | Ok None | Error _ -> ()

let add_deny c body =
  let kind = string_field "kind" body in
  let value =
    String.trim (Option.value (string_field "value" body) ~default:"")
  in
  match kind with
  | None -> invalid ~field:"kind" "kind" "Choose a kind."
  | Some k when not (List.mem k Deny.kinds) ->
      invalid ~field:"kind" "kind" "Choose a kind."
  | Some _ when value = "" -> invalid ~field:"value" "empty" "Enter a value."
  | Some k -> (
      match
        if k = Gen.Deny_entry_kind.(to_string Pattern) then
          Result.map ignore (Deny.compile_pattern value)
        else Ok ()
      with
      (* codegen-lint-ignore: the error code a bad pattern is refused with, not a deny entry kind *)
      | Error m -> invalid ~field:"value" "pattern" m
      | Ok () ->
          if
            List.exists
              (fun (e : Store.deny_entry) -> e.d_kind = k && e.value = value)
              (Store.deny_list (log c))
          then invalid ~field:"value" "duplicate" "Already on the list."
          else
            let e = Store.add_deny (log c) ~kind:k ~value () in
            share_deny c;
            ok ~status:201 (deny_json e))

(* phones: the phrase signs one device body and is dropped; it is never logged or echoed. *)

let add_phone c body =
  let code = Option.value (string_field "pairing_code" body) ~default:"" in
  let phrase = Option.value (string_field "recovery_phrase" body) ~default:"" in
  match Digestif_daily.Phones.add c.node ~phrase ~code with
  | Error (Pairing_code m) -> invalid ~field:"pairing_code" "invalid" m
  | Error (Recovery_phrase m) -> invalid ~field:"recovery_phrase" "invalid" m
  | Error (Not_signed m) -> invalid "not_signed" m
  | Ok (hash, key) ->
      c.on_write ();
      ok ~status:201
        (`Assoc
           [
             ("key", str key);
             ("role", str (Bodies.role_to_string Bodies.Device));
             ( "admitted_at",
               str (Option.value (envelope_time c hash) ~default:"") );
             ("phone", `Bool true);
           ])

(* The member experience (DES-37265, docs/design.md): one section per row that builds it, each a
   module of its own, so the rows edit disjoint lines. Every operation the spec adds for them is
   routed below; a section not yet built answers 501 not_built, naming its issue. A section that
   adds fields to a response the node already serves returns them from a function `route` folds
   in, so no row edits another row's function. *)

let with_found v f = match v with Some x -> f x | None -> not_found ()
let not_built issue = errors 501 "not_built" ("Not built yet: " ^ issue ^ ".")

(* Fields a section adds to an object, or to every object of a list. *)
let extend_json extra = function `Assoc f -> `Assoc (f @ extra) | j -> j

let extend (r : response) extra =
  match r.body with
  | Some j -> { r with body = Some (extend_json extra j) }
  | None -> r

let extend_each f (r : response) =
  match r.body with
  | Some (`List l) ->
      { r with body = Some (`List (List.map (fun j -> extend_json (f j) j) l)) }
  | _ -> r

let with_found_opt v f = match v with Some x -> f x | None -> not_found ()

let string_of name = function
  | `Assoc f -> (
      match List.assoc_opt name f with Some (`String s) -> s | _ -> "")
  | _ -> ""

(* ISS-38781: the record and where each note starts (DES-37265, The record and where each
   note starts). The work run reads it; no operation of the local API does. *)
module Record = struct end

(* ISS-38777: checks find and fix (DES-37265, Checks find and fix): the note's Log. Each entry
   names a part and what a check removed from it, never text (note_checks.ml). A note is named by its
   held row or, once signed, by its envelope hash. *)
module Checks = struct
  let log c id =
    match Store.Checks.entries (log c) ~note_id:id with
    | [] when Store.Notes.find (log c) id = None -> not_found ()
    | entries -> ok (`List (List.map Yojson.Safe.from_string entries))
end

(* ISS-38778: repositories and commit authors (DES-37265, Repositories). A choice or status that
   decides a repository settles or recounts the repositories notice before the response returns
   (Repositories_notice.sync), so the Inbox drops it the moment Undecided empties. DIG-947 *)
module Repositories = struct
  module R = Store.Repositories

  (* The page reads the stored scan (Machine_scan), which the node's pass retakes, so a clone made
     since shows up within Machine_scan.max_age (within Machine_scan.read_max_age on a node running
     only digestif ui); a node whose sources were set by hand (the demo circle) is never scanned. *)
  let scanned c = not (Machine_scan.fixed (log c))
  let refresh c = Machine_scan.ensure ~now:c.now c.node

  let organization_json (o : R.organization) : Yojson.Safe.t =
    `Assoc
      [
        ("id", str o.o_id);
        ("name", str o.o_name);
        ("choice", str o.choice);
        (* codegen-lint-ignore: a JSON field name of the organization object, not an item subject *)
        ("repositories", `Int o.repositories);
      ]

  (* [path] is one clone's, as the scan stored it (with ~ for the home directory); the Undecided
     view names it beside how many others there are (DES-37153, The new-repositories ask). *)
  let repository_json (r : R.repository) : Yojson.Safe.t =
    `Assoc
      ([
         ("id", str r.r_id);
         ("organization_id", str r.organization_id);
         ("name", str r.r_name);
         ("status", str r.status);
         ("found_at", str r.found_at);
         ("clone_count", `Int (List.length r.r_paths));
       ]
      @ opt "path" (match r.r_paths with p :: _ -> Some p | [] -> None)
      (* ISS-42314: how a repository found after setup turned up, and its last own commit; each
         absent when there is none. *)
      @ List.filter_map
          (fun (k, v) -> Option.map (fun v -> (k, str v)) v)
          [
            ("found_by", r.found_by);
            ("last_own_commit_at", r.last_own_commit_at);
          ])

  let author_json (a : R.author) : Yojson.Safe.t =
    `Assoc
      ([ ("id", str a.a_id); ("email", str a.email) ]
      @ opt "name" a.a_name
      @ [ ("label", str a.label); ("member_set", `Bool a.member_set) ])

  (* One of an enum's values from a body field, or 422 naming the field. *)
  let enum_field name values body =
    match string_field name body with
    | Some v when List.mem v values -> Ok v
    | _ ->
        Error
          (invalid ~field:name name
             ("Choose one of: " ^ String.concat ", " values ^ "."))

  (* ISS-41944: one page of organizations, by name. *)
  let organizations c q =
    let known id = R.organization (log c) id <> None in
    match
      let* limit = limit_param q ~default:100 in
      let* after = cursor_param q ~known in
      Ok (limit, after)
    with
    | Error e -> e
    | Ok (limit, after) ->
        refresh c;
        ok
          (`List
             (List.map organization_json
                (R.organizations (log c) ?after ~limit)))

  let set_organization c id body =
    with_found_opt
      (R.organization (log c) id)
      (fun _ ->
        match enum_field "choice" R.choices body with
        | Error e -> e
        | Ok choice ->
            R.set_choice (log c) id choice;
            Repositories_notice.sync (log c) ~now:c.now;
            with_found_opt
              (R.organization (log c) id)
              (fun o -> ok (organization_json o)))

  let int_param q name ~default ~min ?max () =
    match List.assoc_opt name q with
    | None | Some "" -> Ok default
    | Some v -> (
        match int_of_string_opt v with
        | Some n
          when n >= min && Option.fold ~none:true ~some:(fun m -> n <= m) max ->
            Ok n
        | _ -> Error (invalid ~field:name name ("Not a valid " ^ name ^ ".")))

  let nonempty q k =
    match List.assoc_opt k q with
    | Some v when String.trim v <> "" -> Some (String.trim v)
    | _ -> None

  let repositories c q =
    let nonempty = nonempty q in
    let result =
      let* limit = int_param q "limit" ~default:50 ~min:1 ~max:200 () in
      let* offset = int_param q "offset" ~default:0 ~min:0 () in
      let* status =
        match nonempty "status" with
        | Some s when not (List.mem s R.statuses) ->
            Error (invalid ~field:"status" "status" "Unknown status.")
        | s -> Ok s
      in
      let* after =
        cursor_param q ~known:(fun id -> R.repository (log c) id <> None)
      in
      (* ISS-41944: a cursor reads the page from the index; an offset still reads its rows in. *)
      let offset = if after = None then offset else 0 in
      Ok (limit, offset, status, after)
    in
    match result with
    | Error e -> e
    | Ok (limit, offset, status, after) ->
        refresh c;
        R.repositories (log c) ?q:(nonempty "q") ?status
          ?organization_id:(nonempty "organization_id")
          ?after ~limit ~offset
        |> List.map repository_json
        |> fun l -> ok (`List l)

  (* ISS-38823: the status chips' counts, under the list's own search and organization. *)
  let counts c q =
    refresh c;
    R.counts (log c) ?q:(nonempty q "q")
      ?organization_id:(nonempty q "organization_id")
    |> List.map (fun (s, n) -> `Assoc [ ("status", str s); ("count", `Int n) ])
    |> fun l -> ok (`List l)

  let set_repository c id body =
    with_found_opt
      (R.repository (log c) id)
      (fun _ ->
        match enum_field "status" R.statuses body with
        | Error e -> e
        | Ok status ->
            R.set_status (log c) id status;
            Repositories_notice.sync (log c) ~now:c.now;
            with_found_opt
              (R.repository (log c) id)
              (fun r -> ok (repository_json r)))

  (* The scan's proposal enters the list the first time it is read. *)
  let authors c =
    if scanned c && not (R.authors_proposed (log c)) then begin
      refresh c;
      Machine_scan.propose_authors ~now:c.now c.node
    end;
    ok (`List (List.map author_json (R.authors (log c))))

  let add_author c body =
    let email =
      String.trim (Option.value (string_field "email" body) ~default:"")
    in
    let name =
      match string_field "name" body with
      | Some n when String.trim n <> "" -> Some (String.trim n)
      | _ -> None
    in
    if email = "" then invalid ~field:"email" "empty" "Enter an email."
    else
      match enum_field "label" R.labels body with
      | Error e -> e
      | Ok label -> (
          match R.add_author (log c) ~email ~name ~label with
          | Error `Duplicate ->
              invalid ~field:"email" "duplicate"
                "That email is already an author."
          | Ok id ->
              with_found_opt
                (R.author (log c) id)
                (fun a -> ok ~status:201 (author_json a)))

  let label_author c id body =
    with_found_opt
      (R.author (log c) id)
      (fun _ ->
        match enum_field "label" R.labels body with
        | Error e -> e
        | Ok label ->
            R.label_author (log c) id label;
            with_found_opt (R.author (log c) id) (fun a -> ok (author_json a)))

  let remove_author c id =
    with_found_opt
      (R.author (log c) id)
      (fun _ ->
        R.remove_author (log c) id;
        no_content)
end

(* ISS-38782: Notes and the note page (DES-37265, Approve and Edit, Rules and Learnings,
   Status and Shared, Approval and sending are two small jobs).

   A note is written once and waits. The agent hands it over checked, and approves it in the same
   act when auto approval is saved (`digestif note --approve`); the node never reads the setting
   for it. The member approves exactly the version on the page, or edits it: an edit is a new
   version, both checks run on it in the check behavior, and Save & approve goes out only if they
   removed nothing. Sending is a job of its own: every pass signs each approved note not yet
   signed, whoever approved it, and the sync posts it to every relay and retries; Shared is when a
   relay took it. *)
module Notes = struct
  module N = Store.Notes

  let with_version_id (v : N.version) (e : Yojson.Safe.t) =
    match e with
    | `Assoc f -> `Assoc (f @ [ ("version_id", str v.v_id) ])
    | j -> j

  (* When the send reached the circle: the first relay that took the envelope. *)
  let shared_at c (n : N.note) =
    match n.n_posted_hash with
    | None -> None
    | Some h -> (
        match Log.sightings (log c) h with
        | [] -> None
        | l -> (
            match
              List.sort compare (List.filter_map (fun (_, _, at) -> at) l)
            with
            | at :: _ -> Some at
            | [] -> n.approved_at))

  let newest c (n : N.note) =
    match List.rev (N.versions (log c) ~note_id:n.n_id) with
    | v :: _ -> Some v
    | [] -> None

  let shown_by_default c (n : N.note) =
    List.find_opt N.passed (List.rev (N.versions (log c) ~note_id:n.n_id))

  let version_json (v : N.version) : Yojson.Safe.t =
    `Assoc
      ([
         ("id", str v.v_id);
         ("number", `Int v.number);
         ("voice", str v.v_voice);
         ("created_at", str v.v_created_at);
         ("checks", `Assoc [ ("pii", str v.pii); ("rules", str v.rules) ]);
       ]
      @ (if N.passed v then opt "text" v.v_text else [])
      @ [ ("removed", `Bool v.removed) ])

  (* The version on the page may be approved: it is the newest, or one of the pair a note written
     in two versions still offers (ISS-51009). [pair] is that pair, when there is one. *)
  let approvable ?pair (n : N.note) ~(newest : N.version option) (v : N.version)
      =
    let of_pair =
      match pair with
      | Some ((a : N.version), (b : N.version)) ->
          a.v_id = v.v_id || b.v_id = v.v_id
      | None -> false
    in
    (n.n_status = Gen.Note_status.(to_string Waiting))
    && N.passed v
    && (of_pair
       || Option.map (fun (x : N.version) -> x.v_id) newest = Some v.v_id)
    && Option.value v.v_text ~default:"" <> ""

  let note_json c ?shown (n : N.note) : Yojson.Safe.t =
    let newest = newest c n in
    let pair =
      if n.n_status = Gen.Note_status.(to_string Waiting) then N.pair (log c) n
      else None
    in
    let shown =
      match shown with Some v -> Some v | None -> shown_by_default c n
    in
    let newer =
      match (shown, newest) with
      | Some s, Some x when x.number > s.number ->
          [ ("newer_version_id", str x.v_id) ]
      | _ -> []
    in
    `Assoc
      ([
         ("id", str n.n_id);
         ("written_at", str n.written_at);
         ("status", str n.n_status);
       ]
      @ opt "shared_at" (shared_at c n)
      @ (match shown with
        | Some v -> [ ("version", version_json v) ]
        | None -> [])
      @ newer
      @ (match First_note.progress c n with
        | Some p -> [ ("progress", p) ]
        | None -> [])
      @ (match pair with
        | Some (a, b) -> [ ("pair", `List [ version_json a; version_json b ]) ]
        | None -> [])
      @ [
          ( "can_approve",
            `Bool
              (match shown with
              | Some v -> approvable ?pair n ~newest v
              | None -> false) );
          ( "can_edit",
            `Bool
              ((n.n_status = Gen.Note_status.(to_string Waiting))
              && newest <> None) );
        ]
      @ opt "not_sent" n.n_held_reason)

  let summary_json c (n : N.note) : Yojson.Safe.t =
    `Assoc
      ([
         ("id", str n.n_id);
         ("written_at", str n.written_at);
         ("status", str n.n_status);
       ]
      @ opt "shared_at" (shared_at c n)
      @
      match Option.bind (shown_by_default c n) (fun v -> v.v_text) with
      | Some t -> [ ("preview", str (Note_preview.of_text t)) ]
      | None -> [])

  (* Notes, one page at a time, the newest first (ISS-41988), beside the auto approval suggestion. *)
  let list c query =
    let known id = N.find (log c) id <> None in
    match
      let* limit = limit_param query ~default:100 in
      let* after = cursor_param query ~known in
      Ok (limit, after)
    with
    | Error e -> e
    | Ok (limit, after) ->
        ok
          (`Assoc
             [
               ( "notes",
                 `List (List.map (summary_json c) (N.all (log c) ?after ~limit))
               );
               ("suggest_auto_approval", `Bool (N.suggest (log c)));
               ("no_activity", `Bool (First_note.no_activity c));
             ])

  let note c id query =
    with_found
      (N.find (log c) id)
      (fun n ->
        match List.assoc_opt "version" query with
        | None -> ok (note_json c n)
        | Some vid -> (
            match N.version (log c) vid with
            | Some v when v.v_note = n.n_id -> ok (note_json c ~shown:v n)
            | _ -> not_found ()))

  (* The member approved [v]: the note is theirs to send. An approval of the agent's own words
     counts toward the suggestion; one of an edited note restarts it. *)
  let approve_as_member c (n : N.note) (v : N.version) =
    N.approve (log c) ~note_id:n.n_id ~version_id:v.v_id
      ~status:Gen.Note_status.(to_string Approved);
    let edited =
      List.exists
        (fun (x : N.version) -> x.v_voice = Gen.Voice.(to_string Person))
        (N.versions (log c) ~note_id:n.n_id)
    in
    if edited then N.restart_count (log c)
    else N.set_unchanged (log c) (N.unchanged (log c) + 1);
    add_log c ~note_id:n.n_id
      [
        with_version_id v
          (Note_checks.entry ~at:(Time_fmt.now ())
             Gen.Log_event.(to_string Approved)
             []);
      ];
    c.on_write ()

  let bool_field name body ~default =
    match field name body with
    | Some (`Bool b) -> Ok b
    | None | Some `Null -> Ok default
    | Some _ -> Error (invalid ~field:name name (name ^ " is true or false."))

  let add_version c id body =
    with_found
      (N.find (log c) id)
      (fun n ->
        let text =
          String.trim (Option.value (string_field "text" body) ~default:"")
        in
        let edited = string_field "edited_version_id" body in
        (* codegen-lint-ignore: a request body field name, not a waiting act *)
        match bool_field "approve" body ~default:false with
        | Error e -> e
        | Ok approve -> (
            match
              Option.bind edited (fun e ->
                  match N.version (log c) e with
                  | Some v when v.v_note = n.n_id -> Some v
                  | _ -> None)
            with
            | _ when n.n_status <> Gen.Note_status.(to_string Waiting) ->
                invalid "not_waiting" "This note is not waiting."
            | _ when text = "" ->
                invalid ~field:"text" "empty" "Write the note."
            | None ->
                invalid ~field:"edited_version_id" "edited_version_id"
                  "Name the version you edited."
            | Some reading ->
                let v =
                  N.add_edit (log c) ~note_id:n.n_id ~edited:reading.v_id
                    ~approve text
                in
                N.restart_count (log c);
                add_log c ~note_id:n.n_id
                  [
                    with_version_id v
                      (Note_checks.entry ~at:v.v_created_at
                         Gen.Log_event.(to_string Edited)
                         []);
                  ];
                c.on_write ();
                with_found
                  (N.find (log c) id)
                  (fun n -> ok ~status:201 (note_json c ~shown:reading n))))

  let approve c id body =
    with_found
      (N.find (log c) id)
      (fun n ->
        let newest = newest c n in
        let pair = N.pair (log c) n in
        match
          Option.bind (string_field "version_id" body) (N.version (log c))
        with
        | _ when n.n_status <> Gen.Note_status.(to_string Waiting) ->
            invalid "not_waiting" "This note is not waiting."
        | Some v when v.v_note = n.n_id && approvable ?pair n ~newest v ->
            approve_as_member c n v;
            with_found
              (N.find (log c) id)
              (fun n -> ok (note_json c ~shown:v n))
        | Some v when v.v_note = n.n_id ->
            invalid ~field:"version_id" "not_approvable"
              "There is nothing to approve until the newest version's checks \
               pass."
        | _ ->
            invalid ~field:"version_id" "version_id"
              "No such version of this note.")

  let dismiss_suggestion c =
    N.restart_count (log c);
    no_content

  (* Dismiss: the member discards a waiting note before approving it. ISS-47299 *)
  let dismiss c id =
    with_found
      (N.find (log c) id)
      (fun n ->
        if not (N.dismiss (log c) ~note_id:n.n_id) then
          invalid "not_waiting" "This note is not waiting."
        else begin
          add_log c ~note_id:n.n_id
            [
              Note_checks.entry ~at:(Time_fmt.now ())
                Gen.Log_event.(to_string Dismissed)
                [];
            ];
          with_found (N.find (log c) id) (fun n -> ok (note_json c n))
        end)

  let versions c id =
    with_found
      (N.find (log c) id)
      (fun n ->
        ok (`List (List.map version_json (N.versions (log c) ~note_id:n.n_id))))

  (* Write a note now: the note writer runs on the next pass rather than at Note time, unless the
     run could not start then (Store.nightly_run_refusal). DIG-212 *)
  let run_now c =
    match Store.nightly_run_refusal (log c) with
    | Some (code, message) -> invalid code message
    | None ->
        Store.request_nightly_run (log c);
        c.on_write ();
        { status = 202; body = None }

  (* A note as the feed shows it: its own message until it is signed, at the note's id, and the
     signed summary once it is. ISS-47299 *)
  let message_of c (n : N.note) : msg =
    match Option.bind n.n_posted_hash (Log.find (log c)) with
    | Some r -> of_row c r
    | None ->
        let shown = shown_by_default c n in
        {
          hash = n.n_id;
          kind = K.to_string K.Summary;
          voice =
            (match newest c n with
            | Some v -> v.v_voice
            | None -> Gen.Voice.(to_string Agent));
          author = Option.value (self_identity c) ~default:"";
          created_at = n.written_at;
          status =
            (match Gen.Note_status.of_string n.n_status with
            | Ok Gen.Note_status.Waiting ->
                Gen.Message_status.(to_string Awaiting_approval)
            | Ok Gen.Note_status.Dismissed ->
                Gen.Message_status.(to_string Dismissed)
            | _ -> Gen.Message_status.(to_string Sending));
          text = Option.bind shown (fun v -> v.v_text);
          reply_to = None;
          refused_rule = None;
          held_reason = n.n_held_reason;
        }

  (* The feed's notes not yet signed, beside the messages the log holds. *)
  let in_feed c ~before ~limit =
    List.map (message_of c) (N.in_feed (log c) ?before ~limit)

  (* GET /messages/:hash: a message, carrying the note it was sent as; or a note by its id. *)
  let message c hash =
    match find_msg c hash with
    | Some m ->
        ok
          (message_json c m
             ?note_id:
               (Option.map
                  (fun (n : N.note) -> n.n_id)
                  (N.of_posted (log c) m.hash)))
    | None ->
        with_found
          (N.find (log c) hash)
          (fun n -> ok (message_json c ~note_id:n.n_id (message_of c n)))

  let approval_json c : Yojson.Safe.t =
    `Assoc
      ([ ("setting", str (N.approval (log c))) ]
      @ opt "updated_at" (N.approval_updated_at (log c)))

  let approval c = ok (approval_json c)

  let set_approval c body =
    match string_field "setting" body with
    | Some s when List.mem s N.settings ->
        N.set_approval (log c) s;
        ok (approval_json c)
    | _ ->
        invalid ~field:"setting" "setting"
          "Choose Every note waits for me or Auto approve every note."

  let learnings_json c : Yojson.Safe.t =
    let d = N.learnings (log c) in
    `Assoc ([ ("text", str d.text) ] @ opt "updated_at" d.updated_at)

  let learnings c = ok (learnings_json c)

  let set_learnings c body =
    N.set_learnings (log c)
      (String.trim (Option.value (string_field "text" body) ~default:""));
    ok (learnings_json c)

  let check_job check = check ^ "_check"

  (* The problem kind a check that could not finish is reported as: the agent signed out, out of
     budget, or anything else the model did not answer. *)
  let problem_kind problem =
    match Gen.Problem_kind.of_string problem with
    | Ok Gen.Problem_kind.(Signed_out | Out_of_budget) -> problem
    | _ -> Gen.Problem_kind.(to_string Model_unavailable)

  (* A check could not finish on [v]: it stays unseen and unapproved, its Log says so and when the
     checks alone run again, and the check's problem stays open until they pass. *)
  let could_not_finish c ?(runs = []) (v : N.version) ~check ~problem ~retry =
    let kind = problem_kind problem in
    add_log c ~note_id:v.v_note
      (List.map (with_version_id v)
         (runs
         @ [
             Note_checks.entry ~at:(Time_fmt.now ())
               Gen.Log_event.(to_string Could_not_finish)
               [
                 ("check", str check);
                 ("problem", str kind);
                 ("retry_at", str (Time_fmt.of_unix retry));
               ];
           ]));
    ignore
      (Problems.report c ~note_id:v.v_note ~logged:true ~job:(check_job check)
         ~kind ())

  let checks_passed c =
    Problems.resolve c ~job:Gen.Problem_job.(to_string Pii_check) ();
    Problems.resolve c ~job:Gen.Problem_job.(to_string Rules_check) ()

  (* `digestif note`: the agent hands over a checked note, approving it when auto approval is
     saved. With [could_not_finish] a check could not finish on what it wrote: the note is kept
     with that version unseen, and the check behavior runs the checks alone again in an hour.
     Answers the note's id, which names its page and its Log. *)
  let submit ?(runs = []) ?could_not_finish:cnf ?(ends = []) ?prompt ?pair
      ~approve c text =
    let at = Time_fmt.now () in
    (* A note written in two versions waits for its member whatever the approval setting: the
       pick is theirs (ISS-51009). *)
    let pair = if cnf = None then pair else None in
    let approve = approve && cnf = None && pair = None in
    let status =
      if approve then Gen.Note_status.(to_string Auto_approved)
      else Gen.Note_status.(to_string Waiting)
    in
    let retry = c.now +. N.retry_hour in
    let id, written =
      N.add (log c) ~at
        ?could_not_finish:(Option.map (fun (check, _) -> (check, retry)) cnf)
        ?prompt
        ?pair:
          (Option.map
             (fun (suggestion, sprompt, stext, _) ->
               (suggestion, (sprompt, stext)))
             pair)
        ~status text
    in
    let v, others =
      match (written, pair) with
      | [ a; b ], Some (_, sprompt, _, sruns) ->
          let current, suggested =
            if a.prompt_id = Some sprompt then (b, a) else (a, b)
          in
          (current, [ (suggested, sruns) ])
      | v :: _, _ -> (v, [])
      | [], _ -> assert false
    in
    (* Where the note ends moves each source's start once it is approved: now, when the agent
       approved it, else when the member does (Store.Notes.approve). *)
    Store.Record.set_ends (log c) ~note_id:id ends;
    if approve then Store.Record.approve (log c) ~note_id:id;
    add_log c ~note_id:id
      (List.map (with_version_id v)
         ((Note_checks.written ~at :: (if cnf = None then runs else []))
         @
         if approve then
           [ Note_checks.entry ~at Gen.Log_event.(to_string Auto_approved) [] ]
         else []));
    List.iter
      (fun (o, oruns) ->
        add_log c ~note_id:id
          (List.map (with_version_id o) (Note_checks.written ~at :: oruns)))
      others;
    Problems.resolve c ~job:Gen.Problem_job.(to_string Write_version) ();
    (match cnf with
    | Some (check, problem) -> could_not_finish c ~runs v ~check ~problem ~retry
    | None -> checks_passed c);
    Store.add_tick (log c) ~at:(Time_fmt.of_unix c.now)
      (if approve then Store.Posted else Store.Held);
    c.on_write ();
    Ok id

  (* `digestif note --revise`: the agent hands over a revised version of a note still waiting for
     the member, written from the record read again once a command source that failed when the
     note was written could be read (DIG-133). It is checked like the first, takes the next number,
     and carries where its own record ends, which approving it moves each source to. A note
     approved, dismissed, edited by the member or written in two versions is not revised. *)
  let revise ?(runs = []) ?(ends = []) ?prompt c ~note_id text =
    if not (N.revisable (log c) note_id) then
      Error
        (Printf.sprintf
           "%s does not wait for a revision: only a note waiting for its \
            member, in one version and not edited, is revised"
           note_id)
    else begin
      let at = Time_fmt.now () in
      let v = N.add_agent_version (log c) ~at ?prompt ~note_id text in
      Store.Record.set_version_ends (log c) ~note_id ~version_id:v.v_id ends;
      add_log c ~note_id
        (List.map (with_version_id v) (Note_checks.written ~at :: runs));
      checks_passed c;
      c.on_write ();
      Ok note_id
    end

  (* What the checks removed from an edit, in the page's words: why Save & approve did not go out. *)
  let removed_reason (runs : Yojson.Safe.t list) =
    let get k = function `Assoc f -> List.assoc_opt k f | _ -> None in
    let count check =
      List.fold_left
        (fun acc r ->
          if get "check" r = Some (`String check) then
            match get "removals" r with
            | Some (`List l) ->
                List.fold_left
                  (fun acc x ->
                    match get "count" x with
                    | Some (`Int n) -> acc + n
                    | _ -> acc)
                  acc l
            | _ -> acc
          else acc)
        0 runs
    in
    let parts =
      List.fold_left
        (fun acc r ->
          match get "removals" r with
          | Some (`List l) ->
              List.fold_left
                (fun acc x ->
                  match get "part" x with
                  | Some (`String p) when not (List.mem p acc) -> acc @ [ p ]
                  | _ -> acc)
                acc l
          | _ -> acc)
        [] runs
    in
    let said =
      List.filter_map
        (fun (check, name) ->
          match count check with
          | 0 -> None
          | n -> Some (Printf.sprintf "the %s check removed %d" name n))
        [
          (Gen.Check.(to_string Pii), "PII");
          (Gen.Check.(to_string Rules), "Rules");
        ]
    in
    let and_ = function
      | [] -> ""
      | [ x ] -> x
      | l ->
          String.concat ", " (List.filteri (fun i _ -> i < List.length l - 1) l)
          ^ " and "
          ^ List.nth l (List.length l - 1)
    in
    let who =
      match said with [] -> "the checks removed something" | l -> and_ l
    in
    Printf.sprintf
      "Not sent. %s from your edit%s. Approve sends the text below."
      (String.capitalize_ascii who)
      (match parts with [] -> "" | l -> ", in " ^ and_ l)

  type checked =
    | Passed of { text : string; removed : bool }
    | Could_not_finish of { check : string; problem : string }
        (** [problem]: signed_out, out_of_budget or model_unavailable. *)

  (* The agent's own version, whose checks could not finish when it was written, passed them on a
     later run: it waits for the member, or the agent approves it when auto approval is saved. A
     version the checks emptied is no note, so nothing is written and the day has nothing to share. *)
  let agent_checked c (n : N.note) (v : N.version) ~runs ~text ~removed ~approve
      =
    if text = "" then begin
      N.delete (log c) ~note_id:n.n_id;
      Store.add_tick (log c) ~at:(Time_fmt.of_unix c.now) Store.Quiet
    end
    else begin
      N.checked (log c) v.v_id ~text ~removed;
      add_log c ~note_id:n.n_id (List.map (with_version_id v) runs);
      if approve && n.n_status = Gen.Note_status.(to_string Waiting) then begin
        let at = Time_fmt.now () in
        N.approve (log c) ~note_id:n.n_id ~version_id:v.v_id
          ~status:Gen.Note_status.(to_string Auto_approved);
        add_log c ~note_id:n.n_id
          [
            with_version_id v
              (Note_checks.entry ~at Gen.Log_event.(to_string Auto_approved) []);
          ]
      end
    end;
    c.on_write ()

  (* `digestif note checked`: the check behavior hands back a version's checks: an edit's, or the
     agent's own when they could not finish as it was written. Save & approve goes out when they
     removed nothing; otherwise the note stays Waiting and the member sees why. *)
  let checked ?(approve = false) ~runs c vid result =
    match N.version (log c) vid with
    | None -> Error "no such version"
    | Some v when N.passed v -> Error "this version's checks already passed"
    | Some v -> (
        let n = Option.get (N.find (log c) v.v_note) in
        match result with
        | Could_not_finish { check; problem } ->
            let retry = c.now +. N.retry_hour in
            N.could_not_finish (log c) vid ~check ~retry_at:retry;
            could_not_finish c ~runs v ~check ~problem ~retry;
            Ok ()
        | Passed { text; removed } when v.v_voice = Gen.Voice.(to_string Agent)
          ->
            checks_passed c;
            agent_checked c n v ~runs ~text ~removed ~approve;
            Ok ()
        | Passed { text; removed } ->
            checks_passed c;
            N.checked (log c) vid ~text ~removed;
            add_log c ~note_id:n.n_id (List.map (with_version_id v) runs);
            let v = Option.get (N.version (log c) vid) in
            let newest = newest c n in
            if v.approve && n.n_status = Gen.Note_status.(to_string Waiting)
            then
              if (not removed) && approvable n ~newest v then
                approve_as_member c n v
              else if
                Option.map (fun (x : N.version) -> x.v_id) newest = Some vid
              then
                Log.exec (log c)
                  "UPDATE ui_notes SET held_reason = ? WHERE id = ?"
                  [ Log.s (removed_reason runs); Log.s n.n_id ];
            c.on_write ();
            Ok ())

  (* `digestif learnings set VERSION`: the agent's update of Learnings from an edit's diff. *)
  let learned c vid text =
    match N.version (log c) vid with
    | Some v
      when (v.v_voice = Gen.Voice.(to_string Person))
           && N.passed v && not v.learned ->
        N.set_learnings (log c) (String.trim text);
        N.set_learned (log c) vid;
        Problems.resolve c ~job:Gen.Problem_job.(to_string Learnings) ();
        add_log c ~note_id:v.v_note
          [
            with_version_id v
              (Note_checks.entry ~at:(Time_fmt.now ())
                 Gen.Log_event.(to_string Learnings_updated)
                 []);
          ];
        Ok ()
    | Some _ -> Error "this version owes no Learnings update"
    | None -> Error "no such version"

  (* The send job: on every pass, sign each approved note not yet signed, whoever approved it; the
     sync posts it to every relay and retries. The check at signing reads the exact bytes: a trip
     returns the note to Waiting with the reason on its page and never edits. Shared is logged
     once a relay has taken it. *)
  (* One send at a time in the process. Each request runs on its own thread (Http.serve_one), and
     the demo plays this job before every one: two passes reading the same note as unsent would
     sign it twice. Nothing inside calls on_write, so it never re-enters. ISS-47299 *)
  let sending = Mutex.create ()

  let send_locked c =
    List.iter
      (fun (n : N.note) ->
        match Option.bind n.approved_version (N.version (log c)) with
        | None -> ()
        | Some v -> (
            let text = Option.value v.v_text ~default:"" in
            match signing_backstop c text with
            | Some r ->
                N.not_sent (log c) ~note_id:n.n_id r.reason;
                add_log c ~note_id:n.n_id
                  [
                    with_version_id v
                      (Note_checks.signing_refused ~at:(Time_fmt.now ()));
                  ];
                ignore
                  (Problems.report c ~note_id:n.n_id ~logged:true
                     ~job:Gen.Problem_job.(to_string Send)
                     ~kind:Gen.Problem_kind.(to_string Signing_refused)
                     ())
            | None -> (
                let stage = Store.Stages.going_out (log c) in
                match
                  sign c ~kind:(K.to_string K.Summary)
                    (Content.summary_body ~text
                       ~voice:Gen.Voice.(to_string Agent)
                       ~stage ?prompt:v.prompt_id ?suggestion:n.n_suggestion ())
                with
                | Ok hash ->
                    N.posted (log c) ~note_id:n.n_id ~hash;
                    send_note_questions c ~note_hash:hash text;
                    Store.Stages.reset_clock ~now:c.now (log c);
                    Problems.resolve c ~job:Gen.Problem_job.(to_string Send) ()
                | Error _ ->
                    ignore
                      (Problems.report c ~note_id:n.n_id
                         ~job:Gen.Problem_job.(to_string Send)
                         ~kind:Gen.Problem_kind.(to_string Failed)
                         ()))))
      (N.unsent (log c));
    List.iter
      (fun (n : N.note) ->
        match shared_at c n with
        | Some at
          when not
                 (List.exists
                    (fun e ->
                      match Yojson.Safe.from_string e with
                      | `Assoc f ->
                          List.assoc_opt "event" f
                          = Some (`String Gen.Log_event.(to_string Shared))
                      | _ -> false)
                    (Store.Checks.entries (log c) ~note_id:n.n_id)) ->
            add_log c ~note_id:n.n_id
              [ Note_checks.entry ~at Gen.Log_event.(to_string Shared) [] ]
        | _ -> ())
      (N.all (log c))

  let send c = Mutex.protect sending (fun () -> send_locked c)
end

(* ISS-38780: Settings is one tab (DES-37265, Settings is one tab). *)
module Settings = struct
  (* The machine's IANA time zone: TZ when it names one, else what /etc/localtime links to. *)
  let time_zone () =
    let after_zoneinfo p =
      match Re.exec_opt (Re.compile (Re.str "zoneinfo/")) p with
      | Some g ->
          let i = Re.Group.stop g 0 in
          Some (String.sub p i (String.length p - i))
      | None -> None
    in
    let from_tz =
      match Sys.getenv_opt "TZ" with
      | Some tz ->
          let tz =
            if String.length tz > 0 && tz.[0] = ':' then
              String.sub tz 1 (String.length tz - 1)
            else tz
          in
          if String.contains tz '/' then
            Some (Option.value (after_zoneinfo tz) ~default:tz)
          else if tz = "UTC" then Some tz
          else None
      | None -> None
    in
    match from_tz with
    | Some tz -> tz
    | None -> (
        match Unix.readlink "/etc/localtime" with
        | p -> Option.value (after_zoneinfo p) ~default:"UTC"
        | exception Unix.Unix_error _ -> "UTC")

  let note_time_json t =
    `Assoc [ ("time", str t); ("time_zone", str (time_zone ())) ]

  let note_time c = ok (note_time_json (Store.Settings.note_time (log c)))

  let set_note_time c body =
    match
      Option.bind (string_field "time" body) Store.Settings.parse_note_time
    with
    | None ->
        invalid ~field:"time" "invalid" "Enter a time of day, such as 07:00."
    | Some t ->
        Store.Settings.set_note_time (log c) t;
        ok (note_time_json t)

  (* Digest: where and when the daily digest is mailed (ISS-50743). The member who joined without
     an email supplies one here; until then no digest is written. *)
  let digest_json c =
    let module D = Digestif_daily.Daily_digest in
    `Assoc (opt "email" (D.email c.node) @ [ ("hour", `Int (D.hour c.node)) ])

  let digest c = ok (digest_json c)

  let set_digest c body =
    let module D = Digestif_daily.Daily_digest in
    match
      ( Option.bind (string_field "email" body) D.parse_email,
        match field "hour" body with
        | Some (`Int h) when h >= 0 && h < 24 -> Some h
        | _ -> None )
    with
    | None, _ ->
        invalid ~field:"email" "invalid"
          "Enter an email address, such as you@example.com."
    | _, None -> invalid ~field:"hour" "invalid" "The hour is 0 to 23."
    | Some email, Some hour ->
        ignore (D.set_email c.node email);
        ignore (D.set_hour c.node hour);
        ok (digest_json c)

  (* The deny list's own section of Settings, one page at a time, oldest first (ISS-41988). *)
  let deny_list c query =
    let known id = Store.deny_entry (log c) id <> None in
    match
      let* limit = limit_param query ~default:100 in
      let* after = cursor_param query ~known in
      Ok (limit, after)
    with
    | Error e -> e
    | Ok (limit, after) ->
        ok (`List (List.map deny_json (Store.deny_list (log c) ?after ~limit)))
end

(* ISS-38822: Names, the agent and removing a phone, on Settings (DES-37265, Settings is one tab). *)

(* Names are the member's signed card, as `digestif card` and the setup chat write it. With no card
   yet this is the first, which every other member then reads them by, and setup's names step is
   done: a setup chat that skipped Names is finished here. *)
module Names = struct
  let publish (node : Node.t) ~member_name ~agent_name =
    let member_name = String.trim member_name
    and agent_name = String.trim agent_name in
    if member_name = "" then Error (Some "member_name", "Enter your name.")
    else if agent_name = "" then Error (Some "agent_name", "Name your agent.")
    else if Log.get_config node.log Node.k_identity = None then
      Error (None, "This machine has not joined a circle: run digestif setup.")
    else
      let card =
        Result.bind (Node.encryption_key node) (fun enc ->
            Node.write node ~kind:(K.to_string K.Card)
              (Bodies.make_card ~name:member_name ~agent_name
                 ~encryption_key:(Keys.encryption_public enc)
                 ?hybrid_key:(Keys.hybrid_public enc) ()))
      in
      match card with
      | Error e -> Error (None, e)
      | Ok _ ->
          Store.Setup.names_saved node.log;
          Ok ()

  let json ?member_name ?agent_name ~published () =
    `Assoc
      (opt "member_name" member_name
      @ opt "agent_name" agent_name
      @ [ ("published", `Bool published) ])

  let get c =
    let me = self_identity c in
    match Option.bind me (card c) with
    | Some k ->
        ok
          (json ~member_name:k.card_name ~agent_name:k.agent_name
             ~published:true ())
    | None ->
        ok
          (json
             ?member_name:(Option.bind me (invited_name c))
             ~published:false ())

  let set c body =
    let member_name = Option.value (string_field "member_name" body) ~default:""
    and agent_name =
      Option.value (string_field "agent_name" body) ~default:""
    in
    match publish c.node ~member_name ~agent_name with
    | Error (field, m) -> invalid ?field "invalid" m
    | Ok () ->
        c.on_write ();
        ok
          (json ~member_name:(String.trim member_name)
             ~agent_name:(String.trim agent_name) ~published:true ())
end

(* The agent is the program setup checked and saved as the node's agent config: the setup chat's,
   and the note writer's harness, whatever its kind. A change passes the same check setup runs
   first (Agents.check), so a program that does not answer is never saved. The check runs the agent
   twice and can take minutes; Save answers with its verdict, and every other page answers meanwhile,
   each on a thread of its own (Http.run). *)
module Agent = struct
  module A = Digestif_invite.Agents

  let k_agent = "agent"

  (* How the check is run: a test replaces it, since the real one runs the agent. *)
  let check =
    ref (fun ~dir (a : A.t) ->
        let e = Sys.executable_name in
        let exe =
          if Filename.is_relative e then Filename.concat (Sys.getcwd ()) e
          else e
        in
        A.check ~exe ~dir a)

  let saved (node : Node.t) =
    Option.bind (Log.get_config node.log k_agent) (fun p ->
        Result.to_option (A.of_path p))

  let json (a : A.t) = `Assoc [ ("name", str a.name); ("path", str a.path) ]

  (* The note writer runs the member's agent as its harness, with that kind's flags
     (behaviors/src/hook.ts reads config.json): the harness and its kind are written together, and
     every other field is kept. *)
  let set_harness ~(dir : string) (a : A.t) =
    let dir = Filename.concat dir "behaviors/nightly" in
    let file = Filename.concat dir "config.json" in
    let others =
      match Yojson.Safe.from_file file with
      | `Assoc f -> List.remove_assoc "agent" (List.remove_assoc "harness" f)
      | _ -> []
      | exception (Sys_error _ | Yojson.Json_error _) -> []
    in
    Fs.mkdir_p dir;
    Yojson.Safe.to_file file
      (`Assoc
         (("harness", str a.path)
         :: ("agent", str (A.kind_key a.kind))
         :: others))

  (* The newest check this process started, and where it stands. It is not kept across a restart,
     which ends a running check with the process. *)
  type status = Checking | Passed | Failed of string
  type checked = { agent : A.t; status : status }

  let last : checked option Atomic.t = Atomic.make None
  let checking = Atomic.make false

  let check_json { agent; status } =
    let s, message =
      match status with
      | Checking -> (Gen.Agent_check_status.(to_string Checking), None)
      | Passed -> (Gen.Agent_check_status.(to_string Passed), None)
      | Failed m -> (Gen.Agent_check_status.(to_string Failed), Some m)
    in
    `Assoc
      ([ ("name", str agent.name); ("path", str agent.path); ("status", str s) ]
      @ opt "message" message)

  let failed (a : A.t) why =
    Failed (Printf.sprintf "%s %s. Not saved." a.name why)

  (* The check: saved only when it passes. *)
  let run ~dir (a : A.t) (log : Log.t) =
    let status =
      match !check ~dir a with
      | A.Fails why -> failed a why
      | A.Works ->
          Log.set_config log k_agent a.path;
          set_harness ~dir a;
          Passed
      | exception e ->
          failed a ("could not be checked (" ^ Printexc.to_string e ^ ")")
    in
    Atomic.set last (Some { agent = a; status })

  let get c = with_found (saved c.node) (fun a -> ok (json a))
  let get_check _c = with_found (Atomic.get last) (fun k -> ok (check_json k))

  let set c body =
    match A.of_path (Option.value (string_field "path" body) ~default:"") with
    | Error m -> invalid ~field:"path" "not_a_program" (m ^ ".")
    | Ok a ->
        let busy () =
          invalid "checking"
            (match Atomic.get last with
            | Some { agent; status = Checking } ->
                agent.name ^ " is still being checked."
            | _ -> "A check is still running.")
        in
        if not (Atomic.compare_and_set checking false true) then busy ()
        else
          (* The check runs inside the request: each request has a thread of its own (Http.run), so
             every other page answers while it runs, and the answer is the check's verdict. *)
          Fun.protect
            ~finally:(fun () -> Atomic.set checking false)
            (fun () ->
              Atomic.set last (Some { agent = a; status = Checking });
              run ~dir:c.node.dir a (log c);
              match Atomic.get last with
              | Some k -> ok (check_json k)
              | None -> busy ())
end

(* Removing a phone: the identity re-derived from the phrase signs a revoke of the phone's key, as
   `digestif revoke` does, and the phrase is dropped. Every relay is read first, so the revoke keeps
   everything the phone wrote before it. *)
module Phones = struct
  let sync_first =
    ref (fun (node : Node.t) -> ignore (Sync.sync node : _ result))

  let revoke c key body =
    let phrase =
      Option.value (string_field "recovery_phrase" body) ~default:""
    in
    match Fold.find c.fold key with
    | Some d when Some d.identity = self_identity c && is_phone c d -> (
        if d.revoked_by <> None then
          invalid "revoked" "This phone is already removed."
        else
          match Node.identity_from_phrase c.node phrase with
          | Error m -> invalid ~field:"recovery_phrase" "invalid" m
          | Ok by -> (
              !sync_first c.node;
              match
                Result.bind
                  (Node.revoke_body c.node ~by ~target:key)
                  (Node.write c.node ~kind:(K.to_string K.Revoke))
              with
              | Error m -> invalid "not_signed" m
              | Ok (hash, _) ->
                  c.on_write ();
                  ok (device_json ?revoked_at:(envelope_time c hash) c d)))
    | _ -> not_found ()
end

(* ISS-38784: stages, the clock, the status note and Members (DES-37265, Onboarding, Active
   and Paused, The clock, The status note, Members is one table). *)
module Stages = struct
  module S = Store.Stages

  (* node_status: stage. *)
  let status_fields c : (string * Yojson.Safe.t) list =
    [ ("stage", str (S.stage (log c))) ]

  (* feed_item, by hash: status_note and its words. A status note is one muted line under the
     author's agent. *)
  let feed_fields c hash : (string * Yojson.Safe.t) list =
    status_note_fields c hash

  (* Invites not yet used: a guest no join has spent, whose invite has not expired. Each is an
     Invited row of Members, its expiry in the last-note cell, until the join makes it Onboarding. *)
  let invitees c =
    let spent key =
      match Hashtbl.find_opt c.fold.invites key with
      | Some { spent_by = Some _; _ } -> true
      | _ -> false
    in
    dinner_bodies c
    |> List.concat_map (fun (_, (d : Bodies.dinner)) ->
        List.filter_map
          (fun (g : Bodies.guest) ->
            if spent g.invite_key || c.now >= unix g.expires_at then None
            else
              Some
                ( g.expires_at,
                  `Assoc
                    [
                      ("name", str g.name);
                      ("expires_at", str g.expires_at);
                      ("invited_by", member_ref c d.host);
                    ] ))
          d.guests)
    |> List.sort compare |> List.map snd
    |> fun l -> ok (`List l)

  (* The fixed words the clock sends, the first row that holds (docs/protocol.md, Content bodies);
     Paused is Pause's own, sent as part of the act. A reason never travels: the kind of a failure
     stays a problem on this machine. *)
  let clock_status c =
    let l = log c in
    let waiting = Store.Notes.waiting l in
    if
      List.exists
        (fun (n : Store.Notes.note) -> Store.Notes.readable l ~note_id:n.n_id)
        waiting
    then Gen.Status_note.(to_string Waiting_for_approval)
    else if Store.Problems.work_run_failed l || waiting <> [] then
      Gen.Status_note.(to_string Could_not_run)
    else Gen.Status_note.(to_string Nothing_to_share)

  (* A status note goes out with no check and no approval: it carries no words, only their name.
     Like any note going out it sets the clock. *)
  let send_status c status =
    match
      sign c ~kind:(K.to_string K.Summary)
        (Content.status_body ~status ~stage:(S.stage (log c)))
    with
    | Ok hash ->
        S.reset_clock ~now:c.now (log c);
        Problems.resolve c ~job:Gen.Problem_job.(to_string Send) ();
        Ok hash
    | Error e ->
        ignore
          (Problems.report c
             ~job:Gen.Problem_job.(to_string Send)
             ~kind:Gen.Problem_kind.(to_string Failed)
             ());
        Error e

  (* The clock, on every pass: run out for an Active member, it sends the status note. A clock
     that runs out while a work run is going waits for that run to end. *)
  let clock c ~working =
    if working || not (S.clock_out (log c) ~now:c.now) then None
    else
      let status = clock_status c in
      Some (status, send_status c status)

  (* Post to the circle (/feed/new, POST /api/v0/messages) opens at Active. *)
  let compose c f =
    if S.active (log c) then f ()
    else
      invalid "not_active"
        "Nothing is posted in your name until your first note goes out."
end

(* ISS-38785: Pause (DES-37265, Pause). Paused is Digestif as a whole: the work run writes nothing
   (Behaviors.after_pass) and the agent answers nobody (post_body), while sync, sending and reading
   the circle go on. *)
module Pause = struct
  module P = Store.Pause

  let iso t = str (Time_fmt.of_unix t)

  let note_ref (n : Store.Notes.note) =
    `Assoc [ ("id", str n.n_id); ("written_at", str n.written_at) ]

  (* The member's Note time, HH:MM local, for the next-note sentence. *)
  let note_time c = Store.Settings.note_time (log c)

  (* node_status: pause_warning, the banner three days before a pause. *)
  let status_fields c : (string * Yojson.Safe.t) list =
    match P.warning ~upkeep:(upkeep c) (log c) ~now:c.now with
    | None -> []
    | Some (n, from, at) ->
        [
          ( "pause_warning",
            `Assoc
              [
                ("note", note_ref n);
                ("waited_days", `Int (int_of_float ((c.now -. from) /. P.day)));
                ("pauses_at", iso at);
              ] );
        ]

  (* The Paused page: since when, why, the Note time, and a note still waiting, the oldest. *)
  let page c =
    let l = log c in
    let waiting =
      match List.rev (Store.Notes.waiting l) with
      | n :: _ -> [ ("waiting_note", note_ref n) ]
      | [] -> []
    in
    `Assoc
      ([
         ("since", iso (Option.value (P.since l) ~default:c.now));
         ("reason", str (P.reason l));
         ("note_time", str (note_time c));
       ]
      @ waiting)

  let paused c = if P.paused (log c) then ok (page c) else not_found ()

  (* ISS-42315: the Paused ask (DES-37153, The Paused ask). A pause the node made asks the member
     whether to unpause: Unpause recommended, Stay paused standing with no answer, and no deadline.
     It names the stage and two dates the circle's Paused note already told everyone, so it is an
     ordinary ask, reaching the phone and the mail with answer links. *)
  module Ask = struct
    (* codegen-lint-ignore: the Paused ask's key in the asks store, not an item subject *)
    let key = "paused"
    let unpause = "unpause"
    let stay = "stay_paused"

    let months =
      [|
        "Jan";
        "Feb";
        "Mar";
        "Apr";
        "May";
        "Jun";
        "Jul";
        "Aug";
        "Sep";
        "Oct";
        "Nov";
        "Dec";
      |]

    let day t =
      let g = Unix.localtime t in
      Printf.sprintf "%s %d" months.(g.tm_mon) g.tm_mday

    let clock t =
      let g = Unix.localtime t in
      let h = match g.tm_hour mod 12 with 0 -> 12 | h -> h in
      Printf.sprintf "%d:%02d %s" h g.tm_min
        (if g.tm_hour < 12 then "AM" else "PM")

    (* Its words: Your Nov 1 note waited 30 days, so Digestif paused on Dec 1 at 8:07 AM. *)
    let body ~(note : Store.Notes.note) ~now : Digestif_mail.Ask.t =
      {
        kind = Some (Subject.to_string Subject.Paused);
        title = "Digestif paused. Unpause?";
        detail =
          Printf.sprintf
            "Your %s note waited 30 days, so Digestif paused on %s at %s. No \
             notes are written while it stays paused."
            (day (unix note.written_at))
            (day now) (clock now);
        about = None;
        options =
          [
            { id = unpause; label = "Unpause"; recommended = true };
            { id = stay; label = "Stay paused"; recommended = false };
          ];
        on_no_answer = stay;
        lapses_at = None;
      }

    (* Raised at the moment of the pause and appended at once; the next pass mails it, after quiet
       hours. *)
    let raise_ c ~note =
      match
        Digestif_daily.Daily_digest.ask_now c.node ~key (body ~note ~now:c.now)
      with
      | Ok _ -> c.on_write ()
      | Error e ->
          Printf.eprintf "%s pause: the Paused ask: %s\n" (Time_fmt.now ()) e

    let open_ c =
      match Asks.find (log c) key with
      | Some ({ answer = None; _ } as a) -> Some a
      | _ -> None

    (* An unpause on the machine closes the open ask by writing its Unpause pick on the node's
       paused choice with the device key, so the Inbox and its answer links read it as answered
       (docs/protocol.md, Items, Picks). An ask no digest appended yet has no envelope to answer and is recorded
       answered here. *)
    let close c =
      match open_ c with
      | None -> ()
      | Some a -> (
          let via =
            match
              ( a.envelope,
                Result.bind
                  (Node.encryption_key c.node)
                  Digestif_mail.Seal.published_of_key )
            with
            | Some ask, Ok own -> (
                match
                  sign c ~kind:(K.to_string K.Decision)
                    (Digestif_mail.Ask.pick_body
                       ~naming:(Digestif_daily.Seal_naming.of_log (log c))
                       ~keys:[ own ] ~item:ask ~option:unpause)
                with
                | Ok d -> Some (Asks.Decision d)
                | Error e ->
                    Printf.eprintf "%s unpause: the Paused ask's decision: %s\n"
                      (Time_fmt.now ()) e;
                    None)
            | None, _ -> Some Asks.Person
            | Some _, Error e ->
                Printf.eprintf "%s unpause: the Paused ask's decision: %s\n"
                  (Time_fmt.now ()) e;
                None
          in
          match via with
          | None -> ()
          | Some via ->
              ignore
                (Asks.record_answer (log c)
                   ~answered_at:(Time_fmt.of_unix c.now) ~via ~key unpause))

    (* The Paused ask answered Unpause from the phone, the mail or the Asks page, settled at this
       pass's sync for the pause it was raised for: an answer older than the pause belongs to an
       earlier one. *)
    let answered_unpause c =
      match (Asks.find (log c) key, P.since (log c)) with
      | ( Some
            {
              answer = Some o;
              answered_via = Some (Decision _);
              answered_at;
              _;
            },
          Some since )
        when o = unpause ->
          Option.bind answered_at Time_fmt.to_unix
          |> Option.fold ~none:false ~some:(fun at -> at > since)
      | _ -> false
  end

  (* Pausing sends the Paused status note at once, as part of the act. A note still waiting stays
     waiting and does not go out with it. A pause the node made, because [note] waited 30 days, also
     raises the Paused ask. *)
  let enter ?note c ~reason =
    if not (P.pause (log c) ~now:c.now ~reason) then None
    else
      let sent = Stages.send_status c Gen.Status_note.(to_string Paused) in
      Option.iter (fun note -> Ask.raise_ c ~note) note;
      Some sent

  let pause c =
    match enter c ~reason:"pressed_pause" with
    | None ->
        invalid "not_active"
          "Only an Active member pauses: your first note has not gone out yet."
    | Some _ ->
        c.on_write ();
        ok ~status:201 (page c)

  (* Unpause: Active at once, the clock set to 24 hours, no note written and nothing sent but the
     Paused ask's own decision, which closes it. *)
  let unpause c =
    if P.unpause (log c) ~now:c.now then begin
      Ask.close c;
      no_content
    end
    else not_found ()

  (* On every pass: a note that has waited 30 days pauses an Active member. *)
  let due c =
    match P.due (log c) ~now:c.now with
    | None -> None
    | Some note ->
        Option.map
          (fun r -> (Gen.Status_note.(to_string Paused), r))
          (enter ~note c ~reason:"note_waited")

  (* On every pass, after the sync settled the asks: the Paused ask answered Unpause unpauses, as the
     Paused page's Unpause does. Answers whether it did. *)
  let answered c = Ask.answered_unpause c && P.unpause (log c) ~now:c.now
end

(* ISS-52609: the Inbox (docs/protocol.md, Items; spec/digestif-node.json, /items). A draft stays
   in the store until it is sent; sending signs a circle item as plaintext through the deny layer,
   and seals an item to named members and its author. Every item that reaches the member is
   indexed from the log once, with its answers, closes and picks, and each one's status is the
   member's own: Draft, New or Read. An item is settled by its outcome (its done), and Archive
   takes it out of the Inbox. A choice closes on its picks or its default at its
   deadline, and a question with no answer after a week, by the same rules on every node. *)
(* DIG-554, DIG-101, DIG-236: what the fold says about every key (its role, whether it is revoked,
   the cutoff and the mail it may read), kept per key under a config entry so a pass learns WHICH
   keys changed since the last one. Whether an envelope can be opened, and whether a follow-up
   counts, are functions of its author key's state alone (Fold.reads_content, Fold.identity_of), so
   a join or a revoke re-opens and re-decides only what the changed keys signed, never the whole
   history. *)
module Fold_keys = struct
  type change = Unchanged | All | Keys of string list

  let state (f : Fold.t) =
    Hashtbl.fold
      (fun key (k : Fold.key_state) acc ->
        let role =
          match k.role with
          | Bodies.Identity -> "i"
          | Device -> "d"
          | Mail -> "m"
        in
        let mail =
          match k.mail_read with
          | None -> "-"
          | Some h -> String.concat "," (Fold.Hashes.elements h)
        in
        let after =
          match k.after_seq with None -> "-" | Some i -> string_of_int i
        in
        ( key,
          Printf.sprintf "%s|%b|%s|%s" role (k.revoked_by <> None) after mail )
        :: acc)
      f.keys []
    |> List.sort compare

  let encode l =
    Yojson.Safe.to_string (`Assoc (List.map (fun (k, v) -> (k, `String v)) l))

  let decode s =
    match Yojson.Safe.from_string s with
    | `Assoc l ->
        Some
          (List.filter_map
             (function k, `String v -> Some (k, v) | _ -> None)
             l)
    | _ -> None
    | exception _ -> None

  (* The keys whose state differs between [old] and [now], one that appeared or went included. *)
  let diff old now =
    let changed a b =
      List.filter_map
        (fun (k, v) -> if List.assoc_opt k b = Some v then None else Some k)
        a
    in
    List.sort_uniq compare (changed old now @ changed now old)

  (* How the fold changed since [config] was last recorded on [l]: All when nothing usable is
     recorded (a first pass, or a store from before DIG-236), which decides everything again once. *)
  let change (l : Log.t) ~config (f : Fold.t) =
    let now = state f in
    let encoded = encode now in
    match Log.get_config l config with
    | Some s when s = encoded -> (Unchanged, encoded)
    | None -> (All, encoded)
    | Some s -> (
        match decode s with
        | None -> (All, encoded)
        | Some old -> (Keys (diff old now), encoded))

  (* The author keys [change] narrows a forget to: None for every row. *)
  let authors = function Keys ks -> Some ks | Unchanged | All -> None
end

module Inbox = struct
  module I = Store.Items

  let statuses = I.statuses

  (* DIG-554: whether the follow-up envelope [e], by [identity], is by a reader of the item. The
     fold must read the envelope from its author (Fold.author_in_force: admitted, and unrevoked or
     inside the revoked key's cutoff), and the author is the item's author, a member it names, or
     on a circle item anyone. The cutoff is the protocol's own and the same on every node, so an
     answer from someone who has since left keeps counting, and one from a key never admitted does
     not. The fold's reading is Fold.reads_content: an admitted device or mail key, in force when it
     wrote. This node's own keys count only while the fold has not admitted them (a revocation of
     this node's own device binds it like any other). This is the one place the rule is written;
     decide_follow_ups stores its result. *)
  let in_force c (e : Log.row) =
    let key = e.signed.envelope.author in
    match Fold.find c.fold key with
    | Some _ ->
        Fold.reads_content c.fold
          { hash = e.hash; envelope = e.signed.envelope; body = None }
    | None -> List.mem key (Node.own_keys c.node)

  let is_reader c (r : I.row) (e : Log.row) identity =
    in_force c e
    && (identity = r.author
       ||
       match r.to_ with
       | Item.Circle -> true
       | Members l -> List.mem identity l)

  (* Whether the answer [a] counts: its author is a reader. *)
  let answer_counts c (r : I.row) (e : Log.row) (a : I.answer) =
    is_reader c r e a.a_author

  (* Whether the pick [p] counts: by a reader, signed at a time in the Z form, of an offered
     option, before the deadline. A reader's second pick is not judged here; [picks] folds it away
     on read. DIG-99: a pick whose signed time is not in the Z form has no time to order or judge
     by, so it counts for nothing, as on the phone; it is still kept. *)
  let pick_counts c (r : I.row) (e : Log.row) (p : I.pick) =
    let deadline = Option.map unix r.item.deadline in
    Time_fmt.is_z p.p_at && is_reader c r e p.p_author
    && List.exists (fun (x : Item.option_) -> x.id = p.option) r.item.options
    && match deadline with None -> true | Some d -> p.p_unix < d

  (* DIG-100: whether the close [x] counts: by the item's author, read from a key in force when it
     wrote, as [is_reader] reads one. A close past its revoked key's cutoff stands for nothing, on a
     node that indexed it before the revoke as on one that had the revoke first. *)
  let close_counts c (r : I.row) (e : Log.row) (x : I.close) =
    in_force c e && x.c_author = r.author

  (* DIG-554: the rule's version. Raise it when [is_reader], [answer_counts], [pick_counts],
     [close_counts] or [counted_answers] change; the next index pass decides every stored result
     again. *)
  let rule_version = "4"
  let k_rule = "ui_follow_up_rule"

  (* DIG-554, DIG-236: what the fold says about every key (Fold_keys), when the stored results were
     last decided. A stored result is a function of the log, so the follow-ups signed by a key whose
     state changed (a revocation with a cutoff, an admission) are decided again, as on a node that
     had it first. *)
  let k_fold = "ui_follow_up_fold_keys"

  (* [(item, [follow-up hash])], in order, one entry per item. *)
  let group_by_item pairs =
    let tbl = Hashtbl.create 16 and order = ref [] in
    List.iter
      (fun (i, h) ->
        match Hashtbl.find_opt tbl i with
        | None ->
            order := i :: !order;
            Hashtbl.replace tbl i [ h ]
        | Some l -> Hashtbl.replace tbl i (h :: l))
      pairs;
    List.rev_map (fun i -> (i, List.rev (Hashtbl.find tbl i))) !order

  (* Decide, once, every follow-up whose item is in the index and whose result is not stored, and
     store it on its row. Answers the items they touch. Arrival order inside a pass makes no
     difference: the decision reads the follow-up's envelope and the fold, not the clock. When the
     rule has changed since the last pass every stored result is forgotten first, and when the
     fold's reading of some keys has, every result for a follow-up those keys signed (DIG-236), and
     decided again in this pass, so the result is the same on every node whatever order the log
     reached it in. *)
  let decide_follow_ups c ~(change : Fold_keys.change) =
    let l = log c in
    if Log.get_config l k_rule <> Some rule_version then (
      I.forget_decisions l;
      Log.set_config l k_rule rule_version)
    else if change <> Unchanged then
      I.forget_decisions ?authors:(Fold_keys.authors change) l;
    let each undecided read find_one decide store =
      List.filter_map
        (fun (item, hs) ->
          match I.by_hash l ~now:c.now item with
          | None -> None
          | Some r ->
              let all = read l item in
              List.iter
                (fun h ->
                  match (Log.find l h, find_one all h) with
                  | Some e, Some f -> store l h (decide c r e f)
                  | _ -> ())
                hs;
              Some item)
        (group_by_item (undecided l))
    in
    each I.undecided_answers I.answers
      (fun answers h ->
        List.find_opt (fun (a : I.answer) -> a.a_hash = h) answers)
      answer_counts I.decide_answer
    @ each I.undecided_picks I.picks
        (fun picks h -> List.find_opt (fun (p : I.pick) -> p.p_hash = h) picks)
        pick_counts I.decide_pick
    @ each I.undecided_closes I.closes
        (fun closes h ->
          List.find_opt (fun (x : I.close) -> x.c_hash = h) closes)
        close_counts I.decide_close

  (* Why a named body cannot be sealed to its readers: one has no published card, one's newest card
     names no hybrid key (they upgrade, and their node writes the card again), or there are more
     readers than a body fits (Seal.max_recipients). *)
  type unsealable =
    | No_card of string
    | No_hybrid of string
    | Too_many of { readers : int; most : int }

  (* How this node names the recipients of what it seals (Seal_naming). *)
  let naming c = Digestif_daily.Seal_naming.of_log (log c)

  (* The recipients a named body is sealed to: [readers], deduplicated, each by the X-Wing key its
     newest card publishes (Seal.seal_published), named as this node names them. *)
  let keys_for c readers =
    let readers = List.sort_uniq compare readers in
    let n = List.length readers in
    let naming = naming c in
    let most = Digestif_mail.Seal.max_recipients naming in
    if n > most then Error (Too_many { readers = n; most })
    else
      Result.map (Item.sealing ~naming)
      @@ List.fold_right
           (fun id acc ->
             let* acc = acc in
             match card c id with
             | None -> Error (No_card id)
             | Some (k : Bodies.card) -> (
                 match Digestif_mail.Seal.published k.card_hybrid_key with
                 | Some p -> Ok (p :: acc)
                 | None -> Error (No_hybrid id)))
           readers (Ok [])

  let readers (r : I.row) = r.author :: Item.to_list r.to_

  (* What the member reads when a named body cannot be sealed: who holds it up, by name. *)
  let unsealable_words c = function
    | No_card id ->
        ( "no_card",
          fst (names c id)
          ^ " has not published a card yet, so nothing can be sealed to them."
        )
    | No_hybrid id when self_identity c = Some id ->
        ( "no_hybrid_key",
          "Your card names no hybrid key yet, so nothing can be sealed to you. \
           Run digestif hybrid-key with your recovery phrase on stdin; the \
           next pass publishes it on your card." )
    | No_hybrid id ->
        ( "no_hybrid_key",
          fst (names c id)
          ^ "'s card names no hybrid key yet, so nothing can be sealed to them \
             until they update Digestif." )
    | Too_many { readers; most } ->
        ( "too_many_readers",
          Printf.sprintf
            "A sealed item reaches at most %d members; this one names %d." most
            readers )

  let no_card c e =
    let code, words = unsealable_words c e in
    invalid code words

  (* DIG-99: the order follow-ups are listed in, the phone's followUpOrder: one signed in the Z
     form first, by its signed time and then hash; any other after, by its time and hash as bytes. *)
  let follow_up_order (z, at, hash) (z', at', hash') =
    match (z, z') with
    | true, false -> -1
    | false, true -> 1
    | true, true -> compare (unix at, hash) (unix at', hash')
    | false, false -> compare (at, hash) (at', hash')

  (* A reader's answers (stored, decide_follow_ups), in follow_up_order. One whose signed time is not
     in the Z form is listed and counts for nothing (counted_answers). *)
  let answers c (r : I.row) =
    match r.hash with
    | None -> []
    | Some h ->
        List.filter
          (fun (a : I.answer) -> a.a_counts = Some true)
          (I.answers (log c) h)
        |> List.stable_sort (fun (a : I.answer) (b : I.answer) ->
            follow_up_order (a.a_z, a.a_at, a.a_hash) (b.a_z, b.a_at, b.a_hash))

  (* Every close and reopen that counts, by the item's author (stored, decide_follow_ups): those in
     the Z form newest first by signed time and then hash, any other after them. DIG-106: the
     signed time orders them, not the text of created_at. *)
  let closes c (r : I.row) =
    match r.hash with
    | None -> []
    | Some h ->
        List.filter
          (fun (x : I.close) -> x.c_counts = Some true)
          (I.closes (log c) h)
        |> List.stable_sort (fun (a : I.close) (b : I.close) ->
            match (a.c_z, b.c_z) with
            | true, false -> -1
            | false, true -> 1
            | _ ->
                follow_up_order (b.c_z, b.c_at, b.c_hash)
                  (a.c_z, a.c_at, a.c_hash))

  (* The close that stands. DIG-99: one whose signed time is not in the Z form counts for nothing,
     as on the phone; it is still kept and listed. *)
  let standing closes =
    Option.map
      (fun (_, _, _, x) -> x)
      (Item.standing
         (List.filter_map
            (fun (x : I.close) ->
              if x.c_z then Some (x.c_voice, x.c_at, x.c_hash, x) else None)
            closes))

  (* DIG-87: the time the question [r] stopped taking answers that count, None while it takes
     them: the close by its author that stands; a reopen of theirs that stands, the end of the new
     week it starts when no one but its author answered inside that week (DIG-88); else, with no
     close of its own, its lapse when no one but its author answered inside the week. An answer signed at or after it is late: kept and
     shown, and neither reopens the question nor is new activity, as a pick after a deadline is
     not. Another kind's replies always count. Store.Items.answer_by reads the result
     index_now stores from [counted_answers]. *)
  let answered_between c (r : I.row) ~from ~until =
    List.exists
      (fun (a : I.answer) ->
        a.a_author <> r.author && a.a_z
        &&
        let t = unix a.a_at in
        t >= from && Item.before_lapse t ~until)
      (answers c r)

  let answered_in_week c (r : I.row) =
    answered_between c r ~from:Float.neg_infinity
      ~until:(unix r.created_at +. Item.question_lapse)

  (* DIG-88: a reopen by the author that stands starts a new week from its signed time; whether
     someone other than the author answered inside it, signed at or after the reopen. *)
  let answered_after_reopen c (r : I.row) (x : I.close) =
    let at = unix x.c_at in
    answered_between c r ~from:at ~until:(at +. Item.question_lapse)

  let answers_until c (r : I.row) =
    if r.item.kind <> Gen.Item_kind.(to_string Question) then None
    else
      match standing (closes c r) with
      | Some x when x.closed -> Some (unix x.c_at)
      | Some x ->
          if answered_after_reopen c r x then None
          else Some (unix x.c_at +. Item.question_lapse)
      | None ->
          if answered_in_week c r then None
          else Some (unix r.created_at +. Item.question_lapse)

  (* The answers that count: the answers, less every late one (answers_until) and every one whose
     signed time is not in the Z form (DIG-99). *)
  let counted_answers c (r : I.row) =
    let timed = List.filter (fun (a : I.answer) -> a.a_z) (answers c r) in
    match answers_until c r with
    | None -> timed
    | Some t ->
        List.filter
          (fun (a : I.answer) -> Item.before_lapse (unix a.a_at) ~until:t)
          timed

  (* The picks that count: each reader's first, of an option the choice offers, before its
     deadline. Whether a pick counts is stored (decide_follow_ups); only the first per author is
     folded here. *)
  let picks c (r : I.row) =
    match r.hash with
    | None -> []
    | Some h ->
        List.fold_left
          (fun acc (p : I.pick) ->
            if List.exists (fun (q : I.pick) -> q.p_author = p.p_author) acc
            then acc
            else if p.p_counts = Some true then acc @ [ p ]
            else acc)
          []
          (I.picks (log c) h)

  (* Settle whether the item is closed from what the node holds of it: the close that stands, or,
     with none, its picks and the clock. A prompt suggestion closes as its rounds decide, which
     Prompts.sync settles from the circle's notes. *)
  let refresh c (r : I.row) =
    if
      r.hash <> None
      && r.item.subject <> Some (Subject.to_string Subject.Suggestion)
    then
      match standing (closes c r) with
      | Some x when x.closed ->
          I.set_closed (log c) r.id ~closed:true ~closes_unix:None
      | Some x ->
          (* DIG-88: a reopen starts a new week, and a choice keeps its deadline. *)
          I.set_closed (log c) r.id ~closed:false
            ~closes_unix:
              (Item.reopened_closes_at ~kind:r.item.kind ~reopened:(unix x.c_at)
                 ~deadline:(Option.map unix r.item.deadline)
                 ~answered:(answered_after_reopen c r x))
      | None ->
          (* DIG-544: only an answer signed before the question's own lapse counts; a later one is
             kept and shown, and does not reopen it. The signed time decides, not the arrival.
             DIG-91: an answer whose signed time is not in the Z form has no time to judge, so it
             counts for nothing here either, as on the phone; it is still kept and shown. *)
          let answered = answered_in_week c r in
          let picked = List.map (fun (p : I.pick) -> p.p_author) (picks c r) in
          I.set_closed (log c) r.id
            ~closed:
              ((r.item.kind = Gen.Item_kind.(to_string Choice))
              && Item.closed_by_picks ~subject:r.item.subject ~to_:r.to_ ~picked
              )
            ~closes_unix:
              (Item.closes_at ~kind:r.item.kind ~sent:(unix r.created_at)
                 ~deadline:(Option.map unix r.item.deadline)
                 ~answered)

  (* ISS-52614: what the member did from their digest, or on a phone, reaches the node as a
     decision under one of their keys: a pick on a choice settles it Picked for them, and an
     Acknowledge (Digestif_mail.Ask.acknowledge) on a notice settles it Acknowledged. *)
  let settle_from_decisions c (r : I.row) =
    match (r.hash, self_identity c, r.done_) with
    | Some h, Some me, None -> (
        let mine =
          List.filter (fun (p : I.pick) -> p.p_author = me) (I.picks (log c) h)
        in
        match Gen.Item_kind.of_string r.item.kind with
        | Ok Gen.Item_kind.Notice -> (
            match
              List.find_opt
                (fun (p : I.pick) -> p.option = Digestif_mail.Ask.acknowledge)
                mine
            with
            | Some p ->
                (* ISS-88476: an Acknowledge from the digest or a phone is an Archive. *)
                I.settle (log c) ~read:true r.id
                  ~why:Gen.Item_done.(to_string Acknowledged)
                  ~at:p.p_at;
                I.archive (log c) r.id ~at:p.p_at
            | None -> ())
        | Ok Gen.Item_kind.Choice -> (
            match
              List.find_opt (fun (p : I.pick) -> p.p_author = me) (picks c r)
            with
            | Some p ->
                I.settle (log c) ~read:true r.id
                  ~why:Gen.Item_done.(to_string Picked)
                  ~at:p.p_at
            | None -> ())
        | _ -> ())
    | _ -> ()

  (* DIG-821: an as_work credit credits the member who wrote the message it is about. One whose
     about message this node holds, written by someone other than the one member it names, is not
     indexed as a readable item, so it is neither listed nor counted as that member's work. A credit
     about a message this node does not hold is indexed as before. *)
  let credit_names_author c to_ (item : Item.t) =
    match (item.subject, Item.adopted_of item, item.about, to_) with
    | Some subject, Some "as_work", Some about, Item.Members [ m ]
      when subject = Subject.to_string Subject.Credit -> (
        match message_author c about with
        | Some author -> m = author
        | None -> true)
    | _ -> true

  (* What the member's agent sent to the member alone, a "Filed ..." work notice for one: signed as
     theirs, yet written for them to read, so it is New until they open it. *)
  let written_for_member ~me (item : Item.t) to_ =
    (item.voice = Gen.Voice.(to_string Agent)) && to_ = Item.Members [ me ]

  (* One envelope of each kind, read with the member's key [priv] and its author's identity:
     each answers the item hashes it touches. *)
  let index_item c ~priv (r : Log.row) author at body =
    let l = log c in
    match (author, Option.bind body (Item.read_item ~priv)) with
    (* DIG-102: an item's own signed time, which its lapse is counted from, is in the Z form or
       the item is unreadable, as a choice's deadline is (DIG-555). *)
    | Some author, Some (to_, item)
      when Time_fmt.is_z at
           && (not (Item.local_subject item.subject))
           (* DIG-822: the cutoff rule of answers, closes and picks (in_force). *)
           && in_force c r
           && credit_names_author c to_ item ->
        (* ISS-52614: the node's own items reach the member New, though signed as theirs. So does
           what their agent sent to them alone (written_for_member). *)
        let read_at =
          if
            Some author = self_identity c
            && (item.voice <> Gen.Voice.(to_string Node))
            && not (written_for_member ~me:author item to_)
          then Some at
          else None
        in
        I.add l ~id:r.hash ~hash:r.hash ~author ~item ~to_ ~created_at:at
          ~sent_at:at ?read_at ();
        if Some author = self_identity c then I.due l r.hash;
        [ (r.hash, None) ]
    | _ ->
        I.add_unreadable l ~hash:r.hash ~created_at:at;
        []

  let index_answer c ~priv (r : Log.row) author at body =
    let l = log c in
    match (author, Option.bind body (Item.read_answer ~priv)) with
    (* DIG-851: a work report is no answer: it is kept apart, and its answer row names no item, so
       nothing reads it as a reply and it makes nothing New. *)
    | Some author, Some a when a.a_work <> [] ->
        Store.Work.put l ~hash:r.hash ~item:a.a_item ~author ~at a.a_work;
        I.put_answer l ~hash:r.hash ~created_at:at None;
        []
    | Some author, Some a ->
        I.put_answer l ~hash:r.hash ~created_at:at
          (Some (a.a_item, author, a.a_voice, a.text));
        [ (a.a_item, Some (`Answer r.hash)) ]
    | _ ->
        I.put_answer l ~hash:r.hash ~created_at:at None;
        []

  let index_close c ~priv (r : Log.row) author at body =
    match (author, Option.bind body (Item.read_close ~priv)) with
    | Some author, Some x ->
        I.put_close (log c) ~hash:r.hash ~created_at:at
          (Some (x.c_item, author, x.closed, x.answer, x.c_voice));
        [ (x.c_item, None) ]
    | _ ->
        I.put_close (log c) ~hash:r.hash ~created_at:at None;
        []

  let index_pick c ~priv (r : Log.row) author at body =
    let pick =
      match (author, Option.bind body (Item.read_pick ~priv)) with
      | Some author, Some (item, option) -> Some (item, author, option)
      | _ -> None
    in
    I.put_pick (log c) ~hash:r.hash ~created_at:at ~created_unix:(unix at) pick;
    match pick with
    | Some (item, _, _) -> [ (item, Some (`Pick r.hash)) ]
    | None -> []

  (* Bring the index up to the log: every item, answer, close and pick not opened yet, then each
     item they touch settled again. An envelope whose body has not arrived is left for the next
     read; one this node cannot read, or retracted, is kept as unreadable. index_now runs inside a
     transaction the caller holds (the daily digest's); index holds its own. *)
  (* The approvals' own index and the items it files and settles (Approvals.sync_now, ISS-87806),
     brought up with the Inbox's so an approval item reads as it stands. Set once Approvals is
     defined below. *)
  let sync_approvals : (ctx -> unit) ref = ref (fun _ -> ())

  (* One pass: every envelope not indexed yet opened, every follow-up not decided yet decided, and,
     when the fold's reading of some keys changed ([change]), what those keys signed opened and
     decided again (DIG-554, DIG-101, DIG-236): an item or a follow-up that reached the log before
     its author's admission was indexed as unreadable, and reads now as on a node that had the
     admission first. [fold_state] is recorded once the pass has used it. *)
  let index_pass c ~priv ~change ~fold_state =
    let l = log c in
    if change <> Fold_keys.Unchanged then begin
      let authors = Fold_keys.authors change in
      I.forget_unread ?authors l;
      (* DIG-822: an item indexed before its author's revoke arrived, now past the cutoff. *)
      I.forget_read l
        (List.filter
           (fun h ->
             match Log.find l h with
             | Some r -> not (in_force c r)
             | None -> false)
           (I.read_hashes ?authors l))
    end;
    let each kind f =
      let pass = I.unindexed l kind in
      let x =
        pass.hashes
        |> List.concat_map (fun hash ->
            match Log.find l hash with
            | Some r when r.signed.body <> None || r.retracted_by <> None ->
                let body =
                  if r.retracted_by = None then r.signed.body else None
                in
                f c ~priv r
                  (identity_of c r.signed.envelope.author)
                  r.signed.envelope.created_at body
            | _ -> [])
      in
      Store.Index_mark.settle l pass;
      x
    in
    (* An item indexed in this pass is not freshened by a follow-up of the same pass: it is
       New or Read as it arrived (the follow-ups are indexed first, when its row does not
       exist yet, as before DIG-535). *)
    let arrived = ref [] in
    let index_new c ~priv r author at body =
      let x = index_item c ~priv r author at body in
      arrived := List.map fst x @ !arrived;
      x
    in
    let indexed =
      each (K.to_string K.Item) index_new
      @ each (K.to_string K.Item_answer) index_answer
      @ each (K.to_string K.Item_close) index_close
      @ each (K.to_string K.Decision) index_pick
    in
    (* DIG-706: an as_work credit indexed while its source was not held, or before DIG-821, is
       decided again once the source is here: one naming someone other than its author is dropped
       and opened again in this pass, so it is kept as unreadable, as on a node that had the source
       first. *)
    (match
       List.filter
         (fun h ->
           match I.by_hash l ~now:c.now h with
           | Some r -> not (credit_names_author c r.to_ r.item)
           | None -> false)
         (I.credits_to_check l)
     with
    | [] -> ()
    | stale ->
        I.forget_read l stale;
        ignore (each (K.to_string K.Item) index_new));
    (* DIG-554: a follow-up indexed before its item is decided once the item is here. *)
    let touched =
      indexed @ List.map (fun i -> (i, None)) (decide_follow_ups c ~change)
    in
    let follow_ups_of h =
      List.filter_map (fun (i, e) -> if i = h then e else None) touched
    in
    let me = self_identity c in
    List.sort_uniq compare (List.map fst touched)
    |> List.iter (fun h ->
        Option.iter
          (fun r ->
            (* DIG-535: only a counted follow-up by someone else is new activity; DIG-87: a late
               answer is not one. *)
            let counted = function
              | `Answer e ->
                  List.exists
                    (fun (a : I.answer) ->
                      a.a_hash = e && Some a.a_author <> me)
                    (counted_answers c r)
              | `Pick e ->
                  List.exists
                    (fun (p : I.pick) -> p.p_hash = e && Some p.p_author <> me)
                    (picks c r)
            in
            if
              (not (List.mem h !arrived))
              && List.exists counted (follow_ups_of h)
            then I.freshen l h ~me;
            I.set_in_time l h
              (List.map (fun (a : I.answer) -> a.a_hash) (counted_answers c r));
            refresh c r;
            settle_from_decisions c r)
          (I.by_hash l ~now:c.now h));
    I.clock_close l ~now:c.now;
    I.age_out l ~now:c.now;
    if change <> Fold_keys.Unchanged then Log.set_config l k_fold fold_state

  let index_now c =
    !sync_approvals c;
    match encryption c with
    | None -> ()
    | Some enc ->
        let l = log c in
        let change, fold_state = Fold_keys.change l ~config:k_fold c.fold in
        index_pass c
          ~priv:(Digestif_mail.Seal.opener_of enc)
          ~change ~fold_state

  let index c = catch_up c (fun () -> index_now c)

  let find c id =
    index c;
    I.find (log c) ~now:c.now id

  let to_json c (to_ : Item.to_) : Yojson.Safe.t =
    `Assoc
      [
        ("circle", `Bool (to_ = Circle));
        ("members", `List (List.map (member_ref c) (Item.to_list to_)));
      ]

  let own c (r : I.row) = self_identity c = Some r.author

  (* Whether [r] is closed at [at]: closed by its own flag, or [at] is not before its lapse, the
     expression refresh counts an answer by, so an answer signed at [at] is refused exactly when the
     fold would discount it (DIG-86). *)
  let closed_at (r : I.row) ~at =
    r.closed_flag
    ||
    match r.closes_unix with
    | Some t -> not (Item.before_lapse at ~until:t)
    | None -> false

  let closed c (r : I.row) = closed_at r ~at:c.now

  (* ISS-88476: whom the item waits on, the same reading as Store.Items.waiting_on_you and
     waiting_on_others: the member's ask (their draft to send, an open question, choice or approval
     of someone else's or their node's they have not settled), or, on their own open question or
     choice, whoever has not acted yet: anyone of the circle until the first act, else each member
     it names. Acting is a counted answer on a question or a counted pick on a choice; a reply never
     acts (DIG-535, definitions in docs/design.md). *)
  let waiting c (r : I.row) : Yojson.Safe.t option =
    let you act =
      Some
        (`Assoc
           [
             ("on", str Gen.Item_waiting_on.(to_string You));
             ("act", str (Gen.Item_waiting_act.to_string act));
           ])
    in
    let asks =
      (r.item.kind = Gen.Item_kind.(to_string Question))
      || r.item.kind = Gen.Item_kind.(to_string Choice)
    in
    if r.sent_at = None then you Gen.Item_waiting_act.Send
    else if closed c r then None
    else if (r.item.voice = Gen.Voice.(to_string Node)) || not (own c r) then
      match Gen.Item_kind.of_string r.item.kind with
      | _ when r.done_ <> None -> None
      | Ok Gen.Item_kind.Question -> you Gen.Item_waiting_act.Answer
      | Ok Gen.Item_kind.Choice -> you Gen.Item_waiting_act.Pick
      | _ when r.item.subject = Some (Subject.to_string Subject.Approval) ->
          you Gen.Item_waiting_act.Approve
      | _ -> None
    else if not asks then None
    else
      let acted =
        (if r.item.kind = Gen.Item_kind.(to_string Question) then
           List.map (fun (a : I.answer) -> a.a_author) (answers c r)
         else List.map (fun (p : I.pick) -> p.p_author) (picks c r))
        |> List.filter (( <> ) r.author)
      in
      let others circle members =
        Some
          (`Assoc
             [
               ("on", str Gen.Item_waiting_on.(to_string Others));
               ("circle", `Bool circle);
               ("members", `List (List.map (member_ref c) members));
             ])
      in
      match r.to_ with
      | Circle -> if acted = [] then others true [] else None
      | Members l -> (
          match
            List.filter (fun m -> m <> r.author && not (List.mem m acted)) l
          with
          | [] -> None
          | left -> others false left)

  let summary_fields c (r : I.row) =
    [ ("id", str r.id); ("kind", str r.item.kind) ]
    @ opt "subject" r.item.subject
    @ [
        ("voice", str r.item.voice);
        ("author", member_ref c r.author);
        ("to", to_json c r.to_);
        ("title", str r.item.title);
        ("status", str r.status);
        ("closed", `Bool (closed c r));
      ]
    @ (if r.item.kind = Gen.Item_kind.(to_string Choice) then
         opt "deadline_at" r.item.deadline
       else [])
    @ [ ("created_at", str r.created_at) ]
    @ opt "about" r.item.about @ opt "link" r.item.link
    (* codegen-lint-ignore: JSON field names of the item object (done, waiting), not enum values *)
    @ opt "done"
        (match r.done_ with
        | Some d -> Some d
        | None when closed c r -> Some Gen.Item_done.(to_string Closed)
        | None -> None)
    @ opt "archived_at" r.archived_at
    @ opt "archived_why" r.archived_why
    @ (match waiting c r with Some j -> [ ("waiting", j) ] | None -> [])
    @ if own c r then [] else opt "reviewed_at" r.reviewed_at

  let summary c r = `Assoc (summary_fields c r)

  let close_json (x : I.close) : Yojson.Safe.t =
    `Assoc
      ([ ("closed", `Bool x.closed) ]
      @ opt "answer" x.answer
      @ [ ("voice", str x.c_voice); ("at", str x.c_at) ])

  (* Where on this node the member acts on the item: a prompt suggestion is picked on the note
     waiting in two versions for it, and read on its own page until one waits. *)
  let path c (r : I.row) =
    match (r.item.subject, r.hash) with
    | Some s, Some h
      when s = Subject.to_string Subject.Suggestion && not (closed c r) -> (
        match
          List.find_opt
            (fun (n : Store.Notes.note) -> n.n_suggestion = Some h)
            (Store.Notes.waiting (log c))
        with
        | Some n -> Some ("/feed/" ^ n.n_id)
        | None -> Some ("/settings/note-prompt/" ^ h))
    | Some s, Some h when s = Subject.to_string Subject.Suggestion ->
        Some ("/settings/note-prompt/" ^ h)
    | Some subject, _
      when (r.item.voice = Gen.Voice.(to_string Node)) && own c r ->
        Item.notice_page subject
    | _ -> None

  (* The member's own node notice: the address to type for its page on the node's machine, the
     node's own URL so its port is the one it bound, and the one line of what to do there. A notice
     raised before it carried a line reads the line its subject fixes (ISS-74093). *)
  let own_notice c (r : I.row) =
    (r.item.voice = Gen.Voice.(to_string Node)) && own c r

  let address c r =
    match (path c r, ui_url c) with
    | Some p, Some u when own_notice c r -> Some (u ^ p)
    | _ -> None

  let detail c (r : I.row) =
    match r.item.subject with
    | Some subject when r.item.detail = "" && own_notice c r ->
        Option.value (Item.notice_instruction subject) ~default:""
    | _ -> r.item.detail

  (* DIG-378: a notice from the member's own node that has a page is the one thing Ask your agent
     takes: the agent is handed where the member would act, never what the notice says. *)
  let askable c (r : I.row) =
    (r.item.kind = Gen.Item_kind.(to_string Notice))
    && own_notice c r && r.done_ = None
    && (not (closed c r))
    && path c r <> None

  (* Where an Ask your agent on the item stands, kept in the node's config on this machine: the
     status, when it changed and the agent's reply. It is never signed, sent or mailed. *)
  let k_ask id = "agent_ask:" ^ id

  (* [pgid] is the agent's process group while it runs, kept so a later start can kill what a crash
     left behind. It is never shown on the item. *)
  let ask_record ~status ~at ?reply ?pgid () =
    Yojson.Safe.to_string
      (`Assoc
         ([ ("status", str status); ("at", str at) ]
         @ opt "reply" reply
         @ match pgid with Some g -> [ ("pgid", `Int g) ] | None -> []))

  (* The words for an ask that did not answer. *)
  let ask_failure why = Printf.sprintf "Your agent did not answer (%s)." why

  (* An ask left asked past its run's deadline and a margin never finished: its worker died with the
     process or could not write. It reads as failed, so the page never waits on it for good. *)
  let ask_deadline = 600.0
  let ask_margin = 120.0

  (* The read says failed at 720 s while the run's own deadline is 600 s. A late write can still turn
     failed into answered, and that is fine: the worker's own write is authoritative, and the margin
     only covers a slow write after the deadline, so the page is never left waiting on a worker that
     has died. *)
  let ask_json c id =
    match Log.get_config (log c) (k_ask id) with
    | None -> None
    | Some s -> (
        match Yojson.Safe.from_string s with
        | exception Yojson.Json_error _ -> None
        | `Assoc f0 ->
            let f = List.remove_assoc "pgid" f0 in
            let j = `Assoc f in
            let field name =
              match List.assoc_opt name f with Some (`String v) -> v | _ -> ""
            in
            let late =
              match Time_fmt.to_unix (field "at") with
              | Some at -> c.now -. at > ask_deadline +. ask_margin
              | None -> true
            in
            if
              (field "status" = Gen.Item_agent_ask_status.(to_string Asked))
              && late
            then
              Some
                (`Assoc
                   [
                     ("status", str Gen.Item_agent_ask_status.(to_string Failed));
                     ("at", str (field "at"));
                     ("reply", str (ask_failure "it ran past ten minutes"));
                   ])
            else Some j
        | j -> Some j)

  (* DIG-825: Try again on a node's own "Could not file" notice, as the item carries it: one press
     a row, each with the reply a read run kept for it on this machine, never signed. [status] is
     asked while any press waits for its reply, else where the newest press ended. A press left
     asked or handed past the read run's deadline (draft_deadline) reads as failed, as an ask does;
     a late reply still turns it to answered. *)
  let retry_json c (r : I.row) : Yojson.Safe.t option =
    let waits s =
      (s = Gen.Item_retry_status.(to_string Asked)) || s = "handed"
    in
    let late (p : Store.Retries.press) =
      waits p.p_status
      &&
      match Time_fmt.to_unix p.p_at with
      | Some at -> c.now -. at > draft_deadline
      | None -> true
    in
    let ended (p : Store.Retries.press) =
      if late p then
        ( Gen.Item_retry_status.(to_string Failed),
          Some "Your agent did not answer in time." )
      else (p.p_status, p.p_reply)
    in
    match
      List.map
        (fun (p : Store.Retries.press) -> (p, ended p))
        (Store.Retries.of_item (log c) r.id)
    with
    | [] -> None
    | ended_presses ->
        let newest, (newest_status, _) =
          List.nth ended_presses (List.length ended_presses - 1)
        in
        let status =
          if List.exists (fun (_, (s, _)) -> waits s) ended_presses then
            Gen.Item_retry_status.(to_string Asked)
          else if newest_status = Gen.Item_retry_status.(to_string Answered)
          then Gen.Item_retry_status.(to_string Answered)
          else Gen.Item_retry_status.(to_string Failed)
        in
        let replies =
          List.filter_map
            (fun ((p : Store.Retries.press), (s, reply)) ->
              if waits s then None
              else
                Some
                  (`Assoc
                     [
                       ("text", str (Option.value reply ~default:""));
                       ("created_at", str p.p_at);
                       ("status", str s);
                     ]))
            ended_presses
        in
        Some
          (`Assoc
             [
               ("status", str status);
               ("at", str newest.p_at);
               ("replies", `List replies);
             ])

  (* ISS-85463: the words of the message [about] an item came from, as this node holds them: a note
     or a post by its text, an item by its title and detail. *)
  let message_text c hash =
    match find_msg c hash with
    | Some m -> m.text
    | None -> (
        match I.by_hash (log c) ~now:c.now hash with
        | Some r when r.item.kind <> "" ->
            Some
              (if r.item.detail = "" then r.item.title
               else r.item.title ^ "\n\n" ^ r.item.detail)
        | _ -> None)

  (* The paragraph of that message holding the item's quote, when the run recorded one and the
     message still holds it. *)
  let source c (r : I.row) =
    match (r.item.about, r.item.quote) with
    | Some h, Some quote ->
        Option.bind (message_text c h) (fun text -> Source.find ~quote text)
    | _ -> None

  (* DIG-837: the replies to the note a question came from, by someone other than the question's
     author, that still hold their text, oldest first: a candidate answer to the question, kept
     beside its answers and never one of them. Every question of the note has the same ones. A
     reply to a note is a signed message with reply_to set to it, not an item answer, so the lapse,
     reopen and late-answer rules (answers_until, counted_answers) never read it. *)
  let replies_to_note c ~author note : (string * msg) list =
    View.replies ~kinds:Content.feed_kinds (log c) c.fold note
    |> List.map (of_row c)
    |> List.filter (fun (m : msg) ->
        m.author <> author
        && (m.status <> Gen.Message_status.(to_string Retracted))
        && Time_fmt.is_z m.created_at
        && match m.text with Some t -> String.trim t <> "" | None -> false)
    |> List.stable_sort (fun (a : msg) (b : msg) ->
        compare (a.created_at, a.hash) (b.created_at, b.hash))
    |> List.map (fun m -> (note, m))

  let note_replies c (r : I.row) : (string * msg) list =
    match (Gen.Item_kind.of_string r.item.kind, r.item.about) with
    | Ok Gen.Item_kind.Question, Some note ->
        replies_to_note c ~author:r.author note
    | _ -> []

  let note_reply_json c (note, (m : msg)) : Yojson.Safe.t =
    `Assoc
      [
        ("hash", str m.hash);
        ("author", member_ref c m.author);
        ("voice", str m.voice);
        ("text", str (Option.value m.text ~default:""));
        ("created_at", str m.created_at);
        ("reply_to", str note);
      ]

  (* The approval an approval item carries (Approvals.of_item, ISS-87806), set once Approvals is
     defined below. *)
  let approval_of : (ctx -> I.row -> Yojson.Safe.t option) ref =
    ref (fun _ _ -> None)

  (* DIG-842: what the message a credit's ideas came from is and when it was written, for the one
     link the page's header has to it. None when this node does not hold it. *)
  let about_message c (r : I.row) : Yojson.Safe.t option =
    match r.item.about with
    | Some about when r.item.ideas <> [] ->
        let found =
          match I.by_hash (log c) ~now:c.now about with
          | Some (m : I.row) -> Some (m.item.kind, m.author, m.created_at)
          | None -> (
              match Log.find (log c) about with
              | Some (row : Log.row)
                when row.signed.envelope.kind = K.to_string K.Summary ->
                  let k = row.signed.envelope.author in
                  Some
                    ( "note",
                      Option.value (identity_of c k) ~default:k,
                      row.signed.envelope.created_at )
              | _ -> None)
        in
        Option.map
          (fun (noun, author, at) ->
            `Assoc
              [
                ("noun", str noun);
                ("author", member_ref c author);
                ("created_at", str at);
              ])
          found
    | _ -> None

  (* DIG-851: a credit's ideas, each with where its work stands when the adopter's node has
     reported it. A link nothing was reported on carries no status. *)
  let ideas_with_work c (r : I.row) =
    let held =
      match r.hash with
      | Some hash when r.item.ideas <> [] ->
          Store.Work.standing ~keep:(in_force c) (log c) ~author:r.author hash
      | _ -> []
    in
    let with_work (i : Item.credit_idea) =
      match
        (Item.idea_json i, Option.bind i.i_link (fun l -> List.assoc_opt l held))
      with
      | `Assoc fields, Some (status, at) ->
          `Assoc
            (fields
            @ [ ("work_status", str status); ("work_status_at", str at) ])
      | j, _ -> j
    in
    match r.item.ideas with
    | [] -> []
    | l -> [ ("ideas", `List (List.map with_work l)) ]

  let item_json c (r : I.row) : Yojson.Safe.t =
    let closes = closes c r in
    `Assoc
      (summary_fields c r @ opt "hash" r.hash
      @ [ ("detail", str (detail c r)); ("local", `Bool r.local) ]
      @ (match source c r with
        | Some sp -> [ ("source", Source.to_json sp) ]
        | None -> [])
      @ opt "adopted" (Item.adopted_of r.item)
      (* codegen-lint-ignore: a JSON field name of the item object, not an item subject *)
      @ opt "credit" r.item.credit
      @ ideas_with_work c r
      @ (match about_message c r with
        | Some j -> [ ("about_message", j) ]
        | None -> [])
      @ [ ("options", `List (List.map Item.option_json r.item.options)) ]
      @ opt "default_option" r.item.default
      @ [
          ( "answers",
            `List
              (List.map
                 (fun (a : I.answer) ->
                   `Assoc
                     [
                       ("hash", str a.a_hash);
                       ("author", member_ref c a.a_author);
                       ("voice", str a.a_voice);
                       ("text", str a.text);
                       ("created_at", str a.a_at);
                     ])
                 (answers c r)) );
          ( "note_replies",
            `List (List.map (note_reply_json c) (note_replies c r)) );
          ( "picks",
            `List
              (List.map
                 (fun (p : I.pick) ->
                   `Assoc
                     [
                       ("member", member_ref c p.p_author);
                       ("option_id", str p.option);
                       ("picked_at", str p.p_at);
                     ])
                 (picks c r)) );
        ]
      @ (match standing closes with
        | Some x -> [ ("close", close_json x) ]
        | None -> [])
      @ [ ("closes", `List (List.map close_json closes)) ]
      @ (match r.drafted with
        | Some (t, d) ->
            [ ("drafted", `Assoc [ ("title", str t); ("detail", str d) ]) ]
        | None -> [])
      @ opt "path" (path c r)
      @ opt "address" (address c r)
      @ (match Option.map Subject.of_string r.item.subject with
        | Some (Ok Subject.Send_invite) when own_notice c r -> (
            match Invite_notice.cancelled_at c.node r.id with
            | Some at ->
                [
                  ( "invite_cancelled_at",
                    str (Digestif_invite.Dinner.iso8601 at) );
                ]
            | None -> (
                match Invite_notice.email c.node r.id with
                | Some (Ok e) ->
                    [ ("invite_email", Invite_notice.email_json e) ]
                | Some (Error e) -> [ ("invite_email_problem", str e) ]
                | None -> []))
        | _ -> [])
      @ (if askable c r then
           [ ("agent_connected", `Bool (Agent.saved c.node <> None)) ]
         else [])
      @ (match ask_json c r.id with
        | Some j -> [ ("agent_ask", j) ]
        | None -> [])
      @ (match retry_json c r with Some j -> [ ("retry", j) ] | None -> [])
      @ opt "sent_at" r.sent_at @ opt "read_at" r.read_at
      @ (if own c r then [] else opt "review" r.review)
      @ (match !approval_of c r with
        (* codegen-lint-ignore: a JSON field name of the item object, not an item subject or envelope kind *)
        | Some j -> [ ("approval", j) ]
        | None -> [])
      @
      match
        ( Gen.Item_kind.of_string r.item.kind,
          Option.map Subject.of_string r.item.subject,
          r.item.about )
      with
      | Ok Gen.Item_kind.Question, _, _ -> (
          match Store.Reviews.agent_answer (log c) r.id with
          | Some a -> [ ("agent_answer", agent_answer_json a) ]
          | None -> [])
      (* A work notice about another member's note: the reply the member's agent drafted to that
         note waits here, and one is asked for here (ISS-83154). *)
      | Ok Gen.Item_kind.Notice, Some (Ok Subject.Work), Some h
        when reply_note c h <> None ->
          ("reply_to", str h) :: reply_fields c h
      | _ -> [])

  (* The item [id] as it stands now, the answer of a write that changed it. *)
  let answer_with ?(status = 200) c id =
    match find c id with
    | Some r ->
        refresh c r;
        with_found
          (I.find (log c) ~now:c.now id)
          (fun r -> ok ~status (item_json c r))
    | None -> not_found ()

  (* DIG-825: a node's own "Could not file" work notice about a note: the one thing Try again takes.
     The member's own agent writes it (POST /inbox_agent/runs), so its voice is agent, never node. *)
  let retryable c (r : I.row) =
    (r.item.kind = Gen.Item_kind.(to_string Notice))
    && (r.item.voice = Gen.Voice.(to_string Agent))
    && own c r
    && r.item.subject = Some (Subject.to_string Subject.Work)
    && r.item.about <> None
    && String.starts_with ~prefix:"Could not file" r.item.title

  (* POST /items/:id/retry-filing: the member presses Try again. Each press adds one row, asked, and
     is answered 202 at once with the item, whose retry says asked; the next pass hands it to a read
     run, which files the notice's failed ideas again and writes the press's one reply (POST
     /inbox_agent/retries). A press while another waits adds its own: one reply a press. *)
  let retry_filing c id =
    match find c id with
    | None -> not_found ()
    | Some r when not (retryable c r) ->
        invalid "not_retryable"
          "Only your node's own Could not file notice can be tried again."
    | Some r -> (
        match Log.get_config (log c) (Store.k_behavior "read") with
        | None ->
            invalid "no_reader"
              "No read behavior is set, so nothing can file it again."
        | Some _ ->
            Store.Retries.press (log c) r.id ~at:(Time_fmt.now ());
            c.on_write ();
            answer_with ~status:202 c id)

  (* GET /items: one page of the member's Inbox, Draft and New first and then the newest. Each of
     [status], [state], [kind] and [subject] given more than once reads the items in any of them;
     [kind] and [subject] together name what the Inbox calls an item (Store.Items.named_condition). *)
  let list c query =
    index c;
    let known id = I.find (log c) ~now:c.now id <> None in
    let many name values =
      match
        List.filter_map
          (fun (k, v) -> if k = name && v <> "" then Some v else None)
          query
      with
      | [] -> Ok None
      | l when List.for_all (fun v -> List.mem v values) l -> Ok (Some l)
      | _ -> Error (invalid ~field:name name ("Unknown " ^ name ^ "."))
    in
    match
      let* status = many "status" statuses in
      let* state = many "state" (Gen.Item_state.(to_string Done) :: I.states) in
      (* "done" is how an older UI named the Archive (ISS-88476). *)
      let state =
        Option.map
          (List.map (fun s ->
               if s = Gen.Item_state.(to_string Done) then
                 Gen.Item_state.(to_string Archived)
               else s))
          state
      in
      let* kinds = many "kind" Item.kinds in
      let* subjects = many "subject" Item.subjects in
      let* voices = many "voice" (List.map Gen.Voice.to_string Gen.Voice.all) in
      let* limit = limit_param query ~default:100 in
      let* after = cursor_param query ~known in
      Ok (status, state, kinds, subjects, voices, limit, after)
    with
    | Error e -> e
    | Ok (status, state, kinds, subjects, voices, limit, after) ->
        ok
          (`List
             (List.map (summary c)
                (I.page (log c) ~now:c.now ?inbox:(self_identity c) ?status
                   ?state ?kinds ?subjects ?voices ?after ~limit ())))

  (* The author of what [hash] names among the replies a close may name (DIG-814): one of the
     question's answers, or a reply to the note it came from. Only resolves the close; the counts
     and lapse rules stay on [answers]. *)
  let closed_on_author c (r : I.row) hash =
    match
      List.find_opt (fun (a : I.answer) -> a.a_hash = hash) (answers c r)
    with
    | Some a -> Some a.a_author
    | None ->
        Option.map
          (fun (_, (m : msg)) -> m.author)
          (List.find_opt
             (fun (_, (m : msg)) -> m.hash = hash)
             (note_replies c r))

  (* DIG-795: a question's row and its answers summarised. The answers are [answers], the set
     GET /items/:id lists (every one with counts = 1: late ones and ones not signed in the Z form
     too), so the count is the length of that list; [answerers] are their authors in order of first
     answer, [last_answer_at] is the signed time of the last of them in that order, and
     [unblocked_by] is the author of the answer the standing close names. *)
  let question_summary c (r : I.row) =
    let counted = answers c r in
    (* By signed instant (offset forms read too), the follow-up order breaking ties: the sort is
       stable and [counted] is in that order. A non-Z answer is not last for being non-Z. *)
    let by_time =
      List.stable_sort
        (fun (a : I.answer) (b : I.answer) ->
          compare (instant a.a_at) (instant b.a_at))
        counted
    in
    let answerers =
      List.fold_left
        (fun acc (a : I.answer) ->
          if List.mem a.a_author acc then acc else acc @ [ a.a_author ])
        [] by_time
    in
    let last =
      match List.rev by_time with
      | (a : I.answer) :: _ -> Some a.a_at
      | [] -> None
    in
    let unblocked_by =
      match standing (closes c r) with
      | Some (x : I.close) when x.closed ->
          Option.map (member_ref c)
            (Option.bind x.answer (closed_on_author c r))
      | _ -> None
    in
    `Assoc
      (summary_fields c r
      @ [
          ("answer_count", `Int (List.length counted));
          ("answerers", `List (List.map (member_ref c) answerers));
        ]
      @ opt "last_answer_at" last
      @ match unblocked_by with Some j -> [ ("unblocked_by", j) ] | None -> [])

  (* DIG-823: a questions bound as the protocol Z text of the first millisecond at or after [t].
     A question's time has at most millisecond precision, so rounding up keeps both "at or after
     since" and "before until" exact for a finer bound. *)
  let millisecond_bound t =
    let ms_ps = 1_000_000_000L in
    let _, ps = Ptime.Span.to_d_ps (Ptime.to_span t) in
    let past = Int64.rem (Int64.add (Int64.rem ps ms_ps) ms_ps) ms_ps in
    let up =
      if past = 0L then t
      else
        Option.bind
          (Ptime.Span.of_d_ps (0, Int64.sub ms_ps past))
          (Ptime.add_span t)
        |> Option.value ~default:t
    in
    (* The first 23 characters are YYYY-MM-DDTHH:MM:SS.mmm. *)
    String.sub (Ptime.to_rfc3339 ~frac_s:3 ~tz_offset_s:0 up) 0 23 ^ "Z"

  (* GET /questions (DIG-795): one page of every question the member can read, newest first
     (Store.Items.questions). Reads only: no Prompts.sync, and nothing is marked read or sent. *)
  let questions c query =
    index c;
    let find id = I.find (log c) ~now:c.now id in
    let known id = find id <> None in
    (* DIG-796: the values of a repeatable parameter, each of which [valid] accepts, or 422 naming
       the parameter. An empty value is no value, as in [list]. *)
    let many name valid =
      let values =
        List.filter_map
          (fun (k, v) -> if k = name && v <> "" then Some v else None)
          query
      in
      match List.find_opt (fun v -> not (valid v)) values with
      | Some _ -> Error (invalid ~field:name name ("Not a valid " ^ name ^ "."))
      | None -> Ok (if values = [] then None else Some values)
    in
    let member_known id =
      List.exists (fun (k : Fold.key_state) -> k.key = id) (identities c)
    in
    (* A date-time with an offset (Z or +hh:mm), read as an instant. *)
    let instant name =
      let values =
        List.filter_map
          (fun (k, v) -> if k = name && v <> "" then Some v else None)
          query
      in
      match values with
      | [] -> Ok None
      | _ :: _ :: _ ->
          Error (invalid ~field:name name ("Give " ^ name ^ " only once."))
      | [ v ] -> (
          match Ptime.of_rfc3339 ~sub:true v with
          | Ok (t, _, n) when n = String.length v -> Ok (Some t)
          | _ ->
              Error
                (invalid ~field:name name
                   ("Not a date-time with an offset (" ^ name ^ ").")))
    in
    match
      let* limit = limit_param query ~default:25 in
      let* after = cursor_param query ~known in
      let* askers = many "asker" member_known in
      let* voices =
        many "voice" (fun v ->
            (v = Gen.Voice.(to_string Person))
            || v = Gen.Voice.(to_string Agent))
      in
      let* answerers = many "answerer" member_known in
      let* since = instant "since" in
      let* until = instant "until" in
      let* () =
        match (since, until) with
        | Some s, Some u when not (Ptime.is_earlier s ~than:u) ->
            Error (invalid ~field:"since" "since" "since must be before until.")
        | _ -> Ok ()
      in
      Ok (limit, after, askers, voices, answerers, since, until)
    with
    | Error e -> e
    | Ok (limit, after, askers, voices, answerers, since, until) -> (
        let since = Option.map millisecond_bound since
        and until = Option.map millisecond_bound until in
        match self_identity c with
        | None -> ok (`List [])
        | Some me ->
            let after =
              Option.bind after (fun id ->
                  Option.map (fun (r : I.row) -> (r.created_at, id)) (find id))
            in
            ok
              (`List
                 (List.map (question_summary c)
                    (I.questions (log c) ~now:c.now ~me ?askers ?voices
                       ?answerers ?since ?until ?after ~limit ()))))

  (* GET /items/threads/:key (DIG-225): one Inbox thread, oldest first, read by its key. *)
  let thread c key =
    ok
      (`List
         (List.map (summary c)
            (I.thread (log c) ~now:c.now ?me:(self_identity c) key)))

  (* Whom a form addresses: the circle, or the members it names, each in the circle and none the
     member. A prompt suggestion's ([judges]) is always the members it names, the member taken out
     because they judge it anyway, and the member alone when it names nobody else. *)
  let to_of ?(judges = false) c ~me ~circle ~members =
    if circle && not judges then Ok Item.Circle
    else
      let members = List.sort_uniq compare members in
      let members =
        if judges then List.filter (( <> ) me) members else members
      in
      let in_circle id =
        List.exists (fun (k : Fold.key_state) -> k.key = id) (identities c)
      in
      match members with
      | [] when judges -> Ok (Suggestions.to_of ~author:me [])
      | [] ->
          Error
            (invalid ~field:"members" "no_members"
               "Name who it is for, or send it to the circle.")
      | l when List.mem me l ->
          Error
            (invalid ~field:"members" "self" "You are not one of its readers.")
      | l when not (List.for_all in_circle l) ->
          Error
            (invalid ~field:"members" "not_in_circle"
               "Everyone it names must be in the circle.")
      | l -> Ok (Item.Members l)

  let bool_field name body ~default =
    match field name body with Some (`Bool b) -> b | _ -> default

  (* DIG-808: an adoption record's envelope may not pass the relay's 65,536 bytes; the envelope
     around the body is well under [envelope_overhead]. *)
  let envelope_cap = Node.max_envelope_bytes
  let envelope_overhead = 2_048

  (* Who may read the source [about] and is still admitted now, apart from this node's member: a
     note's or a circle item's readers are every identity admitted at or before its epoch, a named
     item's its [to] and its author. None when this node does not hold the source. *)
  let adoption_readers c ~me about =
    let ictx : Ideas.ctx =
      { fold = c.fold; log = log c; now = c.now; identity_of = identity_of c }
    in
    match Ideas.source ictx about with
    | None -> None
    | Some src ->
        let live =
          List.filter
            (fun (k : Fold.key_state) -> k.revoked_by = None)
            (identities c)
        in
        let epoch =
          match Log.find (log c) about with
          | Some r -> r.signed.envelope.epoch
          | None -> max_int
        in
        let ids =
          match src.readers with
          | Item.Circle ->
              List.filter_map
                (fun (k : Fold.key_state) ->
                  if k.join_epoch <= epoch then Some k.key else None)
                live
          | Item.Members l ->
              List.filter
                (fun id ->
                  List.exists (fun (k : Fold.key_state) -> k.key = id) live)
                (src.author :: l)
        in
        Some (List.sort_uniq compare (List.filter (( <> ) me) ids))

  (* One record for each of the ideas of the signed credit [item] (hash [hash]) that [have] does
     not hold yet, sealed to the source readers. A reader with no card is left out and logged; a
     record the deny layer refuses, or that would pass the envelope cap, is not written. The credit
     stays sent whatever happens here. *)
  let write_adoption_records c ~me ~(item : Item.t) ~hash ~have =
    let owed =
      List.filter
        (fun (i : Ideas.idea) -> not (List.mem (i.title, i.quote) have))
        (Ideas.ideas_of_item item)
    in
    match item.about with
    | _ when owed = [] -> ()
    | None -> ()
    | Some about -> (
        match adoption_readers c ~me about with
        | None -> ()
        | Some readers -> (
            let readers =
              List.filter
                (fun id ->
                  match keys_for c [ id ] with
                  | Ok _ -> true
                  | Error _ ->
                      Printf.eprintf
                        "%s adoption records: %s has no published card\n"
                        (Time_fmt.now ()) id;
                      false)
                readers
            in
            match (readers, keys_for c (me :: readers)) with
            | [], _ -> ()
            | _, Error _ -> ()
            | _, Ok keys ->
                List.iter
                  (fun (i : Ideas.idea) ->
                    let record : Item.t =
                      {
                        kind = Gen.Item_kind.(to_string Notice);
                        subject = Some (Subject.to_string Subject.Adoption);
                        voice = item.voice;
                        title = i.title;
                        detail = "";
                        about = Some about;
                        quote = i.quote;
                        options = [];
                        default = None;
                        deadline = None;
                        adopted =
                          Some (Option.value item.adopted ~default:"as_work");
                        link = None;
                        credit = Some hash;
                        ideas = [];
                      }
                    in
                    let to_ = Item.Members readers in
                    let body = Item.item_body ~to_ ~keys record in
                    if
                      deny_check c ~count:false (Item.words record) = None
                      && String.length (Yojson.Safe.to_string body)
                         + envelope_overhead
                         <= envelope_cap
                    then (
                      let id = "item-" ^ Store.random_id () in
                      I.add (log c) ~id ~author:me ~item:record ~to_
                        ~created_at:(Time_fmt.now ()) ();
                      match
                        sign
                          { c with on_write = ignore }
                          ~kind:(K.to_string K.Item) body
                      with
                      | Error _ -> I.discard (log c) id
                      | Ok h ->
                          let at =
                            Option.value (envelope_time c h)
                              ~default:(Time_fmt.now ())
                          in
                          I.sent (log c) id ~hash:h ~at
                            ~closes_unix:
                              (Item.closes_at
                                 ~kind:Gen.Item_kind.(to_string Notice)
                                 ~sent:(unix at) ~deadline:None ~answered:false)))
                  owed))

  (* The credit [r] was just signed as [hash]: with the setting on, its records. *)
  let adopt_records c (r : I.row) ~hash =
    match self_identity c with
    | Some me
      when r.item.subject = Some (Subject.to_string Subject.Credit)
           && r.author = me
           && Store.Adoption.since (log c) <> None ->
        write_adoption_records c ~me ~item:r.item ~hash ~have:[]
    | _ -> ()

  (* On start, with the setting on: the records owed for this node's own credits signed since
     writing was turned on, that are not retracted and that no record of its own names in [credit]
     yet. Idempotent: a record already written is found by its credit and words. *)
  let write_owed_adoptions c =
    match (self_identity c, Store.Adoption.since (log c)) with
    | Some me, Some since ->
        let select () =
          I.select (log c) ~now:c.now
            "WHERE author = ?2 AND subject IN ('credit', 'adoption')"
            [ Log.s me ]
        in
        (* A record row left unsigned by a crash between its insert and its signing is dropped once
           it is older than [grace], so the record is written again and no stale draft stays beside
           it. A younger one may be a send in flight on another thread or process (insert, sign,
           stamp), so it counts as written and is left alone. *)
        let grace = 600.0 in
        List.iter
          (fun (r : I.row) ->
            if
              r.item.subject = Some (Subject.to_string Subject.Adoption)
              && r.hash = None
              && unix r.created_at < c.now -. grace
            then I.discard (log c) r.id)
          (select ());
        let own = select () in
        let written credit =
          List.filter_map
            (fun (r : I.row) ->
              if
                r.item.subject = Some (Subject.to_string Subject.Adoption)
                && r.item.credit = Some credit
              then Some (r.item.title, r.item.quote)
              else None)
            own
        in
        List.iter
          (fun (r : I.row) ->
            match r.hash with
            | Some hash
              when r.item.subject = Some (Subject.to_string Subject.Credit)
                   && unix r.created_at >= unix since
                   &&
                   match Log.find (log c) hash with
                   | Some row -> row.retracted_by = None
                   | None -> false ->
                write_adoption_records c ~me ~item:r.item ~hash
                  ~have:(written hash)
            | _ -> ())
          own;
        c.on_write ()
    | _ -> ()

  (* Sign the draft [r]: the deny layer reads every word first, and a named item is sealed to
     everyone it names and its author. *)
  let send c (r : I.row) =
    match (Item.deadline_error r.item, deny_check c (Item.words r.item)) with
    | Some why, _ -> invalid "bad_deadline" why
    | None, Some rule ->
        invalid "refused" ("Refused before signing: " ^ rule ^ ".")
    | None, None -> (
        let body =
          match r.to_ with
          | Circle -> Ok (Item.item_body ~to_:Circle ~keys:Item.no_keys r.item)
          | Members _ ->
              Result.map
                (fun keys -> Item.item_body ~to_:r.to_ ~keys r.item)
                (keys_for c (readers r))
        in
        match body with
        | Error e -> no_card c e
        | Ok body -> (
            (* The draft is stamped with its envelope before anything is told of the write: a pass
               on_write runs (the demo's send_notes) indexes the Inbox, and would open the new
               envelope as a second row with the same hash. *)
            match
              sign { c with on_write = ignore } ~kind:(K.to_string K.Item) body
            with
            | Error e -> invalid "not_signed" e
            | Ok hash ->
                let at =
                  Option.value (envelope_time c hash) ~default:(Time_fmt.now ())
                in
                I.sent (log c) r.id ~hash ~at
                  ~opened:(not (written_for_member ~me:r.author r.item r.to_))
                  ~closes_unix:
                    (Item.closes_at ~kind:r.item.kind ~sent:(unix at)
                       ~deadline:(Option.map unix r.item.deadline)
                       ~answered:false);
                I.due (log c) r.id;
                (* DIG-808: the credit is sent whatever the records do. *)
                (try adopt_records c r ~hash
                 with e ->
                   Printf.eprintf "%s adoption records: %s\n" (Time_fmt.now ())
                     (Printexc.to_string e));
                c.on_write ();
                answer_with ~status:201 c r.id))

  (* A draft for the member: theirs from New item, or one their agent wrote (ISS-52611), which
     waits for them to send, edit or discard it. *)
  let add_draft c ~author ~(item : Item.t) ~to_ =
    let id = "item-" ^ Store.random_id () in
    I.add (log c) ~id ~author ~item ~to_ ~created_at:(Time_fmt.now ()) ();
    id

  (* What a member may write on New item, or why not: a question or a notice of their own, or an
     intro naming the two people it introduces. A share, a behavior and work come only from an
     agent, and a prompt suggestion is written by Prompts.create, which builds its choice. *)
  let member_kind ~kind ~subject ~circle ~members ~title =
    let fail ?(field = "kind") code m = Error (invalid ~field code m) in
    match (kind, subject) with
    | None, _ -> fail "kind" "Choose a question or a notice."
    | Some k, _ when not (List.mem k Item.kinds) ->
        fail "kind" "Choose a question or a notice."
    | _, Some s when not (List.mem s Item.member_subjects) ->
        fail ~field:"subject" "subject"
          "A share, a behavior and work come only from an agent."
    | _, Some s when s = Subject.to_string Subject.Suggestion ->
        fail ~field:"subject" "subject"
          "A prompt suggestion is written with its prompt and judges."
    | Some k, None when k = Gen.Item_kind.(to_string Choice) ->
        fail "kind"
          "A choice's options come from what it is for; ask a question instead."
    | Some k, Some s
      when s = Subject.to_string Subject.Intro
           && k <> Gen.Item_kind.(to_string Notice) ->
        fail "kind" "An intro is a notice."
    | _, Some s
      when s = Subject.to_string Subject.Intro
           && (circle || List.length (List.sort_uniq compare members) <> 2) ->
        (* codegen-lint-ignore: the error code an intro naming the wrong members is refused with *)
        fail ~field:"members" "intro"
          "An intro names the two people it introduces."
    | _ when title = "" -> fail ~field:"title" "empty" "Give it a title."
    | Some k, _ -> Ok k

  (* POST /items: New item, saved as a Draft or sent at once; one the deny layer refuses is not
     kept. *)
  let create c body =
    let text name =
      String.trim (Option.value (string_field name body) ~default:"")
    in
    let subject = string_field "subject" body and title = text "title" in
    let members = Option.value (strings_field "members" body) ~default:[] in
    let circle = bool_field "circle" body ~default:true in
    match self_identity c with
    | None -> invalid "not_joined" "This node has not joined a circle yet."
    | Some me -> (
        match
          let* kind =
            member_kind ~kind:(string_field "kind" body) ~subject ~circle
              ~members ~title
          in
          let* to_ = to_of c ~me ~circle ~members in
          Ok (kind, to_)
        with
        | Error e -> e
        | Ok (kind, to_) -> (
            let item : Item.t =
              {
                kind;
                subject;
                voice = Gen.Voice.(to_string Person);
                title;
                detail = text "detail";
                about = string_field "about" body;
                quote = None;
                options = [];
                default = None;
                deadline = None;
                adopted = None;
                link = None;
                credit = None;
                ideas = [];
              }
            in
            let id = add_draft c ~author:me ~item ~to_ in
            if not (bool_field "send" body ~default:false) then
              answer_with ~status:201 c id
            else
              match I.find (log c) ~now:c.now id with
              | None -> not_found ()
              | Some r ->
                  let res = Stages.compose c (fun () -> send c r) in
                  if res.status <> 201 then I.discard (log c) id;
                  res))

  let draft_only (r : I.row) f =
    if r.status <> Gen.Item_status.(to_string Draft) then
      invalid "not_draft" "This item has been sent."
    else f ()

  (* PUT /items/:id: edit a draft. The member's first change to their agent's words keeps the
     agent's beside them, and the words are the member's from then on. *)
  let edit c (r : I.row) body =
    draft_only r (fun () ->
        let title =
          String.trim (Option.value (string_field "title" body) ~default:"")
        in
        let detail =
          String.trim (Option.value (string_field "detail" body) ~default:"")
        in
        if title = "" then invalid ~field:"title" "empty" "Give it a title."
        else
          let to_ =
            match (field "circle" body, strings_field "members" body) with
            | None, None -> Ok r.to_
            | circle, members ->
                to_of c ~me:r.author
                  ~judges:
                    (r.item.subject
                    = Some (Subject.to_string Subject.Suggestion))
                  ~circle:(circle = Some (`Bool true))
                  ~members:(Option.value members ~default:[])
          in
          match to_ with
          | Error e -> e
          | Ok to_ ->
              let changed = title <> r.item.title || detail <> r.item.detail in
              let by_agent = r.item.voice = Gen.Voice.(to_string Agent) in
              I.edit (log c) r.id ~title ~detail ~to_
                ~voice:
                  (if by_agent && changed then Gen.Voice.(to_string Person)
                   else r.item.voice)
                ~drafted:
                  (if by_agent && changed then Some (r.item.title, r.item.detail)
                   else None);
              answer_with c r.id)

  let sent_only (r : I.row) f =
    match r.hash with
    | Some h -> f h
    | None when r.status = Gen.Item_status.(to_string Draft) ->
        invalid "not_sent" "This item is a draft."
    | None -> invalid "local" "This item stays on this machine."

  (* Sign an answer or a reply to the sent item [r] (hash [h]) in [voice], through the deny layer: in
     the clear on a circle item, sealed to its readers on a named one. *)
  let sign_answer c (r : I.row) h ~at ~text ~voice =
    match deny_check c text with
    | Some rule -> Error (`Refused rule)
    | None -> (
        let body =
          match r.to_ with
          | Circle ->
              Ok
                (Item.answer_body ~item:h ~to_:Circle ~keys:Item.no_keys ~text
                   ~voice)
          | Members _ ->
              Result.map
                (fun keys ->
                  Item.answer_body ~item:h ~to_:r.to_ ~keys ~text ~voice)
                (keys_for c (readers r))
        in
        match body with
        | Error id -> Error (`No_card id)
        | Ok body -> (
            match
              sign c ~created_at:at ~kind:(K.to_string K.Item_answer) body
            with
            | Error e -> Error (`Not_signed e)
            | Ok hash -> Ok hash))

  (* DIG-851: sign a work report on the member's own credit [r] (hash [h]), sealed to its readers,
     through the deny layer as an answer is. *)
  let sign_work c (r : I.row) h ~text ~work =
    match deny_check c text with
    | Some rule -> Error (`Refused rule)
    | None -> (
        let body =
          match r.to_ with
          | Circle ->
              Ok
                (Item.work_body ~item:h ~to_:Circle ~keys:Item.no_keys ~text
                   ~work)
          | Members _ ->
              Result.map
                (fun keys ->
                  Item.work_body ~item:h ~to_:r.to_ ~keys ~text ~work)
                (keys_for c (readers r))
        in
        match body with
        | Error id -> Error (`No_card id)
        | Ok body -> (
            match sign c ~kind:(K.to_string K.Item_answer) body with
            | Error e -> Error (`Not_signed e)
            | Ok hash -> Ok hash))

  (* Whether the member is the only reader of [r]: they wrote it, it is not to the circle, and every
     member it names is the member. A reply on it would reach no one. *)
  let to_self c (r : I.row) =
    match r.to_ with
    | Circle -> false
    | Members l ->
        let me = self_identity c in
        own c r && List.for_all (fun m -> Some m = me) l

  (* POST /items/:id/answers: the member's answer to a question, or their reply to a notice or a
     choice (ISS-88476), which joins the item as an answer does: in the clear on a circle item
     through the deny layer, sealed to every reader of a named one. Answering someone else's
     question settles it for the member; a reply settles nothing. Neither goes to the node's own
     items, which have no one to read it, nor to an item only the member reads (DIG-536), nor to a
     closed question (DIG-538). A reply on a closed notice or choice reopens nothing and stays
     allowed. *)
  let answer c (r : I.row) body =
    let text =
      String.trim (Option.value (string_field "text" body) ~default:"")
    in
    (* DIG-86: one time for the answer, the request's, in the protocol's millisecond form: the time
       it is refused against and the time its envelope is signed with, so a node never takes an
       answer the fold then counts as late. *)
    let at = Time_fmt.of_unix c.now in
    if (r.item.voice = Gen.Voice.(to_string Node)) || r.local then
      invalid "not_answerable" "Your node's own items take no reply."
    else if to_self c r then
      invalid "to_self"
        "Only you read this item, so a reply would reach no one."
    else if
      (r.item.kind = Gen.Item_kind.(to_string Question))
      && closed_at r ~at:(unix at)
    then invalid "closed" "This question is closed."
    else if text = "" then
      invalid ~field:"text" "empty" "Write an answer first."
    else
      sent_only r (fun h ->
          match
            sign_answer c r h ~at ~text ~voice:Gen.Voice.(to_string Person)
          with
          | Error (`Refused rule) ->
              invalid ~field:"text" "refused"
                ("Refused before signing: " ^ rule ^ ".")
          | Error (`No_card e) -> no_card c e
          | Error (`Not_signed e) -> invalid "not_signed" e
          | Ok _ ->
              if
                (r.item.kind = Gen.Item_kind.(to_string Question))
                && not (own c r)
              then
                I.settle (log c) ~read:true r.id
                  ~why:Gen.Item_done.(to_string Answered)
                  ~at:(Time_fmt.now ());
              answer_with ~status:201 c r.id)

  (* POST /items/:id/picks: a decision naming the choice, sealed to the member and its author. *)
  let pick c (r : I.row) body =
    let me = Option.value (self_identity c) ~default:"" in
    let option = string_field "option_id" body in
    if r.item.kind <> Gen.Item_kind.(to_string Choice) then
      invalid "not_choice" "Only a choice takes a pick."
    else if r.item.subject = Some (Subject.to_string Subject.Suggestion) then
      invalid "suggestion" "A suggestion is picked on the note's approval page."
    else if
      r.done_ = Some Gen.Item_done.(to_string Picked)
      || List.exists (fun (p : I.pick) -> p.p_author = me) (picks c r)
    then invalid "picked" "You have picked already."
    else if closed c r then invalid "closed" "This choice is closed."
    else
      match option with
      | Some o
        when List.exists (fun (x : Item.option_) -> x.id = o) r.item.options ->
          sent_only r (fun h ->
              match keys_for c [ me; r.author ] with
              | Error e -> no_card c e
              | Ok keys -> (
                  match
                    sign c ~kind:(K.to_string K.Decision)
                      (Item.pick_body ~item:h ~keys ~option:o)
                  with
                  | Error e -> invalid "not_signed" e
                  | Ok _ ->
                      I.settle (log c) ~read:true r.id
                        ~why:Gen.Item_done.(to_string Picked)
                        ~at:(Time_fmt.now ());
                      answer_with ~status:201 c r.id))
      | _ -> invalid ~field:"option_id" "unknown_option" "No such option."

  (* An Acknowledge or a Not for me from an older UI: settled and archived (ISS-88476). *)
  let settle c (r : I.row) why =
    if r.status = Gen.Item_status.(to_string Draft) then
      invalid "not_sent" "This item is a draft."
    else
      let at = Time_fmt.now () in
      I.settle (log c) ~read:true r.id ~why ~at;
      I.archive (log c) r.id ~at;
      answer_with c r.id

  (* POST /items/:id/cancel-invite on the member's own Send invite notice (DIG-876): the invite it is
     for is cancelled (Invite_cancel), the notice settles with its cause gone, and the next sync
     takes the cancel to every relay. *)
  let cancel_invite c (r : I.row) =
    if not (r.item.subject = Some Invite_notice.subject && own_notice c r) then
      invalid "not_invite" "Only your own Send invite notice cancels an invite."
    else
      match Invite_notice.cancel c.node r.id with
      | None -> invalid "not_invite" "This notice names no invite."
      | Some (Error e) -> invalid "not_cancelled" e
      | Some (Ok _) ->
          I.settle (log c) ~read:true r.id
            ~why:Gen.Item_done.(to_string Resolved)
            ~at:(Time_fmt.now ());
          c.on_write ();
          answer_with c r.id

  (* PUT /items/:id/close: the author closes or reopens it, naming the answer that unblocked a
     question; theirs stands over their agent's. A local item closes on this machine alone. The
     agent's close is the same act in its [voice] (Questions). *)
  let close ?(voice = Gen.Voice.(to_string Person)) c (r : I.row) body =
    let answer = string_field "answer" body in
    match field "closed" body with
    | _ when not (own c r) ->
        invalid "not_yours" "Only its author closes an item."
    | _ when r.status = Gen.Item_status.(to_string Draft) ->
        invalid "not_sent" "This item is a draft."
    | None
    | Some
        (`Null | `Assoc _ | `List _ | `String _ | `Int _ | `Intlit _ | `Float _)
      ->
        invalid ~field:"closed" "closed" "closed is true or false."
    | Some (`Bool closed) -> (
        match answer with
        | Some a
          when not
                 (List.exists (fun (x : I.answer) -> x.a_hash = a) (answers c r)
                 || List.exists
                      (fun (_, (m : msg)) -> m.hash = a)
                      (note_replies c r)) ->
            invalid ~field:"answer" "unknown_answer"
              "That is not one of its answers."
        | _ -> (
            match r.hash with
            | None ->
                I.set_closed (log c) r.id ~closed ~closes_unix:None;
                answer_with c r.id
            | Some h -> (
                let fields = Item.close_body ~item:h ~closed ?answer ~voice in
                let body =
                  match r.to_ with
                  | Circle -> Ok (fields ~to_:Circle ~keys:Item.no_keys ())
                  | Members _ ->
                      Result.map
                        (fun keys -> fields ~to_:r.to_ ~keys ())
                        (keys_for c (readers r))
                in
                match Result.map_error (no_card c) body with
                | Error e -> e
                | Ok body -> (
                    match sign c ~kind:(K.to_string K.Item_close) body with
                    | Error e -> invalid "not_signed" e
                    | Ok _ -> answer_with c r.id))))

  let route c ~meth ~rest ~body =
    (* codegen-lint-ignore: the item routes match URL path segments, not item enum values *)
    match (meth, rest) with
    | "POST", [] -> create c body
    | meth, id :: rest ->
        with_found (find c id) (fun r ->
            match (meth, rest) with
            | "GET", [] -> ok (item_json c r)
            | "PUT", [] -> edit c r body
            | "DELETE", [] ->
                draft_only r (fun () ->
                    I.discard (log c) r.id;
                    no_content)
            | "POST", [ "send" ] ->
                draft_only r (fun () -> Stages.compose c (fun () -> send c r))
            | "POST", [ "read" ] ->
                I.read (log c) r.id ~at:(Time_fmt.now ());
                answer_with c r.id
            | "POST", [ "unread" ] ->
                if r.status = Gen.Item_status.(to_string Draft) then
                  invalid "not_sent" "This item is a draft."
                else (
                  I.unread (log c) r.id;
                  answer_with c r.id)
            | "POST", [ "archive" ] ->
                if r.status = Gen.Item_status.(to_string Draft) then
                  invalid "not_sent" "This item is a draft."
                else (
                  I.archive (log c) r.id ~at:(Time_fmt.now ());
                  answer_with c r.id)
            | "DELETE", [ "archive" ] ->
                I.unarchive (log c) r.id ~at:(Time_fmt.now ());
                answer_with c r.id
            | "POST", [ "answers" ] -> answer c r body
            | "POST", [ "picks" ] -> pick c r body
            | "POST", [ "acknowledge" ] ->
                if r.item.kind <> Gen.Item_kind.(to_string Notice) then
                  invalid "not_notice" "Only a notice is acknowledged."
                else settle c r Gen.Item_done.(to_string Acknowledged)
            | "POST", [ "cancel-invite" ] -> cancel_invite c r
            | "POST", [ "not_for_me" ] ->
                if r.item.kind <> Gen.Item_kind.(to_string Question) then
                  invalid "not_question" "Only a question is set aside."
                else if own c r then invalid "own" "You asked this question."
                else settle c r Gen.Item_done.(to_string Not_for_me)
            | "PUT", [ "close" ] -> close c r body
            | _ -> not_found ())
    | _ -> not_found ()

  (* The node's own item to the member alone, sealed to their own key, or kept on this machine
     when its subject is local: a notice (raise_notice), or a choice of the node's (ISS-85004: the
     offer of a practice). Answers the item's id. *)
  let raise_item c (item : Item.t) =
    match (Item.deadline_error item, self_identity c, encryption c) with
    | Some why, _, _ -> Error why
    | None, None, _ | None, _, None ->
        Error "This node has not joined a circle yet."
    | None, Some me, Some enc -> (
        let to_ = Item.Members [ me ] in
        let l = log c in
        if Item.local_subject item.subject then (
          let id = "item-" ^ Store.random_id () in
          let at = Time_fmt.of_unix c.now in
          I.add l ~id ~author:me ~item ~to_ ~created_at:at ~sent_at:at ();
          Ok id)
        else
          match
            Result.bind (Digestif_mail.Seal.published_of_key enc) (fun own ->
                sign c ~kind:(K.to_string K.Item)
                  (Item.item_body ~to_
                     ~keys:(Item.sealing ~naming:(naming c) [ own ])
                     item))
          with
          | Error e -> Error e
          | Ok hash ->
              let at =
                Option.value (envelope_time c hash)
                  ~default:(Time_fmt.of_unix c.now)
              in
              I.add l ~id:hash ~hash ~author:me ~item ~to_ ~created_at:at
                ~sent_at:at
                ?closes_unix:
                  (Item.closes_at ~kind:item.kind ~sent:(unix at)
                     ~deadline:(Option.map unix item.deadline)
                     ~answered:false)
                ();
              Ok hash)

  (* ISS-52614 (docs/protocol.md, Items): a notice from the member's node, addressed to them alone
     and sealed to their own key, New until they open or acknowledge it. A local subject
     (Item.local_subject) is kept on this machine and never signed. Answers the item's id. *)
  let raise_notice c ~subject ~title ?(detail = "") () =
    raise_item c
      {
        kind = Gen.Item_kind.(to_string Notice);
        subject = Some subject;
        voice = Gen.Voice.(to_string Node);
        title;
        detail;
        about = None;
        quote = None;
        options = [];
        default = None;
        deadline = None;
        adopted = None;
        link = None;
        credit = None;
        ideas = [];
      }

  (* The words a member is shown for who wrote an item. *)
  let name c identity =
    match member_ref c identity with
    | `Assoc f -> (
        match List.assoc_opt "name" f with
        | Some (`String n) -> n
        | _ -> "A member")
    | _ -> "A member"

  let to_words c (r : I.row) =
    match r.to_ with
    | Item.Circle -> "the circle"
    | Members l when own c r && l = [ r.author ] -> "you"
    | Members l ->
        let me = self_identity c in
        String.concat " and "
          (List.map (fun id -> if Some id = me then "you" else name c id) l)

  (* An entry's line: who wrote it, to whom, and where a question stands. *)
  let digest_line c (r : I.row) =
    let kind = String.capitalize_ascii r.item.kind in
    let from =
      match Gen.Voice.of_string r.item.voice with
      | Ok Gen.Voice.Node -> "your node"
      | _ when own c r && r.item.voice = Gen.Voice.(to_string Agent) ->
          "your agent"
      | _ when own c r -> "you"
      | Ok Gen.Voice.Agent -> name c r.author ^ "'s agent"
      | _ -> name c r.author
    in
    if r.status = Gen.Item_status.(to_string Draft) then
      Printf.sprintf "Draft by %s to %s" from (to_words c r)
    else if r.item.voice = Gen.Voice.(to_string Node) then
      kind ^ " from your node"
    else
      let answers =
        if r.item.kind <> Gen.Item_kind.(to_string Question) then ""
        else
          match List.length (answers c r) with
          | 0 -> " \xc2\xb7 no answers yet"
          | 1 -> " \xc2\xb7 1 answer"
          | n -> Printf.sprintf " \xc2\xb7 %d answers" n
      in
      Printf.sprintf "%s from %s to %s%s" kind from (to_words c r) answers

  (* ISS-52614 (docs/protocol.md, The digest): the digest's Inbox part, every Draft and New item
     of the member's, Draft first and then the newest, with what the digest's reader does with
     each. [page] is the item's page on this machine's UI. *)
  let digest_entries c ~page : Digestif_mail.Digest.entry list =
    index_now c;
    let me = Option.value (self_identity c) ~default:"" in
    let rows =
      let inbox = self_identity c in
      I.page (log c) ~now:c.now ?inbox
        ~status:[ Gen.Item_status.(to_string Draft) ]
        ~limit:1000 ()
      @ I.page (log c) ~now:c.now ?inbox
          ~status:[ Gen.Item_status.(to_string New) ]
          ~limit:1000 ()
      (* Member review: the member's own notice is carried to their mail, and an admin's item
         asking about another member is not, so no digest but the member's mentions a review. *)
      |> List.filter (fun (r : I.row) ->
          not
            (r.item.subject = Some (Subject.to_string Subject.Review)
            && r.item.about <> Some me))
    in
    List.map
      (fun (r : I.row) ->
        let open_page label =
          Digestif_mail.Digest.Page { label; url = page r.id }
        in
        let keys () =
          match r.hash with
          | None -> None
          | Some _ -> (
              (* A pick an answer link pre-signs is sealed as every pick is (Link.presign_pick). *)
              match keys_for c [ me; r.author ] with
              | Ok k -> Some k.keys
              | Error _ -> (
                  (* An own item, the node's included: the member's own key alone. *)
                  match encryption c with
                  | Some enc when r.author = me ->
                      Result.to_option
                        (Result.map
                           (fun k -> [ k ])
                           (Digestif_mail.Seal.published_of_key enc))
                  | _ -> None))
        in
        let action =
          match
            ( Gen.Item_status.of_string r.status,
              Gen.Item_kind.of_string r.item.kind )
          with
          | Ok Gen.Item_status.Draft, _ -> open_page "Read the draft"
          | _, Ok Gen.Item_kind.Question -> open_page "Answer"
          | _, Ok Gen.Item_kind.Choice
            when r.item.subject = Some (Subject.to_string Subject.Suggestion) ->
              open_page "Pick on your machine"
          | _, Ok Gen.Item_kind.Choice -> (
              match keys () with
              | Some keys ->
                  Pick
                    {
                      keys;
                      options =
                        List.map
                          (fun (o : Item.option_) ->
                            {
                              Digestif_mail.Ask.id = o.id;
                              label = o.label;
                              recommended = o.recommended;
                            })
                          r.item.options;
                      default = r.item.default;
                      deadline = r.item.deadline;
                    }
              | None -> open_page "Pick")
          | _ -> (
              match keys () with
              | Some keys when not r.local -> Acknowledge { keys }
              | _ -> open_page "Open")
        in
        {
          Digestif_mail.Digest.item = r.id;
          hash = r.hash;
          kind = r.item.kind;
          subject = r.item.subject;
          title =
            Option.value
              (Item.off_machine_title r.item.subject)
              ~default:r.item.title;
          line = digest_line c r;
          action;
        })
      rows

  (* ISS-52614, ISS-52683 (docs/design.md, The Inbox agent): Your agent did, the review lines the
     member's agent's reading runs wrote since [since], on items that reached them and on other
     members' notes (Store.Reviews, by envelope hash), oldest first. Each line comes with the path
     of what it reviewed on this machine, the item's Inbox page or the note's Feed page, where what
     the run drafted is read. ISS-78222 *)
  let agent_did c ~since =
    let item id =
      match I.find (log c) ~now:c.now id with
      | Some r when not (own c r) ->
          Option.map
            (fun review ->
              ( Printf.sprintf "%s's %s: %s" (name c r.author) r.item.kind review,
                "/inbox/" ^ r.id ))
            r.review
      | _ -> None
    in
    let note hash =
      match Log.find (log c) hash with
      | Some row when row.signed.envelope.kind = K.to_string K.Summary -> (
          match
            ( identity_of c row.signed.envelope.author,
              Store.Reviews.find (log c) hash )
          with
          | Some author, Some (_, Some review)
            when Some author <> self_identity c ->
              Some
                ( Printf.sprintf "%s's note: %s" (name c author) review,
                  "/feed/" ^ hash )
          | _ -> None)
      | _ -> None
    in
    Log.rows (log c)
      "SELECT 'item', id, reviewed_at FROM ui_items WHERE review IS NOT NULL \
       AND review <> '' AND reviewed_at IS NOT NULL AND (? IS NULL OR \
       reviewed_at > ?) UNION ALL SELECT 'note', hash, reviewed_at FROM \
       ui_reviews WHERE review IS NOT NULL AND review <> '' AND (? IS NULL OR \
       reviewed_at > ?) ORDER BY 3, 2"
      [ Log.opt since; Log.opt since; Log.opt since; Log.opt since ]
    |> List.filter_map (fun row ->
        match Log.text row.(0) with
        | "note" -> note (Log.text row.(1))
        | _ -> item (Log.text row.(1)))

  (* node_status.inbox: the member's Draft and New items, counted from the index as it stands:
     the run loop and the writes bring it up (catch_up), never a status call. ISS-83181 DIG-375 *)
  let status_fields c : (string * Yojson.Safe.t) list =
    [
      ("inbox", `Int (I.inbox_count (log c) ~now:c.now ?me:(self_identity c) ()));
    ]
end

(* ISS-51009: suggesting a change to the nightly note prompt (docs/design.md, Suggesting a change to
   the note prompt). A suggestion is an item, a choice whose subject is `suggestion`, addressed to its
   judges and sealed to them (docs/protocol.md, Items, Prompt suggestions); the rounds are read out
   of the summaries the judges approve. Once every judge has picked the
   suggested version in a round, the suggestion's author's node writes a `prompt` envelope, circle
   state every member reads, a newcomer included: from then on it is the circle's live prompt, and
   every member's note is written with it. The author's nightly behavior then opens the pull
   request proposing it as the release's default, and records it here. *)
module Prompts = struct
  module S = Suggestions
  module I = Store.Items

  let read c = S.read (log c) ~identity_of:(identity_of c)

  (* The Inbox index brought up to the log, then each suggestion item's close settled from its
     fold: closed once its rounds decide it, open while its judges judge it (ISS-52613). Catch-up
     work, so a GET does none of it (catch_up, DIG-375). *)
  let sync c =
    if c.upkeep_waits then begin
      Inbox.index c;
      let l = log c in
      catch_up c (fun () ->
          if Store.Suggestion_picks.behind l then Store.Suggestion_picks.index l;
          List.iter
            (fun (j : S.judged) ->
              match I.by_hash l ~now:c.now j.s.hash with
              | Some r ->
                  let closed = j.status <> S.Judging in
                  if r.closed_flag <> closed || r.closes_unix <> None then
                    I.set_closed l r.id ~closed ~closes_unix:None
              | None -> ())
            (read c))
    end

  (* Every suggestion this node can read, folded, after [sync]. *)
  let all c =
    sync c;
    read c

  let me c = Option.value (self_identity c) ~default:""
  let k_pull_request hash = "prompt_pull_request:" ^ hash
  let pull_request c hash = Store.config (log c) (k_pull_request hash)

  let name_of c id =
    match member_ref c id with
    | `Assoc f -> (
        match List.assoc_opt "name" f with Some (`String n) -> n | _ -> id)
    | _ -> id

  (* The circle's live prompt: the newest `prompt` envelope this node can stand behind. One that
     names a suggestion this node holds must match it: its author, its text, and an adoption this
     node's own fold reached. One naming a suggestion this node cannot read (it was written before
     this member joined) stands on its signature, as every circle-state envelope does. *)
  type live = {
    l_suggestion : string;
    l_text : string;
    l_change : string;
    l_author : string;
    l_at : string;
  }

  let live c (judged : S.judged list) =
    Log.of_kind (log c) (K.to_string K.Prompt)
    |> List.filter_map (fun (r : Log.row) ->
        match (r.signed.body, identity_of c r.signed.envelope.author) with
        | Some b, Some author -> (
            match
              ( Content.str_field "suggestion" b,
                Content.str_field "text" b,
                Content.str_field "change" b )
            with
            | Some sh, Some text, change ->
                let stands =
                  match S.find judged sh with
                  | None -> true
                  | Some j ->
                      j.status = S.Adopted_status
                      && j.s.text = text && j.s.author = author
                in
                if stands then
                  Some
                    {
                      l_suggestion = sh;
                      l_text = text;
                      l_change = Option.value change ~default:"";
                      l_author = author;
                      l_at = r.signed.envelope.created_at;
                    }
                else None
            | _ -> None)
        | _ -> None)
    |> List.fold_left
         (fun acc l ->
           match acc with Some a when a.l_at >= l.l_at -> acc | _ -> Some l)
         None

  let summary_json c ~me ~(running : S.judged option) (j : S.judged) :
      Yojson.Safe.t =
    `Assoc
      [
        ("hash", str j.s.hash);
        ("author", member_ref c j.s.author);
        ("created_at", str j.s.created_at);
        ("change", str j.s.change);
        ("status", str (S.status_name j.status));
        ("judge", `Bool (S.judges_ j ~me));
        ( "running",
          `Bool
            (match running with Some r -> r.s.hash = j.s.hash | None -> false)
        );
      ]

  let round_json c (r : S.round) : Yojson.Safe.t =
    `Assoc
      ([
         ("number", `Int r.number);
         ( "picks",
           `List
             (List.map
                (fun (judge, p, at) ->
                  `Assoc
                    [
                      ("judge", member_ref c judge);
                      (* codegen-lint-ignore: a JSON field name of a judge's pick, not a waiting act *)
                      ("pick", str (S.pick_name p));
                      ("at", str at);
                    ])
                r.picks) );
       ]
      @
      match r.result with
      | Some x -> [ ("result", str (S.result_name x)) ]
      | None -> [])

  (* A pull request is owed once the author's node has written the adoption and recorded none. *)
  let written_adoption c hash =
    List.exists
      (fun (r : Log.row) ->
        Option.bind r.signed.body (Content.str_field "suggestion") = Some hash)
      (Log.of_kind (log c) (K.to_string K.Prompt))

  let owed c ~me (j : S.judged) =
    j.status = S.Adopted_status
    && j.s.author = me
    && pull_request c j.s.hash = None
    && written_adoption c j.s.hash

  let suggestion_json c (judged : S.judged list) (j : S.judged) : Yojson.Safe.t
      =
    let me = me c in
    let running = S.running judged ~me in
    let live = live c judged in
    `Assoc
      ([
         ("hash", str j.s.hash);
         ("author", member_ref c j.s.author);
         ("created_at", str j.s.created_at);
         ("change", str j.s.change);
         ("text", str j.s.text);
         ("prompt_id", str j.s.id);
         ("judges", `List (List.map (member_ref c) j.s.judges));
         ("status", str (S.status_name j.status));
         ("judge", `Bool (S.judges_ j ~me));
         ( "running",
           `Bool
             (match running with
             | Some r -> r.s.hash = j.s.hash
             | None -> false) );
         ("rounds", `List (List.map (round_json c) j.rounds));
       ]
      @ opt "decided_at" j.decided_at
      @ [
          ( "live",
            `Bool
              (match live with
              | Some l -> l.l_suggestion = j.s.hash
              | None -> false) );
          ("can_withdraw", `Bool (j.status = S.Judging && j.s.author = me));
          ("pull_request_owed", `Bool (owed c ~me j));
        ]
      @ opt "pull_request_url" (pull_request c j.s.hash))

  (* GET /note_prompt: the circle's live prompt, and the suggestion this member's notes judge. *)
  let note_prompt c =
    let judged = all c in
    let me = me c in
    let live = live c judged in
    ok
      (`Assoc
         ((match live with
            | None -> []
            | Some l ->
                [
                  ("text", str l.l_text);
                  ("id", str (S.prompt_id l.l_text));
                  (* codegen-lint-ignore: a JSON field name of the prompt version, not an item subject *)
                  ( "adoption",
                    `Assoc
                      [
                        ("suggestion", str l.l_suggestion);
                        ("change", str l.l_change);
                        ("author", member_ref c l.l_author);
                        ("at", str l.l_at);
                      ] );
                ])
         @
         match S.running judged ~me with
         | Some j -> [ ("running", suggestion_json c judged j) ]
         | None -> []))

  let list c query =
    let judged = all c in
    let newest = List.rev judged in
    let known h = List.exists (fun (j : S.judged) -> j.s.hash = h) judged in
    match
      let* limit = limit_param query ~default:100 in
      let* after = cursor_param query ~known in
      Ok (limit, after)
    with
    | Error e -> e
    | Ok (limit, after) ->
        let rec drop = function
          | [] -> []
          | (j : S.judged) :: rest when Some j.s.hash = after -> rest
          | _ :: rest -> drop rest
        in
        let page = match after with None -> newest | Some _ -> drop newest in
        let me = me c in
        let running = S.running judged ~me in
        ok
          (`List
             (List.filteri (fun i _ -> i < limit) page
             |> List.map (summary_json c ~me ~running)))

  let get c hash =
    let judged = all c in
    with_found (S.find judged hash) (fun j -> ok (suggestion_json c judged j))

  let one_line s =
    String.concat " "
      (List.filter
         (fun w -> w <> "")
         (String.split_on_char ' '
            (String.map (function '\n' | '\r' | '\t' -> ' ' | ch -> ch) s)))

  (* Why a suggestion of [text], [change] and the judges [named] cannot be written, or whom it is
     addressed to. The words pass the deny layer before anything is kept, as every outbound text
     does; [unknown_code] is the code a judge who is not a member is refused with. *)
  let check c ~text ~change ~named ~unknown_code =
    match self_identity c with
    | None -> Error (invalid "not_joined" "This node has not joined a circle.")
    | Some me -> (
        let live = live c (all c) in
        match () with
        | _ when Store.Stages.stage (log c) <> "active" ->
            Error
              (invalid "not_active"
                 "Your first note has to go out before you suggest a change.")
        | _ when text = "" ->
            Error
              (invalid ~field:"text" "empty" "Write the prompt you suggest.")
        | _ when not (Re.execp (Re.compile (Re.str S.placeholder)) text) ->
            Error
              (invalid ~field:"text" "always_on"
                 ("The prompt has to include " ^ S.placeholder
                ^ ", where the always-on rule goes."))
        | _ when change = "" ->
            Error
              (invalid ~field:"change" "empty"
                 "Say in one line what it changes.")
        | _ when match live with Some l -> l.l_text = text | None -> false ->
            Error
              (invalid ~field:"text" "unchanged"
                 "This is the prompt that stands now.")
        | _
          when List.exists (fun j -> j <> me && find_identity c j = None) named
          ->
            Error
              (invalid ~field:"judges" unknown_code "A judge is not a member.")
        | _ -> (
            match (deny_check c text, deny_check c change) with
            | Some rule, _ | None, Some rule ->
                Error (invalid "deny" ("Not sent. " ^ rule))
            | None, None -> (
                match
                  Inbox.to_of ~judges:true c ~me ~circle:false ~members:named
                with
                | Error e -> Error e
                | Ok to_ -> Ok (me, to_))))

  (* Write the suggestion as a draft in its author's Inbox, and send it when [send]: the item the
     judges' Inboxes hold, a choice to them (Suggestions.item). Answers the item's id. *)
  let write c ~text ~change ~named ~send ~unknown_code =
    match check c ~text ~change ~named ~unknown_code with
    | Error e -> Error e
    | Ok (me, to_) -> (
        let id =
          Inbox.add_draft c ~author:me ~item:(S.item ~text ~change) ~to_
        in
        if not send then Ok id
        else
          match I.find (log c) ~now:c.now id with
          | None -> Error (not_found ())
          | Some r ->
              let res = Stages.compose c (fun () -> Inbox.send c r) in
              if res.status <> 201 then (
                I.discard (log c) id;
                Error res)
              else Ok id)

  let named_of = function
    | Some (`List l) ->
        Ok (List.filter_map (function `String s -> Some s | _ -> None) l)
    | None | Some `Null -> Ok []
    | Some _ -> Error ()

  (* POST /suggestions: the suggestion's own form, sent at once. *)
  let create c body =
    let text =
      String.trim (Option.value (string_field "text" body) ~default:"")
    in
    let change =
      one_line (Option.value (string_field "change" body) ~default:"")
    in
    match named_of (field "judges" body) with
    | Error () ->
        invalid ~field:"judges" "judges" "judges is a list of identities."
    | Ok named -> (
        match
          write c ~text ~change ~named ~send:true ~unknown_code:"judges"
        with
        | Error e -> e
        | Ok id -> (
            match I.find (log c) ~now:c.now id with
            | Some { hash = Some hash; _ } ->
                let judged = all c in
                with_found (S.find judged hash) (fun j ->
                    ok ~status:201 (suggestion_json c judged j))
            | _ -> not_found ()))

  (* POST /items with the subject suggestion: New item's prompt suggestion, whose title is the
     change line, whose detail is the prompt and whose members are its judges, saved as a Draft or
     sent at once. *)
  let create_item c body =
    let text =
      String.trim (Option.value (string_field "detail" body) ~default:"")
    in
    let change =
      one_line (Option.value (string_field "title" body) ~default:"")
    in
    match named_of (field "members" body) with
    | Error () ->
        invalid ~field:"members" "members" "members is a list of identities."
    | Ok named -> (
        let send =
          match field "send" body with Some (`Bool b) -> b | _ -> false
        in
        match
          write c ~text ~change ~named ~send ~unknown_code:"not_in_circle"
        with
        | Error e -> e
        | Ok id -> Inbox.answer_with ~status:201 c id)

  (* POST /items/:id/send on a suggestion's draft: checked again, since the prompt that stands may
     have changed since it was saved. *)
  let send_item c (r : I.row) =
    if r.status <> Gen.Item_status.(to_string Draft) then
      invalid "not_draft" "This item has been sent."
    else
      match
        check c ~text:r.item.detail ~change:(one_line r.item.title)
          ~named:(Item.to_list r.to_) ~unknown_code:"not_in_circle"
      with
      | Error e -> e
      | Ok _ -> Stages.compose c (fun () -> Inbox.send c r)

  (* The suggestion's own writes on /items: creating one, and sending its draft. Every other item
     route, and every read, is the Inbox's, after the suggestions are settled. *)
  let route_items c ~meth ~rest ~body =
    sync c;
    match (meth, rest) with
    | "POST", []
      when string_field "subject" body
           = Some (Subject.to_string Subject.Suggestion) ->
        create_item c body
    | "POST", [ id; "send" ] -> (
        match Inbox.find c id with
        | Some r
          when r.item.subject = Some (Subject.to_string Subject.Suggestion) ->
            send_item c r
        | _ -> Inbox.route c ~meth ~rest ~body)
    | _ -> Inbox.route c ~meth ~rest ~body

  (* DELETE /suggestions/:hash: its author withdraws it with a retract. *)
  let withdraw c hash =
    let judged = all c in
    with_found (S.find judged hash) (fun j ->
        if j.s.author <> me c then
          invalid "not_author" "Only its author withdraws a suggestion."
        else if j.status <> S.Judging then
          invalid "decided" "This suggestion is already decided."
        else
          match
            sign c ~kind:(K.to_string K.Retract)
              (Bodies.make_retract ~target:hash)
          with
          | Error e -> errors 500 "failed" e
          | Ok retract ->
              Log.drop_body (log c) ~hash ~retracted_by:retract;
              no_content)

  (* PUT /suggestions/:hash/pull_request: the nightly behavior opened it. *)
  let set_pull_request c hash body =
    let judged = all c in
    with_found (S.find judged hash) (fun j ->
        match string_field "url" body with
        | Some url when owed c ~me:(me c) j && String.trim url <> "" ->
            Store.set_config (log c) (k_pull_request hash) (String.trim url);
            Problems.resolve c ~job:Gen.Problem_job.(to_string Pull_request) ();
            ok (suggestion_json c judged j)
        | (Some _ | None) when not (owed c ~me:(me c) j) ->
            invalid "not_owed" "No pull request is owed for this suggestion."
        | _ -> invalid ~field:"url" "url" "Name the pull request.")

  (* On every pass: each suggestion this member wrote that its judges adopted becomes the circle's
     live prompt, by the `prompt` envelope only its author's node writes. *)
  let adopt_due c =
    match self_identity c with
    | None -> ()
    | Some me ->
        List.iter
          (fun (j : S.judged) ->
            if
              j.status = S.Adopted_status
              && j.s.author = me
              && not (written_adoption c j.s.hash)
            then
              ignore
                (sign c ~kind:(K.to_string K.Prompt)
                   (`Assoc
                      [
                        ("suggestion", str j.s.hash);
                        ("text", str j.s.text);
                        ("change", str j.s.change);
                      ])))
          (all c)
end

(* ISS-52611: the Inbox agent (docs/design.md, The Inbox agent). Every member with an agent reads
   what reaches them under an Inbox prompt, the release's default (behaviors/prompts/inbox.md) until
   they edit it; the reading behavior runs it once a sync and hands back what the run did. The guards
   are here, never in the prompt: an answer goes out in the agent's voice only while the member is
   Active and only through the deny layer, and is otherwise kept for the member; an intro, a share and
   a behavior are drafts the member sends; work is a notice to the member alone. Nothing here picks a
   choice or sends a draft. A practice the run saw working for another member's agent is adopted
   into the member's practices only while they turned adopting on, and is otherwise a notice to
   them alone (ISS-80159). *)
module Inbox_agent = struct
  module I = Store.Items

  let k_prompt = "inbox_prompt"

  (* The message of a refusal, for the run's problems. *)
  let message_of (r : response) =
    match r.body with
    | Some (`List (`Assoc f :: _)) -> (
        match List.assoc_opt "message" f with
        | Some (`String m) -> m
        | _ -> "refused")
    | _ -> "refused"

  (* A behavior choice stands on Not now a week after the agent drafted it. *)
  let behavior_deadline = 7.0 *. 86_400.0

  let default_file c =
    Filename.concat
      (Digestif_update.Layout.behaviors_in
         (Digestif_update.Layout.good_link c.node.dir))
      "prompts/inbox.md"

  (* The release's default, as its file holds it; None for a release without one. *)
  let default_text c =
    match In_channel.with_open_bin (default_file c) In_channel.input_all with
    | t when String.trim t <> "" -> Some t
    | _ -> None
    | exception Sys_error _ -> None

  let k_updated = "inbox_prompt_updated_at"

  (* Why the agent does not run now (ISS-65250): no read hook is set, or its last run failed. *)
  let cannot_run c =
    let l = log c in
    if Log.get_config l (Store.k_behavior "read") = None then
      Some "No read hook is set, so the Inbox agent does not run."
    else
      match
        List.find_opt
          (fun (p : Store.Problems.problem) ->
            p.job = Gen.Problem_job.(to_string Read_circle))
          (Store.Problems.open_ l)
      with
      | Some p ->
          Some
            ("The Inbox agent's last run failed. " ^ Problems.agent_sentence p)
      | None -> None

  (* ISS-80159: practices from the circle. A practice is one line of how the member's Inbox agent
     works, which the reading run saw working for another member's agent. While the member turned
     adopting on (setup's Inbox step, or Settings, Inbox agent), one the run names is added to their
     practices, which every later reading run reads under their own prompt; otherwise it is a notice
     to them alone, for them to decide. The filing run is never handed a practice, so none can say
     where or how work is filed, and none can widen a guard: every guard is this module's code. *)
  let k_adopt = "inbox_adopt_practices"
  let k_practices = "inbox_practices"

  (* How many practices a member keeps, and how long one may be: one line. *)
  let max_practices = 20
  let max_practice_length = 300

  type practice = {
    p_id : string;
    p_text : string;
    p_author : string;  (** the identity whose message it was seen in *)
    p_about : string;  (** that message's envelope hash *)
    p_at : string;
  }

  let adopting c = Log.get_config (log c) k_adopt = Some "true"

  let set_adopting c on =
    if on then Log.set_config (log c) k_adopt "true"
    else Log.unset_config (log c) k_adopt

  let practices c =
    match
      Option.map Yojson.Safe.from_string (Log.get_config (log c) k_practices)
    with
    | Some (`List l) ->
        List.filter_map
          (function
            | `Assoc f -> (
                let s k =
                  match List.assoc_opt k f with
                  | Some (`String v) -> Some v
                  | _ -> None
                in
                match
                  (s "id", s "text", s "author", s "about", s "adopted_at")
                with
                | Some p_id, Some p_text, Some p_author, Some p_about, Some p_at
                  ->
                    Some { p_id; p_text; p_author; p_about; p_at }
                | _ -> None)
            | _ -> None)
          l
    | _ -> []
    | exception Yojson.Json_error _ -> []

  let save_practices c ps =
    Log.set_config (log c) k_practices
      (Yojson.Safe.to_string
         (`List
            (List.map
               (fun p ->
                 `Assoc
                   [
                     ("id", str p.p_id);
                     ("text", str p.p_text);
                     ("author", str p.p_author);
                     ("about", str p.p_about);
                     ("adopted_at", str p.p_at);
                   ])
               ps)))

  let practice_json c p : Yojson.Safe.t =
    `Assoc
      [
        ("id", str p.p_id);
        ("text", str p.p_text);
        ("author", member_ref c p.p_author);
        ("about", str p.p_about);
        ("adopted_at", str p.p_at);
      ]

  (* Two practices are the same when their words are, whatever the case and spacing. *)
  let same_words a b =
    let norm t =
      String.concat " "
        (List.filter (( <> ) "")
           (String.split_on_char ' ' (String.lowercase_ascii (String.trim t))))
    in
    norm a = norm b

  let json c text : Yojson.Safe.t =
    let d = default_text c in
    let reviewed, last = Store.Reviews.totals (log c) in
    `Assoc
      ([
         ("text", str text);
         ("is_default", `Bool (d = Some text));
         ("default_text", str (Option.value d ~default:""));
       ]
      @ opt "updated_at" (Log.get_config (log c) k_updated)
      @ [ ("reviewed", `Int reviewed) ]
      @ opt "last_reviewed_at" last
      @ opt "cannot_run" (cannot_run c)
      @ [
          ("adopt_practices", `Bool (adopting c));
          ("practices", `List (List.map (practice_json c) (practices c)));
        ])

  (* ISS-85467: the read behavior's log, behaviors/read.log, where every run of the Inbox agent says
     what it read, what it did and why it failed, for the member to read on their own machine: its
     last [log_lines] lines, oldest first, read from at most the file's last [log_tail_bytes]. *)
  let log_lines = 200
  let log_tail_bytes = 65_536

  let log_path c =
    Filename.concat (Filename.concat c.node.dir "behaviors") "read.log"

  let tail path =
    match open_in_bin path with
    | exception Sys_error _ -> []
    | ic ->
        Fun.protect
          ~finally:(fun () -> close_in_noerr ic)
          (fun () ->
            let len = in_channel_length ic in
            let from = max 0 (len - log_tail_bytes) in
            seek_in ic from;
            let ls =
              String.split_on_char '\n' (really_input_string ic (len - from))
              |> List.filter (fun l -> String.trim l <> "")
            in
            (* A read from the middle of the file starts mid-line: that line goes. *)
            let ls = match ls with _ :: r when from > 0 -> r | l -> l in
            let n = List.length ls in
            List.filteri (fun i _ -> i >= n - log_lines) ls)

  (* DIG-484: the nightly note's log, the page a could_not_run notice opens: every open problem on a
     note's job, then the node's log of the nightly, behaviors/nightly.log, with the newest date's
     own log, which the nightly keeps in its state directory, in the order of the time each line
     starts with; a line with none follows the one before it. *)
  let note_log_lines c =
    let dir = Filename.concat c.node.dir "behaviors" in
    let runs = Filename.concat dir "nightly/logs" in
    let newest =
      (match Sys.readdir runs with
        | names -> Array.to_list names
        | exception Sys_error _ -> [])
      |> List.filter (fun n ->
          String.starts_with ~prefix:"nightly-" n
          && String.ends_with ~suffix:".log" n)
      |> List.fold_left max ""
    in
    let stamped path =
      let at = ref 0.0 in
      List.map
        (fun line ->
          (match String.index_opt line ' ' with
          | Some i ->
              Option.iter
                (fun t -> at := t)
                (Time_fmt.to_unix (String.sub line 0 i))
          | None -> ());
          (!at, line))
        (tail path)
    in
    let all =
      stamped (Filename.concat dir "nightly.log")
      @ if newest = "" then [] else stamped (Filename.concat runs newest)
    in
    let n = List.length all in
    List.stable_sort (fun (a, _) (b, _) -> compare a b) all
    |> List.filteri (fun i _ -> i >= n - log_lines)
    |> List.map snd

  let note_log c =
    ok
      (`Assoc
         [
           (* DIG-682: two open problems can read as one sentence (a PII check and then a Rules
              check each without a model), and the page keys its rows by the sentence: each is
              shown once, where it first appears. *)
           ( "failures",
             `List
               (List.map str
                  (List.fold_left
                     (fun acc p ->
                       let f = Problems.note_sentence p in
                       if List.mem f acc then acc else acc @ [ f ])
                     []
                     (Problems.open_note_problems (log c)))) );
           ("lines", `List (List.map str (note_log_lines c)));
         ])

  let run_log c =
    ok
      (`Assoc
         ([ ("lines", `List (List.map str (tail (log_path c)))) ]
         @ opt "cannot_run" (cannot_run c)))

  (* The member's own save; a reset is the default again, with no time of its own. *)
  let save c text ~edited =
    Log.set_config (log c) k_prompt text;
    if edited then Log.set_config (log c) k_updated (Time_fmt.now ())
    else Log.unset_config (log c) k_updated

  let no_agent () =
    errors 404 "no_agent"
      "Choose an agent first: the Inbox agent is your agent."

  let no_default () =
    errors 404 "no_default" "This release carries no default Inbox prompt."

  (* The member's prompt. A node with an agent that has none saved saves the default, so every node
     with an agent reads under one. *)
  let prompt c =
    match Log.get_config (log c) k_prompt with
    | Some t -> Some t
    | None ->
        Option.map
          (fun d ->
            Log.set_config (log c) k_prompt d;
            d)
          (default_text c)

  let with_agent c f = if Agent.saved c.node = None then no_agent () else f ()

  let get c =
    with_agent c (fun () ->
        match prompt c with Some t -> ok (json c t) | None -> no_default ())

  let put c body =
    with_agent c (fun () ->
        let text = Option.value (string_field "text" body) ~default:"" in
        if String.trim text = "" then
          invalid ~field:"text" "empty"
            "Write the prompt, or reset it to default."
        else (
          (match field "adopt_practices" body with
          | Some (`Bool on) -> set_adopting c on
          | _ -> ());
          save c text ~edited:true;
          ok (json c text)))

  (* DELETE /settings/inbox_agent/practices/:id: the member removes a practice; later runs no
     longer read it. *)
  let remove_practice c id =
    with_agent c (fun () ->
        let ps = practices c in
        if not (List.exists (fun p -> p.p_id = id) ps) then
          errors 404 "not_found" "No such practice."
        else (
          save_practices c (List.filter (fun p -> p.p_id <> id) ps);
          match prompt c with Some t -> ok (json c t) | None -> no_default ()))

  let reset c =
    with_agent c (fun () ->
        match default_text c with
        | None -> no_default ()
        | Some d ->
            save c d ~edited:false;
            ok (json c d))

  let trimmed name j =
    String.trim (Option.value (string_field name (Some j)) ~default:"")

  let list name body =
    match field name body with Some (`List l) -> l | _ -> []

  (* Reviewed and the review line on everything the run read: an item that reached the member, or
     another member's note. The member's own items and the node's are never read. *)
  let review c ~at j =
    let hash = trimmed "hash" j in
    let line = trimmed "review" j in
    let review = if line = "" then None else Some line in
    match I.by_hash (log c) ~now:c.now hash with
    | Some r when Inbox.own c r -> Error (hash ^ ": the member's own item")
    | Some r ->
        I.set_review (log c) r.id ~at ~review;
        Ok ()
    | None -> (
        match Log.find (log c) hash with
        | Some row when row.signed.envelope.kind = K.to_string K.Summary ->
            Store.Reviews.set (log c) hash ~at ~review;
            Ok ()
        | _ -> Error (hash ^ ": no item or note"))

  let inactive =
    "Nothing is sent in your name until your first note goes out, or while you \
     are paused."

  (* An answer to another member's note is a reply to it in the circle, in the agent's voice
     (ISS-83154), sent like an answer to a question: only while the member is Active and through
     the deny layer, and otherwise kept for the member as the note's draft reply. *)
  let reply c ~keep (m : msg) ~send ~text =
    match () with
    | _ when text = "" -> Error (m.hash ^ ": an empty answer")
    | _ when not send -> keep None
    | _ when not (Store.Stages.active (log c)) -> keep (Some inactive)
    | _ -> (
        match deny_check c text with
        | Some rule -> keep (Some ("Refused before signing: " ^ rule ^ "."))
        | None -> (
            let body =
              Content.summary_body ~text
                ~voice:Gen.Voice.(to_string Agent)
                ~reply_to:m.hash
                ~stage:(Store.Stages.stage (log c))
                ()
            in
            match sign c ~kind:(K.to_string K.Summary) body with
            | Ok _ -> Ok `Sent
            | Error e -> keep (Some e)))

  (* One answer: sent in the agent's voice when the agent may send it, else kept for the member.
     A question's answer, or a note's reply. A draft the member asked for is never sent. *)
  let answer c ~at j =
    let hash = trimmed "item" j and text = trimmed "text" j in
    let asked = Store.Reviews.draft_request (log c) hash <> None in
    let send = field "send" (Some j) <> Some (`Bool false) && not asked in
    (* DIG-86: the time the answer is refused against is the time it is signed with. *)
    let signed_at = Time_fmt.now () in
    let keep reason =
      Store.Reviews.set_agent_answer (log c) hash ~text ~reason ~at;
      Store.Reviews.end_draft (log c) hash;
      Ok `Kept
    in
    match I.by_hash (log c) ~now:c.now hash with
    | None -> (
        match reply_note c hash with
        | Some m -> reply c ~keep m ~send ~text
        | None -> Error (hash ^ ": no such item or note"))
    | Some r when r.item.kind <> Gen.Item_kind.(to_string Question) ->
        Error (hash ^ ": not a question")
    | Some r when Inbox.own c r -> Error (hash ^ ": the member's own question")
    | Some _ when text = "" -> Error (hash ^ ": an empty answer")
    | Some r when Inbox.closed_at r ~at:(unix signed_at) ->
        Error (hash ^ ": the question is closed")
    | Some _ when not send -> keep None
    | Some _ when not (Store.Stages.active (log c)) -> keep (Some inactive)
    | Some r -> (
        match
          Inbox.sign_answer c r hash ~at:signed_at ~text
            ~voice:Gen.Voice.(to_string Agent)
        with
        | Ok _ ->
            I.settle (log c) r.id ~why:Gen.Item_done.(to_string Answered) ~at;
            Ok `Sent
        | Error (`Refused rule) ->
            keep (Some ("Refused before signing: " ^ rule ^ "."))
        | Error (`No_card e) -> keep (Some (snd (Inbox.unsealable_words c e)))
        | Error (`Not_signed e) -> keep (Some e))

  (* The most bytes a credit's typed ideas may take. *)
  let credit_ideas_bound = 24_576

  (* One item the agent wrote: an intro, a share or a behavior as a draft its member sends; work as
     a notice to the member alone, sent at once while they are Active; or a credit, the notice to an
     idea's author that the member's agent filed it (ISS-65274), sent at once only when the reading
     behavior says the brief, Rules and both checks allow it, the member is Active and the deny layer
     passes it, and otherwise left a draft the member sends. *)
  let item c ~me j =
    let subject = trimmed "subject" j and title = trimmed "title" j in
    let detail = trimmed "detail" j and about = trimmed "about" j in
    let members =
      List.sort_uniq compare
        (Option.value (strings_field "members" (Some j)) ~default:[])
    in
    let circle = field "circle" (Some j) = Some (`Bool true) in
    let kind = trimmed "kind" j in
    let send_asked = field "send" (Some j) = Some (`Bool true) in
    let adopted = trimmed "adopted" j in
    (* ISS-85463: the words of the message that produced it, kept on what reaches the member alone
       or the message's own author, whose node holds that message; a share, an intro or a behavior
       goes to members the message may never have reached, so it carries none. *)
    let quote =
      match (trimmed "quote" j, Subject.of_string subject) with
      | q, Ok Subject.(Work | Practice | Credit) when q <> "" && about <> "" ->
          Some q
      | _ -> None
    in
    let base : Item.t =
      {
        kind = Gen.Item_kind.(to_string Notice);
        subject = Some subject;
        voice = Gen.Voice.(to_string Agent);
        title;
        detail;
        about = (if about = "" then None else Some about);
        quote;
        options = [];
        default = None;
        deadline = None;
        adopted = None;
        link =
          (let l = trimmed "link" j in
           if l <> "" && Item.link_subject (Some subject) then Some l else None);
        credit = None;
        ideas =
          (if subject <> Subject.to_string Subject.Credit then []
           else
             (* DIG-842: left out when they would crowd the envelope; the words carry them. *)
             let l = Item.ideas_of_json (field "ideas" (Some j)) in
             let size =
               String.length
                 (Yojson.Safe.to_string (`List (List.map Item.idea_json l)))
             in
             if size > credit_ideas_bound then [] else l);
      }
    in
    let to_ () = Inbox.to_of c ~me ~circle ~members in
    let err e = Error (subject ^ ": " ^ message_of e) in
    let built =
      match Subject.of_string subject with
      | _ when title = "" -> Error (subject ^ ": an empty title")
      | Ok Subject.Intro when circle || List.length members <> 2 ->
          Error "intro: an intro names the two people it introduces"
      | Ok Subject.Intro -> (
          match to_ () with Ok t -> Ok (base, t, false) | Error e -> err e)
      | Ok Subject.Share -> (
          let kind =
            if kind = Gen.Item_kind.(to_string Question) then
              Gen.Item_kind.(to_string Question)
            else Gen.Item_kind.(to_string Notice)
          in
          match to_ () with
          | Ok t -> Ok ({ base with kind }, t, false)
          | Error e -> err e)
      | Ok Subject.Behavior -> (
          match to_ () with
          | Ok t ->
              Ok
                ( {
                    base with
                    kind = Gen.Item_kind.(to_string Choice);
                    options =
                      [
                        {
                          id = "install";
                          label = "Install";
                          recommended = false;
                        };
                        {
                          id = "not_now";
                          label = "Not now";
                          recommended = true;
                        };
                      ];
                    default = Some "not_now";
                    deadline =
                      Some (Time_fmt.of_unix (c.now +. behavior_deadline));
                  },
                  t,
                  false )
          | Error e -> err e)
      | Ok Subject.(Work | Practice) -> Ok (base, Item.Members [ me ], true)
      | Ok Subject.Credit when circle || List.length members <> 1 ->
          Error "credit: a credit names the one member who had the idea"
      | Ok Subject.Credit when about = "" ->
          Error "credit: a credit names the message the idea came from"
      | Ok Subject.Credit
        when adopted <> "" && not (List.mem adopted Item.adopted_values) ->
          Error "credit: adopted is as_work or as_how_agent_works"
      | Ok Subject.Credit
        when (adopted = "" || adopted = "as_work")
             && message_author c about <> Some (List.hd members) ->
          (* DIG-821: work credited to a member is credited to who wrote the message; a message this
             node does not hold has no author it can check. *)
          Error
            "credit: an as_work credit names the member who wrote the message \
             it is about"
      | Ok Subject.Credit -> (
          let adopted = if adopted = "" then "as_work" else adopted in
          match to_ () with
          | Ok t -> Ok ({ base with adopted = Some adopted }, t, send_asked)
          | Error e -> err e)
      | Ok _ | Error _ ->
          Error (subject ^ ": not a subject the Inbox agent writes")
    in
    match built with
    | Error e -> Error e
    | Ok (item, to_, send) -> (
        let id = Inbox.add_draft c ~author:me ~item ~to_ in
        if not (send && Store.Stages.active (log c)) then Ok id
        else
          match I.find (log c) ~now:c.now id with
          | None -> Ok id
          | Some r ->
              let res = Inbox.send c r in
              if res.status = 201 then Ok id
              else if subject = Subject.to_string Subject.Credit then
                (* The deny layer refused it: the draft waits for the member. *)
                Ok id
              else
                Error ("work: the notice could not be sent: " ^ message_of res))

  let has_link t =
    let has sub =
      let n = String.length sub and m = String.length t in
      let rec go i = i + n <= m && (String.sub t i n = sub || go (i + 1)) in
      go 0
    in
    has "http://" || has "https://"

  (* ISS-85004: the credit a reading run composed for a practice, held beside the line and sent to
     the practice's author only once the line is saved. Its words were checked by the behavior;
     Active and the deny layer are read again when it is sent. *)
  type credit = { cr_title : string; cr_detail : string; cr_send : bool }

  let credit_of j =
    (* codegen-lint-ignore: a field name of the Inbox agent's item body, not an item subject *)
    match field "credit" (Some j) with
    | Some (`Assoc _ as cj) ->
        let title = trimmed "title" cj in
        if title = "" then None
        else
          Some
            {
              cr_title = title;
              cr_detail = trimmed "detail" cj;
              cr_send = field "send" (Some cj) = Some (`Bool true);
            }
    | _ -> None

  let credit_json cr : Yojson.Safe.t =
    `Assoc
      [
        ("title", str cr.cr_title);
        ("detail", str cr.cr_detail);
        ("send", `Bool cr.cr_send);
      ]

  (* ISS-85004: an offer of a practice to a member whose adopting is off: the node's choice of
     Adopt or Not now ([o_item]), the line, its author and message, and the credit the run
     composed. Kept until the member picks, or the offer's week runs out. *)
  let k_offers = "inbox_practice_offers"
  let adopt_option = "adopt"
  let not_now_option = "not_now"

  type offer = {
    o_item : string;
    o_text : string;
    o_author : string;
    o_about : string;
    o_quote : string;  (** ISS-85463: empty when the run recorded none *)
    o_credit : credit option;
  }

  let offers c =
    match
      Option.map Yojson.Safe.from_string (Log.get_config (log c) k_offers)
    with
    | Some (`List l) ->
        List.filter_map
          (fun j ->
            let s k = trimmed k j in
            match (s "item", s "text", s "author", s "about") with
            | "", _, _, _ | _, "", _, _ | _, _, "", _ | _, _, _, "" -> None
            | o_item, o_text, o_author, o_about ->
                Some
                  {
                    o_item;
                    o_text;
                    o_author;
                    o_about;
                    o_quote = s "quote";
                    o_credit = credit_of j;
                  })
          l
    | _ -> []
    | exception Yojson.Json_error _ -> []

  let save_offers c os =
    if os = [] then Log.unset_config (log c) k_offers
    else
      Log.set_config (log c) k_offers
        (Yojson.Safe.to_string
           (`List
              (List.map
                 (fun o ->
                   `Assoc
                     ([
                        ("item", str o.o_item);
                        ("text", str o.o_text);
                        ("author", str o.o_author);
                        ("about", str o.o_about);
                      ]
                     @ (if o.o_quote = "" then []
                        else [ ("quote", str o.o_quote) ])
                     @
                     match o.o_credit with
                     | None -> []
                     (* codegen-lint-ignore: a JSON field name of the outcome, not an item subject *)
                     | Some cr -> [ ("credit", credit_json cr) ]))
                 os)))

  let drop_offer c id =
    save_offers c (List.filter (fun o -> o.o_item <> id) (offers c))

  (* Whether [text] may be saved now: not the same words as a line already held, and fewer than
     [max_practices] held. *)
  let can_save c text =
    let ps = practices c in
    if List.exists (fun p -> same_words p.p_text text) ps then Error `Held
    else if List.length ps >= max_practices then Error `Full
    else Ok ()

  let held_already = "practice: adopted already"

  let full_message =
    Printf.sprintf
      "practice: %d practices are adopted already; the member removes one on \
       Settings, Inbox agent"
      max_practices

  let why = function `Held -> held_already | `Full -> full_message

  (* DIG-855: a quote on one line: every run of space, tab, CR and LF is one space, and those
     characters are trimmed from its ends. Any other character, a non-breaking space too, is
     kept. *)
  let one_line q =
    let b = Buffer.create (String.length q) in
    let pending = ref false in
    String.iter
      (fun ch ->
        if ch = ' ' || ch = '\t' || ch = '\r' || ch = '\n' then pending := true
        else begin
          if !pending && Buffer.length b > 0 then Buffer.add_char b ' ';
          pending := false;
          Buffer.add_char b ch
        end)
      q;
    Buffer.contents b

  (* DIG-842: a practice as the idea a credit names: the line, and its quote on one line. *)
  let practice_idea ~title ~quote : Item.credit_idea =
    {
      i_title = title;
      i_link = None;
      i_taken = None;
      i_quote = (match one_line quote with "" -> None | q -> Some q);
    }

  (* The credit [cr] to [author] for what was taken from their message [about]: an
     as_how_agent_works credit, sent within its guards, else kept as the member's draft. *)
  let send_credit c ~me ~author ~about ~quote ~(ideas : Item.credit_idea list)
      cr =
    item c ~me
      (`Assoc
         [
           ("subject", str (Subject.to_string Subject.Credit));
           ("members", `List [ str author ]);
           ("title", str cr.cr_title);
           ("detail", str cr.cr_detail);
           ("about", str about);
           ("quote", str quote);
           ("ideas", `List (List.map Item.idea_json ideas));
           ("send", `Bool cr.cr_send);
           ("adopted", str "as_how_agent_works");
         ])

  (* The line saved into the member's practices, unless its words are held already or the list is
     full. *)
  let save c ~text ~author ~about =
    match can_save c text with
    | Error e -> Error (why e)
    | Ok () ->
        save_practices c
          (practices c
          @ [
              {
                p_id = "practice-" ^ Store.random_id ();
                p_text = text;
                p_author = author;
                p_about = about;
                p_at = Time_fmt.now ();
              };
            ]);
        Ok ()

  (* The notice to the member alone that what [about] said is now how their agent works. *)
  let notice c ~me ~about ~quote ~title ~detail =
    item c ~me
      (`Assoc
         [
           ("subject", str (Subject.to_string Subject.Practice));
           ("title", str title);
           ("detail", str detail);
           ("about", str about);
           ("quote", str quote);
         ])

  let works_this_way =
    "Your Inbox agent works this way from its next run. Settings, Inbox agent \
     lists it, where you remove it."

  (* The notice for one line saved: its author and the line. *)
  let lone_notice c ~me ~text ~author ~about ~quote =
    let name, _ = names c author in
    notice c ~me ~about ~quote
      ~title:("Adopted a practice from " ^ name ^ ": " ^ text)
      ~detail:works_this_way

  (* The step that saves a practice on Adopt of an offer (ISS-85004): the line saved, a notice to
     the member alone saying so, and the credit to its author sent within its guards, else kept as
     the member's draft. Answers the notice's id, and the credit's id or why it could not be
     written. A run saves its practices with [save] and tells of them itself, one notice and one
     credit per message (DIG-307, DIG-309). *)
  let adopt c ~me ~text ~author ~about ~quote ~credit =
    match save c ~text ~author ~about with
    | Error e -> Error e
    | Ok () ->
        let credited =
          Option.map
            (fun (cr : credit) ->
              send_credit c ~me ~author ~about ~quote
                ~ideas:[ practice_idea ~title:text ~quote ]
                cr)
            credit
        in
        Result.map
          (fun id -> (id, credited))
          (lone_notice c ~me ~text ~author ~about ~quote)

  (* A practice a run saved: the line, the message it came from, its author, and the credit the
     behavior composed and checked for it alone, if any. *)
  type owed = {
    w_text : string;
    w_author : string;
    w_about : string;
    w_quote : string;
    w_credit : credit option;
  }

  (* Words without the stop a list line puts after them. *)
  let bare t =
    let rec go n =
      if n > 0 && String.contains " .;:," t.[n - 1] then go (n - 1) else n
    in
    String.sub t 0 (go (String.length t))

  let list_line text = "- " ^ bare text ^ "."

  (* DIG-307: the one credit for several practices a run saved from one message, as the as_work
     credit for several ideas reads (DIG-306): "<member> is adopting <n> of your ideas", its detail
     the message's day and then each line saved. Sent only when every line's own credit would have
     been, else one draft the member sends. *)
  (* The most bytes of UTF-8 a grouped credit's detail may take once quote lines are in it. *)
  let credit_detail_bound = 16384

  (* DIG-855: the quote line after each idea's line, "  > <quote on one line>", for each idea with
     a quote that is not empty then, in order while the whole detail stays within the bound; an
     idea whose quote line would pass it gets none and later ideas are still tried. *)
  let with_quote_lines head (lines : (string * string) list) =
    let size =
      List.fold_left
        (fun n (l, _) -> n + 1 + String.length l)
        (match head with [ h ] -> String.length h | _ -> -1)
        lines
    in
    let size = ref size in
    List.concat_map
      (fun (l, q) ->
        match one_line q with
        | "" -> [ l ]
        | one ->
            let ql = "  > " ^ one in
            let add = 1 + String.length ql in
            if !size + add > credit_detail_bound then [ l ]
            else begin
              size := !size + add;
              [ l; ql ]
            end)
      lines

  let merged_credit c ~me (ws : (owed * credit) list) =
    let name, _ = names c me in
    let details =
      List.sort_uniq compare (List.map (fun (_, cr) -> cr.cr_detail) ws)
    in
    let lines = List.map (fun (w, _) -> (list_line w.w_text, w.w_quote)) ws in
    let head =
      match details with [ d ] when bare d <> "" -> [ bare d ^ ":" ] | _ -> []
    in
    {
      cr_title =
        Printf.sprintf "%s is adopting %d of your ideas" name (List.length ws);
      cr_detail = String.concat "\n" (head @ with_quote_lines head lines);
      cr_send = List.for_all (fun (_, cr) -> cr.cr_send) ws;
    }

  (* DIG-309: the one notice to the member for several practices a run saved from one message,
     counting them, its detail each line and then where they are listed. *)
  let merged_notice c ~me ~about ~quote (ws : owed list) =
    let author = (List.hd ws).w_author in
    let name, _ = names c author in
    notice c ~me ~about ~quote
      ~title:
        (Printf.sprintf "Adopted %d of %s's practices" (List.length ws) name)
      ~detail:
        (String.concat "\n"
           (List.map (fun w -> list_line w.w_text) ws
           @ [
               "Your Inbox agent works these ways from its next run. Settings, \
                Inbox agent lists them, where you remove them.";
             ]))

  let logged = function
    | Ok id -> Some id
    | Error e ->
        Printf.eprintf "%s inbox agent: %s\n" (Time_fmt.now ()) e;
        None

  (* What a run tells of the practices it saved, one message at a time: one notice to the member
     and one credit to the author, a lone line's as today's, several one naming them all. Answers
     the ids written. *)
  let tell_saved c ~me (ws : owed list) =
    let abouts =
      List.fold_left
        (fun acc w ->
          if List.mem w.w_about acc then acc else acc @ [ w.w_about ])
        [] ws
    in
    List.concat_map
      (fun about ->
        let group = List.filter (fun w -> w.w_about = about) ws in
        let first = List.hd group in
        let quote =
          match
            List.sort_uniq compare (List.map (fun w -> w.w_quote) group)
          with
          | [ q ] -> q
          | _ -> ""
        in
        let noticed =
          match group with
          | [ w ] ->
              lone_notice c ~me ~text:w.w_text ~author:w.w_author ~about
                ~quote:w.w_quote
          | _ -> merged_notice c ~me ~about ~quote group
        in
        let credited =
          match
            List.filter_map
              (fun w -> Option.map (fun cr -> (w, cr)) w.w_credit)
              group
          with
          | [] -> None
          | [ (w, cr) ] ->
              Some
                (send_credit c ~me ~author:w.w_author ~about ~quote:w.w_quote
                   ~ideas:[ practice_idea ~title:w.w_text ~quote:w.w_quote ]
                   cr)
          | crs ->
              let cr = merged_credit c ~me crs in
              (* A quote the bound kept out of the words is kept out of the ideas too. *)
              let lines = String.split_on_char '\n' cr.cr_detail in
              let ideas =
                List.map
                  (fun ((w : owed), _) ->
                    let i =
                      practice_idea ~title:(bare w.w_text) ~quote:w.w_quote
                    in
                    match i.i_quote with
                    | Some q when not (List.mem ("  > " ^ q) lines) ->
                        { i with i_quote = None }
                    | _ -> i)
                  crs
              in
              Some
                (send_credit c ~me ~author:first.w_author ~about ~quote ~ideas
                   cr)
        in
        List.filter_map logged (noticed :: Option.to_list credited))
      abouts

  (* The offer's words: the line and its author, and what Adopt also does about the credit. *)
  let offer_detail ~name credit =
    match credit with
    | None -> "Adopt this from " ^ name ^ "?"
    | Some cr when cr.cr_send ->
        Printf.sprintf
          "Adopt this from %s? Adopting also tells %s their idea is in how \
           your agent works."
          name name
    | Some _ ->
        Printf.sprintf
          "Adopt this from %s? Adopting also keeps a credit to %s as your \
           draft to send."
          name name

  (* ISS-85004: the offer, the node's choice of Adopt or Not now to the member alone, Not now a
     week after the run. The credit waits beside it. *)
  let offer c ~text ~author ~about ~quote ~credit =
    let name, _ = names c author in
    let item : Item.t =
      {
        kind = Gen.Item_kind.(to_string Choice);
        subject = Some (Subject.to_string Subject.Practice);
        voice = Gen.Voice.(to_string Node);
        title = "A practice you could adopt, from " ^ name ^ ": " ^ text;
        detail = offer_detail ~name credit;
        about = Some about;
        quote = (if quote = "" then None else Some quote);
        options =
          [
            { id = adopt_option; label = "Adopt"; recommended = false };
            { id = not_now_option; label = "Not now"; recommended = false };
          ];
        default = Some not_now_option;
        deadline = Some (Time_fmt.of_unix (c.now +. behavior_deadline));
        adopted = None;
        link = None;
        credit = None;
        ideas = [];
      }
    in
    match Inbox.raise_item c item with
    | Error e -> Error ("practice: the offer could not be written: " ^ e)
    | Ok id ->
        save_offers c
          (offers c
          @ [
              {
                o_item = id;
                o_text = text;
                o_author = author;
                o_about = about;
                o_quote = quote;
                o_credit = credit;
              };
            ]);
        Ok id

  (* One practice the run saw working for another member's agent (ISS-80159): its text checked
     here, its author read from the message it names, never from the run. Adopted, with the
     credit the run composed for its author, while the member turned adopting on; otherwise
     offered to them as a choice of Adopt or Not now (ISS-85004). Words already held are neither.
     Answers the text adopted, if any, the ids of what it wrote, and the line it saved, which the
     run tells of with the others from the same message: one notice and one credit (DIG-307,
     DIG-309). *)
  let practice c ~me j =
    let text =
      String.concat " "
        (List.filter (( <> ) "")
           (String.split_on_char ' '
              (String.map
                 (function '\n' | '\r' | '\t' -> ' ' | ch -> ch)
                 (trimmed "text" j))))
    in
    let about = trimmed "about" j in
    let quote = trimmed "quote" j in
    let credit = credit_of j in
    match message_author c about with
    | _ when text = "" -> Error "practice: an empty practice"
    | _ when String.length text > max_practice_length ->
        Error
          (Printf.sprintf "practice: longer than %d characters"
             max_practice_length)
    | _ when has_link text ->
        Error "practice: names a link; a practice says how to work, not where"
    | None -> Error "practice: names no message this node holds"
    | Some author when author = me -> Error "practice: the member's own message"
    | Some _ when can_save c text = Error `Held -> Error held_already
    | Some author when not (adopting c) ->
        Result.map
          (fun id -> (None, [ id ], None))
          (offer c ~text ~author ~about ~quote ~credit)
    | Some author ->
        Result.map
          (fun () ->
            ( Some text,
              [],
              Some
                {
                  w_text = text;
                  w_author = author;
                  w_about = about;
                  w_quote = quote;
                  w_credit = credit;
                } ))
          (save c ~text ~author ~about)

  (* Adopt on an offer: the run's step, then the offer is settled. A full list refuses it and keeps
     the offer, so Adopt succeeds once the member removes a line; words held already drop it. *)
  let adopt_offer c ~me o =
    match
      adopt c ~me ~text:o.o_text ~author:o.o_author ~about:o.o_about
        ~quote:o.o_quote ~credit:o.o_credit
    with
    | Ok _ ->
        drop_offer c o.o_item;
        Ok ()
    | Error e when e = held_already ->
        drop_offer c o.o_item;
        Error e
    | Error e -> Error e

  (* On every pass and every run: an offer the member picked from their digest or phone is acted
     on as Adopt on the Inbox is; one picked Not now, or past its week, is dropped with its
     credit. *)
  let settle_offers c =
    match self_identity c with
    | None -> ()
    | Some me ->
        Inbox.index c;
        List.iter
          (fun o ->
            match I.find (log c) ~now:c.now o.o_item with
            | None -> drop_offer c o.o_item
            | Some r -> (
                match
                  List.find_opt
                    (fun (p : I.pick) -> p.p_author = me)
                    (Inbox.picks c r)
                with
                | Some p when p.option = adopt_option ->
                    ignore (adopt_offer c ~me o)
                | Some _ -> drop_offer c o.o_item
                | None when Inbox.closed c r -> drop_offer c o.o_item
                | None -> ()))
          (offers c)

  (* POST /items/:id/picks on an offer: Adopt is refused before it is signed when the line could
     not be saved, and runs the adopt step once it is; every other pick is the Inbox's. *)
  let pick c id body ~otherwise =
    let held =
      match (self_identity c, Inbox.find c id) with
      | Some me, Some r ->
          Option.map
            (fun o -> (me, o))
            (List.find_opt
               (fun o -> Some o.o_item = r.hash || o.o_item = r.id)
               (offers c))
      | _ -> None
    in
    match held with
    | Some (me, o) when string_field "option_id" body = Some adopt_option -> (
        match can_save c o.o_text with
        | Error `Held ->
            drop_offer c o.o_item;
            invalid "adopted_already"
              "Your agent works this way already: Settings, Inbox agent lists \
               it."
        | Error `Full ->
            invalid "practices_full"
              (Printf.sprintf
                 "%d practices are adopted already. Remove one on Settings, \
                  Inbox agent, then Adopt."
                 max_practices)
        | Ok () ->
            let (res : response) = otherwise () in
            if res.status = 201 then ignore (adopt_offer c ~me o);
            res)
    | Some (_, o) ->
        let (res : response) = otherwise () in
        if res.status = 201 then drop_offer c o.o_item;
        res
    | None -> otherwise ()

  (* POST /inbox_agent/retries (DIG-825): the reply a read run wrote for one press of Try again on a
     "Could not file" notice that it was handed. It is kept on this machine beside the press, as one
     of the item's retry.replies; it is never signed, sent or an answer of the item. A press that
     was not handed, or has its reply already, takes none. *)
  let retry_reply c body =
    match (field "request" body, string_field "text" body) with
    | Some (`Int id), Some text when String.trim text <> "" ->
        if
          Store.Retries.answer (log c) id ~at:(Time_fmt.now ())
            ~reply:(String.trim text)
        then begin
          c.on_write ();
          ok
            (`Assoc
               [
                 ("request", `Int id);
                 ("status", str Gen.Item_retry_status.(to_string Answered));
               ])
        end
        else
          invalid "not_handed"
            "No press of Try again was handed to a run under that number."
    | _ ->
        invalid "bad_reply"
          "A reply is a request number and its text, which is not empty."

  (* The words a work report says of one status. *)
  let work_words s =
    if s = Gen.Credit_work_status.(to_string Closed) then
      "closed without being built"
    else s

  (* The report on the credit [r] of what [read] changes: every link of its ideas with a status,
     the read one over the held one, signed only when one differs from what stands. *)
  let report_work c ~me (r : I.row) ~read =
    match r.hash with
    | None -> Ok false
    | Some hash -> (
        let held = Store.Work.standing (log c) ~author:me hash in
        let now_at (i : Item.credit_idea) =
          Option.bind i.i_link (fun link ->
              let was = Option.map fst (List.assoc_opt link held) in
              let status =
                match List.assoc_opt link read with
                | Some s -> Some s
                | None -> was
              in
              Option.map (fun s -> (i.i_title, link, s, was <> Some s)) status)
        in
        let found = List.filter_map now_at r.item.ideas in
        if not (List.exists (fun (_, _, _, changed) -> changed) found) then
          Ok false
        else
          let text =
            String.concat "\n"
              ("Where the work stands:"
              :: List.map
                   (fun (title, _, s, _) -> "- " ^ title ^ ": " ^ work_words s)
                   found)
          in
          let work = List.map (fun (_, link, s, _) -> (link, s)) found in
          match Inbox.sign_work c r hash ~text ~work with
          | Ok _ -> Ok true
          | Error (`Refused rule) -> Error ("Refused before signing: " ^ rule)
          | Error (`No_card e) -> Error (snd (Inbox.unsealable_words c e))
          | Error (`Not_signed e) -> Error e)

  (* POST /inbox_agent/work: where a read run found the member's filed work to stand (DIG-851),
     told to each credit's reader as a work report on that credit. A post, an empty one included,
     says the handed links were read (Store.Work.confirm). Nothing is signed while the member is
     not Active. *)
  let work_report c body =
    match self_identity c with
    | None -> invalid "not_joined" "This node has not joined a circle yet."
    | Some _ when not (Store.Stages.active (log c)) ->
        invalid "not_active" "Nothing is reported while you are not Active."
    | Some me ->
        Inbox.index c;
        Store.Work.confirm (log c);
        (* codegen-lint-ignore: a request body field name, not an item subject *)
        let read = Item.work_of_json (field "work" body) in
        let outcomes =
          List.map
            (fun (r, _) -> report_work c ~me r ~read)
            (Store.Work.open_credits (log c) ~me ~now:c.now)
        in
        ok
          (`Assoc
             [
               ( "reported",
                 `Int (List.length (List.filter (( = ) (Ok true)) outcomes)) );
               ( "problems",
                 `List
                   (List.filter_map
                      (function Error e -> Some (str e) | Ok _ -> None)
                      outcomes) );
             ])

  (* POST /inbox_agent/runs: what one reading run did. Each part is applied on its own: one that
     cannot be is named in [problems], and the rest stand. The read behavior runs the member's
     harness from its own configuration, so a run needs no agent saved here. *)
  let run c body =
    match self_identity c with
    | None -> invalid "not_joined" "This node has not joined a circle yet."
    | Some me ->
        let at = Time_fmt.now () in
        let problems = ref [] in
        let note = function
          | Ok _ -> ()
          | Error e -> problems := e :: !problems
        in
        Inbox.index c;
        settle_offers c;
        let reviewed =
          List.length
            (List.filter
               (fun j ->
                 let r = review c ~at j in
                 note r;
                 Result.is_ok r)
               (list "reviews" body))
        in
        (* A reply kept for the member reaches them in the Inbox: on the run's work notice about
           that note, or else on one written for it. One they asked for, they are reading already. *)
        let kept_replies = ref [] in
        let answers =
          List.filter_map
            (fun j ->
              let hash = trimmed "item" j in
              let asked = Store.Reviews.draft_request (log c) hash <> None in
              match answer c ~at j with
              | Ok o ->
                  if o = `Kept && (not asked) && reply_note c hash <> None then
                    kept_replies := hash :: !kept_replies;
                  Some
                    (`Assoc
                       [
                         ("item", str (trimmed "item" j));
                         ( "outcome",
                           str
                             (match o with `Sent -> "sent" | `Kept -> "kept") );
                       ])
              | Error e ->
                  note (Error e);
                  None)
            (list "answers" body)
        in
        let work_about h j =
          trimmed "subject" j = Subject.to_string Subject.Work
          && trimmed "about" j = h
        in
        let reply_notices =
          List.filter_map
            (fun h ->
              if List.exists (work_about h) (list "items" body) then None
              else
                Option.map
                  (fun (m : msg) ->
                    let name, _ = names c m.author in
                    `Assoc
                      [
                        ("subject", str (Subject.to_string Subject.Work));
                        ("title", str ("Reply to " ^ name ^ "'s note"));
                        ( "detail",
                          str
                            "Your agent drafted a reply for you to read, edit \
                             and send." );
                        ("about", str h);
                      ])
                  (reply_note c h))
            (List.rev !kept_replies)
        in
        let items =
          List.filter_map
            (fun j ->
              match item c ~me j with
              | Ok id ->
                  Option.map (Inbox.summary c) (I.find (log c) ~now:c.now id)
              | Error e ->
                  note (Error e);
                  None)
            (list "items" body @ reply_notices)
        in
        let practiced =
          List.filter_map
            (fun j ->
              match practice c ~me j with
              | Ok (a, ids, w) -> Some (a, ids, w)
              | Error e ->
                  note (Error e);
                  None)
            (list "practices" body)
        in
        let adopted = List.filter_map (fun (a, _, _) -> a) practiced in
        let told =
          tell_saved c ~me (List.filter_map (fun (_, _, w) -> w) practiced)
        in
        let items =
          items
          @ List.filter_map
              (fun id ->
                Option.map (Inbox.summary c) (I.find (log c) ~now:c.now id))
              (List.concat_map (fun (_, ids, _) -> ids) practiced @ told)
        in
        ok
          (`Assoc
             [
               ("reviewed", `Int reviewed);
               ("answers", `List answers);
               ("items", `List items);
               ("adopted", `List (List.map str adopted));
               ("problems", `List (List.rev_map str !problems));
             ])
end

(* DIG-378: Ask your agent. The question goes to the agent connected on Setup (Agent.saved), which
   runs on this machine as the agent check does, so nothing leaves it. It is handed the member's
   Inbox prompt and one block with the item's id, kind, title, the fixed line of what to do, its
   page and address and nothing else of the item: not its stored detail, not what it is about. The
   run is on a thread of its own with a deadline, the route answers at once, and the agent's
   answer, or why there is none, is kept with the item's status (Inbox.ask_json), where the Inbox
   item reads it. The reply is never signed, because the
   notice is addressed to the member alone and a signed reply is the circle's. What the member is
   told of a failure is in their words; the agent's own output goes to this process's stderr. *)
module Ask_agent = struct
  module A = Agent.A

  (* A run that has not answered by then did not answer. *)
  let deadline = Inbox.ask_deadline

  let has sub s =
    let n = String.length sub in
    let rec go i =
      i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
    in
    go 0

  (* The asks running in this process, so one item is never asked twice at once, and the process
     of each once it has started, so a stop can kill it. [killed] holds the asks a stop killed, so
     their worker says why instead of reading the exit code. *)
  let running : (string, unit) Hashtbl.t = Hashtbl.create 4
  let pids : (string, int) Hashtbl.t = Hashtbl.create 4
  let killed : (string, unit) Hashtbl.t = Hashtbl.create 4
  let running_lock = Mutex.create ()

  let claim id =
    Mutex.protect running_lock (fun () ->
        if Hashtbl.mem running id then false
        else (
          Hashtbl.replace running id ();
          true))

  let release id =
    Mutex.protect running_lock (fun () ->
        Hashtbl.remove running id;
        Hashtbl.remove pids id)

  (* How the agent is run: a test replaces it, since the real one runs the agent. [id] is the item,
     so a stop can find the run, and [on_spawn] is told the agent's pid once it runs. The agent
     leads a process group of its own and the deadline, like a stop, kills the group, so what it
     spawned (Codex, an Other agent's children) goes with it. An Error is the reason, in the
     member's words. *)
  let run :
      (A.t ->
      id:string ->
      on_spawn:(int -> unit) ->
      prompt:string ->
      (string, string) result)
      ref =
    ref (fun a ~id ~on_spawn ~prompt ->
        let result =
          Fun.protect
            ~finally:(fun () ->
              Mutex.protect running_lock (fun () -> Hashtbl.remove pids id))
            (fun () ->
              Proc.run ~timeout:deadline ~group:true ~on_spawn
                (A.answer_argv a ~prompt))
        in
        match result with
        | Error e ->
            Printf.eprintf "%s ask your agent: %s\n%!" (Time_fmt.now ()) e;
            Error
              (if has "still running after" e then "it ran past ten minutes"
               else "it could not be started")
        | Ok r when r.Proc.code <> 0 ->
            Printf.eprintf "%s ask your agent: exit %d: %s\n%!"
              (Time_fmt.now ()) r.Proc.code
              (if String.trim r.Proc.stderr <> "" then r.Proc.stderr
               else r.Proc.stdout);
            if r.Proc.code = 127 then Error "it could not be started"
            else Error (Printf.sprintf "it stopped with code %d" r.Proc.code)
        | Ok r -> Ok r.Proc.stdout)

  (* On stop: kill every ask's process group and fail its ask as the node stopping, so the next
     start finds nothing that may still be working. *)
  let kill_running (log : Log.t) =
    let ids =
      Mutex.protect running_lock (fun () ->
          let ids = Hashtbl.fold (fun id () acc -> id :: acc) running [] in
          List.iter
            (fun id ->
              Hashtbl.replace killed id ();
              match Hashtbl.find_opt pids id with
              | Some pid -> Proc.kill_group pid
              | None -> ())
            ids;
          Hashtbl.reset pids;
          ids)
    in
    List.iter
      (fun id ->
        try
          Log.set_config log (Inbox.k_ask id)
            (Inbox.ask_record
               ~status:Gen.Item_agent_ask_status.(to_string Failed)
               ~at:(Time_fmt.now ())
               ~reply:(Inbox.ask_failure "the node stopped")
               ())
        with e ->
          Printf.eprintf "%s ask your agent: %s\n%!" (Time_fmt.now ())
            (Printexc.to_string e))
      ids

  (* How a recorded process group is killed: a test replaces it, so it never signals a real one. *)
  let kill_pgid : (int -> unit) ref = ref Proc.kill_pgid

  (* Whether an ask asked at [at] can still have its agent running: a run the node started is killed
     at its deadline, and one the node left behind (the agent leads its own session, so it outlives
     a crash) has had as long to finish. Past that the recorded number may lead an unrelated group
     by now, since pids wrap, so it is never signalled. An ask with no readable time is past it. *)
  let may_still_run ~now at =
    match Time_fmt.to_unix at with
    | Some t -> now -. t <= Inbox.ask_deadline +. Inbox.ask_margin
    | None -> false

  (* At startup no ask is running: one left asked by the process before is failed. *)
  let settle_leftovers ?now (log : Log.t) =
    let now = match now with Some t -> t | None -> Unix.gettimeofday () in
    (* A worker the process before left behind (it crashed, was killed or was stopped hard) is
       killed first, by the process group it recorded, so no run goes on beside a new ask, but only
       while it can still be that worker (may_still_run). *)
    List.iter
      (function
        | [| key; value |] -> (
            match Yojson.Safe.from_string (Log.text value) with
            | `Assoc f
              when List.assoc_opt "status" f
                   = Some (`String Gen.Item_agent_ask_status.(to_string Asked))
              ->
                let recorded =
                  match List.assoc_opt "at" f with
                  | Some (`String a) -> Some a
                  | _ -> None
                in
                (match (List.assoc_opt "pgid" f, recorded) with
                | Some (`Int g), Some a when may_still_run ~now a ->
                    !kill_pgid g
                | _ -> ());
                let at = Option.value recorded ~default:(Time_fmt.now ()) in
                Log.set_config log (Log.text key)
                  (Inbox.ask_record
                     ~status:Gen.Item_agent_ask_status.(to_string Failed)
                     ~at
                     ~reply:(Inbox.ask_failure "the node restarted")
                     ())
            | _ -> ()
            | exception Yojson.Json_error _ -> ())
        | _ -> ())
      (Log.rows log "SELECT key, value FROM config WHERE key LIKE 'agent_ask:%'"
         [])

  (* This node's address as the page was asked for, when the node has no address of its own saved. *)
  let origin = ref "http://127.0.0.1:7420"

  (* The prompt: the member's Inbox prompt when they have one, else the release's default, which is
     read and never saved here, then the hand-off and nothing else. The agent cannot open a page
     (it runs with no tools, or read-only), so it is handed what the member sees inline: the item's
     id, kind and title, the one line of what to do there, which is fixed by the notice's subject,
     the page and the address to type for it. It is asked where and how to act, never to open
     anything. Nothing here is peer text: the title of a notice from this node and fixed strings. *)
  let prompt c (r : Inbox.I.row) page =
    let inbox =
      match
        match Log.get_config (log c) Inbox_agent.k_prompt with
        | Some p -> Some p
        | None -> Inbox_agent.default_text c
      with
      | Some p when String.trim p <> "" -> String.trim p ^ "\n\n"
      | _ -> ""
    in
    let todo =
      match Option.bind r.item.subject Item.notice_instruction with
      | Some line -> [ "What the member does there: " ^ line ]
      | None -> []
    in
    let address =
      match Inbox.address c r with Some a -> a | None -> !origin ^ page
    in
    inbox
    ^ String.concat "\n"
        ([
           "The member asks you about one notice in their Inbox.";
           "Item id: " ^ r.id;
           "Kind: " ^ r.item.kind;
           "Title: " ^ r.item.title;
         ]
        @ todo
        @ [
            "Page: " ^ page;
            "Address, on the member's machine: " ^ address;
            "Do not open anything: you cannot. Say where the member should act \
             and how, in a few short steps, or what you would do and what you \
             need from them.";
          ])

  (* The run itself, on its own connection to the log. *)
  let work ~dir ~id (agent : A.t) ~prompt =
    Fun.protect
      ~finally:(fun () -> release id)
      (fun () ->
        let status, reply =
          let failed why =
            (Gen.Item_agent_ask_status.(to_string Failed), Inbox.ask_failure why)
          in
          (* A stop between the claim and the fork has marked the ask killed with no pid yet: the
             agent is not started, or, should it start in between, [spawned] kills it at once. *)
          let spawned pid =
            (* The check and the write are one step under the lock, so a stop cannot fail the ask
               between them and have the write bring back an asked row with a stale group. The
               agent leads its own group, so its pid is the group, kept with the ask. *)
            let stop_now =
              Mutex.protect running_lock (fun () ->
                  if Hashtbl.mem killed id then true
                  else (
                    Hashtbl.replace pids id pid;
                    (try
                       let log = Log.reopen (Node.log_path dir) in
                       Fun.protect
                         ~finally:(fun () -> Log.close log)
                         (fun () ->
                           Log.set_config log (Inbox.k_ask id)
                             (Inbox.ask_record
                                ~status:
                                  Gen.Item_agent_ask_status.(to_string Asked)
                                ~at:(Time_fmt.now ()) ~pgid:pid ()))
                     with e ->
                       Printf.eprintf "%s ask your agent: %s\n%!"
                         (Time_fmt.now ()) (Printexc.to_string e));
                    false))
            in
            if stop_now then Proc.kill_group pid
          in
          let result =
            if Mutex.protect running_lock (fun () -> Hashtbl.mem killed id) then
              Error "the node stopped"
            else
              try !run agent ~id ~on_spawn:spawned ~prompt
              with e ->
                Printf.eprintf "%s ask your agent: %s\n%!" (Time_fmt.now ())
                  (Printexc.to_string e);
                Error "it could not be run"
          in
          let stopped =
            Mutex.protect running_lock (fun () ->
                let k = Hashtbl.mem killed id in
                Hashtbl.remove killed id;
                k)
          in
          match result with
          | _ when stopped -> failed "the node stopped"
          | Ok text when String.trim text <> "" ->
              (Gen.Item_agent_ask_status.(to_string Answered), String.trim text)
          | Ok _ -> failed "it answered nothing"
          | Error why -> failed why
        in
        try
          let log = Log.reopen (Node.log_path dir) in
          Fun.protect
            ~finally:(fun () -> Log.close log)
            (fun () ->
              Log.set_config log (Inbox.k_ask id)
                (Inbox.ask_record ~status ~at:(Time_fmt.now ()) ~reply ()))
        with e ->
          Printf.eprintf "%s ask your agent: %s\n%!" (Time_fmt.now ())
            (Printexc.to_string e))

  let not_askable () =
    errors 422 "not_askable"
      "Only an open notice from your node with a page can be asked about."

  (* POST /items/:id/ask-agent. An item that cannot be asked about is told so before an agent that
     is not connected is, so a notice with no page never reads "Connect an agent". An agent that
     cannot be started is not an error of the route: the ask is recorded failed, in the member's
     words, and answered 202 like any ask, so the item carries it. *)
  let ask c id =
    match Inbox.find c id with
    | None -> not_found ()
    | Some r -> (
        match Inbox.path c r with
        | Some page when Inbox.askable c r -> (
            match Agent.saved c.node with
            | None ->
                errors 422 "no_agent"
                  "Connect an agent on Setup first. Ask your agent goes to it."
            | Some agent ->
                if not (claim r.id) then
                  errors 422 "asking" "Your agent is already working on this."
                else
                  let record =
                    Inbox.ask_record
                      ~status:Gen.Item_agent_ask_status.(to_string Asked)
                      ~at:(Time_fmt.now ()) ()
                  in
                  let record =
                    try
                      Log.set_config (log c) (Inbox.k_ask r.id) record;
                      let prompt = prompt c r page in
                      ignore
                        (Thread.create
                           (fun () ->
                             work ~dir:c.node.dir ~id:r.id agent ~prompt)
                           ());
                      record
                    with e ->
                      release r.id;
                      Printf.eprintf "%s ask your agent: %s\n%!"
                        (Time_fmt.now ()) (Printexc.to_string e);
                      let failed =
                        Inbox.ask_record
                          ~status:Gen.Item_agent_ask_status.(to_string Failed)
                          ~at:(Time_fmt.now ())
                          ~reply:(Inbox.ask_failure "it could not be started")
                          ()
                      in
                      (try Log.set_config (log c) (Inbox.k_ask r.id) failed
                       with _ -> ());
                      failed
                  in
                  ok ~status:202 (Yojson.Safe.from_string record))
        | _ -> not_askable ())
end

(* The question closer (DES-51007, How a question closes): before each note the asker's agent reads
   each of its open questions that has an answer beside its person's record, and closes the ones
   whose block is gone, naming the answer that unblocked it. It runs in the note's behavior
   (behaviors/src/closer.ts), through `digestif question list` and `digestif question close`, so
   its close is the agent's and never the person's: the asker's own close or reopen on the item's
   page stands over it, and the agent's is kept beside it. *)
module Questions = struct
  module I = Store.Items

  (* DIG-99: a close whose signed time is not in the Z form counts for nothing. *)
  let person_closed c r =
    List.exists
      (fun (x : I.close) -> (x.c_voice = Gen.Voice.(to_string Person)) && x.c_z)
      (Inbox.closes c r)

  (* An open question this member asked, answered by someone else, that its author has not closed
     or reopened themselves: the agent never closes over the person. *)
  let to_close c (r : I.row) =
    (r.item.kind = Gen.Item_kind.(to_string Question))
    && Inbox.own c r && r.hash <> None
    && (not (Inbox.closed c r))
    && (not (person_closed c r))
    && (List.exists
          (fun (a : I.answer) -> a.a_author <> r.author && a.a_z)
          (Inbox.answers c r)
       || Inbox.note_replies c r <> [])

  let json c (r : I.row) : Yojson.Safe.t =
    `Assoc
      [
        ("id", str r.id);
        ("title", str r.item.title);
        ("detail", str r.item.detail);
        ("asked_at", str (Option.value r.sent_at ~default:r.created_at));
        ( "answers",
          `List
            (List.filter_map
               (fun (a : I.answer) ->
                 if a.a_author = r.author then None
                 else
                   Some
                     (`Assoc
                        [
                          ("hash", str a.a_hash);
                          ("author", member_ref c a.a_author);
                          ("text", str a.text);
                          ("created_at", str a.a_at);
                        ]))
               (Inbox.answers c r)) );
        (* DIG-837: replies to the note it came from, candidates beside the answers, each marked
           with the note it replies to. Not numbered with the answers, and never named by a close. *)
        ( "note_replies",
          `List (List.map (Inbox.note_reply_json c) (Inbox.note_replies c r)) );
      ]

  (* Every question the closer reads, oldest first. *)
  let open_answered c =
    Inbox.index c;
    I.page (log c) ~now:c.now
      ~kind:Gen.Item_kind.(to_string Question)
      ~limit:max_int ()
    |> List.filter (to_close c)
    |> List.sort (fun (a : I.row) b -> compare a.created_at b.created_at)
    |> List.map (json c)

  (* DIG-791: every question this member asked in the last [days] days, open or closed, answered
     or not, oldest first, each with its state and all its replies: the answers from others and the
     replies to the note it came from. Read-only: it closes nothing, and a reply to the note is
     listed beside the answers, never counted as one. *)
  let recent c ~days =
    Inbox.index c;
    let since = c.now -. (float_of_int days *. 86400.) in
    let asked (r : I.row) =
      unix (Option.value r.sent_at ~default:r.created_at)
    in
    let items =
      I.page (log c) ~now:c.now
        ~kind:Gen.Item_kind.(to_string Question)
        ~limit:max_int ()
      |> List.filter (fun (r : I.row) ->
          (r.item.kind = Gen.Item_kind.(to_string Question))
          && Inbox.own c r && r.hash <> None
          && asked r >= since)
    in
    let from_items =
      List.map
        (fun (r : I.row) ->
          ( asked r,
            match json c r with
            | `Assoc fields ->
                `Assoc
                  (fields
                  @ [
                      ( "state",
                        str (if Inbox.closed c r then "closed" else "open") );
                    ])
            | j -> j ))
        items
    in
    (* DIG-949: a question in the Questions part of this member's own note of the window that is
       no item (a note not sent, or one whose questions were never made items) is note text, and
       is listed too, with the replies to the note. A note's question already listed as an item
       is not listed twice. *)
    let module N = Store.Notes in
    let item_titles =
      List.map (fun (r : I.row) -> (r.item.about, r.item.title)) items
    in
    let from_notes =
      match self_identity c with
      | None -> []
      | Some me ->
          N.all (log c) ~limit:1000
          |> List.concat_map (fun (n : N.note) ->
              let at =
                Option.value (Notes.shared_at c n) ~default:n.written_at
              in
              match Notes.shown_by_default c n with
              | Some { v_text = Some text; _ } when unix at >= since ->
                  let replies =
                    match n.n_posted_hash with
                    | Some h -> Inbox.replies_to_note c ~author:me h
                    | None -> []
                  in
                  Note_checks.questions text
                  |> List.filter (fun q ->
                      not (List.mem (n.n_posted_hash, q) item_titles))
                  |> List.mapi (fun i q ->
                      ( unix at,
                        `Assoc
                          [
                            ("id", str (Printf.sprintf "note:%s:%d" n.n_id i));
                            ("title", str q);
                            ("detail", str "");
                            ("asked_at", str at);
                            ("answers", `List []);
                            ( "note_replies",
                              `List (List.map (Inbox.note_reply_json c) replies)
                            );
                            ("state", str "open");
                          ] ))
              | _ -> [])
    in
    from_items @ from_notes
    |> List.stable_sort (fun (a, _) (b, _) -> compare a b)
    |> List.map snd

  (* The agent closes [id], naming [answer]: one of the questions the closer reads, and one of its
     answers from someone else. *)
  let close c id ~answer =
    match Inbox.find c id with
    | None -> Error "no such item"
    | Some r when not (to_close c r) ->
        Error "not an open question of this member's with an answer"
    | Some r -> (
        if
          not
            (List.exists
               (fun (a : I.answer) ->
                 a.a_hash = answer && a.a_author <> r.author)
               (Inbox.answers c r)
            || List.exists
                 (fun (_, (m : msg)) -> m.hash = answer)
                 (Inbox.note_replies c r))
        then Error "that is not one of its answers"
        else
          let res =
            Inbox.close
              ~voice:Gen.Voice.(to_string Agent)
              c r
              (Some (`Assoc [ ("closed", `Bool true); ("answer", str answer) ]))
          in
          match res.status with
          | 200 -> Ok ()
          | _ -> (
              match res.body with
              | Some j -> Error (Yojson.Safe.to_string j)
              | None -> Error "the close was not signed"))
end

(* ISS-86960: GET /search, one query over the Inbox, the feed, the member's notes and the members,
   answered from the full text the node holds (Store.Search), each kind at most [limit] hits, best
   first. Every hit is a row its own list would show: the Inbox's rows for this member, the feed's
   believed messages (View.believed) beside the member's own refused and unsent ones, the notes by
   the version the Notes list previews, and the circle's current members. *)
module Search = struct
  module S = Store.Search

  (* Whether every word of [q] is in [text], in any case: the member's own unsent rows and the
     circle's names, which are few and are read whole rather than indexed. *)
  let contains q text =
    let text = String.lowercase_ascii text in
    let words =
      String.split_on_char ' ' (String.lowercase_ascii (String.trim q))
      |> List.filter (( <> ) "")
    in
    let has w =
      let n = String.length w and m = String.length text in
      let rec at i = i + n <= m && (String.sub text i n = w || at (i + 1)) in
      at 0
    in
    words <> [] && List.for_all has words

  let take n l = List.filteri (fun i _ -> i < n) l

  let feed c ~limit q text =
    let shown = View.believed (log c) c.fold in
    let own =
      refused c @ Notes.in_feed c ~before:None ~limit:200
      |> List.filter (fun m -> contains text (Option.value m.text ~default:""))
      |> newest_first |> take limit
    in
    let acc = ref [] and n = ref (List.length own) in
    if !n < limit then
      S.each_feed (log c) q (fun hash ->
          (match Log.find (log c) hash with
          | Some r when shown r ->
              acc := of_row c r :: !acc;
              incr n
          | _ -> ());
          if !n >= limit then `Stop else `Continue);
    own @ List.rev !acc

  let feed_json c m = extend_json (Stages.feed_fields c m.hash) (item_json c m)

  (* DIG-128: where each hit matched, by the id its row links with: an item's id, a message's
     hash, a note's id. *)
  let excerpt ref_ ~q text =
    `Assoc [ ("ref", str ref_); ("text", str (Excerpt.of_text ~q text)) ]

  let members c ~limit text =
    let heard, members = members_ordered c in
    List.filter
      (fun (k : Fold.key_state) ->
        let name, agent = names c k.key in
        k.revoked_by = None && contains text (name ^ "\n" ^ agent))
      members
    |> take limit
    |> List.map (fun k -> `Assoc (summary_fields c heard k))

  let search c query =
    let text = Option.value (List.assoc_opt "q" query) ~default:"" in
    match limit_param query ~default:50 with
    | Error e -> e
    | Ok limit ->
        let group name l = (name, `List l) in
        let found =
          match S.query text with
          | None -> ([], [], [], [], [])
          | Some q ->
              Prompts.sync c;
              Inbox.index c;
              let items =
                S.items (log c) ~now:c.now ?inbox:(self_identity c) ~limit q
              in
              let messages = feed c ~limit q text in
              let notes = S.notes (log c) ~limit q in
              let excerpts =
                List.map
                  (fun (r : Store.Items.row) ->
                    excerpt r.id ~q:text (r.item.title ^ "\n" ^ r.item.detail))
                  items
                @ List.filter_map
                    (fun m -> Option.map (excerpt m.hash ~q:text) m.text)
                    messages
                @ List.filter_map
                    (fun (n : Store.Notes.note) ->
                      Option.map (excerpt n.n_id ~q:text)
                        (Option.bind (Notes.shown_by_default c n) (fun v ->
                             v.Store.Notes.v_text)))
                    notes
              in
              ( List.map (Inbox.summary c) items,
                List.map (feed_json c) messages,
                List.map (Notes.summary_json c) notes,
                members c ~limit text,
                excerpts )
        in
        let inbox, feed, notes, members, excerpts = found in
        ok
          (`Assoc
             [
               group "inbox" inbox;
               group "feed" feed;
               group "notes" notes;
               group "members" members;
               group "excerpts" excerpts;
             ])
end

(* Approvals (docs/protocol.md, approval), DES-85466: every admin signs an invite or a signer-set
   change with their release key. ISS-87806 folds each approval this node reads into its state,
   files the reader's Inbox item, answers these operations, and runs the kind's effect where it
   belongs: an invite's on the starting admin's node, a set change's on the node that recorded
   its last signature (Invite_effect, Signer_set_effect). ISS-87810 folds the signer set and answers GET
   /signers. *)
module Approvals = struct
  module A = Store.Approvals
  module I = Store.Items

  (* Each key named with the identity the circle's fold binds it to (Fold.admin_bindings), which a
     removal's document names again for every key it keeps (docs/protocol.md, Approvals). *)
  let approval_signers ?(bound = []) =
    List.map (fun (s : Digestif_update.Release.signer) ->
        {
          Approval.name = s.name;
          key = s.key;
          identity = Option.join (List.assoc_opt s.key bound);
        })

  (* The signer set this node judges approvals by: the circle's own admins when its root names them
     (Circle_admins), else the release signer set in its update state, which every adopted
     signer-set change advances (Circle_signer_set), so a promoted admin's signature is needed from
     the moment the change is adopted. A test sets its own. *)
  let folded_signers c =
    match
      Digestif_update.Circle_admins.trust
        ~state_path:(Digestif_update.Schedule.state_path c.node.dir)
        c.node
    with
    | Ok trust ->
        approval_signers
          ~bound:(Fold.admin_bindings (Node.fold c.node))
          trust.signers
    | Error _ -> approval_signers (Digestif_update.Trust_root.signers ())

  let signer_set = ref folded_signers
  let current c = !signer_set c

  (* The revoked keys of the set this node holds: while any is, no approval but a removal or a
     replacement starts, and every other one still waiting ends halted (Signer_halt). *)
  let halted c =
    Digestif_update.Signer_halt.of_node
      ~state_path:(Digestif_update.Schedule.state_path c.node.dir)
      c.node

  let keys_of (l : Approval.signer list) =
    List.map (fun (s : Approval.signer) -> s.key) l

  (* Who completes a promotion's or a replacement's document: the member being promoted, or the
     admin replacing their own key, who started it. *)
  let first_author (a : A.row) =
    match a.request.kind with
    | Promotion -> a.request.member
    | Replacement -> Some a.author
    | Invite | Removal -> None

  let answers c (a : A.row) =
    List.map
      (fun (hash, author, _, reply, at) ->
        { Approval.a_hash = hash; a_author = author; a_at = at; reply })
      (A.answers (log c) a.hash)

  (* The approval's state now; one that ended keeps the state, the time and the keys it ended
     with, whatever the signer set does after. *)
  (* The set an approval is judged under: the set this node holds while it waits, and once it ended
     the set it ended with, rebuilt from the keys it needed, since a set change it made is then the
     set this node holds. A promotion or a replacement needed the old set and the key that signed
     first; everything else needed the old set alone. *)
  let judged_by ~set (a : A.row) answers =
    match a.ended with
    | None -> set
    | Some (_, _, needed) ->
        let added =
          match a.request.kind with
          | Promotion | Replacement ->
              List.find_map
                (fun (x : Approval.answer) ->
                  match x.reply with
                  | Signature { key; completes = Some _; _ } -> Some key
                  | _ -> None)
                answers
          | Invite | Removal -> None
        in
        let named = set in
        List.filter_map
          (fun k ->
            if Some k = added then None
            else
              Some
                (match
                   List.find_opt (fun (x : Approval.signer) -> x.key = k) named
                 with
                | Some x -> x
                | None -> { Approval.name = k; key = k; identity = None }))
          needed

  (* What every approval of one request is judged against: the signer set and the halt, each read
     from the update state once per request rather than once per approval (DIG-220). *)
  type judge = {
    set : Approval.signer list;
    halt : Digestif_update.Release.signer list;
  }

  let judge c = { set = current c; halt = halted c }

  let progress_by (j : judge) c (a : A.row) =
    let answers = answers c a in
    let p =
      Approval.fold a.request ~readers:a.readers
        ~current:(judged_by ~set:j.set a answers)
        ~first_author:(first_author a) ~now:c.now answers
    in
    match a.ended with
    | Some (state, at, needed) -> { p with state; ended_at = Some at; needed }
    | None
      when p.state = Waiting
           && Digestif_update.Signer_halt.ends ~halted:j.halt a.request.kind ->
        { p with state = Halted; ended_at = Some c.now }
    | None -> p

  let progress c a = progress_by (judge c) c a
  let all c = A.page (log c) ~limit:1000

  (* Every approval beside its progress, each folded once. *)
  let progressed (j : judge) c =
    List.map (fun a -> (a, progress_by j c a)) (all c)

  (* Who holds each release key: the member whose node handed this circle a signature by it that
     counted, else the one member whose card bears the name the signer set gives the key. A key two
     cards could claim, or none, has no holder. [holders_of] takes every approval's progress already
     folded, so a request that reads them all folds each once. *)
  let holders_of c (all : (A.row * Approval.progress) list) =
    let learned =
      List.concat_map
        (fun (_, (p : Approval.progress)) ->
          List.map
            (fun (x : Approval.counted) -> (x.c_key, x.c_author))
            p.counted)
        all
    in
    let named name =
      match
        List.filter
          (fun (k : Fold.key_state) ->
            k.revoked_by = None
            &&
            match card c k.key with
            | Some card -> card.card_name = name
            | None -> false)
          (identities c)
      with
      | [ k ] -> Some k.key
      | _ -> None
    in
    fun (s : Approval.signer) ->
      match (s.identity, List.assoc_opt s.key learned) with
      | Some id, _ | None, Some id -> Some id
      | None, None -> named s.name

  let holders c = holders_of c (progressed (judge c) c)

  (* [holders] for the keys of [set] alone, folding only the approvals that could teach one: a key
     the set binds to an identity needs none, and a signature by any other key counted only on an
     approval with an answer naming it (A.answered_naming). The rest, declines and answers by other
     keys, teach nothing about [set], so a read of the admins costs what their own signatures do
     rather than every approval the circle ever held. *)
  let holders_for c (set : Approval.signer list) =
    let unbound =
      List.filter_map
        (fun (s : Approval.signer) ->
          match s.identity with None -> Some s.key | Some _ -> None)
        set
    in
    let teaching = A.answered_naming (log c) unbound in
    let folded =
      if teaching = [] then []
      else
        let j = judge c in
        List.filter_map
          (fun (a : A.row) ->
            if List.mem a.hash teaching then Some (a, progress_by j c a)
            else None)
          (all c)
    in
    holders_of c folded

  (* Every key of the set beside the member who holds it, when one is known. *)
  let admins c =
    let set = current c in
    let holder = holders_for c set in
    List.map (fun s -> (s, holder s)) set

  let () =
    admin_holders :=
      fun c -> List.sort_uniq compare (List.filter_map snd (admins c))

  module Admission = Digestif_invite.Approved_invite

  let admission (a : A.row) =
    match (a.request.kind, a.request.document) with
    | Invite, Some d -> Result.to_option (Admission.parse_document d)
    | _ -> None

  let member_name c id = fst (names c id)

  (* ---- re-inviting a member who lost their machine and phrase ---- *)

  (* The admins whose signature a re-invite of [member] needs: not the keys bound to them. *)
  let others ~member admins =
    List.filter
      (fun ((s : Approval.signer), _) -> s.identity <> Some member)
      admins

  (* Why no re-invite of [member] could pass: a key held by them that the set does not bind to them
     would still be needed, and so would a set holding no other key. *)
  let reinvite_problem c ~member admins =
    let rest = others ~member admins in
    if List.exists (fun (_, h) -> h = Some member) rest then
      Some
        (Printf.sprintf
           "The signer set does not tie %s's admin key to them, so a re-invite \
            would still need their signature."
           (member_name c member))
    else if rest = [] then Some "No other admin is left to sign a re-invite."
    else None

  (* The address [member] was invited at: from this node's own invite ledger, else from the
     admission whose invite key their join used. *)
  let invited_email c (k : Fold.key_state) =
    Option.bind
      (Log.find (log c) k.admitted_by)
      (fun join ->
        let key = join.signed.envelope.author in
        let from_ledger =
          match Digestif_invite.Host_watch.load c.node.dir with
          | Error _ -> None
          | Ok ledger ->
              List.find_map
                (fun (r : Digestif_invite.Host_watch.record) ->
                  if r.invite_key = key then Some r.guest_email else None)
                ledger
        in
        match from_ledger with
        | Some e -> Some e
        | None ->
            List.find_map
              (fun (a, _) ->
                Option.bind (admission a) (fun x ->
                    if x.Admission.invite_key = key then Some x.guest.email
                    else None))
              (progressed (judge c) c))

  (* Whether [member] holds a key of the release signer set, which a re-invite does not change. *)
  let release_signer c member =
    let signers =
      match
        Digestif_update.State.load
          (Digestif_update.Schedule.state_path c.node.dir)
      with
      | Ok st -> st.trust.signers
      | Error _ -> Digestif_update.Trust_root.signers ()
    in
    let bound =
      List.map
        (fun (s : Approval.signer) -> (s.key, s.identity))
        (Fold.release_signers ())
      @ Fold.admin_bindings (Node.fold c.node)
    in
    let set = approval_signers ~bound signers in
    let holder = holders_for c set in
    List.exists (fun s -> holder s = Some member) set

  let reinvite c (k : Fold.key_state) =
    let admins = admins c in
    match self_identity c with
    | Some me
      when me <> k.key && k.revoked_by = None
           && List.exists (fun (_, h) -> h = Some me) admins ->
        let name = member_name c k.key in
        let to_ =
          match invited_email c k with
          | Some e -> Printf.sprintf "%s <%s>" name e
          | None -> name
        in
        [
          ( "reinvite",
            `Assoc
              ([
                 ("to", str to_);
                 ("release_signer", `Bool (release_signer c k.key));
               ]
              @ opt "problem" (reinvite_problem c ~member:k.key admins)) );
        ]
    | _ -> []

  let () = reinvite_fields := reinvite

  (* The Inbox item's title: what the approval asks, and to a promoted member their own request. *)
  let title c (a : A.row) =
    let member () =
      Option.fold ~none:"A member" ~some:(member_name c) a.request.member
    in
    match a.request.kind with
    | Invite -> (
        match admission a with
        | Some ({ replaces = Some _; _ } as x) -> "Re-invite " ^ x.guest.name
        | Some x -> "Invite " ^ x.guest.name
        | None -> "Invite a guest")
    | Promotion when a.request.member = self_identity c -> "Promote to Admin"
    | Promotion -> member () ^ " \xe2\x86\x92 admin"
    | Removal -> member () ^ " \xe2\x86\x92 member"
    | Replacement -> "Replace " ^ member_name c a.author ^ "'s key"

  let command (a : A.row) = "digestif-update approve " ^ a.hash

  (* The keys a set change adds and takes out, once its document says. *)
  let added (a : A.row) (p : Approval.progress) =
    match a.request.kind with
    | Replacement -> a.request.added_key
    | Promotion -> (
        match p.counted with
        | x :: _ when p.document <> None -> Some x.c_key
        | _ -> None)
    | _ -> None

  let removed (a : A.row) =
    match a.request.kind with
    | Removal | Replacement -> a.request.removed_key
    | _ -> None

  let to_json_by ~holder ~set c (a : A.row) (p : Approval.progress) :
      Yojson.Safe.t =
    let signer_of key =
      match List.find_opt (fun (s : Approval.signer) -> s.key = key) set with
      | Some s -> holder s
      | None when Some key = added a p -> (
          match p.counted with x :: _ -> Some x.c_author | [] -> None)
      | None -> None
    in
    let counted key =
      List.find_opt (fun (x : Approval.counted) -> x.c_key = key) p.counted
    in
    let unsigned = List.filter (fun k -> counted k = None) p.needed in
    (* The member whose key it adds signs first, so they lead while the document waits on them. *)
    let first =
      if p.document = None && p.state = Waiting then
        Option.to_list (first_author a)
      else []
    in
    let waiting_on =
      if p.state <> Waiting then []
      else
        List.fold_left
          (fun acc id -> if List.mem id acc then acc else acc @ [ id ])
          first
          (List.filter_map signer_of unsigned)
    in
    let created = unix a.request.created_at in
    let x = admission a in
    `Assoc
      ([
         ("id", str a.hash);
         ("kind", str (Approval.kind_to_string a.request.kind));
         ("state", str (Approval.state_to_string p.state));
         ("started_by", member_ref c a.author);
         ("created_at", str a.request.created_at);
         ("expires_at", str (Time_fmt.of_unix (Approval.expires_at created)));
       ]
      @ (match a.request.member with
        | Some m -> [ ("member", member_ref c m) ]
        | None -> [])
      @ (match x with
        | Some x -> (
            [
              ( "guest",
                str (Printf.sprintf "%s <%s>" x.guest.name x.guest.email) );
              ("role", str x.role);
              ("email_subject", str x.subject);
              ("email_body", str x.body);
            ]
            @
            match x.replaces with
            | Some r -> [ ("replaces", member_ref c r.identity) ]
            | None -> [])
        | None -> [])
      @ opt "added_key" (added a p)
      @ opt "removed_key" (removed a)
      @ [
          ("waiting_on", `List (List.map (member_ref c) waiting_on));
          ("signed_count", `Int (List.length p.counted));
          ( "needed_count",
            `Int
              (List.length p.needed
              + if p.first <> None || first <> [] then 1 else 0) );
          ( "signers",
            `List
              (List.map
                 (fun key ->
                   let x = counted key in
                   `Assoc
                     ([ ("key", str key) ]
                     @ (match signer_of key with
                       | Some id -> [ ("member", member_ref c id) ]
                       | None -> [])
                     @ [ ("signed", `Bool (x <> None)) ]
                     @
                     match x with
                     | Some x ->
                         [ ("signed_at", str (Time_fmt.of_unix x.c_at)) ]
                     | None -> []))
                 p.needed) );
        ]
      @ opt "document" (Option.map B64url.encode p.document)
      @ opt "item" a.item)

  let to_json c a p = to_json_by ~holder:(holders c) ~set:(current c) c a p

  (* ---- the index and what follows from it ---- *)

  (* DIG-101: the fold's reading of the keys when this index last opened what it could (Fold_keys);
     its own key, since Approvals.sync also runs without the Inbox's pass. *)
  let k_fold = "ui_approvals_fold_keys"

  let index_now c =
    match encryption c with
    | None -> ()
    | Some enc ->
        let l = log c in
        let priv = Digestif_mail.Seal.opener_of enc in
        (* DIG-101: an approval or an answer signed by a key the fold did not know yet was kept as
           unreadable; opened again once that key's reading changes, as on a node that had the
           admission first. Only what a changed key signed is opened again (DIG-236). *)
        let change, fold_state = Fold_keys.change l ~config:k_fold c.fold in
        if change <> Unchanged then (
          A.forget_unread ?authors:(Fold_keys.authors change) l;
          Log.set_config l k_fold fold_state);
        let each kind f =
          let pass = A.unindexed l kind in
          List.iter
            (fun hash ->
              match Log.find l hash with
              | Some r when r.signed.body <> None || r.retracted_by <> None ->
                  let body =
                    if r.retracted_by = None then r.signed.body else None
                  in
                  f r (identity_of c r.signed.envelope.author) body
              | _ -> ())
            pass.hashes;
          Store.Index_mark.settle l pass
        in
        each (K.to_string K.Approval) (fun r author body ->
            A.put l ~hash:r.hash
              (match (author, body) with
              | Some author, Some b -> (
                  match Item.to_of b with
                  | Some (Members readers) ->
                      Option.bind (Item.open_sealed ~priv b) (fun j ->
                          Result.to_option (Approval.request_of_json j))
                      |> Option.map (fun req ->
                          ( author,
                            List.sort_uniq compare (author :: readers),
                            req ))
                  | _ -> None)
              | _ -> None));
        each (K.to_string K.Approval_answer) (fun r author body ->
            let at = unix r.signed.envelope.created_at in
            A.put_answer l ~hash:r.hash ~at
              (match (author, body) with
              | Some author, Some b -> (
                  (* codegen-lint-ignore: the approval_answer body's field name, not an item subject or envelope kind *)
                  match string_field "approval" (Some b) with
                  | Some approval ->
                      Option.bind (Item.open_sealed ~priv b) (fun j ->
                          Result.to_option (Approval.reply_of_json j))
                      |> Option.map (fun reply ->
                          ( approval,
                            author,
                            List.mem r.signed.envelope.author
                              (Node.own_keys c.node),
                            reply ))
                  | None -> None)
              | _ -> None))

  (* This reader's Inbox item for a waiting approval, filed once, and settled once they
     answered it or it ended. *)
  let file_item c (a : A.row) (p : Approval.progress) =
    let me = self_identity c in
    match (a.item, me) with
    | None, Some me when p.state = Waiting && List.mem me a.readers -> (
        match
          Inbox.raise_item c
            {
              kind = Gen.Item_kind.(to_string Notice);
              subject = Some (Subject.to_string Subject.Approval);
              voice = Gen.Voice.(to_string Node);
              title = title c a;
              detail = command a;
              about = Some a.hash;
              quote = None;
              options = [];
              default = None;
              deadline = None;
              adopted = None;
              link = None;
              credit = None;
              ideas = [];
            }
        with
        | Ok id -> A.set_item (log c) a.hash id
        | Error _ -> ())
    | Some id, Some me ->
        let mine =
          List.exists
            (fun (hash, author, _, reply, _) ->
              author = me
              && (reply = Approval.Decline
                 || List.exists
                      (fun (x : Approval.counted) -> x.c_hash = hash)
                      p.counted))
            (A.answers (log c) a.hash)
        in
        if mine then
          I.settle (log c) ~read:true id
            ~why:Gen.Item_done.(to_string Answered)
            ~at:(Time_fmt.of_unix c.now)
        else if p.state <> Waiting then
          I.settle (log c) id
            ~why:Gen.Item_done.(to_string Closed)
            ~at:(Time_fmt.of_unix c.now)
    | _ -> ()

  (* What a signed approval does, once, on the node it belongs to: an invite on the starting
     admin's node, which made the invite key (Invite_effect); a set change on the node that
     recorded the last signature, which posts the signer_set to the circle (Signer_set_effect).
     An effect that answers an error runs again on the next pass. *)
  let take_effect c (a : A.row) (p : Approval.progress) =
    match (a.effected_at, Approval.signed_of ~id:a.hash a.request p) with
    | None, Some signed -> (
        let recorded_here =
          List.exists
            (fun (hash, _, own, _, _) -> own && Some hash = p.last)
            (A.answers (log c) a.hash)
        in
        let done_ () =
          A.set_effected (log c) a.hash ~at:(Time_fmt.of_unix c.now)
        in
        if signed.kind = Invite then (
          if self_identity c = Some a.author then
            match Invite_effect.on_signed c.node signed with
            | Ok () -> done_ ()
            | Error _ -> ())
        else if recorded_here then
          match Signer_set_effect.on_signed c.node signed with
          | Ok () -> done_ ()
          | Error _ -> ())
    | _ -> ()

  (* An approval that ended has nothing left to do on this node once its item is settled, which the
     pass that ended it did, and its effect taken: only a signed one whose effect this node owes
     and has not taken yet is read again (DIG-220). *)
  let open_ c (a : A.row) =
    match a.ended with
    | None -> true
    | Some (Signed, _, _) when a.effected_at = None -> (
        match a.request.kind with
        | Invite -> self_identity c = Some a.author
        | Promotion | Removal | Replacement ->
            List.exists
              (fun (_, _, own, _, _) -> own)
              (A.answers (log c) a.hash))
    | Some _ -> false

  (* Every open approval's end recorded, its Inbox item filed or settled, and its effect taken: work
     that grows with the approvals still open and whose effects read the keystore and write the log,
     so it is the run loop's (keep_up, after every sync) and a write's, never a GET's (catch_up). A
     page reads each approval's progress as it folds now, and its item settles on the next of those
     passes (DIG-374, DIG-375). *)
  let settle_open c =
    let j = judge c in
    List.iter
      (fun (a : A.row) ->
        let p = progress_by j c a in
        (match (a.ended, p.ended_at) with
        | None, Some at when p.state <> Waiting ->
            A.set_ended (log c) a.hash ~state:p.state ~at ~needed:p.needed
        | _ -> ());
        file_item c a p;
        take_effect c a p)
      (List.filter (open_ c) (A.unsettled (log c)))

  let sync_now c =
    index_now c;
    settle_open c

  let sync c = catch_up c (fun () -> sync_now c)
  let found c id = Option.map (fun a -> (a, progress c a)) (A.find (log c) id)

  let answer_with ?(status = 200) c id =
    with_found (found c id) (fun (a, p) -> ok ~status (to_json c a p))

  (* The approval on its Inbox item (GET /items/:id). *)
  let of_item c (r : I.row) =
    if r.item.subject <> Some (Subject.to_string Subject.Approval) then None
    else
      Option.map (fun a -> to_json c a (progress c a)) (A.by_item (log c) r.id)

  (* ---- the operations ---- *)

  let states =
    List.map Gen.Circle_approval_state.to_string Gen.Circle_approval_state.all

  (* GET /approvals: newest first, in any of the states named. *)
  let list c query =
    sync c;
    let wanted =
      List.filter_map
        (fun (k, v) -> if k = "state" && v <> "" then Some v else None)
        query
    in
    match List.find_opt (fun s -> not (List.mem s states)) wanted with
    | Some _ -> invalid ~field:"state" "state" "Unknown state."
    | None -> (
        match List.assoc_opt "limit" query with
        | Some v
          when match int_of_string_opt v with
               | Some n -> n < 1 || n > 50
               | None -> true ->
            invalid ~field:"limit" "limit" "limit is between 1 and 50."
        | v ->
            let limit =
              Option.value (Option.bind v int_of_string_opt) ~default:50
            in
            (* DIG-220: every approval folded once, the page cut to [limit] before any is written
               out, and the holders and the set read once for the whole page. *)
            let j = judge c in
            let all = progressed j c in
            let holder = holders_of c all in
            all
            |> List.filter (fun (_, (p : Approval.progress)) ->
                wanted = []
                || List.mem (Approval.state_to_string p.state) wanted)
            |> List.filteri (fun i _ -> i < limit)
            |> List.map (fun (a, p) -> to_json_by ~holder ~set:j.set c a p)
            |> fun l -> ok (`List l))

  (* "Priya Raman <priya@raman.dev>": the name and the address. *)
  let parse_to s =
    let s = String.trim s in
    match (String.rindex_opt s '<', String.length s) with
    | Some i, n when n > 0 && s.[n - 1] = '>' ->
        let name = String.trim (String.sub s 0 i)
        and email = String.trim (String.sub s (i + 1) (n - i - 2)) in
        if name <> "" && String.contains email '@' then Some (name, email)
        else None
    | _ -> None

  let ( let+ ) r f = match r with Error resp -> resp | Ok v -> f v

  let need name b =
    match string_field name b with
    | Some v when String.trim v <> "" -> Ok v
    | _ -> Error (invalid ~field:name "missing" ("Give " ^ name ^ "."))

  (* What the form asks for: the request and its readers beyond the admins. *)
  (* On a re-invite, what the admission says of the identity it replaces. *)
  let replacement_of c ~me body =
    match string_field "replaces" body with
    | None -> Ok None
    | Some member
      when member = me
           || not
                (List.exists
                   (fun (k : Fold.key_state) ->
                     k.key = member && k.revoked_by = None)
                   (identities c)) ->
        Error
          (invalid ~field:"replaces" "replaces"
             "Re-invite another member of the circle.")
    | Some member ->
        Result.map
          (fun (after_seq, mail_read) ->
            Some { Approval.identity = member; after_seq; mail_read })
          (Result.map_error
             (invalid ~field:"replaces" "replaces")
             (Node.revoke_cutoffs c.node ~target:member))

  let request_of c ~me ~admins ~at body =
    let set = current c in
    match
      string_field "kind" body |> Fun.flip Option.bind Approval.kind_of_string
    with
    | None -> Error (invalid ~field:"kind" "kind" "Unknown kind.")
    | Some Invite ->
        let* to_ = need "to" body in
        let* name, email =
          Option.to_result (parse_to to_)
            ~none:
              (invalid ~field:"to" "to"
                 "Write the name and the address, Priya Raman \
                  <priya@raman.dev>.")
        in
        let role = Option.value (string_field "role" body) ~default:"member" in
        let* () =
          if List.mem role Admission.roles then Ok ()
          else Error (invalid ~field:"role" "role" "Unknown role.")
        in
        let* subject = need "email_subject" body in
        let* email_body = need "email_body" body in
        let* () =
          Result.map_error
            (invalid ~field:"email_body" "marks")
            (Digestif_invite.Invite_email.check_marks email_body)
        in
        let* replaces = replacement_of c ~me body in
        (* The invite key's secret half goes into the keystore, where the invite's effect reads it
           once the dinner is written. *)
        let* invite_key =
          Result.map_error (invalid "not_kept")
            (Admission.new_invite_key c.node)
        in
        let document =
          Admission.document
            {
              circle = c.fold.root;
              created_at = at;
              guest = { Digestif_invite.Dinner.name; email };
              role;
              invite_key;
              subject;
              body = email_body;
              replaces;
            }
        in
        Ok
          ( {
              Approval.kind = Invite;
              created_at = at;
              member = None;
              document = Some document;
              removed_key = None;
              added_key = None;
            },
            [] )
    | Some Promotion ->
        let* member = need "member" body in
        if
          not
            (List.exists
               (fun (k : Fold.key_state) ->
                 k.key = member && k.revoked_by = None)
               (identities c))
        then
          Error (invalid ~field:"member" "member" "Not a member of the circle.")
        else if List.mem member admins then
          Error (invalid ~field:"member" "admin" "Already an admin.")
        else
          Ok
            ( {
                Approval.kind = Promotion;
                created_at = at;
                member = Some member;
                document = None;
                removed_key = None;
                added_key = None;
              },
              [ member ] )
    | Some Removal -> (
        let* member = need "member" body in
        let holder = holders c in
        match List.find_opt (fun s -> holder s = Some member) set with
        | None -> Error (invalid ~field:"member" "not_admin" "Not an admin.")
        | Some _ when List.length set < 3 ->
            Error (invalid "too_few" "A signer set keeps at least two keys.")
        | Some s ->
            let kept = Signed_document.held (keys_of set) in
            Ok
              ( {
                  Approval.kind = Removal;
                  created_at = at;
                  member = Some member;
                  document =
                    Some
                      (Approval.signers_document ~created_at:at
                         (List.filter
                            (fun (x : Approval.signer) ->
                              x.key <> s.key && List.mem x.key kept)
                            set));
                  removed_key = Some s.key;
                  added_key = None;
                },
                [] ))
    | Some Replacement -> (
        let* removed = need "removed_key" body in
        let* added = need "added_key" body in
        let holder = holders c in
        match
          ( List.find_opt (fun (s : Approval.signer) -> s.key = removed) set,
            Keys.parse_ed25519 added )
        with
        | Some s, Ok added
          when holder s = Some me && not (List.mem added (keys_of set)) ->
            Ok
              ( {
                  Approval.kind = Replacement;
                  created_at = at;
                  member = Some me;
                  document = None;
                  removed_key = Some removed;
                  added_key = Some added;
                },
                [] )
        | Some _, Ok _ ->
            Error
              (invalid "not_yours"
                 "Only the admin whose key it is replaces it, with a key not \
                  in the set.")
        | None, _ ->
            Error
              (invalid ~field:"removed_key" "removed_key"
                 "Not a key of the signer set.")
        | _, Error _ ->
            Error (invalid ~field:"added_key" "added_key" "Not an ed25519 key.")
        )

  (* POST /approvals: an admin starts one, sealed to every admin and to a promoted member. *)
  let create c body =
    match (self_identity c, encryption c) with
    | None, _ | _, None ->
        invalid "not_joined" "This node has not joined a circle yet."
    | Some me, Some _ -> (
        let admins = admins c in
        if not (List.exists (fun (_, h) -> h = Some me) admins) then
          invalid "not_admin" "Only an admin starts an approval."
        else
          let member =
            match string_field "kind" body with
            | Some "invite" -> string_field "replaces" body
            | _ -> None
          in
          let blocked =
            Option.bind member (fun member -> reinvite_problem c ~member admins)
          in
          (* A re-invite is asked of, and read by, every admin but the one it replaces. *)
          (* Nor is anything asked of the holder of a lost key (docs/releases.md, A lost release
             key): there is nothing they can sign with it. *)
          let admins =
            Option.fold ~none:admins
              ~some:(fun member -> others ~member admins)
              member
            |> List.filter (fun ((s : Approval.signer), _) ->
                not (Signed_document.is_lost s.key))
          in
          match List.find_opt (fun (_, h) -> h = None) admins with
          | Some ((s : Approval.signer), _) ->
              invalid "unknown_admin"
                (Printf.sprintf
                   "No member of the circle is known to hold %s's release key."
                   s.name)
          | None when blocked <> None ->
              invalid ~field:"replaces" "replaces" (Option.get blocked)
          | None -> (
              let admin_ids = List.filter_map snd admins in
              let at = Time_fmt.of_unix c.now in
              let+ req, more = request_of c ~me ~admins:admin_ids ~at body in
              match
                Digestif_update.Signer_halt.refusal ~halted:(halted c) req.kind
              with
              | Some why -> errors 409 "halted" why
              | None -> (
                  let readers =
                    List.sort_uniq compare (me :: (admin_ids @ more))
                  in
                  match Inbox.keys_for c readers with
                  | Error e -> Inbox.no_card c e
                  | Ok keys -> (
                      let wire =
                        `Assoc
                          [
                            ("to", `List (List.map str readers));
                            ( "sealed",
                              Item.seal ~keys (Approval.request_to_json req) );
                          ]
                      in
                      match sign c ~kind:(K.to_string K.Approval) wire with
                      | Error e -> invalid "not_signed" e
                      | Ok hash ->
                          sync c;
                          answer_with ~status:201 c hash))))

  (* A promotion of [member] this node files itself, as Promote to Admin would: what the starting
     admin's node does once an admin invitee's join folds (Invite_effect, ISS-87808). Answers the
     approval's id. *)
  let file_promotion c ~member =
    let r =
      create c
        (Some (`Assoc [ ("kind", str "promotion"); ("member", str member) ]))
    in
    match (r.status, r.body) with
    | 201, Some j -> Ok (string_of "id" j)
    | _, Some (`List (e :: _)) -> Error (string_of "message" e)
    | _ -> Error "the promotion was not filed"

  (* An answer sealed to the approval's readers. *)
  let write_answer c (a : A.row) reply =
    match Inbox.keys_for c a.readers with
    | Error e -> Inbox.no_card c e
    | Ok keys -> (
        match
          sign c
            ~kind:(K.to_string K.Approval_answer)
            (`Assoc
               [
                 (* codegen-lint-ignore: the approval_answer body's field name, not an item subject or envelope kind *)
                 ("approval", str a.hash);
                 ("sealed", Item.seal ~keys (Approval.reply_to_json reply));
               ])
        with
        | Error e -> invalid "not_signed" e
        | Ok _ ->
            sync c;
            answer_with c a.hash)

  let open_answerable c id f =
    sync c;
    with_found (found c id) (fun (a, p) ->
        if p.state <> Waiting then invalid "ended" "This approval has ended."
        else if not (List.exists (fun r -> Some r = self_identity c) a.readers)
        then invalid "not_reader" "This approval is not addressed to you."
        else f a p)

  (* POST /approvals/:id/declines: a decline ends it; it needs no release key. *)
  let decline c id =
    open_answerable c id (fun a _ -> write_answer c a Approval.Decline)

  (* POST /approvals/:id/signatures: the signature digestif-update approve made. The node takes a
     signature, never a key, and records it only when it is one the approval needs and verifies. *)
  let sign c id body =
    open_answerable c id (fun a p ->
        let+ key = need "key" body in
        let+ signature = need "signature" body in
        let+ completes =
          match string_field "document" body with
          | None -> Ok None
          | Some d -> (
              match B64url.decode d with
              | Ok b -> Ok (Some b)
              | Error _ ->
                  Error (invalid ~field:"document" "document" "Not base64url."))
        in
        let kind = a.request.kind in
        let refuse_unverified document =
          if Approval.verifies ~kind ~document ~key ~signature then Ok ()
          else
            Error
              (invalid ~field:"signature" "not_verified"
                 "The signature does not verify over this approval's document.")
        in
        match p.document with
        | None -> (
            let waiting =
              "Waiting on "
              ^ Option.fold ~none:"the new key" ~some:(member_name c)
                  (first_author a)
              ^ "."
            in
            match completes with
            | _ when first_author a <> self_identity c ->
                invalid "first" waiting
            | None -> invalid ~field:"document" "first" waiting
            | Some doc -> (
                match
                  Approval.check_set_change ~kind ~current:(current c)
                    ?removed:a.request.removed_key ?added:a.request.added_key
                    doc
                with
                | Error e -> invalid ~field:"document" "document" e
                | Ok (Some k) when k = key ->
                    let+ () = refuse_unverified doc in
                    write_answer c a
                      (Approval.Signature
                         { key; signature; completes = Some doc })
                | Ok _ -> invalid ~field:"key" "first" waiting))
        | Some doc ->
            if not (List.mem key p.needed) then
              invalid ~field:"key" "not_needed"
                "This approval does not need that key."
            else if
              List.exists
                (fun (x : Approval.counted) -> x.c_key = key)
                p.counted
            then invalid ~field:"key" "signed" "That key has signed already."
            else
              let+ () = refuse_unverified doc in
              write_answer c a
                (Approval.Signature { key; signature; completes = None }))

  let () =
    Inbox.approval_of := of_item;
    Inbox.sync_approvals := sync_now
end

(* Member review (docs/protocol.md, Member review; docs/design.md, Member review; DES-376): a member
   with no note on three whole UTC days in a row is in review. It is worked out on read from the
   notes, the join and the newest honoured Keep this node holds, with no stored flag and no message
   that opens it, and shown to the admins and the member alone. The admin's Inbox item asking Keep
   or Remove, and the member's own notice, are raised and closed by the node's upkeep after each
   sync and on its own pass (upkeep), never on a read. *)
module Review = struct
  module I = Store.Items
  module R = Member_review

  (* The signer set Review judges by, each key with the identity it is bound to, as the fold holds
     it (docs/protocol.md, Member review): the set at [at], or the one the fold ends on. A test sets
     its own. *)
  let bindings_at =
    ref (fun c ~at ->
        match at with
        | Some at -> Fold.admin_bindings_at c.fold ~at
        | None -> Fold.admin_bindings c.fold)

  let bound_identities l = List.sort_uniq compare (List.filter_map snd l)

  (* The identities of the admins now: those a key of the signer set the fold ends on is bound to,
     whom a Keep is sealed and forwarded to. A key bound to nobody names nobody. *)
  let admin_identities c = bound_identities (!bindings_at c ~at:None)

  type honoured = {
    keep : R.keep;
    kept_at : float;
    by_identity : string;  (** the identity the keeping device belongs to *)
    readers : string list;  (** every identity a copy of it was sealed to *)
  }

  (* Who a Keep's [by] belongs to, when only such a Keep is honoured (Member_review.honoured_by): an
     admitted device of an identity bound to a key of the signer set the fold held at the Keep's
     created_at, other than the member kept. This node's own device counts as its member's before
     the fold has admitted it. *)
  let honoured_by c (k : R.keep) =
    let seated _ ~at id =
      List.mem id (bound_identities (!bindings_at c ~at:(Some at)))
    in
    match R.honoured_by ~seated c.fold k with
    | Some id -> Some id
    | None -> (
        match (Fold.find c.fold k.by, self_identity c) with
        | None, Some me
          when R.verifies k
               && List.mem k.by (Node.own_keys c.node)
               && me <> k.member
               && seated () ~at:k.created_at me ->
            Some me
        | _ -> None)

  (* Every honoured Keep this node can open, one per id however many copies arrived. *)
  let keeps c =
    match encryption c with
    | None -> []
    | Some enc ->
        let by_id = Hashtbl.create 8 in
        List.iter
          (fun (r : Log.row) ->
            match r.signed.body with
            | Some b when r.retracted_by = None -> (
                let to_ =
                  match Item.to_of b with Some (Members l) -> l | _ -> []
                in
                match
                  Option.bind
                    (Item.open_sealed
                       ~priv:(Digestif_mail.Seal.opener_of enc)
                       b)
                    R.of_json
                with
                | None -> ()
                | Some k -> (
                    let id = R.id k in
                    match Hashtbl.find_opt by_id id with
                    | Some h ->
                        Hashtbl.replace by_id id
                          {
                            h with
                            readers = List.sort_uniq compare (to_ @ h.readers);
                          }
                    | None -> (
                        match honoured_by c k with
                        | Some by_identity ->
                            Hashtbl.replace by_id id
                              {
                                keep = k;
                                kept_at = unix k.created_at;
                                by_identity;
                                readers = List.sort_uniq compare to_;
                              }
                        | None -> ())))
            | _ -> ())
          (Log.of_kind (log c) (K.to_string K.Keep));
        Hashtbl.fold (fun _ h acc -> h :: acc) by_id []

  let newest_keep keeps member =
    List.fold_left
      (fun acc h ->
        if h.keep.member <> member then acc
        else
          match acc with
          | Some a when a.kept_at >= h.kept_at -> acc
          | _ -> Some h)
      None keeps

  (* What one request needs to work out every member's review, read once. *)
  type view = {
    admins : string list;
    keeps : honoured list;
    me : string option;
  }

  let view_of c =
    let admins = admin_identities c in
    { admins; keeps = keeps c; me = self_identity c }

  (* One view per request: a Members page works out every row's review from it. A write that adds
     a Keep forgets it. *)
  let cache : (Fold.t * float * view) option ref = ref None

  let view c =
    match !cache with
    | Some (f, now, v) when f == c.fold && now = c.now -> v
    | _ ->
        let v = view_of c in
        cache := Some (c.fold, c.now, v);
        v

  let forget () = cache := None

  (* Whether this node's member sees [member]'s review: an admin sees every member's, and a member
     their own. *)
  let sees v member =
    match v.me with
    | Some me -> me = member || List.mem me v.admins
    | None -> false

  type state = {
    opens : float;  (** when the review opens, or opened *)
    anchor : float;
        (** the latest of the newest note, the newest Keep and the join *)
    in_review : bool;
    keep : honoured option;  (** the newest honoured Keep *)
  }

  let note_of heard (k : Fold.key_state) =
    Option.bind (Hashtbl.find_opt heard k.key) (fun (h : heard) ->
        Option.bind h.note_at Time_fmt.to_unix)

  let state c v ~note (k : Fold.key_state) =
    let keep = newest_keep v.keeps k.key in
    let join = Option.bind (envelope_time c k.admitted_by) Time_fmt.to_unix in
    match R.anchor ~note ~keep:(Option.map (fun h -> h.kept_at) keep) ~join with
    | None -> None
    | Some anchor ->
        Some
          {
            opens = R.opens_at ~anchor;
            anchor;
            in_review = k.revoked_by = None && R.in_review ~now:c.now ~anchor;
            keep;
          }

  (* The newest review outcome: the newest honoured Keep, or the revoke that removed the member
     when another identity signed it, whichever is newer. *)
  let outcome c (st : state option) (k : Fold.key_state) =
    let kept =
      Option.bind st (fun st ->
          Option.map
            (fun h -> ("kept", h.by_identity, h.keep.created_at))
            st.keep)
    in
    let revoked =
      Option.bind k.revoked_by (fun h ->
          match Log.find (log c) h with
          | Some r -> (
              match identity_of c r.signed.envelope.author with
              | Some by when by <> k.key ->
                  Some ("revoked", by, r.signed.envelope.created_at)
              | _ -> None)
          | None -> None)
    in
    match (kept, revoked) with
    | Some (_, _, a), Some (_, _, b) ->
        if unix b >= unix a then revoked else kept
    | Some _, None -> kept
    | None, r -> r

  let fields c heard (k : Fold.key_state) =
    let v = view c in
    if not (sees v k.key) then []
    else
      let st = state c v ~note:(note_of heard k) k in
      (match st with
        | Some st when st.in_review ->
            [ ("in_review_since", str (Time_fmt.of_unix st.opens)) ]
        | _ -> [])
      @
      match outcome c st k with
      | Some (o, by, at) ->
          [
            ( "review",
              `Assoc
                [ ("outcome", str o); ("by", member_ref c by); ("at", str at) ]
            );
          ]
      | None -> []

  let () = review_fields := fields

  (* ---- upkeep: the admin's item and the member's notice ---- *)

  let subject = Subject.to_string Subject.Review
  let k_item member = "member_review_item:" ^ member

  (* The Inbox item this node raised for [member]'s current review, and when that review opened. *)
  let stored c member =
    match Log.get_config (log c) (k_item member) with
    | None -> None
    | Some s -> (
        match String.index_opt s ' ' with
        | Some i -> (
            let id = String.sub s 0 i in
            match
              float_of_string_opt
                (String.sub s (i + 1) (String.length s - i - 1))
            with
            | Some opens -> Some (id, opens)
            | None -> None)
        | None -> None)

  let store c member ~id ~opens =
    Log.set_config (log c) (k_item member) (Printf.sprintf "%s %.0f" id opens)

  let months =
    [|
      "Jan";
      "Feb";
      "Mar";
      "Apr";
      "May";
      "Jun";
      "Jul";
      "Aug";
      "Sep";
      "Oct";
      "Nov";
      "Dec";
    |]

  let day t =
    let g = Unix.localtime t in
    Printf.sprintf "%s %d" months.(g.tm_mon) g.tm_mday

  let plural n = if n = 1 then "1 day" else Printf.sprintf "%d days" n

  (* What the item or the notice says while the review is open: the days with no note, counted from
     Last note or the newest Keep, and when the member was told. *)
  let words c ~me (k : Fold.key_state) (st : state) =
    let days = plural (R.days_without ~now:c.now ~anchor:st.anchor) in
    if k.key = me then
      ( "Your membership is in review",
        Printf.sprintf
          "You have sent no note in %s, so every admin is asked to keep or \
           remove you. A note from you ends the review."
          days )
    else
      let name = fst (names c k.key) in
      ( Printf.sprintf "%s has sent no note in %s" name days,
        Printf.sprintf
          "%s has sent no note in %s and was told on %s that their membership \
           is in review. Keep them, or remove them with: digestif-update \
           remove %s"
          name days (day st.opens) k.key )

  let raise_ c ~me k st =
    let title, detail = words c ~me k st in
    Inbox.raise_item c
      {
        kind = Gen.Item_kind.(to_string Notice);
        subject = Some subject;
        voice = Gen.Voice.(to_string Node);
        title;
        detail;
        about = Some k.key;
        quote = None;
        options = [];
        default = None;
        deadline = None;
        adopted = None;
        link = None;
        credit = None;
        ideas = [];
      }

  (* An item whose review ended: the member's own notice reads Kept when a Keep ended it, and both
     settle, their cause gone. *)
  let close c ~me (k : Fold.key_state) ~id ~opens (st : state option) =
    let at = Time_fmt.of_unix c.now in
    (if k.key = me then
       match st with
       | Some { keep = Some h; _ } when h.kept_at >= opens ->
           I.revise (log c) id
             ~title:
               (Printf.sprintf "Kept by %s \xc2\xb7 %s"
                  (fst (names c h.by_identity))
                  (day h.kept_at))
             ~detail:"" ~fresh:false
       | _ -> ());
    I.settle (log c) id ~why:Gen.Item_done.(to_string Resolved) ~at;
    Log.unset_config (log c) (k_item k.key)

  (* One member's item or notice brought up to their review: raised while it is open, its day count
     kept current, and settled once it is not, or once a new review opened in its place. *)
  let keep_item c v ~me heard (k : Fold.key_state) =
    let st = state c v ~note:(note_of heard k) k in
    let wanted =
      match st with
      | Some st when st.in_review && (k.key = me || List.mem me v.admins) ->
          Some st
      | _ -> None
    in
    match (wanted, stored c k.key) with
    | Some st, Some (id, opens) when opens = st.opens ->
        let title, detail = words c ~me k st in
        let now = I.find (log c) ~now:c.now id in
        if
          Option.fold ~none:false
            ~some:(fun (r : I.row) ->
              r.done_ = None
              && (r.item.title <> title || r.item.detail <> detail))
            now
        then I.revise (log c) id ~title ~detail ~fresh:false
    | Some st, old -> (
        Option.iter (fun (id, opens) -> close c ~me k ~id ~opens None) old;
        match raise_ c ~me k st with
        | Ok id -> store c k.key ~id ~opens:st.opens
        | Error e ->
            Printf.eprintf "%s review: the item for %s: %s\n" (Time_fmt.now ())
              k.key e)
    | None, Some (id, opens) -> close c ~me k ~id ~opens st
    | None, None -> ()

  (* A member another identity revoked finds it in their own Inbox: one notice, raised once by their
     node's upkeep when it reads the revoke and never settled, naming who removed them. *)
  let k_removed me = "member_review_removed:" ^ me

  let removed_words ~by ~circle ~at =
    ( Printf.sprintf "%s removed you from %s" by circle,
      Printf.sprintf
        "%s revoked your membership on %s. Your node sends no more notes and \
         keeps what it read. You return only by a new invite from the admins."
        by (day at) )

  let removed c v ~me heard (k : Fold.key_state) =
    if k.key = me && Log.get_config (log c) (k_removed me) = None then
      match outcome c (state c v ~note:(note_of heard k) k) k with
      | Some ("revoked", by, at) -> (
          let circle =
            match Digestif_invite.Approved_invite.circle_label c.node with
            | "" -> "the circle"
            | l -> l
          in
          let title, detail =
            removed_words ~by:(fst (names c by)) ~circle ~at:(unix at)
          in
          match
            Inbox.raise_item c
              {
                kind = Gen.Item_kind.(to_string Notice);
                subject = Some subject;
                voice = Gen.Voice.(to_string Node);
                title;
                detail;
                about = Some me;
                quote = None;
                options = [];
                default = None;
                deadline = None;
                adopted = None;
                link = None;
                credit = None;
                ideas = [];
              }
          with
          | Ok id -> Log.set_config (log c) (k_removed me) id
          | Error e ->
              Printf.eprintf "%s review: the removed notice: %s\n"
                (Time_fmt.now ()) e)
      | _ -> ()

  (* An admin promoted after a Keep holds no copy of it: every admin's node posts each Keep still in
     force, its plaintext unchanged, sealed to each admin no copy it holds was sealed to and to its
     own member, so this node reads its own copy and forwards it once. *)
  let forward c v ~me heard =
    if List.mem me v.admins then
      List.iter
        (fun (h : honoured) ->
          let note =
            Option.bind (Fold.find c.fold h.keep.member) (fun k ->
                note_of heard k)
          in
          let newest =
            match newest_keep v.keeps h.keep.member with
            | Some (n : honoured) -> R.id n.keep = R.id h.keep
            | None -> false
          in
          if newest && R.in_force ~now:c.now ~kept_at:h.kept_at ~note then
            List.iter
              (fun admin ->
                if not (List.mem admin h.readers) then
                  let to_ = List.sort_uniq compare [ admin; me ] in
                  match Inbox.keys_for c to_ with
                  | Error _ -> ()
                  | Ok keys -> (
                      match
                        sign c ~kind:(K.to_string K.Keep)
                          (`Assoc
                             [
                               Item.to_field (Members to_);
                               ("sealed", Item.seal ~keys (R.to_json h.keep));
                             ])
                      with
                      | Ok _ -> ()
                      | Error e ->
                          Printf.eprintf "%s review: forwarding a Keep: %s\n"
                            (Time_fmt.now ()) e))
              v.admins)
        v.keeps

  (* The node's upkeep, after each sync, after a write and on its own pass: every member's item or
     notice raised or closed, and every Keep in force forwarded to an admin who holds no copy. *)
  let upkeep_now c =
    match self_identity c with
    | None -> ()
    | Some me ->
        forget ();
        let v = view_of c in
        let ids = identities c in
        let heard = heard c ids in
        List.iter
          (fun k ->
            keep_item c v ~me heard k;
            removed c v ~me heard k)
          ids;
        forward c v ~me heard

  let upkeep c = catch_up c (fun () -> upkeep_now c)

  (* ---- Keep ---- *)

  (* POST /members/:identity/keep: an admin keeps a member in review, with one signed Keep sealed to
     every admin and the member. It ends the review on every node that honours it and restarts the
     count from its day. *)
  let keep c id =
    with_found (find_identity c id) (fun k ->
        let v = view_of c in
        match v.me with
        | None -> invalid "not_joined" "This node has not joined a circle yet."
        | Some me when not (List.mem me v.admins) ->
            invalid "not_admin" "Only an admin keeps a member."
        | Some me when me = k.key ->
            invalid "self" "Another admin keeps you; your own Keep is ignored."
        | Some _ when k.revoked_by <> None ->
            invalid "revoked" "This member was removed."
        | Some me -> (
            let heard = heard c [ k ] in
            match state c v ~note:(note_of heard k) k with
            | Some { in_review = true; _ } -> (
                let readers =
                  List.sort_uniq compare ((me :: v.admins) @ [ k.key ])
                in
                match (Inbox.keys_for c readers, Node.device_key c.node) with
                | Error e, _ -> Inbox.no_card c e
                | _, Error e -> invalid "not_signed" e
                | Ok keys, Ok device -> (
                    let keep =
                      R.make ~device ~member:k.key
                        ~created_at:(Time_fmt.of_unix c.now)
                    in
                    match
                      sign c ~created_at:keep.created_at
                        ~kind:(K.to_string K.Keep)
                        (`Assoc
                           [
                             Item.to_field (Members readers);
                             ("sealed", Item.seal ~keys (R.to_json keep));
                           ])
                    with
                    | Error e -> invalid "not_signed" e
                    | Ok _ ->
                        forget ();
                        ok ~status:201 (member_json c k)))
            | _ -> invalid "not_in_review" "Only a member in review is kept."))
end

(* Remove (docs/protocol.md, revoke; docs/design.md, Member review; DES-376): an admin removes a
   member with a revoke signed by their admin key, which this node never holds. digestif-update
   remove asks for the revoke's claim (a draft: target, by and the cutoffs this log holds, after
   reading every relay), signs it with the admin key, and hands back the signature; this node checks
   it and posts the revoke with its own device key, a device of the identity the admin key is bound
   to. Both refuse what the fold would not count, so no revoke is sent that the relay refuses. *)
module Removal = struct
  let ( let+ ) r f = match r with Error resp -> resp | Ok v -> f v

  let need name b =
    match string_field name b with
    | Some v when String.trim v <> "" -> Ok (String.trim v)
    | _ -> Error (invalid ~field:name "missing" ("Give " ^ name ^ "."))

  (* What the fold at [f] says of a revoke of [target] by the admin key [by], posted from this node:
     the rule of docs/protocol.md (revoke), checked before anything is signed or posted. *)
  let refusal c f ~by (target : Fold.key_state) =
    let name () = fst (names c target.key) in
    match self_identity c with
    | None ->
        Some (invalid "not_joined" "This node has not joined a circle yet.")
    | Some me when me = target.key ->
        Some
          (invalid "self"
             "An admin does not remove themselves; another admin removes you.")
    | Some me -> (
        if target.revoked_by <> None then
          Some (invalid "revoked" (name () ^ " was removed already."))
        else
          match Fold.admin_identity f by with
          | Error why ->
              Some
                (invalid ~field:"by" "not_admin"
                   ("This circle does not count a revoke by " ^ by ^ ": " ^ why
                  ^ "."))
          | Ok bound when bound <> me ->
              Some
                (invalid ~field:"by" "not_yours"
                   ("The admin key " ^ by
                  ^ " is bound to another member; run this on their node."))
          | Ok _ when Fold.seats f target.key ->
              Some
                (invalid "sitting_admin"
                   (name ()
                  ^ " still holds an admin key in the signer set. Take it out \
                     first: Remove as Admin on their member page, then every \
                     admin runs digestif-update approve <id>. Once that \
                     removal is signed, remove them."))
          | Ok _ -> None)

  let cutoffs_json after_seq mail_read =
    [
      ("after_seq", Cutoffs.after_seq_json after_seq);
      ("mail_read", Cutoffs.mail_read_json mail_read);
    ]

  (* POST /members/:identity/revocation_drafts: the claim an admin key signs to remove the member,
     its cutoffs read from this log once every relay is fetched. *)
  let draft c id body =
    with_found (find_identity c id) (fun target ->
        let+ by = need "by" body in
        !Phones.sync_first c.node;
        let f = Node.fold c.node in
        let target = Option.value (Fold.find f target.key) ~default:target in
        match refusal c f ~by target with
        | Some r -> r
        | None -> (
            match Node.revoke_cutoffs c.node ~target:target.key with
            | Error m -> invalid "not_admitted" m
            | Ok (after_seq, mail_read) ->
                ok ~status:201
                  (`Assoc
                     ([
                        ("target", str target.key);
                        ("by", str by);
                        ("member", member_json { c with fold = f } target);
                      ]
                     @ cutoffs_json after_seq mail_read))))

  (* POST /members/:identity/revocations: the signed revoke, posted with this node's device key. *)
  let revoke c id body =
    with_found (find_identity c id) (fun target ->
        let+ by = need "by" body in
        let+ signature = need "signature" body in
        let parsed =
          Bodies.parse_revoke
            (`Assoc
               ([
                  ("target", str target.key);
                  ("by", str by);
                  ("signature", str signature);
                ]
               @ List.filter_map
                   (fun k -> Option.map (fun v -> (k, v)) (field k body))
                   [ "after_seq"; "mail_read" ]))
        in
        match parsed with
        | Error m -> invalid "malformed" m
        | Ok r -> (
            let f = Node.fold c.node in
            let target =
              Option.value (Fold.find f target.key) ~default:target
            in
            match refusal c f ~by target with
            | Some resp -> resp
            | None -> (
                if not (Bodies.revoke_signature_valid r) then
                  invalid ~field:"signature" "not_verified"
                    "The signature does not verify over this revoke."
                else
                  match Fold.check_cutoff_keys (Fold.stopped_by f target) r with
                  | Error m -> invalid "malformed" m
                  | Ok () -> (
                      let revoke =
                        `Assoc
                          ([ ("target", str r.target); ("by", str r.by) ]
                          @ cutoffs_json r.after_seq r.mail_read
                          @ [ ("signature", str r.r_signature) ])
                      in
                      match
                        Node.write c.node ~kind:(K.to_string K.Revoke) revoke
                      with
                      | Error m -> invalid "not_signed" m
                      | Ok _ ->
                          c.on_write ();
                          let f = Node.fold c.node in
                          let target =
                            Option.value (Fold.find f target.key)
                              ~default:target
                          in
                          ok ~status:201
                            (member_json { c with fold = f } target)))))
end

(* The signer set that judges this circle's admissions as this node folded it (docs/protocol.md,
   signer_set): the circle's own admins when its root names them (Circle_admins), else the channel's
   release signer set in the node's update state, which every signer-set change on the circle or the channel advances
   (Circle_signer_set), each key with whether it is revoked, and whether the halt holds. A key is
   tied to a member where this node knows it: the identity the circle's fold binds it to
   (Fold.admin_bindings, docs/protocol.md, circle), else its own member, by this machine's
   signer.json. *)
module Signers = struct
  module U = Digestif_update

  let trust c =
    U.Circle_admins.trust ~state_path:(U.Schedule.state_path c.node.dir) c.node

  let get c =
    match trust c with
    | Error e -> errors 500 "signers_unread" e
    | Ok trust ->
        let own = U.Signer_halt.own_key () in
        let me = self_identity c in
        let bound = Fold.admin_bindings (Node.fold c.node) in
        ok
          (`Assoc
             [
               ( "signers",
                 `List
                   (List.map
                      (fun (s : U.Release.signer) ->
                        `Assoc
                          ([ ("key", str s.key); ("name", str s.name) ]
                          @ (match
                               ( Option.join (List.assoc_opt s.key bound),
                                 own,
                                 me )
                             with
                            | Some id, _, _ -> [ ("member", member_ref c id) ]
                            | None, Some k, Some id when k = s.key ->
                                [ ("member", member_ref c id) ]
                            | _ -> [])
                          @ [
                              ( "revoked",
                                `Bool (U.Policy.is_revoked trust s.key) );
                            ]))
                      trust.signers) );
               ("halted", `Bool (U.Signer_halt.revoked trust <> []));
             ])
end

(* DIG-225: GET /feed/threads/:key, one Feed thread read by its key, oldest first, whatever its age.
   The key is the Feed's (ui/src/lib/threads.ts, feedThreadKeys): a reply joins the thread of the
   message it answers; a run of Waiting for approval status notes joins the note its author's agent
   sends next, and until one goes out is a thread of its own keyed by the first of them; any other
   status note from the author ends the run. Only the author's own messages either side of the key
   decide that, so the walk reads the author's index from the key until the run's ends, never the
   circle's feed, and the replies by the reply_to index. *)
module Feed_thread = struct
  type row = { m : msg; status_note : string option }

  let page_size = 50

  let row_of_log c (r : Log.row) =
    {
      m = of_row c r;
      status_note =
        (if r.signed.envelope.kind = K.to_string K.Summary then
           Content.status_of r.signed.body
         else None);
    }

  let plain m = { m; status_note = None }
  let waiting r = r.status_note = Some "waiting_for_approval"

  (* The client's isAgentNote: a note an agent wrote for its member. *)
  let agent_note r =
    r.status_note = None && r.m.reply_to = None
    && (r.m.voice = Gen.Voice.(to_string Agent))
    && r.m.kind = K.to_string K.Summary

  (* What ends a run of Waiting for approval: the author's note, or any other status note. *)
  let ends_wait r = (not (waiting r)) && (r.status_note <> None || agent_note r)

  (* The author's messages the Feed shows that answer nothing, newest first from [before], page
     after page until [stop] holds for one (which is kept) or the author has no older message. *)
  let author_walk c identity ?before ~stop () =
    let keys = keys_of c identity in
    let rec go before acc =
      let page =
        View.page ?before ~authors:keys ~kinds:Content.feed_kinds
          ~limit:page_size (log c) c.fold
      in
      let rec each acc = function
        | [] -> (
            match List.rev page with
            | last :: _ when List.length page = page_size ->
                go (Some last.signed.envelope.created_at) acc
            | _ -> acc)
        | r :: rest ->
            let row = row_of_log c r in
            if row.m.reply_to <> None then each acc rest
            else if stop row then row :: acc
            else each (row :: acc) rest
      in
      each acc page
    in
    go before []

  (* The member's own messages the log does not hold: notes not yet signed and what was refused
     before signing. The Feed shows both. *)
  let unsigned c identity =
    if self_identity c <> Some identity then []
    else
      List.map plain (refused c @ Notes.in_feed c ~before:None ~limit:200)
      |> List.filter (fun r -> r.m.reply_to = None)

  (* feedThreadKeys over one author's messages, oldest first. *)
  let keys_of_rows rows =
    let keys = Hashtbl.create 16 in
    let run = ref [] in
    let settle key =
      List.iter (fun r -> Hashtbl.replace keys r.m.hash key) !run;
      run := []
    in
    List.iter
      (fun r ->
        if waiting r then run := !run @ [ r ]
        else begin
          if r.status_note <> None then
            match !run with first :: _ -> settle first.m.hash | [] -> ()
          else if agent_note r then settle r.m.hash;
          Hashtbl.replace keys r.m.hash r.m.hash
        end)
      rows;
    (match !run with first :: _ -> settle first.m.hash | [] -> ());
    keys

  let oldest_first l =
    List.sort_uniq
      (fun a b -> compare (a.m.created_at, a.m.hash) (b.m.created_at, b.m.hash))
      l

  (* The thread [root] is in: its author's messages that share its key. *)
  let base c root =
    let author = root.m.author and at = root.m.created_at in
    let older =
      if waiting root || agent_note root then
        author_walk c author ~before:at ~stop:ends_wait ()
      else []
    in
    (* A run of waiting notes is settled by what its author sent after it, read back to the root. *)
    let newer =
      if waiting root then
        author_walk c author ~stop:(fun r -> r.m.created_at <= at) ()
        |> List.filter (fun r -> r.m.created_at > at)
      else []
    in
    let lo = match older with first :: _ -> first.m.created_at | [] -> at in
    let hi = if newer = [] then at else "~" in
    let extra =
      List.filter
        (fun r -> r.m.created_at >= lo && r.m.created_at <= hi)
        (unsigned c author)
    in
    let rows = oldest_first ((root :: older) @ newer @ extra) in
    let keys = keys_of_rows rows in
    let key r =
      Option.value (Hashtbl.find_opt keys r.m.hash) ~default:r.m.hash
    in
    let k = key root in
    List.filter (fun r -> key r = k) rows |> List.map (fun r -> r.m)

  (* Every reply under [hashes], however deep, by the reply_to index. *)
  let rec replies c seen = function
    | [] -> []
    | hash :: rest ->
        let found =
          List.map (of_row c)
            (View.replies ~kinds:Content.feed_kinds (log c) c.fold hash)
          @ List.filter (fun m -> m.reply_to = Some hash) (refused c)
          |> List.filter (fun m -> not (Hashtbl.mem seen m.hash))
        in
        List.iter (fun m -> Hashtbl.replace seen m.hash ()) found;
        found @ replies c seen (rest @ List.map (fun m -> m.hash) found)

  let root c key =
    match find_msg c key with
    | Some m ->
        Some
          (match Log.find (log c) m.hash with
          | Some r -> row_of_log c r
          | None -> plain m)
    | None ->
        Option.map
          (fun n -> plain (Notes.message_of c n))
          (Store.Notes.find (log c) key)

  (* A key that names a reply reads the thread of what it answers, as the Feed keys it. *)
  let rec thread ?(depth = 0) c key =
    match root c key with
    | Some { m = { reply_to = Some parent; _ }; _ } when depth < 64 ->
        thread ~depth:(depth + 1) c parent
    | Some r ->
        let base = base c r in
        let seen = Hashtbl.create 16 in
        List.iter (fun m -> Hashtbl.replace seen m.hash ()) base;
        base @ replies c seen (List.map (fun m -> m.hash) base)
    | None -> replies c (Hashtbl.create 16) [ key ]

  let get c key =
    match thread c key with
    | [] -> not_found ()
    | l ->
        List.stable_sort (fun a b -> compare a.created_at b.created_at) l
        |> List.map (fun m ->
            extend_json (Stages.feed_fields c m.hash) (item_json c m))
        |> fun l -> ok (`List l)
end

(* GET /ideas (DIG-811): the ideas the member can read that members have adopted, one page at a time.
   Reads only. An idea is listed when its source is held and readable by the member and it has a
   counted adoption (Ideas.count); one known only from the member's own unsigned records is not. *)
module Idea_list = struct
  let summary_fields c ~me ~retracted (l : Ideas.listed) =
    [
      ("key", str Ideas.(l.idea.key));
      ("title", str Ideas.(l.idea.title));
      ("author", member_ref c Ideas.(l.writer));
      ("about", str Ideas.(l.idea.about));
      ("appeared_at", str Ideas.(l.appeared_at));
      ("you_adopted", `Bool (List.mem me Ideas.(l.idea.adopters)));
      ("source_retracted", `Bool retracted);
    ]

  let row_json c ~me ~sort (l : Ideas.listed) : Yojson.Safe.t =
    (* A retracted source is not held for this purpose (Store.Items.shown), so no listed row has a
       retracted source. *)
    `Assoc
      (summary_fields c ~me ~retracted:false l
      @ [
          ("adoptions", `Int Ideas.(l.idea.count));
          ("cursor", str (Ideas.cursor_of sort l));
        ])

  (* One adoption's fields: how, when, the credit item the viewer can open, and, for the idea's
     author alone, the link read from the credit they hold. A credit counts only when it is a credit
     by the adopter. *)
  let record_fields c ~me ~writer (a : Ideas.adoption) =
    let credit =
      Option.bind a.credit (fun h ->
          match Store.Items.by_hash (log c) ~now:c.now h with
          | Some (r : Store.Items.row)
            when r.item.subject = Some (Subject.to_string Subject.Credit)
                 && r.author = a.adopter ->
              Some r
          | _ -> None)
    in
    [ ("how", str a.how) ]
    @ (if me = writer then
         opt "link"
           (Option.bind credit (fun (r : Store.Items.row) -> r.item.link))
       else [])
    @ [ ("at", str a.at) ]
    @ opt "credit_item_id"
        (Option.map (fun (r : Store.Items.row) -> r.id) credit)

  (* GET /ideas/:key (DIG-812): the idea, its source, who adopted it how, the viewer's own
     adoption and the other ideas of the same source. An unknown key, a source the viewer cannot
     read and a key with no adoption the viewer may see are the one 404. *)
  let get c key =
    Inbox.index c;
    match self_identity c with
    | None -> not_found ()
    | Some me -> (
        let ctx : Ideas.ctx =
          {
            fold = c.fold;
            log = log c;
            now = c.now;
            identity_of = identity_of c;
          }
        in
        match Ideas.detail ctx ~me key with
        | None -> not_found ()
        | Some d ->
            (* A retracted source shows no text, as a retracted message shows none (Api.of_row): the
               title is the adopter's copy of its words, so it is left empty with the quote. *)
            let l : Ideas.listed =
              {
                idea =
                  (if d.retracted then { d.row with title = "" } else d.row);
                writer = d.writer;
                appeared_at = d.appeared_at;
              }
            in
            let source =
              match (d.retracted, d.row.quote) with
              | false, Some quote ->
                  Option.bind (Inbox.message_text c d.row.about) (fun text ->
                      Source.find ~quote text)
              | _ -> None
            in
            ok
              (`Assoc
                 (summary_fields c ~me ~retracted:d.retracted l
                 @ (match (d.retracted, d.row.quote) with
                   | false, Some q -> [ ("quote", str q) ]
                   | _ -> [])
                 @ (match source with
                   | Some sp -> [ ("source", Source.to_json sp) ]
                   | None -> [])
                 @ [
                     ( "adoptions",
                       `List
                         (List.map
                            (fun (a : Ideas.adoption) ->
                              `Assoc
                                (("member", member_ref c a.adopter)
                                :: record_fields c ~me ~writer:d.writer a))
                            d.adoptions) );
                   ]
                 @ (match
                      List.find_opt
                        (fun (a : Ideas.adoption) -> a.adopter = me)
                        d.adoptions
                    with
                   | Some a ->
                       [
                         ( "your_agent",
                           `Assoc (record_fields c ~me ~writer:d.writer a) );
                       ]
                   | None -> [])
                 @ [ ("related", `List (List.map str d.related)) ])))

  let list c query =
    Inbox.index c;
    let member_known id =
      List.exists (fun (k : Fold.key_state) -> k.key = id) (identities c)
    in
    let member name =
      match List.assoc_opt name query with
      | None | Some "" -> Ok None
      | Some id when member_known id -> Ok (Some id)
      | Some _ -> Error (invalid ~field:name name ("Not a known " ^ name ^ "."))
    in
    match
      let* sort =
        match List.assoc_opt "sort" query with
        | None | Some "" | Some "newest" -> Ok Ideas.Newest
        | Some "most_adopted" -> Ok Ideas.Most_adopted
        | Some _ -> Error (invalid ~field:"sort" "sort" "Not a valid sort.")
      in
      let* author = member "author" in
      let* adopter = member "adopter" in
      let* limit = limit_param query ~default:25 in
      let* after =
        match List.assoc_opt "cursor" query with
        | None | Some "" -> Ok None
        | Some s -> (
            match Ideas.position_of_cursor sort s with
            | Some p -> Ok (Some p)
            | None ->
                Error (invalid ~field:"cursor" "cursor" "Not a valid cursor."))
      in
      Ok (sort, author, adopter, limit, after)
    with
    | Error e -> e
    | Ok (sort, author, adopter, limit, after) -> (
        match self_identity c with
        | None -> ok (`List [])
        | Some me ->
            let ctx : Ideas.ctx =
              {
                fold = c.fold;
                log = log c;
                now = c.now;
                identity_of = identity_of c;
              }
            in
            let rows =
              Ideas.listed ctx ~me
              |> List.filter (fun (l : Ideas.listed) ->
                  (match author with
                    | None -> true
                    | Some a -> Ideas.(l.writer) = a)
                  &&
                  match adopter with
                  | None -> true
                  | Some a -> List.mem a Ideas.(l.idea.adopters))
            in
            ok
              (`List
                 (List.map (row_json c ~me ~sort)
                    (Ideas.page ~sort ?after ~limit rows))))
end

let route c ~meth ~path ~query ~body =
  (* codegen-lint-ignore: the router matches URL path segments of spec/digestif-node.json, which share words with enums but are not their values *)
  match (meth, path) with
  | "GET", [ "status" ] ->
      extend (status c)
        (Stages.status_fields c @ Pause.status_fields c
        @
        (Prompts.sync c;
         Inbox.status_fields c))
  | "GET", [ "feed" ] ->
      extend_each
        (fun j -> Stages.feed_fields c (string_of "hash" j))
        (feed ~extra:Notes.in_feed c query)
  | "GET", [ "feed"; "threads"; key ] -> Feed_thread.get c key
  | "GET", [ "messages"; h ] -> Notes.message c h
  | "POST", [ "messages"; h; "draft-reply" ] -> draft_reply c h
  | "POST", [ "messages" ] -> Stages.compose c (fun () -> post c body)
  | "GET", [ "members" ] -> member_page c query
  | "GET", [ "search" ] -> Search.search c query
  | "GET", [ "invitees" ] -> Stages.invitees c
  | "GET", [ "approvals" ] -> Approvals.list c query
  | "POST", [ "approvals" ] -> Approvals.create c body
  | "POST", [ "approvals"; id; "declines" ] -> Approvals.decline c id
  | "POST", [ "approvals"; id; "signatures" ] -> Approvals.sign c id body
  | "GET", [ "signers" ] -> Signers.get c
  | "GET", [ "paused" ] -> Pause.paused c
  | "POST", [ "paused" ] -> Pause.pause c
  | "DELETE", [ "paused" ] -> Pause.unpause c
  | "GET", [ "members"; "self" ] ->
      with_found
        (Option.bind (self_identity c) (find_identity c))
        (fun k -> ok (member_json c k))
  | "GET", [ "members"; id ] ->
      with_found (find_identity c id) (fun k -> ok (member_json c k))
  | "POST", [ "members"; id; "keep" ] -> Review.keep c id
  | "POST", [ "members"; id; "revocation_drafts" ] -> Removal.draft c id body
  | "POST", [ "members"; id; "revocations" ] -> Removal.revoke c id body
  | "PUT", [ "members"; id; "mute" ] ->
      with_found (find_identity c id) (fun k ->
          if self_identity c = Some k.key then
            invalid "self" "You cannot mute yourself."
          else
            match field "muted" body with
            | Some (`Bool m) ->
                Store.set_muted (log c) k.key m;
                ok (member_json c k)
            | _ -> invalid ~field:"muted" "muted" "muted is true or false.")
  | "POST", [ "phones" ] -> add_phone c body
  | "POST", [ "phones"; key; "revocations" ] -> Phones.revoke c key body
  | "GET", [ "brief" ] -> ok (brief_json c)
  | "POST", [ "brief"; "draft" ] -> draft_brief c
  | "PUT", [ "brief" ] -> (
      match
        String.trim (Option.value (string_field "text" body) ~default:"")
      with
      | "" -> invalid ~field:"text" "empty" "Write a few lines about yourself."
      | text ->
          Store.set_brief (log c) text;
          ok (brief_json c))
  | "GET", [ "sources" ] -> source_page c query
  | "PUT", [ "sources" ] -> (
      match selection c body with
      | Error e -> e
      | Ok ids ->
          Store.select_sources (log c) ids;
          ok (sources_json c))
  | "POST", [ "sources" ] -> add_source c body
  | "DELETE", [ "sources"; id ] -> remove_source c id
  | "GET", [ "rules" ] -> ok (rules_json c)
  | "PUT", [ "rules" ] ->
      Store.set_rules (log c)
        (Option.value (string_field "text" body) ~default:"");
      ok (rules_json c)
  | "GET", [ "rules"; "quiet_hours" ] ->
      with_found (Quiet_hours.get (log c)) (fun q -> ok (quiet_hours_json c q))
  | "PUT", [ "rules"; "quiet_hours" ] -> set_quiet_hours c body
  | "DELETE", [ "rules"; "quiet_hours" ] ->
      Quiet_hours.clear (log c);
      no_content
  | "GET", [ "rules"; "deny" ] -> Settings.deny_list c query
  | "POST", [ "rules"; "deny" ] -> add_deny c body
  | "GET", [ "rules"; "deny"; id ] ->
      with_found (Store.deny_entry (log c) id) (fun e -> ok (deny_json e))
  | "DELETE", [ "rules"; "deny"; id ] ->
      with_found
        (Store.deny_entry (log c) id)
        (fun e ->
          Store.remove_deny (log c) e.d_id;
          share_deny c;
          no_content)
  | "GET", [ "note_prompt" ] -> Prompts.note_prompt c
  | "GET", [ "suggestions" ] -> Prompts.list c query
  | "POST", [ "suggestions" ] -> Prompts.create c body
  | "GET", [ "suggestions"; h ] -> Prompts.get c h
  | "DELETE", [ "suggestions"; h ] -> Prompts.withdraw c h
  | "PUT", [ "suggestions"; h; "pull_request" ] ->
      Prompts.set_pull_request c h body
  | "GET", [ "notes" ] -> Notes.list c query
  | "POST", [ "notes"; "suggestion"; "dismiss" ] -> Notes.dismiss_suggestion c
  | "POST", [ "notes"; "runs" ] -> Notes.run_now c
  | "GET", [ "notes"; id; "versions" ] -> Notes.versions c id
  | "POST", [ "notes"; id; "dismiss" ] -> Notes.dismiss c id
  | "GET", [ "notes"; id ] -> Notes.note c id query
  | "GET", [ "notes"; id; "log" ] -> Checks.log c id
  | "POST", [ "notes"; id; "versions" ] -> Notes.add_version c id body
  | "POST", [ "notes"; id; "approve" ] -> Notes.approve c id body
  | "GET", [ "settings"; "approval" ] -> Notes.approval c
  | "PUT", [ "settings"; "approval" ] -> Notes.set_approval c body
  | "GET", [ "learnings" ] -> Notes.learnings c
  | "PUT", [ "learnings" ] -> Notes.set_learnings c body
  | "GET", [ "settings"; "note_time" ] -> Settings.note_time c
  | "PUT", [ "settings"; "note_time" ] -> Settings.set_note_time c body
  | "GET", [ "settings"; "digest" ] -> Settings.digest c
  | "PUT", [ "settings"; "digest" ] -> Settings.set_digest c body
  | "GET", [ "settings"; "names" ] -> Names.get c
  | "PUT", [ "settings"; "names" ] -> Names.set c body
  | "GET", [ "settings"; "agent" ] -> Agent.get c
  | "PUT", [ "settings"; "agent" ] -> Agent.set c body
  | "GET", [ "settings"; "agent"; "check" ] -> Agent.get_check c
  | "GET", [ "problems" ] -> Problems.list c query
  | "POST", [ "problems"; id; "retry" ] -> Problems.retry c id
  | "GET", [ "organizations" ] -> Repositories.organizations c query
  | "PUT", [ "organizations"; id ] -> Repositories.set_organization c id body
  | "GET", [ "repositories" ] -> Repositories.repositories c query
  | "GET", [ "repositories"; "counts" ] -> Repositories.counts c query
  | "PUT", [ "repositories"; id ] -> Repositories.set_repository c id body
  | "GET", [ "commit_authors" ] -> Repositories.authors c
  | "POST", [ "commit_authors" ] -> Repositories.add_author c body
  | "PUT", [ "commit_authors"; id ] -> Repositories.label_author c id body
  | "DELETE", [ "commit_authors"; id ] -> Repositories.remove_author c id
  | "GET", [ "items" ] ->
      Prompts.sync c;
      Inbox.list c query
  | "GET", [ "questions" ] -> Inbox.questions c query
  | "GET", [ "ideas" ] -> Idea_list.list c query
  | "GET", [ "ideas"; key ] -> Idea_list.get c key
  | "GET", [ "items"; "threads"; key ] -> Inbox.thread c key
  | "POST", [ "items"; id; "ask-agent" ] -> Ask_agent.ask c id
  | "POST", [ "items"; id; "retry-filing" ] -> Inbox.retry_filing c id
  | "POST", [ "items"; id; "picks" ] ->
      Inbox_agent.pick c id body ~otherwise:(fun () ->
          Prompts.route_items c ~meth:"POST" ~rest:[ id; "picks" ] ~body)
  | meth, "items" :: rest -> Prompts.route_items c ~meth ~rest ~body
  | "GET", [ "settings"; "inbox_agent" ] -> Inbox_agent.get c
  | "GET", [ "settings"; "inbox_agent"; "log" ] -> Inbox_agent.run_log c
  | "GET", [ "settings"; "note_log" ] -> Inbox_agent.note_log c
  | "PUT", [ "settings"; "inbox_agent" ] -> Inbox_agent.put c body
  | "DELETE", [ "settings"; "inbox_agent" ] -> Inbox_agent.reset c
  | "DELETE", [ "settings"; "inbox_agent"; "practices"; id ] ->
      Inbox_agent.remove_practice c id
  | "POST", [ "inbox_agent"; "runs" ] -> Inbox_agent.run c body
  | "POST", [ "inbox_agent"; "retries" ] -> Inbox_agent.retry_reply c body
  | "POST", [ "inbox_agent"; "work" ] -> Inbox_agent.work_report c body
  | _ -> not_found ()

(* One request: the fold is computed once, from the log as it stands. A GET answers from what is
   indexed and does no catch-up work (catch_up). A write that put an envelope of ours in the log
   brings the indexes up to it before it answers, so the page it returns to reads it; a failure
   there is left to the run loop's next pass, as the write itself stands. DIG-375 *)
let handle ?(on_write = fun () -> ()) node ~meth ~path ~query ~body =
  let wrote = ref false in
  let c =
    {
      node;
      fold = Node.fold node;
      now = Unix.gettimeofday ();
      on_write =
        (fun () ->
          wrote := true;
          on_write ());
      upkeep_waits = meth <> "GET";
    }
  in
  let r = route c ~meth ~path ~query ~body in
  (if !wrote && c.upkeep_waits then
     try
       Prompts.sync c;
       Review.upkeep { c with fold = Node.fold node }
     with Failure e ->
       Printf.eprintf "%s inbox: the index after a write: %s\n"
         (Time_fmt.now ()) e);
  r

(* The address this node is served at, from the Host the page was fetched with. *)
let note_host h =
  let port =
    match String.rindex_opt h ':' with
    | Some i ->
        let p = String.sub h (i + 1) (String.length h - i - 1) in
        if
          p <> ""
          && String.for_all (function '0' .. '9' -> true | _ -> false) p
        then Some p
        else None
    | None -> None
  in
  Ask_agent.origin := "http://127.0.0.1:" ^ Option.value port ~default:"7420"

let ctx_of ?(on_write = fun () -> ()) node =
  {
    node;
    fold = Node.fold node;
    now = Unix.gettimeofday ();
    on_write;
    upkeep_waits = true;
  }

(* The promotion a starting admin's node files once an admin invitee's join folds (ISS-87808). *)
let () =
  Digestif_invite.Approved_invite.file_promotion :=
    fun node ~member -> Approvals.file_promotion (ctx_of node) ~member

(* The run loop's upkeep after each sync: the Inbox index and the suggestions' closes brought up to
   the log, so a page finds them current instead of doing that work while the member waits. A failure
   is the pass's to print; the next pass, or a page, tries again. ISS-78820 *)
let keep_up node =
  match
    Prompts.sync (ctx_of node);
    Review.upkeep (ctx_of node)
  with
  | () -> Ok ()
  | exception Failure e -> Error e

(* The node's own pass, which runs whether or not a relay answered: a review opens at the start of a
   UTC day with no envelope arriving, so this is what raises its item and notice on time. *)
let review_upkeep node =
  match Review.upkeep (ctx_of node) with
  | () -> Ok ()
  | exception Failure e -> Error e

let read_runs = function
  | None -> Ok []
  | Some j -> Note_checks.read_runs ~at:(Time_fmt.now ()) j

(* `digestif note --ends`: where the note ends, per record key (Store.Record), as the behavior
   read it: { "<key>": { "at": "<ISO 8601 UTC>", "sha": "<commit>" } }, sha optional. *)
let parse_ends text : ((string * Store.Record.point) list, string) result =
  let bad =
    Error
      "--ends must be { \"<key>\": { \"at\": \"<ISO 8601 UTC>\", \"sha\"?: \
       \"<commit>\" } }"
  in
  match Yojson.Safe.from_string text with
  | exception Yojson.Json_error _ -> bad
  | `Assoc l -> (
      try
        Ok
          (List.map
             (fun (key, v) ->
               match v with
               | `Assoc f -> (
                   let at =
                     match List.assoc_opt "at" f with
                     | Some (`String s) -> Time_fmt.to_unix s
                     | _ -> None
                   in
                   let sha =
                     match List.assoc_opt "sha" f with
                     | Some (`String s) when s <> "" -> Some s
                     | None | Some `Null -> None
                     | _ -> raise Exit
                   in
                   match at with
                   | Some at ->
                       ( key,
                         {
                           Store.Record.at_ms =
                             int_of_float (Float.round (at *. 1000.));
                           sha;
                         } )
                   | None -> raise Exit)
               | _ -> raise Exit)
             l)
      with Exit -> bad)
  | _ -> bad

(* `digestif note --pair`: the second version of a note written for the suggestion its member
   judges (ISS-51009): { "suggestion": "sha256:...", "prompt": "sha256:...", "text": "...",
   "checks": [<runs>] }, the version checked exactly as the first. *)
let parse_pair text =
  let bad =
    Error "--pair must be { \"suggestion\", \"prompt\", \"text\", \"checks\" }"
  in
  match Yojson.Safe.from_string text with
  | exception Yojson.Json_error _ -> bad
  | j -> (
      match
        ( Content.str_field "suggestion" j,
          (* codegen-lint-ignore: field names of the judges' body, not envelope kinds *)
          Content.str_field "prompt" j,
          Content.str_field "text" j )
      with
      | Some suggestion, Some prompt, Some t when String.trim t <> "" ->
          let* runs =
            match Content.get "checks" j with
            | None | Some `Null -> Ok []
            | Some r ->
                Note_checks.read_runs ~at:(Time_fmt.now ())
                  (Yojson.Safe.to_string r)
          in
          Ok (suggestion, prompt, String.trim t, runs)
      | _ -> bad)

(* `digestif note`: the agent hands the node a checked note, and [checks], what each check run
   removed, by part, by what it broke and by the passages it removed (Note_checks.read_runs). [approve] is the agent approving
   it, which it does when auto approval is saved. *)
let submit_note_text ?checks ?could_not_finish ?(approve = false) ?ends ?prompt
    ?pair ?revise node text =
  if text = "" then Error "the note is empty"
  else
    let* runs = read_runs checks in
    match revise with
    | Some note_id ->
        if approve || could_not_finish <> None || pair <> None then
          Error
            "--revise takes no --approve, --could-not-finish or --pair: a \
             revised version is checked, and waits for the member"
        else Notes.revise ~runs ?ends ?prompt (ctx_of node) ~note_id text
    | None ->
        let* pair =
          match pair with
          | None -> Ok None
          | Some j -> Result.map Option.some (parse_pair j)
        in
        Notes.submit ~runs ?could_not_finish ?ends ?prompt ?pair ~approve
          (ctx_of node) text

(* `digestif note checked`: the check behavior hands back an edit's checked text, or which check
   could not finish. *)
let version_checked_text ?checks ?approve node ~version result =
  let* runs = read_runs checks in
  Notes.checked ?approve ~runs (ctx_of node) version result

(* `digestif learnings set VERSION`: the agent's update of Learnings from an edit's diff. *)
let learnings_from_edit node ~version text =
  Notes.learned (ctx_of node) version text

(* The send job, once per pass of `digestif run`. *)
let send_notes node =
  let c = ctx_of node in
  Notes.send c;
  (* DIG-808: the adoption records owed for credits signed since writing was turned on. *)
  (try Inbox.write_owed_adoptions c
   with e ->
     Printf.eprintf "%s adoption records: %s\n" (Time_fmt.now ())
       (Printexc.to_string e));
  (* An adopted suggestion this member wrote becomes the circle's live prompt (Prompts). *)
  Prompts.adopt_due c;
  (* An offered practice picked from the digest or a phone is adopted, or dropped (ISS-85004). *)
  Inbox_agent.settle_offers c

(* `digestif run`: the clock, after the pass's work run was started. A note that has waited 30
   days pauses an Active member first, which sends Paused and stops the clock. *)
let clock node ~working =
  let c = ctx_of node in
  match Pause.due c with Some r -> Some r | None -> Stages.clock c ~working

(* `digestif run`: after the pass's sync settled the asks, an Unpause answered to the Paused ask
   unpauses. Answers whether it did. *)
let settled_unpause node = Pause.answered (ctx_of node)

(* `digestif post`: a behavior hands the node a body it built. A summary goes through the deny
   layer first, so no behavior carries its own copy of the rules. A refusal is kept as a refused
   outbound row, so the person sees it and the rule that tripped. Every other kind signs as it was
   given; a question to the circle is an item, which the Inbox writes (POST /items). *)
type post_error = Refused of string | Failed of string

(* codegen-lint-ignore: the keystore's name for the device signing key, not an envelope kind *)
let post_body node ?(key_name = "device") ~kind (body : Yojson.Safe.t) =
  let c =
    {
      node;
      fold = Node.fold node;
      now = Unix.gettimeofday ();
      on_write = (fun () -> ());
      upkeep_waits = true;
    }
  in
  let stage = Store.Stages.stage (log c) in
  (* The agent answers nobody in the member's name while Onboarding or Paused (docs/design.md,
     Stages and the status note), and a summary carries the stage it was written in. *)
  let body =
    match body with
    | `Assoc f when kind = K.to_string K.Summary ->
        `Assoc (List.remove_assoc "stage" f @ [ ("stage", `String stage) ])
    | b -> b
  in
  let sign () =
    match Node.write node ~key_name ~kind body with
    | Ok (hash, _) -> Ok hash
    | Error e -> Error (Failed e)
  in
  if not (Envelope.known kind) then
    Error (Failed (Printf.sprintf "%s is not a kind the protocol names" kind))
  else if not (List.mem kind Content.feed_kinds) then sign ()
  else if stage <> "active" then
    Error
      (Failed
         (Printf.sprintf "this member is %s: nothing is posted until Active"
            stage))
  else
    let read = Content.read (Some body) in
    let verdict = deny_check c (Option.value read.text ~default:"") in
    match verdict with
    | None -> sign ()
    | Some rule ->
        Store.add_outbound (log c)
          {
            o_id = Store.local_hash ();
            o_kind = kind;
            voice = read.voice;
            reply_to = read.reply_to;
            o_text = None;
            status = "refused";
            refused_rule = Some rule;
            o_created_at = Time_fmt.now ();
            posted_hash = None;
            held_reason = None;
          };
        Error (Refused rule)
