(* Items on the wire (docs/protocol.md, Items): the item itself, its To, and the bodies of the
   envelopes that carry it, answer it, close it and pick on it, with the rules every node reads the
   same way from them: which close stands, and when a question or a choice closes with no close of
   its own. Nothing here touches the log or the store.

     item:        { "to": "circle", "item": <item> }
                  { "to": [ "ed25519:..." ], "sealed": <sealed item> }
     item_answer: { "item": "sha256:...", "text": "...", "voice": "person" }
                  { "item": "sha256:...", "to": [ ... ], "sealed": <sealed { text, voice }> }
     item_close:  { "item": "sha256:...", "closed": true, "answer": "sha256:...", "voice": "agent" }
                  { "item": "sha256:...", "to": [ ... ], "sealed": <sealed { closed, answer, voice }> }
     decision:    { "item": "sha256:...", "sealed": <sealed { "option": "..." }> } *)

module Gen = Ai_digestif_digestif_node
module Subject = Gen.Item_subject

let kinds = List.map Gen.Item_kind.to_string Gen.Item_kind.all

(* Every caller asks only whether a subject is in the list. *)
let subjects = List.map Subject.to_string Subject.all

(* The generated subject a string names, None for one this node does not know. *)
let subject_of = function
  | Some s -> Result.to_option (Subject.of_string s)
  | None -> None

(* Local is a property of the subject, fixed here and never set per item: a local item is never on
   the wire, mailed or shown off the machine. *)
let local_subject subject =
  match subject_of subject with
  | Some
      ( Subject.Repositories | Folder_access | Skipped_projects | Could_not_run
      | Inbox_agent_failed | Send_invite | Review ) ->
      true
  | Some
      ( Subject.Note_question | Intro | Share | Work | Credit | Adoption
      | Behavior | Practice | Suggestion | Join | Paused | Approval
      | Invites_halted | Note_ready | Pause_coming | Mail_stopped | Undefined _
        )
  | None ->
      false

(* ISS-81607: the title the digest carries for a local notice whose own title names what is on the
   machine (a folder), fixed by the subject so the digest counts the notice and names nothing. A run
   that could not says why in its detail alone, and its digest title sends the member there. *)
let off_machine_title subject =
  match subject_of subject with
  | Some Subject.Folder_access ->
      Some "Digestif cannot read some of your sessions on your machine."
  | Some Subject.Could_not_run ->
      Some "Digestif could not run today. Open it on your machine to see why."
  | Some Subject.Send_invite ->
      Some "An invite waits for you to send on your machine."
  | _ -> None

(* DIG-355: where on this machine a node's notice is acted on, and the one line that says what to do
   there. Both are fixed by the subject, so neither can name a repository, a path or a failure. *)
let notice_page subject =
  match Subject.of_string subject with
  | Ok Subject.Repositories ->
      Some "/settings/repositories/edit?status=undecided"
  | Ok (Subject.Note_ready | Pause_coming) -> Some "/feed"
  | Ok Subject.Could_not_run -> Some "/settings/note-log"
  | Ok Subject.Invites_halted -> Some "/members"
  | Ok Subject.Inbox_agent_failed -> Some "/settings/inbox-agent/log"
  | _ -> None

let notice_instruction subject =
  match Subject.of_string subject with
  | Ok Subject.Repositories ->
      Some
        "Decide whether Digestif may read it. Nothing is read until you say so."
  | Ok Subject.Note_ready ->
      Some "Read the note and approve it, edit it or dismiss it."
  | Ok Subject.Invites_halted ->
      Some
        "Remove the revoked admin from their member page, or wait for the \
         release naming the new signers; nothing admits anyone until then."
  | Ok Subject.Could_not_run -> Some "Open the log to see where the run failed."
  | Ok Subject.Inbox_agent_failed ->
      Some "Open the log to see what the run did before it failed."
  | Ok Subject.Pause_coming ->
      Some "Approve the waiting note before the pause, or Digestif pauses."
  | Ok Subject.Send_invite ->
      Some "Send the email below from your own address, then mark it sent."
  | Ok Subject.Folder_access ->
      Some
        "On macOS, open System Settings, Privacy and Security, Full Disk \
         Access, and add the Digestif node. Until then no session in this \
         folder is read."
  | _ -> None

(* The subjects a member writes on New item; every other subject comes from an agent or the node. *)
let member_subjects = List.map Subject.to_string [ Intro; Suggestion ]

(* A question with no answer this long after it was sent closes by itself. *)
let question_lapse = 7.0 *. 86_400.0

(* DIG-544: an answer signed at [t] counts when it is strictly before [until], the question's
   lapse; one signed at the lapse or after it is late. The one expression every reading of the
   lapse uses: the fold that counts answers, and the node that refuses one (DIG-86). *)
let before_lapse t ~until = t < until

type option_ = { id : string; label : string; recommended : bool }

(* DIG-842: one idea a credit names, as data beside the words in [detail], which every reader that
   does not know the field still shows. *)
type credit_idea = {
  i_title : string;
  i_link : string option;  (** where the work was filed; none for a practice *)
  i_taken : string option;
  i_quote : string option;
}

(* DIG-851: where the work filed for a credit's idea stands, as the adopter's tracker says it.
   [done] is finished work on a tracker that knows no merge, [closed] work that will not be done;
   [released] is said only by a tracker or repository that has releases. *)
let work_statuses =
  List.map Gen.Credit_work_status.to_string Gen.Credit_work_status.all

(* The statuses nothing follows, so the work is read no more. *)
let work_final status =
  match Gen.Credit_work_status.of_string status with
  | Ok (Released | Closed) -> true
  | Ok (Open | Done | Merged | Undefined _) | Error _ -> false

type t = {
  kind : string;
  subject : string option;
  voice : string;  (** person, agent or node *)
  title : string;
  detail : string;
  about : string option;
  quote : string option;
      (** the words of the [about] message that produced it, verbatim
          (ISS-85463) *)
  options : option_ list;  (** a choice's; empty otherwise *)
  default : string option;  (** a choice's option with no pick *)
  deadline : string option;  (** when a choice's default takes effect *)
  adopted : string option;
      (** a credit's or an adoption record's: how the idea was adopted,
          [as_work] or [as_how_agent_works] *)
  link : string option;
      (** work's or a credit's: where the idea was filed, or already was
          (DIG-124). An adoption record carries none. *)
  credit : string option;
      (** an adoption record's: the hash of the credit envelope it counts *)
  ideas : credit_idea list;
      (** a credit's: the ideas it names (DIG-842); empty on every other subject
          and on a credit written as words alone *)
}

(* DIG-807: an adoption record says who adopted an idea; it is sealed to the source readers and
   never shown as an Inbox item. *)
let adoption_subject subject = subject_of subject = Some Subject.Adoption

(* The subjects whose [adopted] is read: a credit's and an adoption record's. *)
let adopted_subject subject =
  match subject_of subject with
  | Some (Subject.Credit | Adoption) -> true
  | _ -> false

(* DIG-124: the subjects that carry where an idea was filed. *)
let link_subject subject =
  match subject_of subject with
  | Some (Subject.Work | Credit) -> true
  | _ -> false

(* ISS-85004: how a credit's idea was adopted. A credit with none reads [as_work], which is what
   every credit before the field was. *)
let adopted_values = [ "as_work"; "as_how_agent_works" ]

let adopted_of t =
  if not (adopted_subject t.subject) then None
  else Some (Option.value t.adopted ~default:"as_work")

type to_ = Circle | Members of string list  (** identities *)

let get name = function `Assoc f -> List.assoc_opt name f | _ -> None

let str_field name j =
  match get name j with Some (`String s) -> Some s | _ -> None

(* DIG-555: a choice's deadline is in the protocol's Z form, like every time on the wire, or the item
   is malformed. Time_fmt.to_unix reads any other as nothing, so no pick would ever count. *)
let deadline_message =
  "a choice's deadline is not in the Z form, such as 2026-12-01T10:00:00.000Z"

let deadline_error t =
  match t.deadline with
  | Some d
    when (t.kind = Gen.Item_kind.(to_string Choice))
         && not (Digestif_core.Time_fmt.is_z d) ->
      Some deadline_message
  | _ -> None

let opt_pair name = function Some v -> [ (name, `String v) ] | None -> []

(* A reader treats a missing or unknown voice as the agent's. *)
let voice_of ?(allowed = List.map Gen.Voice.to_string Gen.Voice.all) j =
  match str_field "voice" j with
  | Some v when List.mem v allowed -> v
  | _ -> Gen.Voice.(to_string Agent)

let option_json o : Yojson.Safe.t =
  `Assoc
    ([ ("id", `String o.id); ("label", `String o.label) ]
    @ if o.recommended then [ ("recommended", `Bool true) ] else [])

let idea_json i : Yojson.Safe.t =
  `Assoc
    ([ ("title", `String i.i_title) ]
    @ opt_pair "link" i.i_link @ opt_pair "taken" i.i_taken
    @ opt_pair "quote" i.i_quote)

(* The ideas a JSON list holds: each with a title, anything else left out. *)
let ideas_of_json = function
  | Some (`List l) ->
      List.filter_map
        (fun j ->
          let text name =
            match str_field name j with
            | Some s when String.trim s <> "" -> Some (String.trim s)
            | _ -> None
          in
          Option.map
            (fun i_title ->
              {
                i_title;
                i_link = text "link";
                i_taken = text "taken";
                i_quote = text "quote";
              })
            (text "title"))
        l
  | _ -> []

let ideas_pair = function
  | [] -> []
  | l -> [ ("ideas", `List (List.map idea_json l)) ]

(* The [(link, status)] pairs of a work report; an entry with no link or a status this node does
   not know is left out. *)
let work_of_json = function
  | Some (`List l) ->
      List.filter_map
        (fun j ->
          match (str_field "link" j, str_field "status" j) with
          | Some link, Some status
            when String.trim link <> "" && List.mem status work_statuses ->
              Some (String.trim link, status)
          | _ -> None)
        l
  | _ -> []

let work_json l : Yojson.Safe.t =
  `List
    (List.map
       (fun (link, status) ->
         `Assoc [ ("link", `String link); ("status", `String status) ])
       l)

let to_json t : Yojson.Safe.t =
  `Assoc
    ([ ("kind", `String t.kind) ]
    @ opt_pair "subject" t.subject
    @ [
        ("voice", `String t.voice);
        ("title", `String t.title);
        ("detail", `String t.detail);
      ]
    @ opt_pair "about" t.about
    @ (if t.about = None then [] else opt_pair "quote" t.quote)
    @ (if adopted_subject t.subject then opt_pair "adopted" t.adopted else [])
    @ (if link_subject t.subject then opt_pair "link" t.link else [])
    @ (if adoption_subject t.subject then opt_pair "credit" t.credit else [])
    @ (if t.subject = Some Subject.(to_string Credit) then ideas_pair t.ideas
       else [])
    @
    if t.kind = Gen.Item_kind.(to_string Choice) then
      [ ("options", `List (List.map option_json t.options)) ]
      @ opt_pair "default" t.default
      @ opt_pair "deadline" t.deadline
    else [])

let ( let* ) = Result.bind

let options_of j =
  match get "options" j with
  | Some (`List l) ->
      List.fold_right
        (fun o acc ->
          let* acc = acc in
          match (str_field "id" o, str_field "label" o) with
          | Some id, Some label ->
              Ok
                ({
                   id;
                   label;
                   recommended = get "recommended" o = Some (`Bool true);
                 }
                :: acc)
          | _ -> Error "an option needs an id and a label")
        l (Ok [])
  | _ -> Error "a choice needs options"

(* An item as the wire carries it, or why it is malformed. A kind this node does not know is an
   error too: a node ignores an item when it cannot tell what it asks of its reader. *)
let of_json j =
  let* kind =
    match str_field "kind" j with
    | Some k when List.mem k kinds -> Ok k
    | _ -> Error "an unknown kind"
  in
  let* title =
    match str_field "title" j with
    | Some t when String.trim t <> "" -> Ok t
    | _ -> Error "an item needs a title"
  in
  let detail = Option.value (str_field "detail" j) ~default:"" in
  let subject =
    match str_field "subject" j with
    | Some s when List.mem s subjects -> Some s
    | _ -> None
  in
  let non_blank name =
    match str_field name j with
    | Some s when String.trim s <> "" -> Some (String.trim s)
    | _ -> None
  in
  let* () =
    if
      subject = Some Subject.(to_string Adoption)
      && (non_blank "about" = None || non_blank "credit" = None)
    then Error "an adoption record needs about and credit"
    else Ok ()
  in
  let* options, default, deadline =
    if kind <> Gen.Item_kind.(to_string Choice) then Ok ([], None, None)
    else
      let* options = options_of j in
      let ids = List.map (fun o -> o.id) options in
      let default = str_field "default" j in
      if List.length options < 2 then Error "a choice needs two options"
      else if List.length (List.sort_uniq compare ids) <> List.length ids then
        Error "an option id is repeated"
      else if List.length (List.filter (fun o -> o.recommended) options) > 1
      then Error "more than one option is recommended"
      else
        match default with
        | Some d when List.mem d ids -> (
            match get "deadline" j with
            | None | Some `Null -> Ok (options, default, None)
            | Some (`String z) when Digestif_core.Time_fmt.is_z z ->
                Ok (options, default, Some z)
            | Some _ -> Error deadline_message)
        | _ -> Error "a choice's default names no option"
  in
  Ok
    {
      kind;
      subject;
      voice = voice_of j;
      title;
      detail;
      about = str_field "about" j;
      quote =
        (match (str_field "about" j, str_field "quote" j) with
        | Some _, Some q when String.trim q <> "" -> Some q
        | _ -> None);
      options;
      default;
      deadline;
      adopted =
        (match str_field "adopted" j with
        | Some a when adopted_subject subject && List.mem a adopted_values ->
            Some a
        | _ -> None);
      link =
        (match str_field "link" j with
        | Some l when link_subject subject && String.trim l <> "" ->
            Some (String.trim l)
        | _ -> None);
      credit = (if adoption_subject subject then non_blank "credit" else None);
      ideas =
        (if subject = Some Subject.(to_string Credit) then
           ideas_of_json (get "ideas" j)
         else []);
    }

(* What the deny layer reads of an item before it is signed: every word a reader is shown. *)
let words t =
  String.concat "\n"
    ((t.title :: t.detail :: List.map (fun o -> o.label) t.options)
     @ Option.to_list t.quote
     @ List.concat_map
         (fun i ->
           (i.i_title :: Option.to_list i.i_taken) @ Option.to_list i.i_quote)
         t.ideas
    |> List.filter (( <> ) ""))

let to_list = function Circle -> [] | Members l -> l

let to_field to_ : string * Yojson.Safe.t =
  match to_ with
  | Circle -> ("to", `String "circle")
  | Members l -> ("to", `List (List.map (fun s -> `String s) l))

let to_of j =
  match get "to" j with
  | Some (`String "circle") -> Some Circle
  | Some (`List (_ :: _ as l)) ->
      let ids =
        List.filter_map (function `String s -> Some s | _ -> None) l
      in
      if List.length ids = List.length l then Some (Members ids) else None
  | _ -> None

(* The recipients a named body is sealed to, every reader and the author, each by the X-Wing key it
   publishes (Seal.seal_published), and how its entries name them (Seal_naming). *)
type sealing = {
  naming : Digestif_mail.Seal.naming;
  keys : Digestif_mail.Seal.published list;
}

let sealing ~naming keys = { naming; keys }

(* What a circle body, sealed to nobody, is given. *)
let no_keys = { naming = Digestif_mail.Seal.By_key; keys = [] }

let seal ~(keys : sealing) plaintext =
  Digestif_mail.Seal.seal_published ~naming:keys.naming ~recipients:keys.keys
    plaintext

let item_body ~to_ ~keys t : Yojson.Safe.t =
  match to_ with
  | Circle -> `Assoc [ to_field Circle; ("item", to_json t) ]
  | Members _ -> `Assoc [ to_field to_; ("sealed", seal ~keys (to_json t)) ]

(* An answer or a close follows its item's To: plaintext beside the item's hash on a circle item,
   sealed to every reader of a named one. *)
let follow_body ~item ~to_ ~keys fields : Yojson.Safe.t =
  match to_ with
  | Circle -> `Assoc (("item", `String item) :: fields)
  | Members _ ->
      `Assoc
        [
          ("item", `String item);
          to_field to_;
          ("sealed", seal ~keys (`Assoc fields));
        ]

let answer_body ~item ~to_ ~keys ~text ~voice =
  follow_body ~item ~to_ ~keys
    [ ("text", `String text); ("voice", `String voice) ]

(* DIG-851: a work report on a credit: an item_answer whose [work] says where each filed link
   stands, with the same said in [text] for a node that does not read the field. *)
let work_body ~item ~to_ ~keys ~text ~work =
  follow_body ~item ~to_ ~keys
    [
      ("text", `String text);
      ("voice", `String Gen.Voice.(to_string Agent));
      ("work", work_json work);
    ]

let close_body ~item ~to_ ~keys ~closed ?answer ~voice () =
  follow_body ~item ~to_ ~keys
    ([ ("closed", `Bool closed) ]
    @ opt_pair "answer" answer
    @ [ ("voice", `String voice) ])

(* A pick is a decision sealed to the picker and the choice's author. *)
let pick_body ~item ~keys ~option : Yojson.Safe.t =
  `Assoc
    [
      ("item", `String item);
      ("sealed", seal ~keys (`Assoc [ ("option", `String option) ]));
    ]

let open_sealed ~priv body =
  match get "sealed" body with
  | None -> None
  | Some s -> Result.to_option (Digestif_mail.Seal.open_with priv s)

(* The item an "item" body carries, when this member can read it: every circle item, and a named
   one sealed to them. A malformed or unknown item reads as None, as one sealed to someone else. *)
let read_item ~priv body =
  match to_of body with
  | None -> None
  | Some Circle ->
      Option.bind (get "item" body) (fun j ->
          Option.map (fun t -> (Circle, t)) (Result.to_option (of_json j)))
  | Some (Members _ as to_) ->
      Option.bind (open_sealed ~priv body) (fun j ->
          Option.map (fun t -> (to_, t)) (Result.to_option (of_json j)))

(* The fields an answer or a close carries, in the clear or opened. *)
let read_follow ~priv body =
  match str_field "item" body with
  | None -> None
  | Some item -> (
      match get "sealed" body with
      | None -> Some (item, body)
      | Some _ -> Option.map (fun j -> (item, j)) (open_sealed ~priv body))

type answer = {
  a_item : string;
  text : string;
  a_voice : string;
  a_work : (string * string) list;
      (** a work report's statuses (DIG-851); empty on a reply *)
}

let read_answer ~priv body =
  Option.bind (read_follow ~priv body) (fun (item, j) ->
      match str_field "text" j with
      | Some text ->
          Some
            {
              a_item = item;
              text;
              a_voice =
                voice_of
                  ~allowed:Gen.Voice.[ to_string Person; to_string Agent ]
                  j;
              a_work = work_of_json (get "work" j);
            }
      | None -> None)

type close = {
  c_item : string;
  closed : bool;
  answer : string option;
  c_voice : string;
}

let read_close ~priv body =
  Option.bind (read_follow ~priv body) (fun (item, j) ->
      match get "closed" j with
      | Some (`Bool closed) ->
          Some
            {
              c_item = item;
              closed;
              answer = str_field "answer" j;
              c_voice =
                voice_of
                  ~allowed:Gen.Voice.[ to_string Person; to_string Agent ]
                  j;
            }
      | _ -> None)

(* The choice a decision picks on and the option, when it is a pick this member can open; a
   decision on an ask names no item. *)
let read_pick ~priv body =
  match str_field "item" body with
  | None -> None
  | Some item ->
      Option.bind (open_sealed ~priv body) (fun j ->
          Option.map (fun o -> (item, o)) (str_field "option" j))

(* Which close stands: the newest in the person's voice, by signed time and then hash, and with
   none the newest in the agent's. [closes] are (voice, at, hash, value), each [at] in the Z form.
   DIG-106: the signed time decides, never the text of [at]: the Z form takes zero to three fraction
   digits, and as text "00.5Z" sorts before "00Z" though it is half a second later. *)
let standing closes =
  let unix at = Option.value (Digestif_core.Time_fmt.to_unix at) ~default:0.0 in
  let newest voice =
    List.filter (fun (v, _, _, _) -> v = voice) closes
    |> List.sort (fun (_, a, h, _) (_, b, g, _) ->
        compare (unix b, g) (unix a, h))
    |> function
    | x :: _ -> Some x
    | [] -> None
  in
  match newest Gen.Voice.(to_string Person) with
  | Some x -> Some x
  | None -> newest Gen.Voice.(to_string Agent)

(* Whether a choice is closed by its picks: one addressed to one member on that member's first
   pick, one addressed to several when every member it names has picked; a circle choice, and a
   suggestion, never by picks. [picked] is the identities with a pick that counts. *)
let closed_by_picks ~subject ~to_ ~picked =
  subject <> Some Subject.(to_string Suggestion)
  &&
  match to_ with
  | Circle -> false
  | Members l -> l <> [] && List.for_all (fun m -> List.mem m picked) l

(* When the item closes by the clock, with no close of its own: a question with no answer a week
   after it was sent, a choice at its deadline. *)
let closes_at ~kind ~sent ~deadline ~answered =
  match Gen.Item_kind.of_string kind with
  | Ok Question when not answered -> Some (sent +. question_lapse)
  | Ok Choice -> deadline
  | _ -> None

(* DIG-88: when an item its author reopened closes by the clock. A reopen starts a new week from
   its signed time [reopened]: a question closes by itself at the end of that week unless someone
   other than its author answered inside it ([answered]), and a choice at the earlier of its
   deadline and the end of that week, whoever picked, since a reader's phone reads no other
   reader's pick. *)
let reopened_closes_at ~kind ~reopened ~deadline ~answered =
  let week = reopened +. question_lapse in
  match Gen.Item_kind.of_string kind with
  | Ok Question when not answered -> Some week
  | Ok Choice ->
      Some (match deadline with Some d -> Float.min d week | None -> week)
  | _ -> None
