(* Every command the digestif binary declares builds its command line. Cmdliner checks a
   command's option names only when that command is evaluated, so two options sharing a name
   (a command's own flag beside the --circle every data_dir term carries) compile, render in
   the parent's help, and die with Invalid_argument the first time a person runs the command.
   This walks the whole tree through --help, which evaluates each command's term. DIG-744 *)

let binary = "../main.exe"

let run path =
  let out = Filename.temp_file "digestif-cli" ".out" in
  let cmd =
    Printf.sprintf "%s %s --help=plain >%s 2>&1" binary
      (String.concat " " (List.map Filename.quote path))
      (Filename.quote out)
  in
  let status = Sys.command cmd in
  let text = In_channel.with_open_bin out In_channel.input_all in
  Sys.remove out;
  (status, text)

(* The names under a help page's COMMANDS section: each starts a line indented seven spaces. *)
let subcommands text =
  let lines = String.split_on_char '\n' text in
  let rec skip = function
    | [] -> []
    | l :: rest -> if String.trim l = "COMMANDS" then rest else skip rest
  in
  let is_name_char = function
    | 'a' .. 'z' | '0' .. '9' | '-' -> true
    | _ -> false
  in
  let rec collect acc = function
    | [] -> List.rev acc
    | l :: _ when String.length l > 0 && l.[0] <> ' ' -> List.rev acc
    | l :: rest ->
        let acc =
          if
            String.length l > 7
            && String.sub l 0 7 = "       "
            && is_name_char l.[7]
          then
            let s = String.sub l 7 (String.length l - 7) in
            let n =
              match String.index_opt s ' ' with
              | Some i -> String.sub s 0 i
              | None -> s
            in
            if String.for_all is_name_char n then n :: acc else acc
          else acc
        in
        collect acc rest
  in
  collect [] (skip lines)

let rec walk path =
  let status, text = run path in
  let name = String.concat " " ("digestif" :: path) in
  if status <> 0 then Alcotest.failf "%s --help exited %d:\n%s" name status text;
  1 + List.fold_left (fun n c -> n + walk (path @ [ c ])) 0 (subcommands text)

let test_every_command_builds () =
  let n = walk [] in
  (* The root and its groups alone are more than this; a parse that found nothing would pass. *)
  Alcotest.(check bool) "walked the command tree" true (n > 40)

let test_service_health_builds () =
  let status, text = run [ "service"; "health" ] in
  Alcotest.(check int) "digestif service health --help exits 0" 0 status;
  Alcotest.(check bool)
    "service health names --members" true
    (let re = "--members" in
     let lt = String.length text and lr = String.length re in
     let rec go i = i + lr <= lt && (String.sub text i lr = re || go (i + 1)) in
     go 0)

let () =
  let t name f = Alcotest.test_case name `Quick f in
  Ci_alcotest.run "digestif-cli"
    [
      ( "commands",
        [
          t "every command builds its command line" test_every_command_builds;
          t "service health builds" test_service_health_builds;
        ] );
    ]
