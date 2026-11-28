### module proc
(: "Subprocess ports. The number of live processes, the queue sizes, and the capture sizes are
    bounded. Creating a process is an ordinary standard-library operation, and the operating system
    decides whether the program may run a given executable.

    `proc.spawn` creates a process resource, subject to the structured-value limits of `port` and to
    the process limits. The resource supports the words of this module and the lifecycle words of
    `port`.

    `proc.wait` runs on its own operation lane, which serves waits in the order they arrive.
    `proc.terminate` and `proc.kill` share a separate control lane, and they do not wait for the
    process to exit. Cancelling a wait leaves the process running. When the process exits, the
    resource stays open for further operations. Closing the resource prevents new operations and
    waits until the backend's cleanup has finished.

    `proc.stdin`, `proc.stdout`, and `proc.stderr` return the process's byte streams as borrowed
    endpoints. The stdin endpoint permits writing and finishing, so `stream.write` and `port.finish`
    work on it. The stdout and stderr endpoints permit reading, so `stream.read`,
    `stream.read-line`, `stream.read-all`, and the `io` readers work on them. Because an endpoint is
    borrowed, `port.close` on it raises `` `type ``; close the resource instead. The endpoints
    follow the same rules for bytes, end of input, and single readers as the corresponding process
    words. Finishing stdin delivers the bytes already accepted and then closes that direction.
    Finishing stdin again has no effect, and every later write, including an empty write, is
    rejected. An endpoint permits its operations but does not own the resource, and `@give` cannot
    transfer it.

    A spawn specification is a dictionary whose keys are symbols. Its only fields are `` `executable
    `` (required), `` `args ``, `` `cwd ``, and `` `env ``. The nested environment dictionary uses
    **string** keys.

    Paths, arguments, and environment strings cannot contain NUL. Environment names must be nonempty
    and contain no `=`. The child inherits nothing from the interpreter's environment: its
    environment is exactly `` `env ``, and a specification without `` `env `` starts the child with
    an empty environment. Forward a host variable explicitly with `getenv`, for example `{} \"HOME\"
    dup getenv put`. There is no shell-command form, no expansion, and no `PATH` search, so spaces
    and shell metacharacters in an argument are passed literally. An unknown field or a missing ``
    `executable `` raises `` `domain ``. A key that is not a symbol, or a field of the wrong type,
    raises `` `type ``. An invalid field value raises `` `domain ``. The specification is validated
    before the process is created.

    Prefer `proc.run` when the output fits a known bound. With `proc.spawn`, a program must feed
    stdin and drain **both** output pipes concurrently when the pipes can fill. A child may wait for
    the end of stdin before it exits, so finish stdin with `proc.stdin port.finish` after feeding
    it. `proc.wait` does not drain output, so a program that waits before it drains can deadlock on
    a full pipe. One read may split a text character or an application message across chunks. Close
    the resource with `port.close` after use, because waiting for exit does not close it.

    Bytes are ordinary lists of integers in `0...255`. Process streams do not decode Unicode. A
    process resource is an opaque `` `port `` value that prints as `<port:N>`. It does not expose
    the process id, and it cannot be passed through JSON. Native words can read its opaque identity
    and forward it.")
(
 ### def spawn
 (spec -- resource :
  "Start the executable that `spec` specifies, with pipes for stdin, stdout, and stderr, and return
   the process resource. `spec` is a symbol-keyed dictionary:
   - `` `executable ``, required: an absolute path string.
   - `` `args ``: a list of argument strings, default `[]`; it excludes the executable name.
   - `` `cwd ``: an absolute path string without `.` or `..` components, default the host-configured
     starting directory.
   - `` `env ``: a string-to-string dictionary that is the child's complete environment, default
     `{}`. Nothing is inherited; forward host variables explicitly with `getenv`.

   Strings must not contain NUL, and environment names must be nonempty and contain no `=`. There is
   no shell expansion and no `PATH` search. An unknown field, an invalid value, or denied authority
   raises `` `domain ``; a field of the wrong type raises `` `type ``; a launch failure raises ``
   `io ``.

   The child, its process group, its pipe tasks, and its membership in the calling task scope are
   all established before `spawn` returns the port. The calling task scope owns the live child. When
   that task scope closes, it signals the process group and waits until the child is reaped, even if
   a copy of the port value is stored elsewhere. Returning or storing the port does not change its
   owner. Only `@give` changes the owner, and the unit that receives the port kills the process
   group when that unit ends. Use `proc.run` for bounded capture, or drain both output streams
   concurrently.")
 (proc.core.process swap port.open) `spawn def

 ### def stdin
 (resource -- stream :
  "Return the process's stdin as a writable byte endpoint for `stream.write` and `port.finish`. Each
   call returns a new borrowed endpoint value for the same pipe. The pipe closes with the process
   resource, so `port.close` on the endpoint raises `` `type ``.")
 (proc.core.stdin port.endpoint) `stdin def

 ### def stdout
 (resource -- stream :
  "Return the process's stdout as a readable byte endpoint for `stream.read`, `stream.read-line`,
   `stream.read-all`, and the `io` readers. Each call returns a new borrowed endpoint value for the
   same pipe. A line reader's read-ahead belongs to the endpoint value, so read all lines through
   one value. Drain stderr concurrently when it can fill, or use `proc.run` to capture both
   streams.")
 (proc.core.stdout port.endpoint) `stdout def

 ### def stderr
 (resource -- stream :
  "Return the process's stderr as a readable byte endpoint. It follows the same rules as `stdout`.")
 (proc.core.stderr port.endpoint) `stderr def

 ### def write
 (resource bytes -- :
  "Queue `bytes`, a list of integers in `0...255`, for the process's stdin. The write parks while
   the bounded queue is full. Convert text with `bytes`. Concurrent calls are served in the order in
   which they reach the scheduler, and each call's bytes stay contiguous. A value that is not a list
   raises `` `type ``; an element outside `0...255` raises `` `domain ``; a write to a finished,
   closed, or broken stdin raises `` `io ``. When `write` returns, the bytes have been accepted, but
   they may not all have reached the child yet. Drain stdout and stderr concurrently to avoid a pipe
   deadlock.")
 (swap stdin swap stream.write) `write def

 ### def read-stdout
 (resource max -- bytes :
  "Read at most `max` bytes from stdout, where `max` is a positive integer. The read parks when no
   data is ready. The result is a list of integers in `0...255`, and it may be shorter than `max`.
   The result `[]` means the end of output, and every later read also returns `[]`. A `max` that is
   not an integer raises `` `type ``, and a `max` that is not positive raises `` `domain ``. Only
   one stdout read may be pending at a time, so an overlapping read raises `` `contract ``. A pipe
   failure raises `` `io ``. Use `chars` to decode UTF-8. Drain stderr concurrently when it can
   fill, or use `proc.run` to capture both streams.")
 (swap stdout swap stream.read) `read-stdout def

 ### def read-stderr
 (resource max -- bytes :
  "Read at most `max` bytes from stderr, where `max` is a positive integer. The read parks when no
   data is ready. The result is a list of integers in `0...255`, and it may be shorter than `max`.
   The result `[]` means the end of output, and every later read also returns `[]`. A `max` that is
   not an integer raises `` `type ``, and a `max` that is not positive raises `` `domain ``. Only
   one stderr read may be pending at a time, so an overlapping read raises `` `contract ``. A pipe
   failure raises `` `io ``. Drain stdout concurrently when it can fill, or use `proc.run` to
   capture both streams.")
 (swap stderr swap stream.read) `read-stderr def

 ### def wait
 (resource -- termination :
  "Park until the direct child terminates, and return its termination as one of these dictionaries:
   - `{kind exited code n}`;
   - `{kind signaled signal n}`;
   - `{kind stopped signal n}`; or
   - `{kind unknown status n}`.

   `wait` does not drain stdout or stderr. Every waiter, and every later call, receives the same
   dictionary. A nonzero exit code is ordinary termination data, not an ECL error. A pipe failure
   raises `` `io ``. Full output pipes can prevent the child from exiting, so drain both pipes
   concurrently or use `proc.run`. `wait` requires an open resource. After the resource closes, a
   program can await a wait exchange that completed earlier, but it cannot begin another wait.
   `wait` leaves the resource open; use `port.close` to close it and wait for cleanup.")
 (proc.core.wait [] port.call) `wait def

 ### def terminate
 (resource -- :
  "Request ordinary termination of the process group, and return without waiting for exit. During
   cleanup, the termination escalates to forced termination when needed. Calling `terminate` again
   has no further effect, and it is safe after the process has exited on its own, as long as the
   resource is open. Use `proc.wait` to wait for termination, and `port.close` to close the resource
   and wait for cleanup.")
 (proc.core.terminate [] port.call pop) `terminate def

 ### def kill
 (resource -- :
  "Request forced termination of the process group, and arrange for the direct child to be reaped.
   `kill` does not wait for exit. Calling `kill` again has no further effect, and it is safe after
   the process has exited on its own, as long as the resource is open. Use `proc.wait` to wait for
   termination, and `port.close` to close the resource and wait for cleanup.")
 (proc.core.kill [] port.call pop) `kill def

 ### defp nonnegative
 (value -- value : "Validate a nonnegative integer option.")
 (dup type `int match? `type error.new "expected a nonnegative integer" error.with-message assert
  dup 0 >= `domain error.new "expected a nonnegative integer" error.with-message assert)
 `nonnegative defp

 ### defp capture-step
 (reader limit chunks size chunk -- reader limit chunks size chunk :
  "Append `chunk`, check the total size against `limit`, and read the next chunk.")
 (|reader limit chunks size chunk|
  reader limit chunks chunk append size chunk len +
  dup limit <= `overflow error.new "process capture limit exceeded" error.with-message assert
  reader 4096 stream.read) `capture-step defp

 ### defp capture
 (reader limit -- bytes :
  "Read `reader` to the end of output and return the bytes. A total larger than `limit` raises ``
   `overflow ``.")
 (|reader limit|
  reader limit [] 0 reader 4096 stream.read
  (dup len 0 >) (capture-step) while pop pop rollup pop pop raze) `capture defp

 ### defp await-all
 (tasks -- result :
  "Await every task in completion order and merge their result dictionaries. The first failure to
   complete is re-raised.")
 ({} (over len 0 >)
  (over task.await-any result.or-raise first swap (dict.merge) dip rollup (swap del) dip)
  while nip) `await-all defp

 ### defp run-result
 (fields -- result : "Return the `term`, `stdout`, and `stderr` fields as a process result.")
 (|fields|
  `term fields `term at `stdout fields `stdout at `stderr fields `stderr at 6 pack dict.from-kvs)
 `run-result defp

 ### defp run-streams
 (spec process stdout-limit stderr-limit -- result :
  "Feed stdin, drain stdout and stderr, and wait for exit in four concurrent tasks. Then close the
   process and return the result.")
 (|spec process stdout-limit stderr-limit|
  process stdin spec `stdin [] dict.get pair
  (dup len 0 > (over swap stream.write) (pop) if port.finish {}) cat @spawn
  process stdout stdout-limit pair
  (capture `stdout swap pair dict.from-kvs) cat @spawn
  process stderr stderr-limit pair
  (capture `stderr swap pair dict.from-kvs) cat @spawn
  process (wait `term swap pair dict.from-kvs) cons @spawn
  4 pack await-all run-result process port.close) `run-streams defp

 ### defp checked-limit
 (value maximum -- value :
  "Check that `value` is a nonnegative integer no larger than the host maximum, and return it.")
 (|value maximum| value nonnegative dup maximum <= `domain error.new
  "process capture limit exceeds host policy" error.with-message assert) `checked-limit defp

 ### defp run-limited
 (spec process limits -- result :
  "Read the capture limits from `spec`, with the host maximums in `limits` as defaults, and run the
   process streams.")
 (|spec process limits|
  spec process
  spec `stdout-limit limits `stdout at dict.get limits `stdout at checked-limit
  spec `stderr-limit limits `stderr at dict.get limits `stderr at checked-limit
  run-streams) `run-limited defp

 ### defp run-body
 (spec -- result :
  "Spawn a process from `spec` without its run-only fields, read the host capture maximums, and run
   the process streams.")
 (dup [stdin stdout-limit stderr-limit timeout-ms] dict.del spawn
  dup proc.core.capture-limits [] port.call run-limited) `run-body defp

 ### defp run-wait
 (task spec -- result :
  "Await `task`, with the deadline from `spec`'s `` `timeout-ms `` field when it is present. The
   caller cancels and awaits the task afterward in every case.")
 (dup `timeout-ms has?
  (`timeout-ms at task.await-for)
  (pop task.await)
  if) `run-wait defp

 ### def run
 (spec -- result :
  "Run a process to completion and return `{term termination stdout stdout-bytes stderr
   stderr-bytes}`. `run` spawns the process through the ordinary port controller, writes all of
   stdin while it drains stdout and stderr concurrently, waits until the direct child is reaped, and
   waits for cleanup. `spec` takes the `proc.spawn` fields, under the same rules for paths, strings,
   and host authority, plus these optional run-only fields, which `proc.spawn` rejects:
   - `` `stdin ``: a list of integer bytes in `0...255`, default `[]`; convert a string with
     `bytes`.
   - `` `stdout-limit ``: a nonnegative integer maximum of total captured stdout bytes, default the
     host stdout capture maximum.
   - `` `stderr-limit ``: a nonnegative integer maximum of total captured stderr bytes, default the
     host stderr capture maximum.
   - `` `timeout-ms ``: a nonnegative integer deadline in milliseconds that covers spawning and
     execution. Without it, the process has no deadline, but cancellation still applies.

   Each capture limit must be no larger than its host maximum, and a limit of zero permits only
   empty output on that stream. Stdin is finished after it is written, even when `` `stdin `` is
   omitted. The result always contains all three keys: `` `term `` has the `proc.wait` shape, and ``
   `stdout `` and `` `stderr `` are byte lists, which are empty when nothing was captured. A nonzero
   exit code is returned as data, so inspect `` `term `` to decide whether the command succeeded,
   and decode output explicitly with `chars`.

   When a capture exceeds its limit, `run` kills and cleans up the process, and then raises ``
   `overflow ``. When the deadline expires, `run` does the same and then raises `` `timeout ``. When
   the task is cancelled, `run` raises `` `cancelled ``, also after cleanup has finished. A field of
   the wrong type raises `` `type ``; an invalid value or denied authority raises `` `domain ``; a
   failure to spawn, a pipe failure, broken input, or a failure to reap raises `` `io ``. The
   deadline covers the child task that opens and runs the process. Each output collector enforces
   its own limit, and a collector that fails cancels the remaining work and waits for the resource's
   cleanup. Writing stdin successfully does not mean that the pipe has delivered the bytes, so a
   pipe that breaks later still fails the run.")
 (dup type `dict match? `type error.new "expected a process specification dict" error.with-message
  assert
  dup `stdin [] dict.get dup type `list match? `type error.new "expected a stdin byte list"
  error.with-message assert
  bytes? `domain error.new "expected stdin bytes in 0...255" error.with-message assert
  dup `timeout-ms 0 dict.get nonnegative pop
  dup (run-body) cons @spawn dup rolldown pair (run-wait) cat @attempt
  swap dup task.cancel task.await pop
  result.or-raise first
  dup `err has?
  (dup `err at dup `kind at `timeout match?
   ("process deadline expired" error.with-message raise)
   (pop) if)
  when result.or-raise first) `run def
) `proc @defm
