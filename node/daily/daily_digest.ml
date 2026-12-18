(* The daily digest (docs/protocol.md, The digest, Answer links, Mailer routes). The node's own
   open asks go on the wire as choices from the node, addressed to the member alone, on the pass
   that finds them (append_open), with each one's item hash kept on the ask. Once a day, after the
   member's digest hour, the node writes the digest: its Inbox part, every Draft and New item of
   the member's with a page link, a pre-signed pick behind every option of a choice and an
   Acknowledge link on a notice (Digest.write); its sections; Your agent did. It keeps the mail
   request sealed to the mailing relay and appends everything on the next sync. The request goes
   to the mailing relay only once the digest is there, and is dropped as soon as the relay answers
   sent or already_sent, which is the only place the link secrets live. What the node's update
   passes found for the person (update-report.json) goes in as the Updates section, and leaves
   the report only once the digest is appended, so a digest that fails to write loses none of it.
   An ask raised to be mailed at once (ask_now, the Paused ask) is appended when it is raised and
   makes a digest due on the next pass outside quiet hours. *)

open Digestif_core
open Digestif_mail
module K = Ai_digestif_digestif_relay.Kind

let k_email = "digest_email"
let k_hour = "digest_hour"
let k_last_date = "last_digest_date"
let k_last_at = "last_digest_at"

(* The asks appended ahead of the daily digest that a digest carries as soon as it may (ask_now),
   as a JSON list of ask keys. *)
let k_carry = "digest_carry"
let default_hour = 7
let ( let* ) = Result.bind

let hour (node : Node.t) =
  match Option.bind (Log.get_config node.log k_hour) int_of_string_opt with
  | Some h when h >= 0 && h < 24 -> h
  | _ -> default_hour

(* The address the digest is mailed to, trimmed: one @ with text on both sides and no space. The
   mailing relay is the judge of whether it receives mail; this refuses only what cannot be one.
   Setup, Settings and `digestif digest email` all save through it. ISS-50743 *)
let parse_email s =
  let s = String.trim s in
  match String.index_opt s '@' with
  | Some i
    when i > 0
         && i < String.length s - 1
         && String.rindex s '@' = i
         && not (String.exists (fun c -> c = ' ' || c = '\t' || c = '\n') s) ->
      Some s
  | _ -> None

let email (node : Node.t) = Log.get_config node.log k_email

let set_email (node : Node.t) address =
  match parse_email address with
  | Some a ->
      Log.set_config node.log k_email a;
      Ok a
  | None -> Error "Enter an email address, such as you@example.com."

let set_hour (node : Node.t) h =
  if h < 0 || h > 23 then Error "The hour is 0 to 23."
  else (
    Log.set_config node.log k_hour (string_of_int h);
    Ok h)

let local_date t =
  let g = Unix.localtime t in
  Printf.sprintf "%04d-%02d-%02d" (g.tm_year + 1900) (g.tm_mon + 1) g.tm_mday

let months =
  [|
    "January";
    "February";
    "March";
    "April";
    "May";
    "June";
    "July";
    "August";
    "September";
    "October";
    "November";
    "December";
  |]

(* The digest's day, with its year: a mail found in an archive says which November it was. ISS-78222 *)
let day_label t =
  let g = Unix.localtime t in
  Printf.sprintf "%s %d, %d" months.(g.tm_mon) g.tm_mday (g.tm_year + 1900)

let carried (node : Node.t) =
  match Log.get_config node.log k_carry with
  | None -> []
  | Some s -> (
      match Yojson.Safe.from_string s with
      | `List l ->
          List.filter_map (function `String k -> Some k | _ -> None) l
      | _ -> []
      | exception Yojson.Json_error _ -> [])

let set_carried (node : Node.t) keys =
  Log.set_config node.log k_carry
    (Yojson.Safe.to_string (`List (List.map (fun k -> `String k) keys)))

(* Due once per local day, at or after the member's digest hour and outside their quiet hours: the
   digest carries every Draft and New item, so a digest hour inside quiet hours waits for them to end. An ask the
   node raised to be mailed at once (ask_now) makes it due at any hour, outside quiet hours. *)
let due (node : Node.t) ~now =
  let today = local_date now in
  Log.get_config node.log k_email <> None
  && (not (Quiet_hours.in_effect node.log ~now))
  && (carried node <> []
     || (Unix.localtime now).tm_hour >= hour node
        &&
        match Log.get_config node.log k_last_date with
        | Some d -> d < today
        | None -> true)

(* Append the open ask [a] as the node's choice (Asks_mail.item_body), an item addressed to the
   member alone, and keep the item's hash on it: a pick naming that hash answers the ask. *)
let append (node : Node.t) ~member_key (a : Asks.t) =
  let* identity =
    Option.to_result ~none:"no identity; run digestif init"
      (Log.get_config node.log Node.k_identity)
  in
  let* body =
    Asks_mail.item_body
      ~naming:(Seal_naming.of_log node.log)
      ~identity ~member_key a
  in
  let* hash, _ = Node.write node ~kind:(K.to_string K.Item) body in
  let* () = Asks.appended node.log ~key:a.key ~envelope:hash in
  Ok hash

(* ISS-52614: every open ask not on the wire yet, appended as the node's choice on the pass that
   finds it, so it is in the member's Inbox at once rather than at the digest hour. Answers the
   hashes appended. *)
let append_open (node : Node.t) =
  match Result.bind (Node.encryption_key node) Seal.published_of_key with
  | Error _ -> []
  | Ok member_key ->
      List.filter_map
        (fun (a : Asks.t) ->
          match append node ~member_key a with
          | Ok h -> Some h
          | Error e ->
              Printf.eprintf "%s digest: ask %s: %s\n" (Time_fmt.now ()) a.key e;
              None)
        (Asks.unappended node.log)

(* Raise [ask] under [key] and append it at once, so a phone shows it at its next read, and have
   the next pass write a digest carrying it rather than wait for the digest hour: quiet hours still
   hold it. *)
let ask_now (node : Node.t) ~key (ask : Ask.t) =
  let* encryption = Node.encryption_key node in
  let* member_key = Seal.published_of_key encryption in
  Log.transaction node.log (fun () ->
      let* key = Asks_mail.add ~key node.log ask in
      let* a =
        Option.to_result ~none:("no ask " ^ key) (Asks.find node.log key)
      in
      let* hash = append node ~member_key a in
      set_carried node (key :: List.filter (( <> ) key) (carried node));
      Ok hash)

(* The ask hashes a digest's answer links name, in link order, each once. *)
let link_asks body =
  let links =
    match body with
    | Some (`Assoc f) -> (
        match List.assoc_opt "links" f with Some (`List l) -> l | _ -> [])
    | _ -> []
  in
  List.fold_left
    (fun acc l ->
      match l with
      | `Assoc g -> (
          match List.assoc_opt "ask" g with
          | Some (`String h) when not (List.mem h acc) -> acc @ [ h ]
          | _ -> acc)
      | _ -> acc)
    [] links

(* What the digest before [r] took as read is read again: last_digest_at goes back to the newest
   other digest of its author, so the next digest's sections carry what [r] did. *)
let reopen_since (node : Node.t) (r : Log.row) =
  let e = r.signed.envelope in
  if Log.get_config node.log k_last_at = Some e.created_at then
    match
      List.filter_map
        (fun (d : Log.row) ->
          if
            d.signed.envelope.author = e.author
            && d.hash <> r.hash
            && not
                 (Mail_stopped.is_notice node
                    ~created_at:d.signed.envelope.created_at)
          then Some d.signed.envelope.created_at
          else None)
        (Log.of_kind node.log (K.to_string K.Digest))
      |> List.sort (fun a b -> compare b a)
    with
    | last :: _ -> Log.set_config node.log k_last_at last
    | [] -> Log.unset_config node.log k_last_at

(* A digest whose answer links name an ask re-signed beside it (Node.drop_refused) cannot follow
   the ask: each link's pre-signed decision names the old ask as its prev, sealed under a secret
   only the mail request holds, so a relay would refuse every answer from that email. The digest
   is dropped instead (its mail request with it, Store), and the asks it carried are carried again,
   which makes the next pass write a digest pre-signed against the hashes the relays will hold.
   What the dropped digest took as read since the last one (last_digest_at) goes back to the
   digest before it, so its sections are written again. ISS-45474 *)
let resign_digest (node : Node.t) ~moved (r : Log.row) =
  let named = link_asks r.signed.body in
  if not (List.exists (fun h -> List.mem_assoc h moved) named) then Node.Resign
  else
    Node.Drop
      (fun () ->
        let now_named =
          List.map
            (fun h -> Option.value (List.assoc_opt h moved) ~default:h)
            named
        in
        let keys =
          List.filter_map
            (fun (a : Asks.t) ->
              match a.envelope with
              | Some h when List.mem h now_named -> Some a.key
              | _ -> None)
            (Asks.list node.log)
        in
        set_carried node
          (List.filter (fun k -> not (List.mem k keys)) (carried node)
          @ List.rev keys);
        reopen_since node r)

(* A digest a relay refused for good (Node.drop_refused) never went out: its sections are read
   again by the next digest (reopen_since), and its Inbox part is the next digest's too, since an
   open item stays open. The day stays done, so the next digest is the next day's and a refusal
   that would recur costs one digest a day, never one a pass. DIG-202 *)
let refused_digest (node : Node.t) (r : Log.row) = reopen_since node r

let register_resign_check () =
  Node.register_resign_check ~kind:(K.to_string K.Digest) resign_digest;
  Node.register_refused_check ~kind:(K.to_string K.Digest) refused_digest

let () = register_resign_check ()

(* The relay whose relay body says mailer: true and carries its encryption key: its url, that key
   and the hybrid key its message names, if any. *)
let mailing_relay (node : Node.t) (fold : Fold.t) =
  let ours =
    List.map (fun (r : Log.relay_row) -> r.url) (Log.relays node.log)
  in
  let candidates =
    Hashtbl.fold
      (fun _ (r : Bodies.relay) acc ->
        match r.relay_encryption_key with
        | Some k when r.mailer -> (r.url, (k, r.relay_hybrid_key)) :: acc
        | _ -> acc)
      fold.relays []
    |> List.sort compare
  in
  match candidates with
  | [] -> Error "no relay in the circle says it mails"
  | _ -> (
      match List.find_opt (fun (u, _) -> List.mem u ours) candidates with
      | None ->
          Error
            ("the mailing relay "
            ^ fst (List.hd candidates)
            ^ " is not one of this node's relays")
      | Some (url, (x25519, hybrid)) -> Ok (url, x25519, hybrid))

(* A mailing relay that publishes no hybrid key is named, since its operator has to upgrade it
   before it mails again. *)
let no_hybrid_at url =
  "the mailing relay " ^ url
  ^ " publishes no hybrid key; its operator upgrades it and writes its relay \
     message again"

let card_of (fold : Fold.t) author =
  Option.bind (Fold.identity_of fold author) (fun id ->
      Option.map fst (Hashtbl.find_opt fold.cards id))

let name_of (fold : Fold.t) author =
  match Fold.identity_of fold author with
  | None -> "Someone"
  | Some _ -> (
      match card_of fold author with
      | Some c -> Printf.sprintf "%s (%s)" c.card_name c.agent_name
      | None -> "A member")

(* At most 140 characters, never cutting a UTF-8 sequence in half (Note_preview.clip), and a line
   that had to be cut says so. *)
let clipped s =
  let s = String.trim s in
  if Note_preview.clip s = s then s else Note_preview.clip ~max:137 s ^ "..."

(* The words a line can show for a content body: its text's first line of content, the same line
   the Feed previews (Note_preview), else its title, else its kind. A note holding only headings
   says it is empty, never a bare heading. A status note never reaches here (status_line).
   ISS-53995 ISS-53999 *)
let gist kind body =
  let field n =
    match body with Some (`Assoc f) -> List.assoc_opt n f | _ -> None
  in
  match (field "text", field "title") with
  | Some (`String s), _ -> (
      match Note_preview.content_line s with
      | Some l -> clipped l
      | None -> "an empty note.")
  | None, Some (`String s) -> clipped (Note_preview.first_line s)
  | _ -> kind

(* A status note's line (docs/protocol.md, Content bodies): its fixed words (Status_note), in the
   voice of the author's agent, named as the Feed names it, Ada (Roman Cherkasov's agent). Any text
   beside a status is ignored. None when [body] is no status note this node knows. ISS-53999 *)
let status_line (fold : Fold.t) ~author body =
  let status =
    match body with
    | Some (`Assoc f) -> (
        match List.assoc_opt "status" f with
        | Some (`String s) -> Some s
        | _ -> None)
    | _ -> None
  in
  Option.bind status (fun status ->
      let speaker, first, agent_name =
        match card_of fold author with
        | Some c ->
            ( Printf.sprintf "%s (%s's agent)" c.agent_name c.card_name,
              Status_note.first_name c.card_name,
              c.agent_name )
        | None -> (name_of fold author, "a member", "their agent")
      in
      Option.map
        (fun w -> speaker ^ ": " ^ w)
        (Status_note.words ~status ~first ~agent_name))

let shown = [ K.to_string K.Summary ]

let body_string name body =
  match body with
  | Some (`Assoc f) -> (
      match List.assoc_opt name f with Some (`String s) -> Some s | _ -> None)
  | _ -> None

(* A summary's status note, when it is one this node knows (Status_note). *)
let status_of body =
  match body_string "status" body with
  | Some s when List.mem s Status_note.statuses -> Some s
  | _ -> None

(* A note an agent wrote for its member: what a waiting-for-approval status note waits on. *)
let agent_note body =
  status_of body = None
  && body_string "reply_to" body = None
  && Option.value (body_string "voice" body) ~default:"agent" = "agent"

(* ISS-85875: the Feed's threads (ui/src/lib/threads.ts, feedThreadKeys) as the digest reads them.
   A "waiting for approval" status note belongs to the note its author's agent sends next; any
   other status note from that author ends the wait. [rows] is the whole feed, oldest first.
   Answers, by a note's hash, the waiting status notes it ended, oldest first, and by a waiting
   status note's hash, the note that ended its wait. *)
let waits (fold : Fold.t) (rows : Log.row list) =
  let waited = Hashtbl.create 8 and ended_by = Hashtbl.create 8 in
  let pending = Hashtbl.create 8 in
  List.iter
    (fun (r : Log.row) ->
      let a = r.signed.envelope.author in
      let who = Option.value (Fold.identity_of fold a) ~default:a in
      let waiting = Option.value (Hashtbl.find_opt pending who) ~default:[] in
      match status_of r.signed.body with
      | Some "waiting_for_approval" -> Hashtbl.replace pending who (r :: waiting)
      | Some _ -> Hashtbl.remove pending who
      | None when agent_note r.signed.body && waiting <> [] ->
          Hashtbl.replace waited r.hash (List.rev waiting);
          List.iter
            (fun (w : Log.row) -> Hashtbl.replace ended_by w.hash r.hash)
            waiting;
          Hashtbl.remove pending who
      | None -> ())
    rows;
  (waited, ended_by)

(* How long a note waited, told by how many days its author's agent said it was waiting. *)
let waited_days n = if n = 1 then "a day" else Printf.sprintf "%d days" n

(* What came in from other members and went out from this one since the last digest. [message]
   is the page of a message on the member's machine, by its envelope hash: each line links to its
   message when the node knows where its UI answers. ISS-78222 A note that waited for approval
   says so on its line, and a digest carrying the note leaves out the waiting lines it ended
   (waits). ISS-85875 *)
let sections ?message (node : Node.t) (fold : Fold.t) ~since ~identity =
  let all = View.feed ~kinds:shown node.log fold in
  let waited, ended_by = waits fold all in
  let rows =
    List.filter
      (fun (r : Log.row) ->
        match since with
        | Some s -> r.signed.envelope.created_at > s
        | None -> true)
      all
  in
  (* A waiting line whose note goes out in this same digest is told by the note's line alone. *)
  let rows =
    let here = List.map (fun (r : Log.row) -> r.hash) rows in
    List.filter
      (fun (r : Log.row) ->
        match Hashtbl.find_opt ended_by r.hash with
        | Some note -> not (List.mem note here)
        | None -> true)
      rows
  in
  let mine, theirs =
    List.partition
      (fun (r : Log.row) ->
        Fold.identity_of fold r.signed.envelope.author = Some identity)
      rows
  in
  let line (r : Log.row) =
    let author = r.signed.envelope.author in
    match status_line fold ~author r.signed.body with
    | Some l -> l
    | None ->
        let wait =
          match Hashtbl.find_opt waited r.hash with
          | Some ws ->
              Printf.sprintf ", whose note waited %s for approval"
                (waited_days (List.length ws))
          | None -> ""
        in
        name_of fold author ^ wait ^ ": "
        ^ gist r.signed.envelope.kind r.signed.body
  in
  let url (r : Log.row) =
    Option.map (fun page -> page (Envelope.hash r.signed.envelope)) message
  in
  let section title rs =
    if rs = [] then []
    else
      [
        {
          Digest.title;
          lines = List.map line rs;
          urls = (if message = None then [] else List.map url rs);
        };
      ]
  in
  section "Came in" theirs @ section "Went out" mine

let plural n one many = Printf.sprintf "%d %s" n (if n = 1 then one else many)

(* The subject is the date alone, year included; the stage, the traffic and the Inbox are the
   body's to say. ISS-53990 ISS-78222 *)
let subject ~now = Printf.sprintf "Digestif, %s" (day_label now)

(* The line a paused member's digest opens On your machine with: the stage the subject no longer
   says. *)
let paused_line = "Digestif is paused."

(* ISS-42319 (DES-37153, What the digest says without an ask): what the machine's own pages hold
   that a digest tells an absent member, read by the caller that knows those pages (the node's web
   store, Digestif_web.Digest_lines). [lines] is the "On your machine" section, each line saying
   only what the circle could already know; [told] records them as carried, inside the digest's
   transaction, so a line goes out once. *)
(* ISS-52614: [inbox] is the digest's Inbox part, every Draft and New item of the member's, which
   replaces the asks list; [agent_did] is Your agent did, the review lines of what the member's
   agent did since the last digest, each with the page on this machine of what it reviewed when the
   node knows where its UI answers. [message] is the page of a message on this machine, by its
   envelope hash (Came in, Went out). ISS-78222 [page] is an Inbox item's page on this machine, by
   the entry's [item]: an entry the digest has no room to carry with its answer links links there
   instead (fit); None until the UI has answered somewhere. DIG-746 *)
type machine = {
  paused : bool;
  lines : string list;
  inbox : Digest.entry list;
  agent_did : (string * string option) list;
  message : (string -> string) option;
  page : (string -> string) option;
  told : unit -> unit;
}

let on_your_machine = "On your machine"
let your_agent_did = "Your agent did"

(* With no web store to read the Inbox from, the node's own open choices are the Inbox part: each
   one still open, and not past its deadline, where its default stands. *)
let asks_inbox (node : Node.t) ~now ~member_key =
  List.filter_map
    (fun (a : Asks.t) ->
      match a.envelope with
      | Some hash when not (Asks.lapsed ~now:(Time_fmt.of_unix now) a) ->
          Some
            {
              Digest.item = hash;
              hash = Some hash;
              kind = "choice";
              subject = a.kind;
              title = a.title;
              line = "Choice from your node";
              action =
                Pick
                  {
                    keys = [ member_key ];
                    options =
                      List.map
                        (fun (c : Asks.choice) ->
                          {
                            Ask.id = c.id;
                            label = c.label;
                            recommended = c.id = a.recommended;
                          })
                        a.options;
                    default = Some a.on_no_answer;
                    deadline = a.lapses_at;
                  };
            }
      | _ -> None)
    (Asks.list node.log)

type written = {
  digest : string;
  asks : string list;
  relay : string;
  stopped : string option;
      (** why no digest could be written, when this is the notice saying so
          (Mail_stopped) *)
}

(* DIG-202: a digest fits one append (Digest.max_bytes). A section shows at most [lines] lines and
   then says how many more are on the member's machine; the Inbox part shows at most [entries]
   entries, Draft first and then the newest as the caller ordered them, and On your machine says
   how many more wait there. An item left out stays open, so a later digest carries it. *)
let max_section_lines = 40
let max_inbox_entries = 20

let rec take n = function
  | x :: rest when n > 0 -> x :: take (n - 1) rest
  | _ -> []

let more_lines n = Printf.sprintf "And %d more on your machine." n

let more_inbox n =
  Printf.sprintf "%s in your Inbox on your machine."
    (if n = 1 then "1 more item waits"
     else Printf.sprintf "%d more items wait" n)

let cap_section n (s : Digest.section) =
  let total = List.length s.lines in
  if total <= n then s
  else
    {
      s with
      lines = take n s.lines @ [ more_lines (total - n) ];
      urls = (if s.urls = [] then [] else take n s.urls @ [ None ]);
    }

(* [sections] and [inbox] cut to [lines] and [entries]. *)
let bounded ~lines ~entries ~sections ~(inbox : Digest.entry list) =
  let sections = List.map (cap_section lines) sections in
  let left = List.length inbox - entries in
  if left <= 0 then (sections, inbox)
  else
    let line = more_inbox left in
    let sections =
      if
        List.exists
          (fun (s : Digest.section) -> s.title = on_your_machine)
          sections
      then
        List.map
          (fun (s : Digest.section) ->
            if s.title = on_your_machine then
              {
                s with
                lines = s.lines @ [ line ];
                urls = (if s.urls = [] then [] else s.urls @ [ None ]);
              }
            else s)
          sections
      else
        { Digest.title = on_your_machine; lines = [ line ]; urls = [] }
        :: sections
    in
    (sections, take entries inbox)

(* An entry carried without its answer links: its page on the member's machine, where it is
   answered. Its ask stays open, since no link of it went out (write's [asks]). DIG-746 *)
let page_entry page (e : Digest.entry) =
  match e.action with
  | Page _ -> e
  | Pick _ ->
      {
        e with
        action = Page { label = "Pick on your machine"; url = page e.item };
      }
  | Acknowledge _ ->
      {
        e with
        action = Page { label = "Open on your machine"; url = page e.item };
      }

(* The digest [write] signs from the first bounds whose encoding fits: the caps, then half of
   each until only the counts are left. Once a halving fits, the most Inbox entries that fit at those
   lines, up to the count before it, are found by bisection, since an answer link is a sealed pick
   whose size turns on how its recipients are named (Seal_naming): a halving alone would leave
   whatever room a shorter name frees unused.

   With [page], an entry's answer links go before the entry does (DIG-746): the bounds are cut as if
   every entry were carried as its page on the member's machine alone, a few hundred bytes against
   kilobytes of links, and then the most entries, first in order, that keep their links within the
   append are found by bisection. The rest link to their page, so the member sees every open item
   up to the cap and answers those on their machine. Answers the digest and the Inbox entries it
   carries. *)
let fit ?page ~sections ~inbox write =
  let attempt ~linked ~lines ~entries =
    let inbox =
      match page with
      | Some page when linked < entries ->
          List.mapi
            (fun i e -> if i < linked then e else page_entry page e)
            inbox
      | _ -> inbox
    in
    let sections, inbox = bounded ~lines ~entries ~sections ~inbox in
    let (w : Digest.written) = write ~sections ~inbox in
    if Digest.encoded_bytes w <= Digest.max_bytes then Ok (w, inbox)
    else Error w
  in
  (* [fits] is the digest at [lo]; [hi] is the first count not yet known to fit. *)
  let rec most f ~fits ~lo ~hi =
    if hi - lo <= 1 then (fits, lo)
    else
      let mid = (lo + hi) / 2 in
      match f mid with
      | Ok r -> most f ~fits:r ~lo:mid ~hi
      | Error _ -> most f ~fits ~lo ~hi:mid
  in
  let bare = if page = None then max_int else 0 in
  let total = List.length inbox in
  let rec go ~lines ~entries ~before =
    match attempt ~linked:bare ~lines ~entries with
    | Ok r ->
        let r, entries =
          match before with
          | None -> (r, min entries total)
          | Some b ->
              most
                (fun n -> attempt ~linked:bare ~lines ~entries:n)
                ~fits:r ~lo:entries
                ~hi:(min b total + 1)
        in
        if page = None then Ok r
        else
          Ok
            (fst
               (most
                  (fun k -> attempt ~linked:k ~lines ~entries)
                  ~fits:r ~lo:0 ~hi:(entries + 1)))
    | Error w ->
        if lines = 0 && entries = 0 then
          Error
            (Printf.sprintf "the digest is %d bytes with nothing left to cut"
               (Digest.encoded_bytes w))
        else go ~lines:(lines / 2) ~entries:(entries / 2) ~before:(Some entries)
  in
  go ~lines:max_section_lines ~entries:max_inbox_entries ~before:None

(* No digest can be sealed, for [reason]: write the notice saying so, once for [cause]
   (Mail_stopped), and answer it as written. Once told, answer [reason]; when the mailing relay has
   no hybrid key to seal it to, answer [reason] and keep that for the node's own notice. A relay message that names none yet is sealed to by the key the
   relay itself reports, since the notice holds nothing the relay does not read to mail it. The day
   is not done, so the digest goes out as soon as it can be sealed. *)
let stopped ?(transport = Relay_client.curl) (node : Node.t) ~now ~to_ ~cause
    ?member_key ~relay:(url, x25519, hybrid) reason =
  let last = Log.get_config node.log k_last_at in
  if Mail_stopped.told node ~last cause then Error reason
  else
    let hybrid =
      match hybrid with
      | Some _ -> hybrid
      | None ->
          Hybrid_relay.reported transport ~url ~encryption_key:(Some x25519)
    in
    match Seal.published hybrid with
    | None ->
        (* A machine with no hybrid key can seal the member no notice either; its pages and
           health already say so (DIG-689). *)
        if cause = Mail_stopped.No_hybrid_at_relay then
          Mail_stopped.set_unsealable node ~relay:url ~now;
        Error reason
    | Some mailer_key ->
        let* digest =
          Mail_stopped.write node ~cause ~now ~date:(local_date now)
            ~subject:(subject ~now ^ ": your mail has stopped")
            ~to_ ~relay:url ~mailer_key ?member_key ()
        in
        Ok (Some { digest; asks = []; relay = url; stopped = Some reason })

(* Write today's digest into the log and keep its mail request. One transaction: the node's open
   choices are appended, the mail key's counter moves and the digest lands together or not at all.
   A day with an empty Inbox part and no section writes nothing and answers None. A digest that
   cannot be sealed for want of a hybrid key is told to the member instead ([stopped]). *)
let rec write ?transport ?machine (node : Node.t) ~now =
  Store.ensure node.log;
  let* identity =
    Option.to_result ~none:"no identity; run digestif init"
      (Log.get_config node.log Node.k_identity)
  in
  let* to_ =
    Option.to_result ~none:"no digest email; run digestif digest email"
      (Log.get_config node.log k_email)
  in
  let* device_key = Node.device_key node in
  let* mail_key = Node.mail_key node in
  let* encryption = Node.encryption_key node in
  let fold = Node.fold node in
  let* ((url, _, hybrid) as mailing) = mailing_relay node fold in
  let stopped = stopped ?transport node ~now ~to_ ~relay:mailing in
  match (Seal.published_of_key encryption, Seal.published hybrid) with
  | Error e, _ -> stopped ~cause:Mail_stopped.No_hybrid_here e
  | Ok member_key, None ->
      stopped ~cause:Mail_stopped.No_hybrid_at_relay ~member_key
        (no_hybrid_at url)
  | Ok member_key, Some mailer_key ->
      Mail_stopped.sealable node;
      write_sealed ?machine node ~now ~identity ~to_ ~device_key ~mail_key ~fold
        ~relay:url ~member_key ~mailer_key

(* The digest itself, once both its readers have a key to seal to. *)
and write_sealed ?machine (node : Node.t) ~now ~identity ~to_ ~device_key
    ~mail_key ~fold ~relay ~member_key ~mailer_key =
  let* () =
    match Fold.find fold (Keys.public mail_key) with
    | Some { role = Mail; revoked_by = None; _ } -> Ok ()
    | _ -> Error "this machine's mail key is not admitted yet"
  in
  let report_path = Digestif_update.Schedule.report_path node.dir in
  let updates =
    Digestif_update.Report.digest_section
      (Digestif_update.Report.load report_path)
  in
  let* written =
    Log.transaction node.log (fun () ->
        ignore (append_open node);
        let machine = Option.map (fun f -> f ~now) machine in
        let sections =
          sections
            ?message:(Option.bind machine (fun (m : machine) -> m.message))
            node fold
            ~since:(Log.get_config node.log k_last_at)
            ~identity
        in
        let here =
          match machine with
          | Some { lines = _ :: _ as lines; _ } ->
              [ { Digest.title = on_your_machine; lines; urls = [] } ]
          | _ -> []
        in
        let inbox =
          match machine with
          | Some m -> m.inbox
          | None -> asks_inbox node ~now ~member_key
        in
        let did =
          match machine with
          | Some { agent_did = _ :: _ as did; _ } ->
              [
                {
                  Digest.title = your_agent_did;
                  lines = List.map fst did;
                  urls = List.map snd did;
                };
              ]
          | _ -> []
        in
        let sections =
          Option.to_list
            (Decisions.needs_phrase_section (Decisions.needs_phrase node ~now))
          @ here @ sections @ did
        in
        let sections =
          match updates with
          | Some (title, lines) ->
              sections @ [ { Digest.title; lines; urls = [] } ]
          | None -> sections
        in
        (* A day with nothing in it sends nothing, in every stage: the day is done. *)
        if inbox = [] && sections = [] then begin
          Log.set_config node.log k_last_date (local_date now);
          set_carried node [];
          Ok None
        end
        else
          let paused =
            match machine with Some { paused; _ } -> paused | None -> false
          in
          let sections =
            if not paused then sections
            else if
              List.exists
                (fun (s : Digest.section) -> s.title = on_your_machine)
                sections
            then
              List.map
                (fun (s : Digest.section) ->
                  if s.title = on_your_machine then
                    {
                      s with
                      lines = paused_line :: s.lines;
                      urls = (if s.urls = [] then [] else None :: s.urls);
                    }
                  else s)
                sections
            else
              {
                Digest.title = on_your_machine;
                lines = [ paused_line ];
                urls = [];
              }
              :: sections
          in
          let seq, prev = Node.next_position node device_key in
          let created_at = Time_fmt.of_unix now in
          let naming = Seal_naming.of_log node.log in
          let* w, inbox =
            fit
              ?page:(Option.bind machine (fun (m : machine) -> m.page))
              ~sections ~inbox
              (fun ~sections ~inbox ->
                Digest.write ~naming ~device_key ~seq ?prev ~epoch:fold.epoch
                  ~created_at ~date:(local_date now) ~to_
                  ~subject:(subject ~now) ~sections ~inbox ~mail_key
                  ~next_mail_seq:(Mail_key.next_seq node) ~member_key
                  ~mailer_key ())
          in
          let digest = Node.store node w.signed in
          Store.add_mail_request node.log ~digest ~relay
            (Digest.mail_request ~naming ~mailer_key w);
          Log.set_config node.log k_last_date (local_date now);
          Log.set_config node.log k_last_at created_at;
          set_carried node [];
          Option.iter (fun (m : machine) -> m.told ()) machine;
          Ok
            (Some
               {
                 digest;
                 asks =
                   List.filter_map
                     (fun (e : Digest.entry) ->
                       match e.action with Page _ -> None | _ -> e.hash)
                     inbox;
                 relay;
                 stopped = None;
               }))
  in
  Option.iter
    (fun (_, lines) -> Digestif_update.Report.drop report_path lines)
    updates;
  Ok written

type sent = {
  digest : string;
  result : (Relay_client.mail_status, string) result;
  kept : bool;  (** false once the request is dropped, sent or expired *)
}

(* How long a mail request is tried before it is dropped. A digest is daily, so one this old has
   been followed by newer ones, and a mailer that kept refusing it would otherwise be asked again
   every pass for ever. *)
let mail_max_age = 3. *. 86_400.

(* Send every kept mail request whose digest the mailing relay already holds. A request is dropped
   on sent or already_sent and kept on anything else, to be sent again on a later pass, until it is
   [mail_max_age] old: then a failure, or a digest the relay still does not hold, drops it. *)
let send ?(transport = Relay_client.curl) ?now (node : Node.t) =
  Store.ensure node.log;
  let now = match now with Some t -> t | None -> Unix.gettimeofday () in
  match Node.device_key node with
  | Error e -> Error e
  | Ok key ->
      Ok
        (List.filter_map
           (fun (r : Store.mail_request) ->
             let expired =
               match Time_fmt.to_unix r.created_at with
               | Some t -> now -. t >= mail_max_age
               | None -> false
             in
             let give_up m =
               Store.drop_mail_request node.log r.digest;
               Mail_stopped.unsent node r.digest;
               Some
                 {
                   digest = r.digest;
                   result =
                     Error
                       (Printf.sprintf "dropped after %.0f days: %s"
                          (mail_max_age /. 86_400.) m);
                   kept = false;
                 }
             in
             if not (Log.held_by node.log ~relay:r.relay r.digest) then
               if expired then give_up "the mailing relay never held the digest"
               else None
             else
               match
                 Relay_client.mail transport ~base:r.relay ~key r.request
               with
               | Ok status ->
                   Store.drop_mail_request node.log r.digest;
                   Some { digest = r.digest; result = Ok status; kept = false }
               | Error e ->
                   let m = Relay_client.error_to_string e in
                   if expired then give_up m
                   else (
                     Store.mail_request_failed node.log r.digest m;
                     Some { digest = r.digest; result = Error m; kept = true }))
           (Store.mail_requests node.log))
