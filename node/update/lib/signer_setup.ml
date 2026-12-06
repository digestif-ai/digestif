(* SIGNER SETUP (docs/releases.md, Where the key comes from): a signer's release key in the login
   Keychain, as the generic password item `digestif-release-key` with an empty list of trusted apps,
   so every read asks for the Keychain password and nothing reads it silently; signer.json's
   key_command reads it with `security find-generic-password`, and `sign --next` runs that command
   once the signer answers `s`. A signer signs every release themselves (DIG-742).

   Setup also takes away what the signing job left on a Mac: its launchd agent, its plist, its
   pinned copies of digestif-update and the signer token item. A step of that cleanup that fails
   is never read as done: setup says what remains and exits nonzero, and running it again
   finishes it.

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
  launchctl : string list -> (Proc.result, string) result;
      (** launchctl with these arguments *)
  read_hidden : unit -> (string, string) result;
      (** the key pasted at a hidden prompt *)
  say : string -> unit;
}

(* Whether the Keychain holds an item of [service]: `security` answers 0 when it does and 44
   (errSecItemNotFound) when it does not; any other answer is a failure, never read as absence.
   Reads no item's data, so nothing asks. *)
let holds io service =
  match io.security [ "find-generic-password"; "-s"; service ] with
  | Ok { Proc.code = 0; _ } -> Ok true
  | Ok { Proc.code = 44; _ } -> Ok false
  | Ok { Proc.code; stderr; _ } ->
      Error
        (Printf.sprintf
           "the Keychain could not say whether it holds a %s item (exit %d): %s"
           service code (String.trim stderr))
  | Error e -> Error ("security: " ^ e)

(* Every item of [service] removed, whichever program created it: deletes until the Keychain
   answers that it holds none. A delete that fails while an item remains is the error. *)
let remove_all io service =
  let rec go n =
    let deleted = io.security [ "delete-generic-password"; "-s"; service ] in
    match deleted with
    | Ok { Proc.code = 0; _ } when n > 1 -> go (n - 1)
    | _ -> (
        match holds io service with
        | Ok false -> Ok ()
        | Error e -> Error e
        | Ok true ->
            let why =
              match deleted with
              | Ok { Proc.code = 0; _ } -> "it still holds one after 16 deletes"
              | Ok { Proc.code; stderr; _ } ->
                  Printf.sprintf "delete-generic-password exited %d: %s" code
                    (String.trim stderr)
              | Error e -> "security: " ^ e
            in
            Error
              (Printf.sprintf "the Keychain's %s item could not be removed: %s"
                 service why))
  in
  go 16

(* The key as the Keychain holds it now, the Keychain asking once (Allow, never Always Allow), else
   pasted at a hidden prompt. *)
let current_key io =
  let* held = holds io key_service in
  if held then (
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

(* launchctl's exit status when it finds no service under the target: `print` answers it for a
   job that is not loaded. *)
let no_such_service = 113

(* The signing job's launchd agent booted out. A bootout that fails leaves no error only when
   `launchctl print` then answers [no_such_service]: the job was not loaded. Any other answer
   from print (a failure, a signal) shows nothing about the job, so the bootout's failure stands. *)
let bootout_job io ~uid =
  let target = Printf.sprintf "gui/%d/%s" uid job_label in
  match io.launchctl [ "bootout"; target ] with
  | Ok { Proc.code = 0; _ } -> Ok ()
  | booted -> (
      let why =
        match booted with
        | Ok { Proc.code; stderr; _ } ->
            Printf.sprintf "exited %d: %s" code (String.trim stderr)
        | Error e -> e
      in
      match io.launchctl [ "print"; target ] with
      | Ok { Proc.code; _ } when code = no_such_service -> Ok ()
      | Ok { Proc.code = 0; _ } ->
          Error (Printf.sprintf "launchctl bootout %s %s" target why)
      | Ok { Proc.code; stderr; _ } ->
          Error
            (Printf.sprintf
               "launchctl bootout %s %s, and whether it is still loaded could \
                not be read: launchctl print exited %d: %s"
               target why code (String.trim stderr))
      | Error e ->
          Error
            (Printf.sprintf
               "launchctl bootout %s %s, and whether it is still loaded could \
                not be read: %s"
               target why e))

let remove_file p =
  match Sys.remove p with
  | () -> Ok p
  | exception Sys_error e ->
      Error (Printf.sprintf "%s could not be removed: %s" p e)

(* Whether [p] exists, read with lstat: [Ok false] only when the path is shown absent (no such
   file, or a component that is not a directory). A path that cannot be inspected (a directory
   above it that cannot be searched) is an error naming it, never taken as absent. *)
let exists p =
  match Unix.lstat p with
  | _ -> Ok true
  | exception Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR), _, _) -> Ok false
  | exception Unix.Unix_error (e, _, _) ->
      Error
        (Printf.sprintf "%s could not be inspected: %s" p (Unix.error_message e))

(* What the signing job left, taken away: its agent booted out, its signer token items, its plist
   and every pinned copy deleted. Every step is tried; answers what it removed and every step that
   failed, each naming what remains. *)
let remove_job io ~home ~uid =
  let plist = job_plist ~home in
  let dir = job_dir ~home in
  let copies =
    match exists dir with
    | Error e -> [ Error e ]
    | Ok false -> []
    | Ok true -> (
        match Sys.readdir dir with
        | exception Sys_error e ->
            [ Error (Printf.sprintf "%s could not be read: %s" dir e) ]
        | names ->
            Array.to_list names
            |> List.filter (String.starts_with ~prefix:"digestif-update-")
            |> List.sort compare
            |> List.map (fun n -> remove_file (Filename.concat dir n)))
  in
  let steps =
    [
      Result.map (fun () -> None) (bootout_job io ~uid);
      Result.map (fun () -> None) (remove_all io token_service);
    ]
    @ (match exists plist with
      | Ok true -> [ Result.map Option.some (remove_file plist) ]
      | Ok false -> []
      | Error e -> [ Error e ])
    @ List.map (Result.map Option.some) copies
  in
  ( List.filter_map (function Ok p -> p | Error _ -> None) steps,
    List.filter_map (function Error e -> Some e | Ok _ -> None) steps )

(* SETUP: the key read and checked against [signers], every item of the key removed, the key
   added back with no trusted app, signer.json pointed at it, and the signing job and its signer
   token taken away. Answers the key's public half, or the cleanup steps that failed. *)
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
  let* () = remove_all io key_service in
  let* () = add io ~account:(account user) key in
  let* held = holds io key_service in
  let* () =
    if held then Ok ()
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
  let removed, failed = remove_job io ~home ~uid in
  io.say
    (Printf.sprintf
       "The Keychain's %s item holds your key %s and trusts no app: every read \
        asks for your Keychain password."
       key_service pub);
  io.say (Printf.sprintf "%s reads it with: %s" config_path key_command);
  List.iter (fun p -> io.say ("removed " ^ p)) removed;
  match failed with
  | [] ->
      io.say
        "Sign with: digestif-update sign --next (s to sign, d to drop). When \
         the Keychain asks, answer Allow, never Always Allow.";
      Ok pub
  | _ ->
      Error
        (Printf.sprintf
           "your key is in place, but what the signing job left is not all \
            gone: %s. Fix that and run signer setup again"
           (String.concat "; " failed))
