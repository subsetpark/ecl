# Git snapshot extension

`zig build git-extension` builds `zig-out/extensions/git/git.eclmod`. The
extension imports only `std` and `ecl-native` and links libgit2 and its native
dependencies. Install that artifact so that module search finds it as module
`git`. The extension does not depend on the package application.
`zig build test-git-extension` runs the extension's public port acceptance
tests against a controlled HTTPS server on Linux and macOS.

The Docker TSan gate uses `zig build test-git-extension -Dgit-tsan=true`.
It compiles the executable and the extension with LLVM instrumentation, and
it keeps the one sanitizer runtime in the executable. A native safety failure
records a bounded diagnostic and aborts. The extension never initializes a
separate host I/O runtime to report a programming defect.

`git.snapshot [] port.open` creates a resource that the calling task scope
owns. To fetch a snapshot, follow these steps:

1. Start an exchange with `resource git.fetch request port.begin`.
2. Acquire the exchange's readable byte endpoint with
   `exchange git.output port.endpoint`.
3. Call `stream.read` on the endpoint until it returns `[]`.
4. Call `exchange port.result`, which returns the resolved commit as a
   40-character lowercase string.
5. Close the exchange and the resource with `port.close`.

A streaming exchange requires a concurrent consumer, because waiting for the
result before consuming the output can block on backpressure.

The request is a dictionary with required fields:

| Field | Value |
| --- | --- |
| `url` | HTTPS URL, at most 8,192 bytes, without credentials, fragments, controls, or backslashes |
| `selector` | Symbol `tag` or `commit` |
| `revision` | Tag name, or full 40-character lowercase commit ID; at most 1,024 bytes |

The optional `ca-file` field selects an explicit trust file. When it is
empty, the extension uses libgit2's system trust roots (`/etc/ssl/cert.pem` on
macOS). Certificate and hostname verification remain enabled in both cases.
The optional `scratch` field selects an absolute directory in which the
extension creates a private temporary repository, and it defaults to `/tmp`.
Neither field specifies an installation destination. A request that contains
an unknown field is rejected.

Each of the following optional fields is a positive integer limit. A request
can only lower a limit below its default, which is also its maximum:

| Field | Default and maximum |
| --- | --- |
| `transfer-bytes` | 512 MiB received pack data |
| `objects` | 200,000 objects in the received pack |
| `files` | 100,000 exported regular files |
| `export-bytes` | 1 GiB of uncompressed tar data, including headers and padding |
| `memory-bytes` | 3 GiB of tracked libgit2 and exporter allocations |
| `timeout-ms` | 180,000 ms, including time waiting for library admission |

The byte stream is a deterministic gzip-compressed POSIX tar archive: paths in
byte order, regular files only, mode 0644, zero owners and timestamps, and PAX
path records for long names. Executable blobs become ordinary files. Links,
submodules, and `.git` entries are rejected. Empty committed trees and arbitrary
regular files are valid, and no manifest or package naming rules apply. A
failed exchange can leave a partial prefix in its output, and the consumer
must discard that prefix. Only successful completion guarantees a complete
archive and a resolved commit.

Every invocation owns its scratch repository, native objects, export index,
and allocation budget until its cleanup has been joined. Cancellation
interrupts waits on the host byte stream. The extension also checks for
cancellation during library admission, network progress, tree traversal, and
chunked export. Each network connect or read wait is finite and lasts at most
ten seconds, or less when the requested deadline is shorter. Deadline checks
are cooperative: a library or OS call that is in progress can finish after the
deadline, and cleanup still runs to completion. The extension sets no
process-wide alarms or resource limits, and it changes neither the working
directory nor the environment.

All calls into libgit2, including initialization, configuration, allocator
selection, and teardown, are serialized by one extension-owned mutex. This
matches libgit2's [library-global configuration and allocator API](https://libgit2.org/docs/reference/v1.9.0/common/git_libgit2_opts.html).
While concurrent resources wait for that mutex, each of them can still be
cancelled independently. The memory budget covers allocations made through
libgit2's configured allocator and by the exporter. The budget does not cover
OS buffers, thread stacks, TLS-library allocations that bypass that allocator,
or unrelated native code. Neither cancellation nor memory accounting provides
process isolation or a hard termination deadline.
