(* Files and directories a node writes. Every failure is a [Unix.Unix_error]; callers map it to
   their own result. *)

(* [dir] and every missing parent, each made with [perm]. A directory another process makes first
   is not an error, so two processes creating the same tree both succeed. *)
let rec mkdir_p ?(perm = 0o700) dir =
  if not (Sys.file_exists dir) then begin
    mkdir_p ~perm (Filename.dirname dir);
    try Unix.mkdir dir perm with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

(* A directory whose file system cannot sync it: Linux answers EINVAL, others EOPNOTSUPP or (for a
   descriptor opened read-only) EBADF. Only these mean "cannot"; any other error, EIO above all,
   means the directory entry may not be durable, and is raised. *)
let dir_sync_unsupported = function
  | Unix.EINVAL | Unix.EOPNOTSUPP | Unix.EBADF -> true
  | _ -> false

(* [dir]'s entries synced to disk with [fsync]. A directory this process cannot open for reading
   (EACCES) or whose file system cannot sync it is skipped; every other failure is raised. *)
let fsync_dir ?(fsync = Unix.fsync) dir =
  match Unix.openfile dir [ Unix.O_RDONLY ] 0 with
  | fd ->
      Fun.protect
        ~finally:(fun () -> Unix.close fd)
        (fun () ->
          try fsync fd
          with Unix.Unix_error (e, _, _) when dir_sync_unsupported e -> ())
  | exception Unix.Unix_error (Unix.EACCES, _, _) -> ()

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
   leaves [path] as it was. A sync that fails is a failed write: the temporary file's raises before
   the rename, so [path] keeps its old bytes, and the directory's raises after it (the new bytes are
   in place but not known durable). [fsync] is the sync, replaced only by a test. Writers of one
   path share [path].tmp, so they hold a lock of their own between them. *)
let write_atomic ?(perm = 0o600) ?(fsync = Unix.fsync) path contents =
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
        fsync fd);
    Unix.rename tmp path;
    fsync_dir ~fsync (Filename.dirname path)
  with e ->
    (try Unix.unlink tmp with Unix.Unix_error _ -> ());
    raise e
