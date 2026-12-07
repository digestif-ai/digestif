(* The cutoffs a revocation carries (docs/protocol.md, revoke): [after_seq] maps each device key it
   stops to the last seq of its honest chain, [mail_read] each mail key to the hashes of its
   envelopes still read. A revoke body carries them, and so does a re-invite's admission
   (docs/protocol.md, Approvals). *)

let ( let* ) = Result.bind
let get name = function `Assoc f -> List.assoc_opt name f | _ -> None

let after_seq_json after_seq : Yojson.Safe.t =
  `Assoc (List.map (fun (k, seq) -> (k, `Int seq)) after_seq)

let mail_read_json mail_read : Yojson.Safe.t =
  `Assoc
    (List.map
       (fun (k, hashes) -> (k, `List (List.map (fun h -> `String h) hashes)))
       mail_read)

let distinct_keys fields =
  List.length (List.sort_uniq compare (List.map fst fields))
  = List.length fields

let parse_after_seq j =
  match get "after_seq" j with
  | None -> Error "missing after_seq"
  | Some (`Assoc fields) when distinct_keys fields ->
      List.fold_right
        (fun (k, v) acc ->
          let* acc = acc in
          match v with
          | `Int seq when seq >= 0 -> Ok ((k, seq) :: acc)
          | _ -> Error ("after_seq " ^ k ^ " is not a non-negative integer"))
        fields (Ok [])
  | Some _ -> Error "after_seq is not an object of keys"

let parse_mail_read j =
  match get "mail_read" j with
  | None -> Error "missing mail_read"
  | Some (`Assoc fields) when distinct_keys fields ->
      List.fold_right
        (fun (k, v) acc ->
          let* acc = acc in
          let bad =
            Error ("mail_read " ^ k ^ " is not a list of envelope hashes")
          in
          match v with
          | `List hs ->
              let hashes =
                List.filter_map
                  (function
                    | `String h when Keys.is_hash h -> Some h | _ -> None)
                  hs
              in
              if List.length hashes = List.length hs then Ok ((k, hashes) :: acc)
              else bad
          | _ -> bad)
        fields (Ok [])
  | Some _ -> Error "mail_read is not an object of keys"
