### module stream
(: "Byte streams. A stream is a byte endpoint. The standard streams, a file opened with
    `fs.open-reader`, the process pipes that `proc.stdin`, `proc.stdout`, and `proc.stderr` return,
    and the two directions of a connection are all streams, and every word in this module works on
    each of them. The words in `stream` do not decode or encode text; the `io` module does that.
    Both `read` and `read-line` may leave bytes read ahead with the stream value, so a program that
    reads lines must keep the value that it reads them through.")
(
 `stream.core [in out err read read-line] import

 ### def read-all
 (stream -- bytes :
  "Read to the end of input and return every byte as one list. A later `read-all` on the same stream
   returns `[]`. `read-all` raises the same errors as `read`.")
 (|reader|
  reader [] reader 1048576 stream.core.read
  (dup len 0 >) (|reader chunks chunk| reader chunks chunk append reader 1048576 stream.core.read)
  while
  pop nip raze) `read-all def

 ### def write
 (stream data -- :
  "Write bytes. `data` is a list of integer bytes in `0...255`, or a list of such lists. The lists
   are written contiguously and in order, so a program that assembles output from pieces does not
   need to join them first. A string raises `` `type ``; use `io.write` to encode and write text. A
   byte element outside `0...255` raises `` `domain ``. A write to a finished stream, or a transport
   failure, raises `` `io ``.")
 (dup type `list match? (dup empty? (dup first type `list match? (raze) when) unless) when
  stream.core.write) `write def

) `stream @defm
