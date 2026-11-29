(* The signed documents of the release channel (docs/releases.md): a release manifest, a key
   revocation, and the detached signatures over either. A signature is over a domain prefix plus the
   document's exact bytes as published, so no canonical encoding is involved and a byte that changes
   after signing breaks every signature. *)

type signer = { name : string; key : Keys.public_key }
type artifact = { platform : string; url : string; sha256 : string; size : int }

type manifest = {
  version : Version.t;
  published_at : string;
  notes : string;
  artifacts : artifact list;
}

(* A change of the signer set (docs/releases.md, Changing the signer set): the whole new set, signed
   by every key of the set it replaces and every key it names. The one way the set changes. *)
type signer_set = { set_signers : signer list; set_created_at : string }

type revocation = {
  revoked_key : Keys.public_key;
  reason : string;
  revoked_at : string;
}

(* One signer's statement that a published version is bad (docs/releases.md, A recall). *)
type recall = {
  recalled_version : Version.t;
  reason : string;
  recalled_at : string;
}

(* One version of the relay: its Worker, its phone app and its D1 migrations, packed as one bundle
   on a version line of its own (docs/releases.md, Relay releases). The same signer set signs it,
   over its own domain line, so a relay signature is never a node release, a revocation or a
   recall. *)
type relay_bundle = {
  bundle_url : string;
  bundle_sha256 : string;
  bundle_size : int;
}

type relay_migration = { migration : string; migration_sha256 : string }

type relay_manifest = {
  relay_version : Version.t;
  relay_published_at : string;
  relay_notes : string;
  bundle : relay_bundle;
  migrations : relay_migration list;
      (** Every migration from the first, in the order they apply. *)
  compatible_with : Version.t;
      (** The oldest relay version this one is wire-compatible with. *)
}

type signature = Signed_document.signature = {
  by : Keys.public_key;
  signature : string;
}

(* A document as fetched: its exact bytes, parsed, and the signatures published beside it. *)
type 'a signed = { bytes : string; doc : 'a; signatures : signature list }

let release_domain = "DIGESTIF-RELEASE-V0\n"
let revocation_domain = Signed_document.revocation_domain
let recall_domain = "DIGESTIF-RECALL-V0\n"
let manifest_format = "digestif-release-v1"
let revocation_format = Signed_document.revocation_format
let recall_format = "digestif-recall-v0"
let relay_release_domain = "DIGESTIF-RELAY-RELEASE-V0\n"
let relay_manifest_format = "digestif-relay-release-v1"
let signer_set_domain = Signed_document.signers_domain
let signer_set_format = Signed_document.signers_format
let ( let* ) = Result.bind
let field name = function `Assoc kv -> List.assoc_opt name kv | _ -> None

let string_field name json =
  match field name json with
  | Some (`String s) -> Ok s
  | _ -> Error (Printf.sprintf "field %S must be a string" name)

let optional_string name json =
  match field name json with
  | None | Some `Null -> Ok ""
  | Some (`String s) -> Ok s
  | _ -> Error (Printf.sprintf "field %S must be a string" name)

let int_field name json =
  match field name json with
  | Some (`Int i) when i >= 0 -> Ok i
  | _ -> Error (Printf.sprintf "field %S must be a non-negative integer" name)

let list_field name json =
  match field name json with
  | Some (`List l) -> Ok l
  | _ -> Error (Printf.sprintf "field %S must be a list" name)

let all f l =
  List.fold_right
    (fun x acc ->
      let* acc = acc in
      let* y = f x in
      Ok (y :: acc))
    l (Ok [])

(* Every document here is read by OCaml, which keeps the first of two members of one name, and by
   JavaScript, which keeps the last, so an object holding a member twice is refused (Jcs). *)
let parse_json what bytes =
  match Yojson.Safe.from_string bytes with
  | exception Yojson.Json_error e ->
      Error (Printf.sprintf "%s is not JSON: %s" what e)
  | json -> (
      match Jcs.duplicate_member json with
      | Some name -> Error (Printf.sprintf "%s holds member %S twice" what name)
      | None -> Ok json)

let expect_format want json =
  let* got = string_field "format" json in
  if got = want then Ok ()
  else Error (Printf.sprintf "format %S, expected %S" got want)

(* One signer as the update state records it (State): the node's own file, written by
   [signer_to_json] from a set it already adopted. A signed document's entries are read by
   Signed_document.parse_signer_list, which holds them to the whole rule. *)
let signer_of_json json =
  let* name = string_field "name" json in
  let* key = string_field "key" json in
  let* key = Keys.parse_ed25519 key in
  Ok { name; key }

let signer_to_json s =
  `Assoc [ ("name", `String s.name); ("key", `String s.key) ]

let artifact_of_json json =
  let* platform = string_field "platform" json in
  let* url = string_field "url" json in
  let* sha256 = string_field "sha256" json in
  let* size = int_field "size" json in
  if not (Keys.is_hash sha256) then
    Error
      (Printf.sprintf "artifact %s: sha256 must be sha256:<64 lowercase hex>"
         platform)
  else Ok { platform; url; sha256; size }

let manifest_of_string bytes =
  let* json = parse_json "manifest" bytes in
  let* () = expect_format manifest_format json in
  let* version = string_field "version" json in
  let* version = Version.of_string version in
  let* published_at = string_field "published_at" json in
  let* notes = optional_string "notes" json in
  let* artifacts = list_field "artifacts" json in
  let* artifacts = all artifact_of_json artifacts in
  (* A signer-set change is a digestif-signers-v0 of its own, never a manifest field: a manifest
     naming signers would be read as an ordinary release, so it is refused. *)
  match field "signers" json with
  | None | Some `Null -> Ok { version; published_at; notes; artifacts }
  | Some _ ->
      Error
        "a manifest carries no signers: the signer set changes by a \
         digestif-signers-v0 document"

(* The signer set a digestif-signers-v0 names, as release-signers.json and the channel's signers/
   write it, read by Signed_document.parse_signers, the reader the admission fold uses too. Each
   entry's identity is checked there and not kept here: the update state does not read it.
   created_at is optional: the build's own release-signers.json carries none. *)
let signer_set_of_string bytes =
  let* s =
    Result.map_error
      (fun e -> "signer set: " ^ e)
      (Signed_document.parse_signers bytes)
  in
  Ok
    {
      set_signers =
        List.map
          (fun (x : Signed_document.signer) -> { name = x.name; key = x.key })
          s.signers;
      set_created_at = Option.value s.created_at ~default:"";
    }

(* A revocation, read by Signed_document.parse_revocation, the reader the admission fold uses. *)
let revocation_of_string bytes =
  let* r =
    Result.map_error
      (fun e -> "revocation: " ^ e)
      (Signed_document.parse_revocation bytes)
  in
  Ok
    {
      revoked_key = r.revoked_key;
      reason = Option.value r.reason ~default:"";
      revoked_at = r.revoked_at;
    }

let recall_of_string bytes =
  let* json = parse_json "recall" bytes in
  let* () = expect_format recall_format json in
  let* version = string_field "version" json in
  let* recalled_version = Version.of_string version in
  let* reason = string_field "reason" json in
  let* recalled_at = string_field "recalled_at" json in
  Ok { recalled_version; reason; recalled_at }

(* A recall document's bytes, as `digestif-update recall` writes it; nobody edits it after. *)
let recall_to_string r =
  Yojson.Safe.pretty_to_string
    (`Assoc
       [
         ("format", `String recall_format);
         ("version", `String (Version.to_string r.recalled_version));
         ("reason", `String r.reason);
         ("recalled_at", `String r.recalled_at);
       ])
  ^ "\n"

(* A revocation document's bytes, as `digestif-update revoke` writes it; nobody edits it after. *)
let revocation_to_string r =
  Yojson.Safe.pretty_to_string
    (`Assoc
       [
         ("format", `String revocation_format);
         ("key", `String r.revoked_key);
         ("reason", `String r.reason);
         ("revoked_at", `String r.revoked_at);
       ])
  ^ "\n"

(* A migration's file name: NNNN_<lowercase words>.sql, as relay/migrations names them, so the
   name alone orders them and none names a path. *)
let is_migration_name name =
  let n = String.length name in
  n > 9
  && String.for_all
       (function '0' .. '9' -> true | _ -> false)
       (String.sub name 0 4)
  && name.[4] = '_'
  && String.ends_with ~suffix:".sql" name
  && String.for_all
       (function 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false)
       (String.sub name 5 (n - 9))

let migration_of_json json =
  let* migration = string_field "name" json in
  let* migration_sha256 = string_field "sha256" json in
  if not (is_migration_name migration) then
    Error
      (Printf.sprintf "migration %S: a name is NNNN_<lowercase words>.sql"
         migration)
  else if not (Keys.is_hash migration_sha256) then
    Error
      (Printf.sprintf "migration %s: sha256 must be sha256:<64 lowercase hex>"
         migration)
  else Ok { migration; migration_sha256 }

(* The migrations in the order they apply: strictly ascending by name, each named once. *)
let check_migration_order migrations =
  let rec go = function
    | a :: (b :: _ as rest) ->
        if String.compare a.migration b.migration < 0 then go rest
        else
          Error
            (Printf.sprintf "migration %s is listed after %s" b.migration
               a.migration)
    | _ -> Ok ()
  in
  go migrations

let relay_manifest_of_string bytes =
  let* json = parse_json "relay manifest" bytes in
  let* () = expect_format relay_manifest_format json in
  let* version = string_field "version" json in
  let* relay_version = Version.of_string version in
  let* relay_published_at = string_field "published_at" json in
  let* relay_notes = optional_string "notes" json in
  let* bundle =
    match field "bundle" json with
    | Some (`Assoc _ as b) ->
        let* bundle_url = string_field "url" b in
        let* bundle_sha256 = string_field "sha256" b in
        let* bundle_size = int_field "size" b in
        if not (Keys.is_hash bundle_sha256) then
          Error "bundle: sha256 must be sha256:<64 lowercase hex>"
        else Ok { bundle_url; bundle_sha256; bundle_size }
    | _ -> Error "field \"bundle\" must be an object"
  in
  let* migrations = list_field "migrations" json in
  let* migrations = all migration_of_json migrations in
  let* () = check_migration_order migrations in
  let* compatible = string_field "compatible_with" json in
  let* compatible_with = Version.of_string compatible in
  if Version.compare compatible_with relay_version > 0 then
    Error
      (Printf.sprintf "compatible_with %s is newer than the version %s"
         compatible
         (Version.to_string relay_version))
  else
    Ok
      {
        relay_version;
        relay_published_at;
        relay_notes;
        bundle;
        migrations;
        compatible_with;
      }

(* A relay manifest's bytes, as `digestif-update relay-manifest` writes it; nobody edits it after,
   since every signature is over these bytes. *)
let relay_manifest_to_string m =
  Yojson.Safe.pretty_to_string
    (`Assoc
       [
         ("format", `String relay_manifest_format);
         ("version", `String (Version.to_string m.relay_version));
         ("published_at", `String m.relay_published_at);
         ("notes", `String m.relay_notes);
         ( "bundle",
           `Assoc
             [
               ("url", `String m.bundle.bundle_url);
               ("sha256", `String m.bundle.bundle_sha256);
               ("size", `Int m.bundle.bundle_size);
             ] );
         ( "migrations",
           `List
             (List.map
                (fun g ->
                  `Assoc
                    [
                      ("name", `String g.migration);
                      ("sha256", `String g.migration_sha256);
                    ])
                m.migrations) );
         ("compatible_with", `String (Version.to_string m.compatible_with));
       ])
  ^ "\n"

(* A node release manifest's bytes, as `digestif-update manifest` writes it; nobody edits it after,
   since every signature is over these bytes. *)
let manifest_to_string m =
  Yojson.Safe.pretty_to_string
    (`Assoc
       [
         ("format", `String manifest_format);
         ("version", `String (Version.to_string m.version));
         ("published_at", `String m.published_at);
         ("notes", `String m.notes);
         ( "artifacts",
           `List
             (List.map
                (fun a ->
                  `Assoc
                    [
                      ("platform", `String a.platform);
                      ("url", `String a.url);
                      ("sha256", `String a.sha256);
                      ("size", `Int a.size);
                    ])
                m.artifacts) );
       ])
  ^ "\n"

(* A document is signed only in its one canonical form: the bytes its renderer writes for what they
   parse to. Any other bytes (a member twice, a member no reader knows, a reordering) could read
   one way to the signer and another way to a different reader, so they are refused. *)
let canonical what ~render bytes doc =
  if String.equal bytes (render doc) then Ok doc
  else
    Error
      (Printf.sprintf
         "%s is not in its canonical form (the bytes differ from the rendering \
          of what they parse to); refusing to sign it"
         what)

(* Which document [bytes] is, read from its format field alone. *)
type document_kind = Node_release | Relay_release | Other of string

let document_kind bytes =
  match parse_json "document" bytes with
  | Error e -> Error e
  | Ok json -> (
      match string_field "format" json with
      | Error e -> Error e
      | Ok f when f = manifest_format -> Ok Node_release
      | Ok f when f = relay_manifest_format -> Ok Relay_release
      | Ok f -> Ok (Other f))

let signatures_of_string bytes =
  let* json = parse_json "signatures" bytes in
  match field "signatures" json with
  | Some l -> Signed_document.signatures_of_json l
  | None -> Error "field \"signatures\" must be a list"

let signatures_to_string sigs =
  Yojson.Safe.pretty_to_string
    (`Assoc [ ("signatures", Signed_document.signatures_to_json sigs) ])
  ^ "\n"

let signed_bytes ~domain bytes = domain ^ bytes

(* The keys among [sigs] whose signature over [bytes] verifies, each counted once. *)
let valid_signers = Signed_document.valid_signers

(* The signatures of [sigs] that verify over [bytes], the first that verifies per key, each by a key
   [wanted] answers true for: what a signature file carries for those keys. An invalid signature by a
   key never shadows a valid one by the same key listed after it. *)
let verified_signatures ~domain ~wanted bytes sigs =
  let msg = signed_bytes ~domain bytes in
  List.fold_left
    (fun acc s ->
      if
        List.exists (fun k -> k.by = s.by) acc
        || (not (wanted s.by))
        || not (Keys.verify ~pub:s.by ~signature:s.signature msg)
      then acc
      else acc @ [ s ])
    [] sigs

(* Add (or replace) [secret]'s signature over [bytes] in [sigs]. *)
let add_signature ~domain ~secret bytes sigs =
  let by = Keys.public secret in
  let signature = Keys.sign secret (signed_bytes ~domain bytes) in
  List.filter (fun s -> s.by <> by) sigs @ [ { by; signature } ]

(* A signed document as a circle message carries it (docs/protocol.md, release_revocation and
   release_recall): the document's exact bytes in base64url, since a signature is over those bytes
   and JCS would re-encode a JSON object, and the signatures from its .sig.json. *)
let body_of_signed (s : _ signed) : Yojson.Safe.t =
  Signed_document.to_body s.bytes s.signatures

(* The document a circle body carries, parsed with [parse], and its signatures read but not yet
   checked against any signer set (Signed_document.of_body: a body any entry of which is malformed
   is refused whole). *)
let signed_of_body parse (json : Yojson.Safe.t) =
  let* bytes, signatures = Signed_document.of_body json in
  let* doc = parse bytes in
  Ok { bytes; doc; signatures }
