(* DIG-810: what idea an adoption is of, and how many members adopted it. An idea is named by the
   source note it came from and its anchor: its quote when it has one, else its title. Each adopter
   counts once per idea, and only when the adoption can be checked on this node. *)

open Digestif_core

(* ---- the words an anchor is made of ---- *)

(* Whitespace here is exactly space, tab, CR and LF: the set the behavior's /[ \t\r\n]+/ and the
   writer of a grouped credit's quote lines (DIG-855) use. A non-breaking space is not whitespace
   here and is kept; so is every other character. *)
let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n'

let trim s =
  let n = String.length s in
  let i = ref 0 and j = ref n in
  while !i < n && is_space s.[!i] do
    incr i
  done;
  while !j > !i && is_space s.[!j - 1] do
    decr j
  done;
  String.sub s !i (!j - !i)

(* Every run of whitespace is one space, and the ends are trimmed. *)
let collapse s =
  let b = Buffer.create (String.length s) in
  let pending = ref false in
  String.iter
    (fun c ->
      if is_space c then pending := true
      else begin
        if !pending && Buffer.length b > 0 then Buffer.add_char b ' ';
        pending := false;
        Buffer.add_char b c
      end)
    s;
  Buffer.contents b

(* Lowercased (ASCII letters; every other byte is kept), whitespace collapsed and trimmed, and a
   trailing run of ". , ; :" stripped. *)
let norm s =
  let s = collapse (String.lowercase_ascii s) in
  let n = ref (String.length s) in
  while !n > 0 && String.contains " .,;:" s.[!n - 1] do
    decr n
  done;
  String.sub s 0 !n

(* ---- the key ---- *)

let alphabet = "abcdefghijklmnopqrstuvwxyz234567"

(* RFC 4648 base32, lowercase, without padding. *)
let base32 raw =
  let b = Buffer.create 64 in
  let acc = ref 0 and bits = ref 0 in
  String.iter
    (fun ch ->
      acc := (!acc lsl 8) lor Char.code ch;
      bits := !bits + 8;
      while !bits >= 5 do
        Buffer.add_char b alphabet.[(!acc lsr (!bits - 5)) land 31];
        bits := !bits - 5
      done;
      acc := !acc land ((1 lsl !bits) - 1))
    raw;
  if !bits > 0 then Buffer.add_char b alphabet.[(!acc lsl (5 - !bits)) land 31];
  Buffer.contents b

type idea = { title : string; quote : string option }

(* "q:" and the quote when the idea has a quote that is not empty once normalised, else "t:" and the
   title. The two prefixes keep a quote and a title that read alike from colliding. *)
let anchor (i : idea) =
  match i.quote with
  | Some q when norm q <> "" -> "q:" ^ norm q
  | _ -> "t:" ^ norm i.title

(* base32(sha256(about ^ "\n" ^ anchor)), its first 20 characters. *)
let key ~about (i : idea) =
  String.sub (base32 (Crypto.sha256 (about ^ "\n" ^ anchor i))) 0 20

(* ---- the one parser of a credit into ideas ---- *)

let find_sub s sub =
  let n = String.length sub and m = String.length s in
  let rec go i =
    if i + n > m then None
    else if String.sub s i n = sub then Some i
    else go (i + 1)
  in
  go 0

let starts_with ~prefix s = String.starts_with ~prefix s
let ends_with ~suffix s = String.ends_with ~suffix s
let single_marker = " is adopting your idea: "

(* "<name> is adopting your idea: <title>": the one idea, with the text after the marker as its title
   and the credit's own quote. *)
let single ~title ~quote =
  match find_sub title single_marker with
  | None -> None
  | Some i ->
      let from = i + String.length single_marker in
      let t = String.sub title from (String.length title - from) in
      if trim t = "" then None
      else
        Some
          {
            title = t;
            quote =
              (match quote with
              | Some q when trim q <> "" -> Some (trim q)
              | _ -> None);
          }

(* "<name> is adopting <n> of your ideas". *)
let grouped_title title =
  let mid = " is adopting " and tail = " of your ideas" in
  match find_sub title mid with
  | None -> false
  | Some i ->
      let from = i + String.length mid in
      let rest = String.sub title from (String.length title - from) in
      ends_with ~suffix:tail rest
      &&
      let digits =
        String.sub rest 0 (String.length rest - String.length tail)
      in
      digits <> "" && String.for_all (fun c -> c >= '0' && c <= '9') digits

(* A filing line reads "- <title>, filed as <link>.<taken>"; a practice line "- <line>.". *)
let line_title line =
  let t = String.sub line 2 (String.length line - 2) in
  let marker = ", filed as " in
  let mlen = String.length marker in
  (* The title may itself contain the marker. The cut is the first marker followed by a link: a
     token with no space and no comma that ends in the "." closing it. A line with no such marker
     is cut at its first one. *)
  let is_link_after i =
    let from = i + mlen in
    let rest = String.sub t from (String.length t - from) in
    let tok, after =
      match String.index_opt rest ' ' with
      | Some k ->
          (String.sub rest 0 k, String.sub rest k (String.length rest - k))
      | None -> (rest, "")
    in
    (* What creditWords writes after the link's "." is nothing or " Taken from it: ". *)
    ends_with ~suffix:"." tok
    && (not (String.contains tok ','))
    && (after = "" || starts_with ~prefix:" Taken from it: " after)
  in
  let rec cut from =
    match find_sub (String.sub t from (String.length t - from)) marker with
    | None -> None
    | Some k ->
        if is_link_after (from + k) then Some (from + k) else cut (from + k + 1)
  in
  let found = match cut 0 with Some i -> Some i | None -> find_sub t marker in
  match found with
  | Some i -> String.sub t 0 i
  | None ->
      let n = ref (String.length t) in
      while !n > 0 && String.contains " .;:," t.[!n - 1] do
        decr n
      done;
      String.sub t 0 !n

(* A quote line is "> " after its leading spaces; its text is what follows. *)
let quote_text line =
  let n = String.length line in
  let i = ref 0 in
  while !i < n && line.[!i] = ' ' do
    incr i
  done;
  let rest = String.sub line !i (n - !i) in
  if starts_with ~prefix:"> " rest then
    Some (trim (String.sub rest 2 (String.length rest - 2)))
  else None

(* One idea per "- " line, each with the quote on the quote line right after it. The detail is split
   on "\n" only, so a lone CR inside a title cannot start a line of its own. Every other line is
   skipped: a head line, a second quote line, a quote line after no idea line. *)
let grouped_ideas detail =
  let ideas = ref [] and open_ = ref false in
  List.iter
    (fun line ->
      if starts_with ~prefix:"- " line && trim (line_title line) <> "" then begin
        ideas := { title = line_title line; quote = None } :: !ideas;
        open_ := true
      end
      else begin
        (match (quote_text line, !ideas) with
        | Some q, i :: rest when !open_ ->
            ideas :=
              { i with quote = (if q = "" then None else Some q) } :: rest
        | _ -> ());
        open_ := false
      end)
    (String.split_on_char '\n' detail);
  List.rev !ideas

(* The ideas a credit names, from its title, detail and quote. Never empty. *)
let ideas_of_credit ~title ~detail ~quote =
  match single ~title ~quote with
  | Some i -> [ i ]
  | None -> (
      let whole = [ { title; quote = None } ] in
      if not (grouped_title title) then whole
      else match grouped_ideas detail with [] -> whole | l -> l)

(* The ideas a credit item names: its typed ideas (DIG-842), else what its words say, as a credit
   from a node that writes no ideas, or one the member edited, reads. *)
let ideas_of_item (item : Item.t) =
  match item.ideas with
  | [] ->
      ideas_of_credit ~title:item.title ~detail:item.detail ~quote:item.quote
  | l ->
      List.map
        (fun (i : Item.credit_idea) -> { title = i.i_title; quote = i.i_quote })
        l

(* The keys a draft credit would count for, for the source [about]. *)
let credit_keys ~about ~title ~detail ~quote =
  List.map (key ~about) (ideas_of_credit ~title ~detail ~quote)

(* ---- the count ---- *)

type ctx = {
  fold : Fold.t;
  log : Log.t;
  now : float;
  identity_of : string -> string option;
      (** a device or mail key's identity, as [Api.identity_of] gives it *)
}

type source = { author : string; readers : Item.to_ }

(* The source note [about]: its author's identity and who may read it. None when this node does not
   hold it. An item is read from the Inbox's store; a note (a summary) is the circle's. *)
let source_at c about =
  match Store.Items.by_hash c.log ~now:c.now about with
  | Some (r : Store.Items.row) ->
      Some ({ author = r.author; readers = r.to_ }, r.created_at)
  | None -> (
      match Log.find c.log about with
      | Some (row : Log.row)
        when row.signed.envelope.kind = "summary" && row.retracted_by = None ->
          let k = row.signed.envelope.author in
          Some
            ( {
                author = Option.value (c.identity_of k) ~default:k;
                readers = Item.Circle;
              },
              row.signed.envelope.created_at )
      | _ -> None)

let source c about = Option.map fst (source_at c about)

let is_reader (src : source) identity =
  identity <> src.author
  &&
  match src.readers with
  | Item.Circle -> true
  | Item.Members l -> List.mem identity l

type row = {
  key : string;
  about : string;
  title : string;
  quote : string option;
  adopters : string list;  (** identities, sorted *)
  count : int;
}

(* The records that count, as (source, adopter, idea): not a tombstone, by an admitted author who
   reads the source and is not its author, signed inside that author's cutoff, of a source this
   node holds. The credit a record names is not looked at. *)
let counted_records ?(src = source) c =
  Store.Items.select c.log ~now:c.now "WHERE subject = 'adoption'" []
  |> List.sort (fun (a : Store.Items.row) (b : Store.Items.row) ->
      compare (a.created_at, a.hash) (b.created_at, b.hash))
  |> List.filter_map (fun (r : Store.Items.row) ->
      match (r.hash, r.item.about) with
      | Some hash, Some about -> (
          match Log.find c.log hash with
          | Some (row : Log.row) when row.retracted_by = None -> (
              let e = row.signed.envelope in
              if
                c.identity_of e.author = None
                || Fold.past_cutoff_at c.fold ~author:e.author ~seq:e.seq ~hash
              then None
              else
                match src c about with
                | Some s when is_reader s r.author ->
                    Some
                      ( about,
                        r.author,
                        ({ title = r.item.title; quote = r.item.quote } : idea),
                        r )
                | _ -> None)
          | _ -> None)
      | _ -> None)

let counted ?src c =
  List.map (fun (a, b, i, _) -> (a, b, i)) (counted_records ?src c)

(* One row per key, with the distinct adopters: the first record's words stand for the idea. *)
let rows_of (l : (string * string * idea) list) =
  let tbl = Hashtbl.create 16 and order = ref [] in
  List.iter
    (fun (about, adopter, (i : idea)) ->
      let k = key ~about i in
      match Hashtbl.find_opt tbl k with
      | None ->
          Hashtbl.replace tbl k (about, i, [ adopter ]);
          order := k :: !order
      | Some (a, first, ads) ->
          Hashtbl.replace tbl k
            (a, first, if List.mem adopter ads then ads else adopter :: ads))
    l;
  List.rev_map
    (fun k ->
      let about, (i : idea), ads = Hashtbl.find tbl k in
      let ads = List.sort compare ads in
      {
        key = k;
        about;
        title = i.title;
        quote = i.quote;
        adopters = ads;
        count = List.length ads;
      })
    !order

(* The adoption count of every idea of the source [about], or of every source when none is named. *)
let count ?src ?about c =
  rows_of
    (List.filter
       (fun (a, _, _) -> match about with None -> true | Some x -> x = a)
       (counted ?src c))

(* ---- the list (DIG-811) ---- *)

type sort = Newest | Most_adopted

(* An idea with its source's author and time. The time is the source's own: an item's created_at,
   a note's envelope created_at. *)
type listed = { idea : row; writer : string; appeared_at : string }

(* A member reads a source when they wrote it or it is the circle's or names them. *)
let readable (src : source) me = me = src.author || is_reader src me

(* Every idea [me] can read that has a counted adoption, one row each, in no order. [count] gives
   only ideas with an adopter; a source this node does not hold or [me] cannot read has no row. *)
let listed c ~me =
  let seen = Hashtbl.create 64 in
  let src about =
    match Hashtbl.find_opt seen about with
    | Some s -> s
    | None ->
        let s = source_at c about in
        Hashtbl.replace seen about s;
        s
  in
  List.filter_map
    (fun (r : row) ->
      match src r.about with
      | Some (s, at) when readable s me ->
          Some { idea = r; writer = (s : source).author; appeared_at = at }
      | _ -> None)
    (count c)

(* ---- one idea (DIG-812) ---- *)

(* [source_at], and also a source whose envelope was retracted: its author, readers and time are
   still known. The bool says it was retracted. *)
let source_any c about : (source * string * bool) option =
  match source_at c about with
  | Some (s, at) -> Some (s, at, false)
  | None -> (
      match Log.find c.log about with
      | Some (row : Log.row) when row.retracted_by <> None ->
          let e = row.signed.envelope in
          if e.kind = "summary" then
            Some
              ( {
                  author =
                    Option.value (c.identity_of e.author) ~default:e.author;
                  readers = Item.Circle;
                },
                e.created_at,
                true )
          else
            Option.map
              (fun (r : Store.Items.row) ->
                ({ author = r.author; readers = r.to_ }, r.created_at, true))
              (Store.Items.by_hash_retracted c.log about)
      | _ -> None)

(* One member's adoption of an idea: the first record they signed of it. [credit] is the hash of
   the credit envelope the record names. *)
type adoption = {
  adopter : string;  (** identity *)
  how : string;
  at : string;
  credit : string option;
}

type detail = {
  row : row;
  writer : string;
  appeared_at : string;
  retracted : bool;  (** the source was retracted *)
  adoptions : adoption list;  (** by time, then adopter *)
  related : string list;  (** the other keys of the same source *)
}

(* The idea [key] as [me] may read it: None when no counted adoption makes that key, or its source
   is not one [me] reads. The two cases are not told apart. A retracted source is kept. *)
let detail c ~me wanted =
  let key_of = key in
  (* One source lookup per note, as [listed] does. *)
  let seen = Hashtbl.create 64 in
  let lookup about =
    match Hashtbl.find_opt seen about with
    | Some s -> s
    | None ->
        let s = source_any c about in
        Hashtbl.replace seen about s;
        s
  in
  let src _ about = Option.map (fun (s, _, _) -> s) (lookup about) in
  let records = counted_records ~src c in
  let rows = rows_of (List.map (fun (a, b, i, _) -> (a, b, i)) records) in
  match List.find_opt (fun (r : row) -> r.key = wanted) rows with
  | None -> None
  | Some r -> (
      match lookup r.about with
      | Some (s, at, retracted) when readable s me ->
          let firsts =
            List.fold_left
              (fun acc (about, adopter, i, (rec_ : Store.Items.row)) ->
                if
                  about = r.about
                  && key_of ~about i = wanted
                  && not (List.exists (fun a -> a.adopter = adopter) acc)
                then
                  {
                    adopter;
                    how = Option.value rec_.item.adopted ~default:"as_work";
                    at = rec_.created_at;
                    credit = rec_.item.credit;
                  }
                  :: acc
                else acc)
              [] records
          in
          Some
            {
              row = r;
              writer = s.author;
              appeared_at = at;
              retracted;
              adoptions =
                List.sort
                  (fun a b -> compare (a.at, a.adopter) (b.at, b.adopter))
                  firsts;
              related =
                List.filter_map
                  (fun (x : row) ->
                    if x.about = r.about && x.key <> wanted then Some x.key
                    else None)
                  rows;
            }
      | _ -> None)

(* The cursor is hex of a tag and the last row's sort tuple, one part per line: "n" with
   (appeared_at, key) for newest, "m" with (adoptions, appeared_at, key) for most adopted. *)
let hex s =
  String.concat ""
    (List.map
       (fun c -> Printf.sprintf "%02x" (Char.code c))
       (List.init (String.length s) (String.get s)))

let unhex s =
  let n = String.length s in
  let digit c =
    match c with
    | '0' .. '9' -> Some (Char.code c - 48)
    | 'a' .. 'f' -> Some (Char.code c - 87)
    | _ -> None
  in
  if n mod 2 <> 0 then None
  else
    let b = Buffer.create (n / 2) in
    let rec go i =
      if i >= n then Some (Buffer.contents b)
      else
        match (digit s.[i], digit s.[i + 1]) with
        | Some h, Some l ->
            Buffer.add_char b (Char.chr ((h * 16) + l));
            go (i + 2)
        | _ -> None
    in
    go 0

let cursor_of sort (l : listed) =
  hex
    (String.concat "\n"
       (match sort with
       | Newest -> [ "n"; l.appeared_at; l.idea.key ]
       | Most_adopted ->
           [ "m"; string_of_int l.idea.count; l.appeared_at; l.idea.key ]))

(* What a row's sort tuple is: the part a cursor carries. *)
type position = At of string * string | Count of int * string * string

let position_of sort (l : listed) =
  match sort with
  | Newest -> At (l.appeared_at, l.idea.key)
  | Most_adopted -> Count (l.idea.count, l.appeared_at, l.idea.key)

(* None when [s] is not a cursor of this sort. *)
let position_of_cursor sort s =
  match (Option.map (String.split_on_char '\n') (unhex s), sort) with
  | Some [ "n"; at; key ], Newest -> Some (At (at, key))
  | Some [ "m"; n; at; key ], Most_adopted ->
      Option.map (fun n -> Count (n, at, key)) (int_of_string_opt n)
  | _ -> None

(* One page: the rows by the sort, highest first, after the cursor's position when there is one. *)
let page ~sort ?after ~limit rows =
  let by (a : listed) (b : listed) =
    compare (position_of sort b) (position_of sort a)
  in
  let sorted = List.stable_sort by rows in
  let rest =
    match after with
    | None -> sorted
    | Some p -> List.filter (fun r -> compare (position_of sort r) p < 0) sorted
  in
  List.filteri (fun i _ -> i < limit) rest
