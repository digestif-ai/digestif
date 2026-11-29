(* Files and directories a node writes. Every failure is a [Unix.Unix_error]; callers map it to
   their own result. *)

(* [dir] and every missing parent, each made with [perm]. A directory another process makes first
   is not an error, so two processes creating the same tree both succeed. *)
let rec mkdir_p ?(perm = 0o700) dir =
  if not (Sys.file_exists dir) then begin
    mkdir_p ~perm (Filename.dirname dir);
    try Unix.mkdir dir perm with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

(* [fd] synced to disk; a file system that cannot sync (a directory, on some) is not an error. *)
let fsync_fd fd = try Unix.fsync fd with Unix.Unix_error _ -> ()

let fsync_dir dir =
  match Unix.openfile dir [ Unix.O_RDONLY ] 0 with
  | fd -> Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> fsync_fd fd)
  | exception Unix.Unix_error _ -> ()

let write_all fd s =
  let b = Bytes.unsafe_of_string s in
  let rec go off =
    if off < Bytes.length b then
      go (off + Unix.write fd b off (Bytes.length b - off))
  in
  go 0

(* [contents] at [path] with mode [perm], or the old bytes: written beside it at [path].tmp,
   synced, renamed over it, and the rename synced, so neither a crash nor a power loss leaves a
   torn or empty file. The mode is set on the open file, so the umask does not narrow it and a
   read-only [perm] (0o555) still takes the write. A failed write removes the temporary file and
   leaves [path] as it was. Writers of one path share [path].tmp, so they hold a lock of their own
   between them. *)
let write_atomic ?(perm = 0o600) path contents =
  let tmp = path ^ ".tmp" in
  (try Unix.unlink tmp with Unix.Unix_error _ -> ());
  try
    let fd =
      Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600
    in
    Fun.protect
      ~finally:(fun () -> Unix.close fd)
      (fun () ->
        write_all fd contents;
        Unix.fchmod fd perm;
        fsync_fd fd);
    Unix.rename tmp path;
    fsync_dir (Filename.dirname path)
  with e ->
    (try Unix.unlink tmp with Unix.Unix_error _ -> ());
    raise e
