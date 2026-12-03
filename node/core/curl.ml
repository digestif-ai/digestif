(* One HTTP request through curl, the transport every network call of the node's makes (the relay,
   the Cloudflare API, the signing job's platform), which every Mac and Linux box carries and which
   brings the system's TLS and certificate store with it.

   Everything about the request travels in curl's config on stdin (`curl -K -`): the url, the method,
   every header and the body or form parts. An argv is readable by every process on the machine, so
   nothing a caller hands in (a bearer token, a session cookie) is ever an argument; the argv holds
   only the fixed options. Every config value is quoted (quote), so no value can end its line and
   start another option. The answer is curl's body with its status appended by -w and split back off
   here. node/update/lib/feed.ml streams a bounded download and is not this. *)

type response = { status : int; body : string }

(* A multipart/form-data part: the file at [file] sent as field [name] with [content_type]. *)
type part = { name : string; file : string; content_type : string }

(* What the request carries after its headers: nothing, a body sent as it stands, or form parts. *)
type payload = No_body | Body of string | Form of part list

(* A value in curl's config syntax: double-quoted, with backslash escapes. *)
let quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

(* The config curl reads on stdin. A body goes as data-raw, which sends it as it stands and never
   reads a file the way a body starting with @ would under data-binary. Exposed so a test can prove
   what is in it. *)
let config ~meth ~url ~headers payload =
  String.concat ""
    (List.map
       (fun (k, v) -> k ^ " = " ^ quote v ^ "\n")
       ([ ("url", url); ("request", meth) ]
       @ List.map (fun (k, v) -> ("header", k ^ ": " ^ v)) headers
       @
       match payload with
       | No_body -> []
       | Body b -> [ ("data-raw", b) ]
       | Form parts ->
           List.map
             (fun p ->
               ("form", p.name ^ "=@" ^ p.file ^ ";type=" ^ p.content_type))
             parts))

(* THE SYSTEM'S CURL: the program at a fixed path no user can replace (/usr/bin, sealed on macOS and
   root's on Linux), started with an environment of PATH alone, so nothing the caller set reaches the
   request: no curl found first on its PATH, no CURL_CA_BUNDLE or SSL_CERT_FILE naming another
   certificate store, no proxy, no HOME holding a .curlrc (and -q, first, reads none anyway). For a
   request whose credential or answer the caller of this process must not be able to take or forge:
   the signing job's. *)
let system_program = "/usr/bin/curl"
let system_env = [ "PATH=/usr/bin:/bin" ]

(* The fixed options. [proto] is the schemes the url may have (a relay under development may be
   http, Cloudflare never is); a redirect never leaves https. A host that does not answer the
   connection costs [connect_timeout] seconds, not the whole [max_time] an answering one may take. *)
let argv ?(program = "curl") ~proto ~connect_timeout ~max_time () =
  [|
    program;
    "-q";
    "-sS";
    "--proto";
    proto;
    "--proto-redir";
    "=https";
    "--connect-timeout";
    string_of_int connect_timeout;
    "--max-time";
    string_of_int max_time;
    "-w";
    "\n%{http_code}";
    "-K";
    "-";
  |]

(* Split the "\n%{http_code}" trailer -w appended off curl's output. *)
let split_status stdout =
  match String.rindex_opt stdout '\n' with
  | None -> Error "curl: no status"
  | Some i -> (
      match
        int_of_string_opt
          (String.sub stdout (i + 1) (String.length stdout - i - 1))
      with
      | Some status -> Ok { status; body = String.sub stdout 0 i }
      | None -> Error "curl: no status")

(* Run one request. curl's own --max-time bounds it; the process is also killed a little after that,
   should curl itself hang. Every error names curl. [system] runs the system's curl (above) in
   place of the one on PATH. *)
let request ?(system = false) ?(proto = "=https") ?(connect_timeout = 10)
    ?(max_time = 60) ?(headers = []) ?(payload = No_body) ~meth url =
  match
    Proc.run
      ~stdin:(config ~meth ~url ~headers payload)
      ~timeout:(float_of_int (max_time + 10))
      ?env:(if system then Some system_env else None)
      ~inherit_env:(not system)
      (argv
         ?program:(if system then Some system_program else None)
         ~proto ~connect_timeout ~max_time ())
  with
  | Error e -> Error e
  | Ok { code = 0; stdout; _ } -> split_status stdout
  | Ok { code; stderr; _ } ->
      Error (Printf.sprintf "curl exited %d: %s" code (String.trim stderr))
