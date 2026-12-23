### module tar
(: "Tar reading and extraction that are safe against hostile input. Binary payloads are ordinary
    lists of integers in `0...255`, and a compressed archive must pass through [`gzip`](#gzip)
    first. `unpack` validates the whole archive before it changes the filesystem, and then it
    publishes the members through the [`fs`](#fs) staging words.")
(
 `tar.core [read] import

 ### defp install
 (stage member -- stage :
  "Create one validated member beneath the stage: a directory, or a file and its missing parents.")
 (|stage member|
  stage member `path at dup path.dirname member `kind at `directory match? (pop) (nip) branch
  fs.mkdirs
  stage member `path at member `bytes at
  member `kind at `file match? (fs.create-bytes) (pop pop pop) branch
  stage) `install defp

 ### defp publish
 (members stage -- : "Create every member beneath the stage, then publish the stage.")
 (swap (install) fold fs.commit-dir) `publish defp

 ### def unpack
 (root destination bytes -- regular-file-paths :
  "Validate a tar byte list and unpack it atomically at `destination`, which must not exist yet.
   `destination` is a canonical relative path under a filesystem root or a directory resource.
   Return the normalized paths of the regular files, in archive order.")
 (|root destination bytes|
  bytes tar.core.read dup (`kind at `file match?) filter (`path at) each swap
  root destination fs.stage-dir
  over over pair (publish) cat @attempt swap port.close result.or-raise pop
  pop) `unpack def
) `tar @defm
