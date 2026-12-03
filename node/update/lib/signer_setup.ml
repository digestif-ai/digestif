(* SIGNER SETUP (docs/releases.md, Where the key comes from): a signer's release key in the login
   Keychain, as the generic password item `digestif-release-key` with an empty list of trusted apps,
   so every read asks for the Keychain password and nothing reads it silently; signer.json's
   key_command reads it with `security find-generic-password`, and `sign --next` runs that command
   once the signer answers `s`. A signer signs every release themselves (DIG-742).

   Setup also takes away what the signing job left on a Mac: its launchd agent, its plist, its
   pinned copies of digestif-update and the signer token item.

   The key reaches `security` on the stdin of its interactive mode, never in an argument, where any
   process of the signer's uid could read it. Every effect goes through [io], so the suite drives it
   with a Keychain of its own. *)

let ( let* ) = Result.bind

(* The item that holds the release key, and the command signer.json runs to read it. *)
let key_service = "digestif-release-key"
let key_command = "security find-generic-password -s " ^ key_service ^ " -w"

(* What the signing job left: its launchd agent's label, the item its signer token was in, the
   directory its pinned copies are in, and its plist. *)
let job_label = "io.digestif.signer"
let token_service = "digestif-signer-token"
let job_dir ~home = Filename.concat (Filename.concat home ".digestif") "signer"

let job_plist ~home =
  Filename.concat
    (Filename.concat home "Library/LaunchAgents")
    (job_label ^ ".plist")

(* The release key, checked: an ed25519 secret whose public half is one of [signers]. Answers the
   secret as `keygen` writes it and its public half. *)
let check_key ~signers printed =
  let* secret =
    Result.map_error
      (fun e -> "the release key: " ^ e)
      (Keys.decode_secret printed)
  in
  let pub = Keys.public secret in
  if List.exists (fun (s : Release.signer) -> s.key = pub) signers then
    Ok (Keys.encode_secret secret, pub)
  else Error (Printf.sprintf "the key %s is not a release signer" pub)

(* The item's account: the signer's login name when it is a plain word, else "digestif", so nothing
   but a word reaches the interactive line. *)
let account user =
  match user with
  | Some u
    when u <> ""
         && String.for_all
              (function
                | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' -> true
                | _ -> false)
              u ->
      u
  | _ -> "digestif"

(* The line `security -i` reads from its stdin to add the item: no trusted app (-T ""), the key
   last. A checked key holds only its prefix and base64url, which `security -i` reads as one
   argument. *)
let add_line ~account key =
  Printf.sprintf "add-generic-password -s %s -a %s -T \"\" -w %s\n" key_service
    account key

(* signer.json with key_command reading the item, the repository it named kept, and public_key
   naming the key, so `sign --next` leaves out what this signer already signed. *)
let config_json ~repo ~public_key =
  let fields =
    [ ("key_command", `String key_command); ("public_key", `String public_key) ]
    @ if repo = Sign_next.default_repo then [] else [ ("repo", `String repo) ]
  in
  Yojson.Safe.pretty_to_string (`Assoc fields) ^ "\n"

type io = {
  security : ?stdin:string -> string list -> (Proc.result, string) result;
      (** /usr/bin/security with these arguments *)
  launchctl : string list -> (unit, string) result;
  read_hidden : unit -> (string, string) result;
      (** the key pasted at a hidden prompt *)
  say : string -> unit;
}

(* Every item of [service] removed, whichever program created it; a Keychain holding none answers a
   nonzero exit, which ends the loop. Reads no item's data, so nothing asks. *)
let remove_all io service =
  let rec go n =
    if n > 0 then
      match io.security [ "delete-generic-password"; "-s"; service ] with
      | Ok { Proc.code = 0; _ } -> go (n - 1)
      | _ -> ()
  in
  go 16

let holds io service =
  match io.security [ "find-generic-password"; "-s"; service ] with
  | Ok { Proc.code = 0; _ } -> true
  | _ -> false

(* The key as the Keychain holds it now, the Keychain asking once (Allow, never Always Allow), else
   pasted at a hidden prompt. *)
let current_key io =
  if holds io key_service then (
    io.say
      "Reading your release key from the Keychain: when it asks, answer Allow, \
       never Always Allow.";
    match io.security [ "find-generic-password"; "-s"; key_service; "-w" ] with
    | Ok { Proc.code = 0; stdout; _ } when String.trim stdout <> "" ->
        Ok (String.trim stdout)
    | Ok { Proc.code; stderr; _ } ->
        Error
          (Printf.sprintf
             "the Keychain's %s item could not be read (exit %d): %s"
             key_service code (String.trim stderr))
    | Error e -> Error e)
  else io.read_hidden ()

(* The item added through `security -i`, which exits 0 even when the add fails: it prints nothing
   when the item was stored and the error when not, with the key taken out of anything it says. *)
let add io ~account key =
  let scrub s =
    let n = String.length key in
    let b = Buffer.create (String.length s) in
    let rec go i =
      if i >= String.length s then ()
      else if n > 0 && i + n <= String.length s && String.sub s i n = key then (
        Buffer.add_string b "<the key>";
        go (i + n))
      else (
        Buffer.add_char b (if s.[i] = '\n' then ' ' else s.[i]);
        go (i + 1))
    in
    go 0;
    Buffer.contents b
  in
  match io.security ~stdin:(add_line ~account key) [ "-i" ] with
  | Ok { Proc.code = 0; stdout; stderr }
    when String.trim stdout = "" && String.trim stderr = "" ->
      Ok ()
  | Ok { Proc.stdout; stderr; _ } ->
      Error
        (Printf.sprintf
           "the Keychain refused the %s item: %s. Download your release key \
            from your password manager and run signer setup again"
           key_service
           (scrub (String.trim (stdout ^ " " ^ stderr))))
  | Error e -> Error ("security: " ^ e)

(* What the signing job left, taken away: its agent booted out (one not loaded is no error), its
   plist and every pinned copy deleted. Answers what it removed. *)
let remove_job io ~home ~uid =
  ignore (io.launchctl [ "bootout"; Printf.sprintf "gui/%d/%s" uid job_label ]);
  let plist = job_plist ~home in
  let removed_plist =
    if Sys.file_exists plist then (
      (try Sys.remove plist with Sys_error _ -> ());
      [ plist ])
    else []
  in
  let dir = job_dir ~home in
  let copies =
    match Sys.readdir dir with
    | exception Sys_error _ -> []
    | names ->
        Array.to_list names
        |> List.filter (String.starts_with ~prefix:"digestif-update-")
        |> List.sort compare
        |> List.filter_map (fun n ->
            let p = Filename.concat dir n in
            match Sys.remove p with
            | () -> Some p
            | exception Sys_error _ -> None)
  in
  removed_plist @ copies

(* SETUP: the key read and checked against [signers], every item of the key and of the signer token
   removed, the key added back with no trusted app, signer.json pointed at it, and the signing job
   taken away. Answers the key's public half. *)
let run io ~signers ~config ~config_path ~home ~uid ~user =
  let* printed = current_key io in
  let* key, pub = check_key ~signers printed in
  let* () =
    match (config : Sign_next.config option) with
    | Some { public_key = Some named; _ } when named <> pub ->
        Error
          (Printf.sprintf
             "your key is %s but signer.json's public_key is %s; nothing was \
              changed"
             pub named)
    | _ -> Ok ()
  in
  remove_all io key_service;
  remove_all io token_service;
  let* () = add io ~account:(account user) key in
  let* () =
    if holds io key_service then Ok ()
    else
      Error
        (Printf.sprintf "the Keychain holds no %s item after the add"
           key_service)
  in
  let repo =
    match config with
    | Some c -> c.Sign_next.repo
    | None -> Sign_next.default_repo
  in
  Fs.mkdir_p ~perm:0o700 (Filename.dirname config_path);
  Fs.write_atomic ~perm:0o600 config_path (config_json ~repo ~public_key:pub);
  let removed = remove_job io ~home ~uid in
  io.say
    (Printf.sprintf
       "The Keychain's %s item holds your key %s and trusts no app: every read \
        asks for your Keychain password."
       key_service pub);
  io.say (Printf.sprintf "%s reads it with: %s" config_path key_command);
  List.iter (fun p -> io.say ("removed " ^ p)) removed;
  io.say
    "Sign with: digestif-update sign --next (s to sign, d to drop). When the \
     Keychain asks, answer Allow, never Always Allow.";
  Ok pub
