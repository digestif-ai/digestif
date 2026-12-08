(* What a node may install, decided from what it trusts and what the channel serves. Pure: no
   network, no disk. docs/releases.md is the prose version of every rule here. *)

open Release

type trust = {
  signers : signer list;
      (** The release signer set: every one of them signs every release. *)
  revoked : Keys.public_key list;
      (** Keys a current signer revoked; never trusted again. *)
}

type refusal =
  | No_signers
  | One_signer of string
      (** The only configured signer's name: one person cannot release. *)
  | Missing_signatures of string list
      (** Names of current signers whose signature is absent. *)
  | Halted_by_revocation of string list
      (** Current signers revoked; only a signer-set change goes. *)
  | Halted_by_loss of string list
      (** Current signers whose key the build names lost; only a signer-set
          change goes. *)
  | Bad_signer_set of string
  | Unproven_new_signers of string list
      (** New signers whose signature is absent. *)

let refusal_to_string = function
  | No_signers ->
      "no release signers are configured, so nothing can be installed"
  | One_signer name ->
      "only " ^ name
      ^ " is configured as a release signer, and a release needs two, so \
         nothing can be installed"
  | Missing_signatures names -> "not signed by " ^ String.concat " and " names
  | Halted_by_revocation names ->
      "updates are halted: the release key of "
      ^ String.concat " and " names
      ^ " is revoked, and only a release replacing the signer set can be \
         installed"
  | Halted_by_loss names ->
      "updates are halted: the release key of "
      ^ String.concat " and " names
      ^ " is lost, and only a signer-set change dropping it lets one install"
  | Bad_signer_set why -> "the signer set it names is refused: " ^ why
  | Unproven_new_signers names ->
      "the new signer set is not signed by its own new keys: "
      ^ String.concat " and " names

let is_revoked trust key = List.mem key trust.revoked

(* A revocation is honored when any CURRENT signer signed it, revoked or not: a signer whose key
   leaked still holds it, and either signer can halt updates by withholding a signature anyway, so a
   revocation grants nobody more than they already had. *)
let apply_revocations trust (revocations : revocation signed list) =
  let rec fixpoint trust =
    let current = List.map (fun (s : signer) -> s.key) trust.signers in
    let next =
      List.fold_left
        (fun trust r ->
          if is_revoked trust r.doc.revoked_key then trust
          else if
            Signed_document.revocation_honoured ~current r.bytes r.signatures
          then { trust with revoked = trust.revoked @ [ r.doc.revoked_key ] }
          else trust)
        trust revocations
    in
    if List.length next.revoked = List.length trust.revoked then trust
    else fixpoint next
  in
  fixpoint trust

(* Signed_document's refusal of a change, in the names of [trust]'s signers and the new set's. *)
let refusal_of_change trust (next : signer list) :
    Signed_document.change_refusal -> refusal =
  let names keys (l : signer list) =
    List.filter_map
      (fun (s : signer) -> if List.mem s.key keys then Some s.name else None)
      l
  in
  function
  | No_current_set -> No_signers
  | Already_adopted -> Bad_signer_set "the change was already adopted"
  | Unsigned_by_current keys -> Missing_signatures (names keys trust.signers)
  | Too_few_keys ->
      Bad_signer_set
        "a signer set has at least two signers, so no one person can release"
  | Key_twice -> Bad_signer_set "a key appears twice"
  | Names_revoked bad ->
      Bad_signer_set ("it names a revoked key: " ^ String.concat ", " bad)
  | Unsigned_by_new keys -> Unproven_new_signers (names keys next)

let check_signer_set trust (signers : signer list) =
  Result.map_error
    (refusal_of_change trust signers)
    (Signed_document.check_set_shape ~revoked:(is_revoked trust)
       (List.map (fun (s : signer) -> s.key) signers))

(* Why nothing may be released under [trust] whoever signed it: a key of the set is revoked, or
   lost, in which case only releases from before the loss carry every signature and installing one
   could undo the build that names it. *)
let halt trust =
  let names keep =
    List.filter_map
      (fun (s : signer) -> if keep s.key then Some s.name else None)
      trust.signers
  in
  match
    (names (is_revoked trust), names Digestif_core.Signed_document.is_lost)
  with
  | [], [] -> None
  | [], lost -> Some (Halted_by_loss lost)
  | revoked, _ -> Some (Halted_by_revocation revoked)

(* Whether [release] may be installed under [trust]: every current signer signed it and no key of
   the set is revoked or lost. A release never changes the set; a signer-set change does
   ([check_set_change]). *)
let check trust (release : manifest signed) =
  match trust.signers with
  | [] -> Error No_signers
  | [ only ] -> Error (One_signer only.name)
  | _ -> (
      let valid =
        valid_signers ~domain:release_domain release.bytes release.signatures
      in
      let missing =
        List.filter (fun s -> not (List.mem s.key valid)) trust.signers
      in
      if missing <> [] then
        Error (Missing_signatures (List.map (fun s -> s.name) missing))
      else match halt trust with None -> Ok trust | Some r -> Error r)

(* Whether [change] replaces the set under [trust] (docs/releases.md, Changing the signer set):
   every key of the current set signed it, a revoked one included since a leaked key is still held
   by its owner; every key of the new set signed it, which proves each is held; and the new set has
   at least two keys, none twice and none revoked. The trust that follows keeps every revocation. *)
let change_verdict ?adopted trust (change : signer_set signed) =
  Signed_document.check_change ?adopted
    ~current:(List.map (fun (s : signer) -> s.key) trust.signers)
    ~revoked:(is_revoked trust) ~bytes:change.bytes
    ~signatures:change.signatures
    (List.map (fun (s : signer) -> s.key) change.doc.set_signers)

let check_set_change trust (change : signer_set signed) =
  let next = change.doc.set_signers in
  match change_verdict trust change with
  | Ok () -> Ok { trust with signers = next }
  | Error r -> Error (refusal_of_change trust next r)

(* Whether a key of the set is revoked: admissions and ordinary releases halt until a set change
   without it takes effect (docs/releases.md, Revoking a release key). *)
let halted trust = List.filter (fun s -> is_revoked trust s.key) trust.signers

type adoption = {
  adopted_trust : trust;
  adopted : signer_set signed list;
      (** The changes this call adopted, in the order it adopted them. *)
  refused : (signer_set signed * refusal) list;
      (** Changes it holds nothing of and could not adopt, with why: one the
          current set did not sign is not a fault when it is an old link of a
          chain this node already followed past. *)
}

(* Fold [changes] into [trust], the way a node first started by an older build reaches the current
   set: each link is checked against the set before it, in passes until a pass adopts nothing, so
   the order the circle or the channel lists them in does not matter. [seen] are the bytes of every
   change already adopted, never adopted again: a removal followed by a replay of the promotion it
   undid would otherwise verify again against the smaller set. Revocations are applied after every
   link, since a key the new set names may have signed one. *)
let adopt_sets ?(seen = []) trust ~revocations
    (changes : signer_set signed list) =
  let rec pass trust seen adopted pending =
    let progress, trust, seen, adopted, pending =
      List.fold_left
        (fun (progress, trust, seen, adopted, pending) (c : signer_set signed)
           ->
          match change_verdict ~adopted:seen trust c with
          | Ok () ->
              ( true,
                apply_revocations
                  { trust with signers = c.doc.set_signers }
                  revocations,
                c.bytes :: seen,
                c :: adopted,
                pending )
          | Error Already_adopted -> (progress, trust, seen, adopted, pending)
          | Error _ -> (progress, trust, seen, adopted, c :: pending))
        (false, trust, seen, adopted, [])
        pending
    in
    let pending = List.rev pending in
    if progress then pass trust seen adopted pending
    else (trust, List.rev adopted, pending)
  in
  let trust = apply_revocations trust revocations in
  let distinct =
    List.fold_left
      (fun acc (c : signer_set signed) ->
        if List.exists (fun (d : signer_set signed) -> d.bytes = c.bytes) acc
        then acc
        else acc @ [ c ])
      [] changes
    |> List.stable_sort (fun (a : signer_set signed) (b : signer_set signed) ->
        String.compare a.doc.set_created_at b.doc.set_created_at)
  in
  let adopted_trust, adopted, pending = pass trust seen [] distinct in
  {
    adopted_trust;
    adopted;
    refused =
      List.filter_map
        (fun c ->
          match check_set_change adopted_trust c with
          | Error r -> Some (c, r)
          | Ok _ -> None)
        pending;
  }

(* Whether a relay release counts under [trust] (docs/releases.md, Relay releases): every key of the
   current signer set signed DIGESTIF-RELAY-RELEASE-V0 and the manifest's bytes, and no key of that
   set is revoked, since a revoked key halts relay releases as it halts node releases. A relay
   release never changes the signer set, so this is the whole rule. *)
let check_relay trust (release : relay_manifest signed) =
  match trust.signers with
  | [] -> Error No_signers
  | [ only ] -> Error (One_signer only.name)
  | _ -> (
      match halt trust with
      | Some r -> Error r
      | None -> (
          let valid =
            valid_signers ~domain:relay_release_domain release.bytes
              release.signatures
          in
          match
            List.filter (fun s -> not (List.mem s.key valid)) trust.signers
          with
          | [] -> Ok ()
          | missing ->
              Error (Missing_signatures (List.map (fun s -> s.name) missing))))

(* A recall that counts: the version it names, the current signers whose recall of it verifies, and
   their reasons. A recall counts only while its signer's key is in the set and unrevoked, so
   removing or revoking a key cancels its recalls, and nothing about a recall is stored: a node
   derives this from the channel and the circle on every pass (docs/releases.md, A recall). *)
type recall = {
  recalled : Version.t;
  by : signer list;
  reasons : string list;
  every_signer : bool;
      (** Every key in the set recalled it, which lifts the week's limit. *)
}

let recall_by_names r = String.concat " and " (List.map (fun s -> s.name) r.by)
let recall_reason r = String.concat "; " r.reasons

(* The recall of [version] that counts under [trust], gathered over every recall document that
   names it, or None. *)
let recall_of trust (recalls : Release.recall signed list) version =
  let live =
    List.filter (fun (s : signer) -> not (is_revoked trust s.key)) trust.signers
  in
  let by, reasons =
    List.fold_left
      (fun (by, reasons) (r : Release.recall signed) ->
        if not (Version.equal r.doc.recalled_version version) then (by, reasons)
        else
          let valid =
            valid_signers ~domain:recall_domain r.bytes r.signatures
          in
          match
            List.filter
              (fun (s : signer) -> List.mem s.key valid && not (List.memq s by))
              live
          with
          | [] -> (by, reasons)
          | fresh ->
              ( by @ fresh,
                if List.mem r.doc.reason reasons then reasons
                else reasons @ [ r.doc.reason ] ))
      ([], []) recalls
  in
  match by with
  | [] -> None
  | _ ->
      let by = List.filter (fun (s : signer) -> List.memq s by) trust.signers in
      Some
        {
          recalled = version;
          by;
          reasons;
          every_signer = List.length by = List.length trust.signers;
        }

let recalled_line (r : recall) =
  Printf.sprintf "Digestif %s was recalled by %s: %s."
    (Version.to_string r.recalled)
    (recall_by_names r) (recall_reason r)

type skipped = { skipped_version : Version.t; reason : string }

type plan = {
  install : manifest signed option;  (** The release to install now, if any. *)
  artifact : artifact option;  (** Its artifact for this platform. *)
  trust : trust;
      (** The trust after every accepted release; persisted whether or not
          installing. *)
  skipped : skipped list;
      (** Releases newer than the installed one that were refused, and why. *)
  pinned_at : Version.t option;
}

(* Walk every release newer than [installed] in version order, adopting each signer-set change both
   current signers signed, and choose the release to install: the pinned version when [pin] is set,
   the newest accepted release otherwise. A version [refused] names (its self-test failed, or it was
   rolled back after a switch) is never chosen again, and neither is one a current signer recalled
   ([recalls]), for as long as the recall counts. Signer-set changes are adopted past a pin, since adopting
   one installs no code and a pinned node must still verify the release it is unpinned onto. *)
let plan ?(refused = fun _ -> None) ?(recalls = []) ~installed ~pin ~platform
    trust ~revocations (releases : manifest signed list) =
  let trust = apply_revocations trust revocations in
  let newer =
    List.filter (fun r -> Version.compare r.doc.version installed > 0) releases
    |> List.stable_sort (fun a b -> Version.compare a.doc.version b.doc.version)
  in
  let duplicated v =
    List.length (List.filter (fun r -> Version.equal r.doc.version v) newer) > 1
  in
  let skip r reason acc_skipped =
    { skipped_version = r.doc.version; reason } :: acc_skipped
  in
  let wanted r =
    match pin with None -> true | Some p -> Version.equal r.doc.version p
  in
  let trust, chosen, skipped =
    List.fold_left
      (fun (trust, chosen, skipped) r ->
        if duplicated r.doc.version then
          ( trust,
            chosen,
            skip r "the channel serves two manifests for this version" skipped
          )
        else
          let refused =
            match refused r.doc.version with
            | Some why -> Some ("this node refused it: " ^ why)
            | None ->
                Option.map
                  (fun rc ->
                    Printf.sprintf "it was recalled by %s: %s"
                      (recall_by_names rc) (recall_reason rc))
                  (recall_of trust recalls r.doc.version)
          in
          match refused with
          | Some why when wanted r -> (trust, chosen, skip r why skipped)
          | _ -> (
              match check trust r with
              | Error e -> (trust, chosen, skip r (refusal_to_string e) skipped)
              | Ok next -> (
                  let next = apply_revocations next revocations in
                  if not (wanted r) then (next, chosen, skipped)
                  else
                    match
                      List.find_opt
                        (fun a -> a.platform = platform)
                        r.doc.artifacts
                    with
                    | None ->
                        ( next,
                          chosen,
                          skip r ("it has no artifact for " ^ platform) skipped
                        )
                    | Some a -> (next, Some (r, a), skipped))))
      (trust, None, []) newer
  in
  {
    install = Option.map fst chosen;
    artifact = Option.map snd chosen;
    trust;
    skipped = List.rev skipped;
    pinned_at = pin;
  }
