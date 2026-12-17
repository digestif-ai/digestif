(* DIG-944, DIG-947: the node's one repositories notice, "N repositories wait for you on your
   machine.", asking the member to decide the repositories waiting Undecided. At most one is open,
   and its title counts every repository that waits undecided now, whatever scan found it.

   [sync] is the notice's whole resolution, run on every pass (Digest_lines.raise_notices) and in
   the request that decides a repository (Api.Repositories), so the Inbox follows the member's
   decisions the moment they are made: the newest open notice is kept with its count revised in
   place (never New again), any other is settled as resolved, and once none waits undecided every
   open one settles as resolved. Raising the notice for repositories not told before is the
   digest's (Digest_lines.repositories). *)

open Digestif_core

let subject = "repositories"

let undecided (log : Log.t) =
  match
    Log.rows log
      "SELECT COUNT(*) FROM ui_repositories WHERE status = 'undecided'" []
  with
  | [ [| n |] ] -> Some (Log.int n)
  | _ -> None

let title = function
  | 1 -> "1 repository waits for you on your machine."
  | n -> Printf.sprintf "%d repositories wait for you on your machine." n

(* The open notices, newest first. *)
let open_ (log : Log.t) =
  Log.rows log
    "SELECT id, title, detail FROM ui_items WHERE kind = 'notice' AND voice = \
     'node' AND subject = ? AND done IS NULL ORDER BY created_at DESC, rowid \
     DESC"
    [ Log.s subject ]
  |> List.filter_map (function
    | [| id; title; detail |] ->
        Some (Log.text id, Log.text title, Log.text_opt detail)
    | _ -> None)

let settle (log : Log.t) ~now ids =
  List.iter
    (fun id ->
      Store.Items.settle log ~read:true id ~why:"resolved"
        ~at:(Time_fmt.of_unix now))
    ids

let sync (log : Log.t) ~now =
  match (open_ log, undecided log) with
  | [], _ | _, None -> ()
  | opened, Some 0 -> settle log ~now (List.map (fun (id, _, _) -> id) opened)
  | (id, title', detail) :: rest, Some n ->
      let title = title n in
      (if title <> title' then
         let detail =
           match detail with
           | Some d when d <> "" -> d
           | _ -> Option.value (Item.notice_instruction subject) ~default:""
         in
         Store.Items.revise log id ~title ~detail ~fresh:false);
      settle log ~now (List.map (fun (id, _, _) -> id) rest)
