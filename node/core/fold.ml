(* The admission fold (protocol.md, The admission fold). A relay folds in its own relay order; a node
   reads several relays whose orders differ, so it folds the union in one order every node agrees on:
   the root (a circle envelope, or a founding dinner) first, then every other circle-state envelope by (created_at, hash), applied in
   passes until a pass applies nothing. An envelope whose prerequisite has not arrived (a join before
   its dinner, a device before its identity) waits for a later pass rather than failing, so two nodes
   holding the same envelopes compute the same fold whatever order the relays delivered them in. An
   invite's expiry is judged against the join's created_at; relays enforce it against their own
   clocks.

   A revoked key is read by its cutoff, never by where its envelopes fall in that order: a device key
   at or below the revoke's after_seq and none above, a mail key the envelopes mail_read lists and no
   other. created_at is the author's clock, and so the thief's once a key is stolen. An envelope past
   a cutoff that folded anyway (its created_at put it ahead of the revoke) is left out and the whole
   fold run again, since it may have admitted keys or guests of its own. *)

module Hashes = Set.Make (String)

type entry = {
  hash : string;
  envelope : Envelope.t;
  body : Yojson.Safe.t option;
}

type key_state = {
  key : string;
  role : Bodies.role;
  identity : string;
  admitted_by : string;
  join_epoch : int;
  mutable revoked_by : string option;
  mutable after_seq : int option;
      (** A revoked device key's cutoff: the highest seq still read from it. *)
  mutable mail_read : Hashes.t option;
      (** A revoked mail key's cutoff: the envelope hashes still read from it.
      *)
}

type invite = {
  invite_key : string;
  dinner : string;
  host_identity : string;
  expires_at : float;
  mutable spent_by : string option;
  mutable cancelled_by : string option;
      (** the invite_cancel that withdrew it: no join is admitted on it after *)
  replaces : Approval.replacement option;
      (** a re-invite's, once its admission verified: the join revokes it *)
}

(* The circle's signer set as the fold holds it at one point (protocol.md, The admission fold): the
   circle root's admins, or for a circle founded at a dinner the release signer set this build
   starts from, changed by each signer_set that verifies against it and each release_revocation one
   of its keys signed. It is what an admin-signed revoke is judged by (protocol.md, revoke). *)
and signer_set = {
  mutable s_keys : string list;
  mutable s_bound : (string * string) list;
      (** key -> the identity it is bound to *)
  s_revoked : (string, unit) Hashtbl.t;
  mutable s_adopted : string list;
      (** the bytes of every signers document adopted into the set, never
          adopted again *)
}

and t = {
  root : string;
  mutable epoch : int;
  keys : (string, key_state) Hashtbl.t;
  invites : (string, invite) Hashtbl.t;
  dinners : (string, string) Hashtbl.t;  (** dinner hash -> host identity *)
  dinner_authors : (string, string) Hashtbl.t;
      (** dinner hash -> the device key that wrote it *)
  joins : (string, string * float) Hashtbl.t;
      (** identity -> the dinner its join named, and the join's created_at *)
  admitted_by_host : (string, string) Hashtbl.t;
      (** identity -> the host identity whose dinner admitted it *)
  cards : (string, Bodies.card * string) Hashtbl.t;
      (** identity -> card, envelope hash *)
  relays : (string, Bodies.relay) Hashtbl.t;
  relay_operators : (string, string) Hashtbl.t;
      (** relay url -> the identity whose device wrote the relay's newest relay
          message, in fold order: the relay's operator (docs/releases.md, Who
          operates a relay) *)
  revokes : (string, entry) Hashtbl.t;  (** revoke envelope hash -> entry *)
  mutable signer_sets : entry list;
      (** every signer_set the fold applied, newest first ([signer_sets]) *)
  mutable root_admins : Approval.signer list option;
      (** the admins a circle root names ([root_admins]) *)
  mutable signer_set : signer_set option;
      (** the signer set at this point of the fold ([admin_bindings]) *)
  mutable binding_history : (string * (string * string option) list) list;
      (** every signer set the fold held, newest applied first, beside the
          created_at of the envelope that set it ([admin_bindings_at]) *)
  replaced : (string, string) Hashtbl.t;
      (** identity a re-invite replaced -> the identity that took its place *)
  mutable dropped_admins : bool;
      (** a re-invite took a key out of the circle's own signer set *)
  mutable applied : string list;  (** in application order *)
  mutable rejected : (string * string) list;  (** hash, reason *)
  mutable waiting : (string * string) list;  (** hash, what it waits for *)
}

type outcome = Applied | Waiting of string | Rejected of string

let empty root =
  {
    root;
    epoch = 0;
    keys = Hashtbl.create 64;
    invites = Hashtbl.create 64;
    dinners = Hashtbl.create 8;
    dinner_authors = Hashtbl.create 8;
    joins = Hashtbl.create 16;
    admitted_by_host = Hashtbl.create 16;
    cards = Hashtbl.create 16;
    relays = Hashtbl.create 8;
    relay_operators = Hashtbl.create 8;
    revokes = Hashtbl.create 8;
    signer_sets = [];
    root_admins = None;
    signer_set = None;
    binding_history = [];
    replaced = Hashtbl.create 2;
    dropped_admins = false;
    applied = [];
    rejected = [];
    waiting = [];
  }

let find t key = Hashtbl.find_opt t.keys key

(* The identity operating [url]: whose device wrote the relay's newest relay message. *)
let relay_operator t url = Hashtbl.find_opt t.relay_operators url

let order a b =
  match compare a.envelope.created_at b.envelope.created_at with
  | 0 -> compare a.hash b.hash
  | c -> c

(* Whether a revoked key's envelope at [seq] with [hash] is inside the key's cutoff. *)
let within_cutoff k ~seq ~hash =
  match (k.after_seq, k.mail_read) with
  | Some cutoff, _ -> seq <= cutoff
  | None, Some hashes -> Hashes.mem hash hashes
  | None, None -> false

(* The author may speak for this entry: admitted, and unrevoked or inside its cutoff. *)
let author_in_force t entry key =
  match find t key with
  | None -> None
  | Some k -> (
      match k.revoked_by with
      | None -> Some k
      | Some _ ->
          if within_cutoff k ~seq:entry.envelope.seq ~hash:entry.hash then
            Some k
          else None)

(* A node must not read this envelope: its author is revoked and it is outside the cutoff. *)
let past_cutoff_at t ~author ~seq ~hash =
  match find t author with
  | Some ({ revoked_by = Some _; _ } as k) -> not (within_cutoff k ~seq ~hash)
  | _ -> false

let past_cutoff t entry =
  past_cutoff_at t ~author:entry.envelope.author ~seq:entry.envelope.seq
    ~hash:entry.hash

let admit t ~key ~role ~identity ~admitted_by ~join_epoch =
  if not (Hashtbl.mem t.keys key) then
    Hashtbl.replace t.keys key
      {
        key;
        role;
        identity;
        admitted_by;
        join_epoch;
        revoked_by = None;
        after_seq = None;
        mail_read = None;
      }

(* The re-invite a guest's admission carries, only when the admission is this circle's, for this
   invite key, and signed by every key it needs of the signer set the fold holds, no key of which is
   revoked (protocol.md, The admission fold). A relay refuses a dinner whose admission is not; a node
   checks it again here, since any member writes a dinner and this one revokes somebody. *)
let verified_replacement t (g : Bodies.guest) =
  match (g.admission, t.signer_set) with
  | Some a, Some s when not (List.exists (Hashtbl.mem s.s_revoked) s.s_keys)
    -> (
      match Jcs.parse_unique a.document with
      | Ok (`Assoc f as j)
        when List.assoc_opt "format" f
             = Some (`String Approval.admission_format)
             && List.assoc_opt "circle" f = Some (`String t.root)
             && List.assoc_opt "invite_key" f = Some (`String g.invite_key) -> (
          match Approval.replacement_of_admission j with
          | Ok (Some r) ->
              let current =
                List.map
                  (fun key ->
                    {
                      Approval.name = key;
                      key;
                      identity = List.assoc_opt key s.s_bound;
                    })
                  s.s_keys
              in
              let signed key =
                List.exists
                  (fun (x : Approval.signature) ->
                    x.key = key
                    && Approval.verifies ~kind:Invite ~document:a.document ~key
                         ~signature:x.signature)
                  a.signatures
              in
              if
                List.for_all signed
                  (Approval.invite_signers ~current a.document)
              then Some r
              else None
          | _ -> None)
      | _ -> None)
  | _ -> None

let record_dinner t ~hash ~author (d : Bodies.dinner) =
  Hashtbl.replace t.dinners hash d.host;
  Hashtbl.replace t.dinner_authors hash author;
  List.iter
    (fun (g : Bodies.guest) ->
      if not (Hashtbl.mem t.invites g.invite_key) then
        match Time_fmt.to_unix g.expires_at with
        | Some expires_at ->
            Hashtbl.replace t.invites g.invite_key
              {
                invite_key = g.invite_key;
                dinner = hash;
                host_identity = d.host;
                expires_at;
                spent_by = None;
                cancelled_by = None;
                replaces = verified_replacement t g;
              }
        | None -> ())
    d.guests

let parse_body entry parse =
  match entry.body with
  | None -> Error "body withheld or dropped"
  | Some b -> parse b

(* ---- the signer set (protocol.md, The admission fold; revoke) ---- *)

(* The release signer set this build was made with: where a circle founded at a dinner starts. *)
let release_signers () =
  match Approval.parse_signers Release_signers_data.json with
  | Ok s -> s
  | Error e -> failwith ("node/update/release-signers.json: " ^ e)

let signer_set_of (signers : Approval.signer list) =
  {
    s_keys = List.map (fun (s : Approval.signer) -> s.key) signers;
    s_bound =
      List.filter_map
        (fun (s : Approval.signer) ->
          Option.map (fun i -> (s.key, i)) s.identity)
        signers;
    s_revoked = Hashtbl.create 2;
    s_adopted = [];
  }

(* A circle root's admins, each bound to its own identity, or, for a root naming one admin and no
   identity, to the root's host, since only the founder writes the root (protocol.md, circle). *)
let root_signer_set ~host (admins : Approval.signer list) =
  match admins with
  | [ ({ identity = None; _ } as only) ] ->
      signer_set_of [ { only with identity = Some host } ]
  | l -> signer_set_of l

let halted s = List.exists (Hashtbl.mem s.s_revoked) s.s_keys

(* A signer_set adopted under the rule of a change (Signed_document.check_change): every key of the
   set held signed it, every key it names signed it, and it names at least two keys, none twice and
   none revoked. It binds every key afresh. One that does not verify, or whose body or document is
   not wholly of its shape, changes nothing: posting one grants nothing. A document already adopted
   is never adopted again, as Digestif_update.Policy.adopt_sets refuses one: a removal followed by a
   replay of the promotion it undid would otherwise verify again against the smaller set and seat
   the removed admin. The set the fold starts from (the root's admins, or the release signers) was
   adopted from no document, so nothing is seen before the first change. *)
let adopt_signer_set s body =
  let ( let* ) = Result.bind in
  let adopted =
    let* bytes, signatures =
      Signed_document.of_body (Option.value body ~default:`Null)
    in
    let* next = Signed_document.parse_signers bytes in
    let keys = List.map (fun (n : Approval.signer) -> n.key) next.signers in
    let* () =
      Result.map_error
        (fun (_ : Signed_document.change_refusal) -> "refused")
        (Signed_document.check_change ~adopted:s.s_adopted ~current:s.s_keys
           ~revoked:(Hashtbl.mem s.s_revoked) ~bytes ~signatures keys)
    in
    Ok (bytes, next.signers)
  in
  match adopted with
  | Error _ -> ()
  | Ok (bytes, signers) ->
      let n = signer_set_of signers in
      s.s_keys <- n.s_keys;
      s.s_bound <- n.s_bound;
      s.s_adopted <- bytes :: s.s_adopted

(* A release_revocation honoured when any key of the set signed it, revoked or not, as
   Digestif_update.Policy.apply_revocations does (Signed_document.revocation_honoured). *)
let apply_set_revocation s body =
  match Signed_document.of_body (Option.value body ~default:`Null) with
  | Error _ -> ()
  | Ok (bytes, signatures) -> (
      match Signed_document.parse_revocation bytes with
      | Error _ -> ()
      | Ok r ->
          if
            Signed_document.revocation_honoured ~current:s.s_keys bytes
              signatures
          then Hashtbl.replace s.s_revoked r.revoked_key ())

(* The identity an admin key revokes as (protocol.md, revoke): Error unless [key] is in the set, no
   key of the set is revoked, and every key of the set is bound, since a set with an unbound key
   cannot tell a sitting admin from a member. *)
let admin_identity t key =
  match t.signer_set with
  | None -> Error "no signer set"
  | Some s when not (List.mem key s.s_keys) ->
      Error ("by " ^ key ^ " is not a key of the signer set")
  | Some s when halted s -> Error "a revoked key is in the signer set"
  | Some s -> (
      match
        List.find_opt (fun k -> not (List.mem_assoc k s.s_bound)) s.s_keys
      with
      | Some k ->
          Error ("the signer set's key " ^ k ^ " is bound to no identity")
      | None -> Ok (List.assoc key s.s_bound))

(* Whether a key of the signer set is bound to [identity]: they are a sitting admin. *)
let seats t identity =
  match t.signer_set with
  | None -> false
  | Some s ->
      List.exists (fun k -> List.assoc_opt k s.s_bound = Some identity) s.s_keys

(* The signer set the fold ended on, each key with the identity it is bound to, if any. *)
let admin_bindings t =
  match t.signer_set with
  | None -> []
  | Some s -> List.map (fun k -> (k, List.assoc_opt k s.s_bound)) s.s_keys

(* The signer set the fold holds once [entry] changed it, recorded at the entry's created_at. *)
let record_bindings t entry =
  t.binding_history <-
    (entry.envelope.created_at, admin_bindings t) :: t.binding_history

(* The signer set the fold held at [at], each key with the identity it is bound to, if any: the set
   after every circle-state envelope ordered at or before [at] (protocol.md, Member review). Before
   the root, no set. *)
let admin_bindings_at t ~at =
  match List.find_opt (fun (c, _) -> c <= at) t.binding_history with
  | Some (_, b) -> b
  | None -> []

(* Whether a key of the signer set the fold held at [at] is bound to [identity]: they sat as an
   admin then, which is what a Keep dated [at] is judged by. *)
let seated_at t ~at identity =
  List.exists (fun (_, i) -> i = Some identity) (admin_bindings_at t ~at)

(* The identity that took [identity]'s place by a re-invite, if one did. *)
let replaced_by t identity = Hashtbl.find_opt t.replaced identity

(* Whether a re-invite took a key out of the circle's own signer set. *)
let dropped_admins t = t.dropped_admins

(* The root is a circle envelope, or the dinner that founded a circle at a dinner (protocol.md, The
   admission fold, step 1): either admits its host and authoring device and records its guests. *)
let apply_root ~release_signers t entry =
  let kind = entry.envelope.kind in
  let ( let* ) = Result.bind in
  let parse b =
    let* d = Bodies.parse_listing ~kind b in
    let* admins = Bodies.circle_admins ~kind b in
    Ok (d, admins)
  in
  match parse_body entry parse with
  | Error m -> Rejected ("root " ^ kind ^ ": " ^ m)
  | Ok (d, admins) ->
      t.root_admins <- admins;
      t.signer_set <-
        Some
          (match admins with
          | Some a -> root_signer_set ~host:d.host a
          | None -> signer_set_of release_signers);
      record_bindings t entry;
      admit t ~key:d.host ~role:Identity ~identity:d.host
        ~admitted_by:entry.hash ~join_epoch:0;
      admit t ~key:entry.envelope.author ~role:Device ~identity:d.host
        ~admitted_by:entry.hash ~join_epoch:0;
      record_dinner t ~hash:entry.hash ~author:entry.envelope.author d;
      Applied

let device_author t entry =
  match author_in_force t entry entry.envelope.author with
  | Some ({ role = Device; _ } as k) -> Ok k
  | Some _ -> Error (Rejected "author is not a device key")
  | None ->
      if Hashtbl.mem t.keys entry.envelope.author then
        Error (Rejected "author revoked")
      else Error (Waiting ("author " ^ entry.envelope.author))

let apply_dinner t entry =
  match device_author t entry with
  | Error o -> o
  | Ok author -> (
      match parse_body entry Bodies.parse_dinner with
      | Error m -> Rejected m
      | Ok d when d.host <> author.identity ->
          Rejected "dinner host is not the author's identity"
      | Ok d ->
          record_dinner t ~hash:entry.hash ~author:author.key d;
          Applied)

(* The keys a revoke of [target] stops: the target, or every key under a target identity. *)
let stopped_by t (target : key_state) =
  match target.role with
  | Identity ->
      Hashtbl.fold
        (fun _ k acc -> if k.identity = target.key then k :: acc else acc)
        t.keys []
  | Device | Mail -> [ target ]

(* A key named in after_seq must be a device key the revoke stops, one in mail_read a mail key. *)
let check_cutoff_keys stopped (r : Bodies.revoke) =
  let stops role key =
    List.exists (fun k -> k.key = key && k.role = role) stopped
  in
  match
    ( List.find_opt (fun (k, _) -> not (stops Device k)) r.after_seq,
      List.find_opt (fun (k, _) -> not (stops Mail k)) r.mail_read )
  with
  | Some (k, _), _ ->
      Error ("after_seq names " ^ k ^ ", not a device key it stops")
  | _, Some (k, _) ->
      Error ("mail_read names " ^ k ^ ", not a mail key it stops")
  | None, None -> Ok ()

(* Two revokes stopping one key leave the lower cutoff, and for a mail key the hashes both list. *)
let record_cutoff (r : Bodies.revoke) ~revoke k =
  if k.revoked_by = None then k.revoked_by <- Some revoke;
  match k.role with
  | Device ->
      let cutoff = Option.value (List.assoc_opt k.key r.after_seq) ~default:0 in
      k.after_seq <-
        Some (match k.after_seq with Some c -> min c cutoff | None -> cutoff)
  | Mail ->
      let listed =
        Hashes.of_list
          (Option.value (List.assoc_opt k.key r.mail_read) ~default:[])
      in
      k.mail_read <-
        Some
          (match k.mail_read with
          | Some held -> Hashes.inter held listed
          | None -> listed)
  | Identity -> ()

(* A re-invite's join (protocol.md, The admission fold): the identity it replaces and every key under
   it are revoked under the cutoffs the admins signed, and in a circle with its own admins the keys
   bound to it leave the signer set, since nobody can sign with them again. A circle judged by the
   release signer set keeps it: that set changes only as docs/releases.md says. *)
let replace t entry ~by_identity (r : Approval.replacement) =
  match find t r.identity with
  | Some ({ role = Identity; _ } as target) when r.identity <> by_identity -> (
      let cutoffs : Bodies.revoke =
        {
          target = r.identity;
          by = r.identity;
          after_seq = r.after_seq;
          mail_read = r.mail_read;
          r_signature = "";
        }
      in
      List.iter (record_cutoff cutoffs ~revoke:entry.hash) (stopped_by t target);
      Hashtbl.replace t.replaced r.identity by_identity;
      match (t.root_admins, t.signer_set) with
      | Some _, Some s ->
          let theirs k = List.assoc_opt k s.s_bound = Some r.identity in
          if List.exists theirs s.s_keys then begin
            s.s_keys <- List.filter (fun k -> not (theirs k)) s.s_keys;
            s.s_bound <- List.filter (fun (_, i) -> i <> r.identity) s.s_bound;
            t.dropped_admins <- true;
            record_bindings t entry
          end
      | _ -> ())
  | _ -> ()

let apply_join t entry =
  match parse_body entry Bodies.parse_join with
  | Error m -> Rejected m
  | Ok j -> (
      match Hashtbl.find_opt t.invites entry.envelope.author with
      | None -> Waiting ("invite key " ^ entry.envelope.author)
      | Some inv ->
          if not (Hashtbl.mem t.dinners j.dinner_hash) then
            Waiting ("dinner " ^ j.dinner_hash)
          else if inv.dinner <> j.dinner_hash then
            Rejected "the invite key belongs to another dinner"
          else if
            not (Bodies.join_signatures_valid ~invite_key:inv.invite_key j)
          then Rejected "bad_signature"
          else if inv.cancelled_by <> None then Rejected "invite cancelled"
          else if inv.spent_by <> None then Rejected "invite already spent"
          else if
            match Time_fmt.to_unix entry.envelope.created_at with
            | Some at -> at >= inv.expires_at
            | None -> true
          then Rejected "invite expired"
          else if Hashtbl.mem t.keys j.device_key then
            Rejected "device key already admitted"
          else begin
            inv.spent_by <- Some entry.hash;
            t.epoch <- t.epoch + 1;
            (match find t j.identity_key with
            | Some { role = Identity; _ } -> ()
            | Some _ -> ()
            | None ->
                admit t ~key:j.identity_key ~role:Identity
                  ~identity:j.identity_key ~admitted_by:entry.hash
                  ~join_epoch:t.epoch;
                Hashtbl.replace t.admitted_by_host j.identity_key
                  inv.host_identity;
                Option.iter
                  (fun at ->
                    Hashtbl.replace t.joins j.identity_key (j.dinner_hash, at))
                  (Time_fmt.to_unix entry.envelope.created_at));
            let join_epoch =
              match find t j.identity_key with
              | Some k -> k.join_epoch
              | None -> t.epoch
            in
            admit t ~key:j.device_key ~role:Device ~identity:j.identity_key
              ~admitted_by:entry.hash ~join_epoch;
            Option.iter
              (replace t entry ~by_identity:j.identity_key)
              inv.replaces;
            Applied
          end)

(* An invite_cancel (protocol.md, invite_cancel): the invite key withdraws its own invite. Only the
   holder of the invite's secret can sign it, the host who made the code or a guest declining it, so
   it needs no other signature. It admits nobody and moves no epoch; it spends the invite, so no
   join on it is admitted after it, and a cancel after a join is refused as spent. It is judged at
   any time: cancelling an invite that already ran out changes nothing a join could reach. *)
let apply_invite_cancel t entry =
  match parse_body entry Bodies.parse_invite_cancel with
  | Error m -> Rejected m
  | Ok dinner_hash -> (
      match Hashtbl.find_opt t.invites entry.envelope.author with
      | None -> Waiting ("invite key " ^ entry.envelope.author)
      | Some inv ->
          if inv.dinner <> dinner_hash then
            Rejected "the invite key belongs to another dinner"
          else if inv.spent_by <> None then Rejected "invite already spent"
          else if inv.cancelled_by <> None then
            Rejected "invite already cancelled"
          else begin
            inv.cancelled_by <- Some entry.hash;
            Applied
          end)

(* A device message's authority is its identity signature. Its author is a device of the same
   identity, or the new key itself: a member who lost their only laptop has no other device to post
   from, and re-derives the identity from the phrase to sign the new key in. *)
let apply_device t entry =
  match parse_body entry Bodies.parse_device with
  | Error m -> Rejected m
  | Ok d -> (
      match find t d.d_identity_key with
      | None -> Waiting ("identity " ^ d.d_identity_key)
      | Some { role = Identity | Device | Mail; revoked_by = Some _; _ } ->
          Rejected "identity revoked"
      | Some { role = Device | Mail; _ } ->
          Rejected "identity_key is not an identity"
      | Some ident -> (
          if not (Bodies.device_signature_valid d) then Rejected "bad_signature"
          else
            let author_ok =
              if entry.envelope.author = d.key then Ok ()
              else
                match author_in_force t entry entry.envelope.author with
                | Some k when k.identity = d.d_identity_key && k.role = Device
                  ->
                    Ok ()
                | Some _ ->
                    Error (Rejected "author is not a device of this identity")
                | None ->
                    if Hashtbl.mem t.keys entry.envelope.author then
                      Error (Rejected "author revoked")
                    else Error (Waiting ("author " ^ entry.envelope.author))
            in
            match author_ok with
            | Error o -> o
            | Ok () -> (
                match find t d.key with
                | Some k when k.identity = d.d_identity_key -> Applied
                | Some _ ->
                    Rejected "key already admitted under another identity"
                | None ->
                    admit t ~key:d.key ~role:d.role ~identity:d.d_identity_key
                      ~admitted_by:entry.hash ~join_epoch:ident.join_epoch;
                    Applied)))

(* How long after a join the device key that wrote its dinner may revoke the identity it admitted:
   the join ask's 72 hours, and room for a host's node that was asleep when it lapsed. *)
let host_device_window = 7. *. 86400.

(* Whether [r.by], an admitted key, may revoke [target] with this entry (an admin key, which is no
   admitted key, is apply_admin_revoke's). An identity revokes its own keys, itself, and
   an identity its dinner admitted. A device key revokes an identity a join on its own dinner
   admitted, within [host_device_window] of the join, signing as itself: that is how the host's node
   revokes an unanswered join ask without the recovery phrase. Each case names who may author it. *)
let revoke_authority t entry (r : Bodies.revoke) ~(by : key_state)
    ~(target : key_state) =
  match (by.role, target.role) with
  | Identity, (Device | Mail) ->
      if target.identity = r.by then Ok `Device_of_by
      else Error "by may not revoke this target"
  | Identity, Identity ->
      if
        r.target = r.by
        || Hashtbl.find_opt t.admitted_by_host r.target = Some r.by
      then Ok `Device_of_by
      else Error "by may not revoke this target"
  | Device, Identity -> (
      match Hashtbl.find_opt t.joins r.target with
      | Some (dinner, joined_at)
        when Hashtbl.find_opt t.dinner_authors dinner = Some r.by -> (
          match Time_fmt.to_unix entry.envelope.created_at with
          | Some at when at <= joined_at +. host_device_window -> Ok `By_itself
          | _ -> Error "past the dinner device's revoke window")
      | _ -> Error "by did not write the dinner that admitted the target")
  | Device, (Device | Mail) ->
      Error "a device key revokes only an identity its dinner admitted"
  | Mail, _ -> Error "a mail key revokes nothing"

(* Marks the target, and for an identity every key under it, revoked, recording each stopped key's
   cutoff. *)
let stop t entry (r : Bodies.revoke) ~(target : key_state) =
  let stopped = stopped_by t target in
  match check_cutoff_keys stopped r with
  | Error m -> Rejected ("malformed: " ^ m)
  | Ok () ->
      Hashtbl.replace t.revokes entry.hash entry;
      List.iter (record_cutoff r ~revoke:entry.hash) stopped;
      Applied

(* A revoke whose [by] is an admin key of the signer set the fold holds at this point (protocol.md,
   revoke): it stops an admitted identity no key of the set is bound to, posted by an admitted
   device of the identity [by] is bound to. What depends on the set waits rather than fails, since a
   signer_set ordered after it may bind the set as a relay that accepted it had. *)
let apply_admin_revoke t entry (r : Bodies.revoke) ~(target : key_state) =
  match admin_identity t r.by with
  | Error why -> Waiting why
  | Ok admin -> (
      if target.role <> Identity then
        Rejected "an admin key revokes only an identity"
      else if seats t target.key then
        Waiting "the target is a sitting admin: their key leaves the set first"
      else if not (Bodies.revoke_signature_valid r) then
        Rejected "bad_signature"
      else
        match author_in_force t entry entry.envelope.author with
        | None ->
            if Hashtbl.mem t.keys entry.envelope.author then
              Rejected "author revoked"
            else Waiting ("author " ^ entry.envelope.author)
        | Some a when a.role <> Device || a.identity <> admin ->
            Rejected "author is not a device of the admin key's identity"
        | Some _ -> stop t entry r ~target)

let apply_revoke t entry =
  match parse_body entry Bodies.parse_revoke with
  | Error m -> Rejected ("malformed: " ^ m)
  | Ok r -> (
      match (find t r.by, find t r.target) with
      | None, Some target -> apply_admin_revoke t entry r ~target
      | None, None -> Waiting ("by " ^ r.by)
      | _, None -> Waiting ("target " ^ r.target)
      | Some by, Some target -> (
          if not (Bodies.revoke_signature_valid r) then Rejected "bad_signature"
          else
            match revoke_authority t entry r ~by ~target with
            | Error m -> Rejected m
            | Ok author_rule -> (
                match author_in_force t entry entry.envelope.author with
                | None ->
                    if Hashtbl.mem t.keys entry.envelope.author then
                      Rejected "author revoked"
                    else Waiting ("author " ^ entry.envelope.author)
                | Some author
                  when author_rule = `Device_of_by
                       && (author.role <> Device || author.identity <> r.by) ->
                    Rejected "author is not a device key of by"
                | Some author
                  when author_rule = `By_itself && author.key <> r.by ->
                    Rejected "author is not by"
                | Some _ -> stop t entry r ~target)))

let apply_card t entry =
  match device_author t entry with
  | Error o -> o
  | Ok author -> (
      match parse_body entry Bodies.parse_card with
      | Error m -> Rejected m
      | Ok c ->
          Hashtbl.replace t.cards author.identity (c, entry.hash);
          Applied)

let apply_relay t entry =
  match device_author t entry with
  | Error o -> o
  | Ok author -> (
      match parse_body entry Bodies.parse_relay with
      | Error m -> Rejected m
      | Ok r ->
          Hashtbl.replace t.relays r.url r;
          Hashtbl.replace t.relay_operators r.url author.identity;
          Applied)

(* A release-key revocation, a recall or a relay release announcement changes no admission
   (protocol.md, release_revocation, release_recall and relay_release): the fold checks its author
   and its two fields, and the node verifies the release signatures against its own signer set
   (Circle_revocation.from_circle, Recall, Circle_relay_release.fold). *)
let apply_release_document t entry =
  let shape = "a " ^ entry.envelope.kind ^ " needs document and signatures" in
  match device_author t entry with
  | Error o -> o
  | Ok _ -> (
      match entry.body with
      | Some (`Assoc fields) -> (
          match
            ( List.assoc_opt "document" fields,
              List.assoc_opt "signatures" fields )
          with
          | Some (`String _), Some (`List _) -> Applied
          | _ -> Rejected shape)
      | _ -> Rejected shape)

(* A signer-set change (protocol.md, signer_set) is a release document of its own: the fold checks
   its author and its two fields as for the other release kinds, then the signer-set hook keeps it,
   in fold order, as the chain the node adopts from (Circle_signer_set, Circle_admins). The fold
   also advances its own signer set by it when it verifies against that set (adopt_signer_set),
   which is what an admin-signed revoke is judged by; posting one that does not verify grants
   nothing. *)
let on_signer_set t entry = t.signer_sets <- entry :: t.signer_sets

(* The admins the circle root names (protocol.md, circle): the circle's own signer set, which a
   node judges its approvals and admissions by (Digestif_update.Circle_admins), changed by the
   circle's signer_set messages alone. None for a dinner root, whose circle is judged by the
   release signer set: every circle root names its admins (Bodies.circle_admins). *)
let root_admins t = t.root_admins

(* Every signer_set the fold applied, in fold order. *)
let signer_sets t = List.rev t.signer_sets

let apply_signer_set t entry =
  match apply_release_document t entry with
  | Applied ->
      on_signer_set t entry;
      Option.iter (fun set -> adopt_signer_set set entry.body) t.signer_set;
      record_bindings t entry;
      Applied
  | o -> o

let apply_release_revocation t entry =
  match apply_release_document t entry with
  | Applied ->
      Option.iter (fun set -> apply_set_revocation set entry.body) t.signer_set;
      Applied
  | o -> o

(* The circle's live nightly note prompt (protocol.md, prompt) changes no admission either: the fold
   checks its author and its two fields, and each node judges it against the suggestion it names
   (Digestif_web.Suggestions). *)
let apply_prompt t entry =
  let shape = "a prompt needs suggestion and text" in
  match device_author t entry with
  | Error o -> o
  | Ok _ -> (
      match entry.body with
      | Some (`Assoc fields) -> (
          match
            (List.assoc_opt "suggestion" fields, List.assoc_opt "text" fields)
          with
          | Some (`String _), Some (`String _) -> Applied
          | _ -> Rejected shape)
      | _ -> Rejected shape)

let apply t entry =
  let module K = Ai_digestif_digestif_relay.Kind in
  match K.of_string entry.envelope.kind with
  | Ok K.Circle -> Rejected "a circle envelope is only ever a circle's root"
  | Ok K.Dinner -> apply_dinner t entry
  | Ok K.Join -> apply_join t entry
  | Ok K.Invite_cancel -> apply_invite_cancel t entry
  | Ok K.Device -> apply_device t entry
  | Ok K.Revoke -> apply_revoke t entry
  | Ok K.Card -> apply_card t entry
  | Ok K.Relay -> apply_relay t entry
  | Ok K.Release_revocation -> apply_release_revocation t entry
  | Ok (K.Release_recall | K.Relay_release) -> apply_release_document t entry
  | Ok K.Signer_set -> apply_signer_set t entry
  | Ok K.Prompt -> apply_prompt t entry
  | Ok
      ( K.Summary | K.Decision | K.Item | K.Item_answer | K.Item_close
      | K.Approval | K.Approval_answer | K.Digest | K.Deny_list
      | K.Service_health | K.Keep | K.Retract | K.Undefined _ )
  | Error _ ->
      Rejected ("not a circle-state kind: " ^ entry.envelope.kind)

(* One fold of the circle-state entries from [root], leaving out [excluded]. *)
let run_once ~release_signers ~root ~excluded entries =
  let t = empty root in
  let circle =
    List.filter
      (fun e ->
        Envelope.is_circle_state e.envelope.kind
        && not (Hashes.mem e.hash excluded))
      entries
  in
  match List.find_opt (fun e -> e.hash = root) circle with
  | None ->
      t.waiting <- [ (root, "the circle root is not in the log") ];
      t
  | Some r -> (
      match apply_root ~release_signers t r with
      | Rejected m ->
          t.rejected <- [ (root, m) ];
          t
      | _ ->
          t.applied <- [ root ];
          let rec pass pending =
            let progressed = ref false in
            let still =
              List.filter_map
                (fun e ->
                  match apply t e with
                  | Applied ->
                      progressed := true;
                      t.applied <- e.hash :: t.applied;
                      None
                  | Rejected m ->
                      progressed := true;
                      t.rejected <- (e.hash, m) :: t.rejected;
                      None
                  | Waiting w -> Some (e, w))
                pending
            in
            if !progressed && still <> [] then pass (List.map fst still)
            else t.waiting <- List.map (fun (e, w) -> (e.hash, w)) still
          in
          pass (List.sort order (List.filter (fun e -> e.hash <> root) circle));
          t.applied <- List.rev t.applied;
          t)

(* Fold every circle-state entry from [root]; entries of other kinds are ignored. A circle founded at
   a dinner starts its signer set from [release_signers], this build's release-signers.json unless
   given. A folded entry past
   its author's cutoff is left out and the fold run again, until nothing folded is past a cutoff. The
   root is never left out: a revoke that cut it off would leave no circle to read. *)
let run ?(release_signers = release_signers ()) ~root entries =
  let by_hash = Hashtbl.create 64 in
  List.iter (fun e -> Hashtbl.replace by_hash e.hash e) entries;
  let rec go excluded =
    let t = run_once ~release_signers ~root ~excluded entries in
    let past =
      List.filter
        (fun h ->
          h <> root
          &&
          match Hashtbl.find_opt by_hash h with
          | Some e -> past_cutoff t e
          | None -> false)
        t.applied
    in
    if past = [] then t
    else go (List.fold_left (fun s h -> Hashes.add h s) excluded past)
  in
  go Hashes.empty

(* Whether a node reads a content envelope: an admitted device or mail key, in force when it wrote. *)
let reads_content t entry =
  match author_in_force t entry entry.envelope.author with
  | Some { role = Device | Mail; _ } -> true
  | _ -> false

let is_chainless t key =
  match find t key with Some { role = Mail; _ } -> true | _ -> false

let identity_of t key = Option.map (fun k -> k.identity) (find t key)
