# ecl — interpreter architecture

This document follows an ecl program from source bytes to observable results
and explains why the interpreter's major boundaries have the shapes they do.

The [language specification](SPEC.md) defines observable language behavior.
The [standard-library reference](STDLIB.md) defines the shipped vocabulary, and
the [environment guide](ENVIRONMENT.md) defines modules, packages, host data,
and command-line behavior. Those documents are authoritative when an
implementation choice and a public contract appear to conflict. Recorded
performance measurements belong in [PERFORMANCE.md](PERFORMANCE.md).

The interpreter executes the same quotation values that ecl programs
manipulate as data. Each word resolves when it is reached, against the
definitions current then; a cell per place a word is written in holds the
answer, and publications keep it true. There is no bytecode, native-code, or JIT-compiled tier. The rest of the
architecture makes that model safe under replacement, array specialization,
concurrency, cancellation, and live module reload.

## Terms

This section defines the terms that are specific to this interpreter. Code
comments and design documents use each term only with the meaning given
here. When a conventional technical term exists for a concept, the
documents use that term instead, and it is not listed here.

### Sessions, units, and fibers

- **Session**: The object that owns every runtime lifetime: the allocator,
  the release domain, the environment, the registry, the persistent operand
  stack, the scheduler, and the host services (`session.Session`).
- **Unit**: One evaluation that `Session.runUnit` runs. A unit is either one
  host submission or the body of a task.
- **Root unit**: The unit for one host submission, such as a REPL line or a
  script. `RootTransaction` checkpoints the persistent operand stack before
  the root unit runs, and restores it if the unit fails.
- **Fiber**: A green thread with its own operand stack, frame stack, fuel,
  and role (`machine.Fiber`). The role is one of root fiber, task fiber, or
  bootstrap fiber. Only a root fiber may define words in the session.
- **Bootstrap fiber**: The fiber that evaluates the prelude while core is
  being built. While it runs, it is the only fiber.
- **Turn**: One period during which the scheduler runs a fiber. A turn
  starts when the scheduler resumes the fiber, and it ends when the fiber
  exhausts its work budget, waits, or finishes.
- **Task**: A fiber that a task constructor created, together with the task
  record that tracks it (`scheduler.TaskRecord`).
- **Task scope**: The set of live tasks that must finish before their parent
  finishes (`scheduler.TaskScope`). The session has one root task scope, and
  each task record has its own task scope. In this repository, "scope"
  without a qualifier means a task scope.
- **Mailbox**: The bounded message queue that a task record owns
  (`mailbox.Mailbox`). An `address` value refers to a mailbox.

### Names and resolution

- **Root**: A namespace that holds definitions: core, the session, or one
  module name (`env.Root`). Each root has one `env.RootId` for the lifetime
  of the `Env`. Other uses of the word take a qualifier: root unit, root
  fiber, root task scope, filesystem root.
- **Core**: The root that holds the builtin words and the prelude. Core is
  sealed after bootstrap, and its directory never changes afterward.
- **Word occurrence**: One symbol value inside a code list. It holds an
  interned name and a link (`value.Symbol`).
- **Link**: The 32-bit field of a word occurrence. It holds a cell id or a
  locals operand, and it may also have the quote flag set
  (`value.Symbol.link`).
- **Place**: A pair of a root and an interned name (`env.Place`). The place
  of a word occurrence is the root it was written in and its name. Each
  place has exactly one cell.
- **Cell**: The record for one place (`env.CellContent`, stored in
  `env.CellTable` and identified by `env.CellId`). A cell caches the
  definition that its place currently resolves to, or holds null when the
  cache is empty. "Cell" refers only to this record.
- **Linker**: The object that converts the names a reader produces into
  links for one root (`env.SymbolLinker`).
- **Definition**: An immutable record that holds one body (ECL source, a
  builtin primitive, or a native callable) together with its effect, its
  documentation, its visibility, and its root (`env.Definition`).
- **Entry**: The value that a directory stores for one name: a definition or
  an alias (`env.Entry`).
- **Alias**: A directory entry that refers to `module.binding`. Each lookup
  of an alias looks up `module.binding` again (`env.Alias`). `import`
  creates aliases.
- **Directory**: An immutable map from names to entries, for the session or
  for one module image (`env.NameMap`). A change publishes a new directory;
  it never modifies a directory that readers can reach.
- **Relink**: To rewrite the links of a body's word occurrences so that
  they refer to the places of a module root instead of the root the body
  was read in (`spans.SpanArchive.RelinkCursor`).
- **Execution site**: The root that an activation runs in. Definitions that
  the activation creates are stored in that root
  (`machine.ExecutionSite`).

### Modules

- **Module image**: One module's sealed directory, together with the
  module's name and documentation (`modules.ModuleImage`). While a
  construction body is filling it, it is an `OwnedImage`.
- **Seal**: To finish a directory so that it can never change. Sealing an
  image turns its staged names into its immutable directory. Core is sealed
  when bootstrap finishes.
- **Registration**: The publication of a sealed image under its module
  name.
- **Generation**: One registered image of a module (`modules.Generation`).
  Each registration of a module name creates a new generation.
- **Registrant**: The set of module names that the running unit may
  register (`modules.Registrant`).
- **Registry**: The object that owns the session's published snapshots, and
  the only writer of cells (`modules.Registry`).

### Publication and reclamation

- **Snapshot**: One published state of the registry: the map from module
  names to images, and the session's directory.
- **Publication**: The act of making a new snapshot current. Publication
  happens while the registry holds its writer lock.
- **View**: A snapshot that a reader holds (`modules.View`). While a view is
  held, the registry does not reclaim the snapshot or anything it refers to.
- **Turn lease**: A reader registration that holds no snapshot
  (`modules.TurnLease`). A turn takes one for its whole length, and it keeps
  every directory that is superseded during the turn alive until the turn
  ends.
- **Epoch**: Reclamation of superseded snapshots uses two epochs, and each
  epoch has a reader count (`snapshot.Publisher`). A reader increments the
  count of the epoch that is current when it starts.
- **Epoch flip**: The act of making the other epoch current
  (`snapshot.Publisher.flipEpoch`). The registry flips the epoch only when
  the epoch it flips to has no readers. A snapshot superseded during one
  epoch is reclaimed only after two flips.
- **Release domain**: The queue of objects whose last reference has been
  released and which are waiting to be destroyed in bounded steps
  (`heap.ReleaseDomain`).
- **Retirement**: The destruction of an unreachable object in bounded steps,
  through a release domain.
- **Drain**: To run retirement until the release domain's queue is empty.
  Only a host owner may drain with blocking (`heap.HostCleanup.drain`).
- **Borrowed**: Describes access to a value without holding a reference to
  it. Each borrowed access is valid only for a stated extent, such as a turn
  or the life of a view.

### Execution

- **Quotation**: A list value used as code (`env.Quotation`).
- **Activation**: One running invocation of a body. An activation records
  its trace information (`machine.Activation`) and holds the owner that
  keeps its definition alive (`env.Owner`).
- **Frame**: One entry on a fiber's control stack: an evaluation, an effect
  check, an application, an after-load step, or a boundary
  (`machine.Frame`).
- **Boundary**: A frame that marks a stack floor for `@attempt`, `@load`, or
  module construction. When a failure unwinds to a boundary, the operand
  stack is truncated to that floor.
- **Continuation**: The frames and the driver state that a fiber needs in
  order to resume after it yields.
- **Cursor**: A resumable state machine that does one bounded step per call
  and returns `poll.Progress(T)`.
- **Work driver**: A cursor installed on a fiber's machine
  (`machine.WorkDriver`). A work driver owns its temporary values and its
  cleanup across yields.
- **Work budget**: The amount of work a fiber may do in one turn
  (`poll.WorkBudget`). Every nested cursor charges the same work budget.
- **Fuel**: A per-fiber count of dispatched forms. When the fuel runs out,
  the machine checks for cancellation and yields.
- **Pervasion**: Applying a scalar operation to each element of a nested
  list, through every level of nesting.
- **Kernel**: A typed loop over flat, specialized list storage
  (`kernel_*.zig`).
- **Idiom**: A source phrase that a guard recognizes and that the
  interpreter runs as one fused operation (`idioms.zig`). The source
  definition remains the reference behaviour.
- **Provenance**: The source span that a code list came from
  (`spans.SpanArchive`).

### External resources

- **Port**: A value that refers to an external resource, such as a process,
  a socket, or a file. A task scope owns each port.
- **Controller**: The thread that runs a port's blocking jobs
  (`port_controller.zig`).

## The system at a glance

A host creates a `Session`, then hands it source one submission at a time: a
REPL logical line, or a whole script. The path through the implementation is:

```text
source bytes
    │
    ▼
UTF-8 lexer and resumable reader
    │  executable quotation values + source provenance
    ▼
frame machine ───────► environment and module resolution
    │
    ├───────────────► primitives and guarded idioms
    │                         │
    │                         ▼
    │                 typed array kernels
    │
    └───────────────► bounded work drivers and task scheduler
                              │
                              ▼
                    values, errors, and explicit I/O
                              │
                              ▼
                    printer and console boundary
```

Each box is a cooperating runtime boundary. Reading creates ordinary runtime
values; every word resolves as it is reached, and nothing checks it before
then; a primitive may install a
resumable driver; and a driver may yield to the scheduler many times before
producing a value. The `Session` owns every component for the whole journey.

The main components are these:

| Component | Responsibility | Primary implementation |
| --- | --- | --- |
| Session | Lifetime root, persistent operand stack, host services, and unit transaction | `session.zig` |
| Reader and source archive | Turn source into executable values while retaining optional diagnostic spans | `lexer.zig`, `reader_*.zig`, `locals.zig`, `spans.zig` |
| Value heap | Values, specialized list storage, dictionaries, ownership, and reclamation | `value.zig`, `heap.zig`, `list.zig`, `dict.zig`, `intern.zig` |
| Names and modules | Resolution at dispatch, immutable definitions, scopes, module images, and generations | `env.zig`, `binder.zig`, `modules.zig` |
| Frame machine | Dispatch quotations, represent continuations, enforce application boundaries, load and construct modules, and construct errors | `machine.zig`, `load.zig`, `module_construction.zig`, `failure.zig`, `error_value.zig` |
| Bulk execution | Pervasive scalar semantics, typed flat loops, and guarded source-phrase recognition | `kernel_*.zig`, `kernels.zig`, `idioms.zig` |
| Scheduler | Green fibers, structured task scopes, task and external waits, cancellation, timers, external membership, and retirement service | `scheduler_core.zig`, `scheduler.zig`, `external.zig`, `task_prims.zig` |
| Port controllers | Typed job submission, FIFO admission and cancellation, independent execution, joined retirement, and shared scope lifetime | `port_controller.zig`, `port_transfer.zig` |
| Process ports | POSIX process-group ownership, bounded pipe queues, and terminal publication | `extensions/proc/proc.zig`, `stdlib/proc.ecl` |
| Network listeners and connections | Normalized IP literals, scope-owned listening sockets, demand-gated accept, bounded connection queues serviced by controller threads, and idempotent close | `extensions/net/net.zig`, `stdlib/net.ecl` |
| Boundary layers | Embedded modules, native extensions, rendering, terminal safety, the REPL, and the CLI | `prelude.zig`, `stdlib.zig`, `native_*.zig`, `print.zig`, `console.zig`, `line_editor.zig`, `main.zig` |

### Position in the design space

ecl combines several familiar techniques into an interpreter for reflective,
concatenative array programs.

| Concern | ecl's choice | Relationship to prior art |
| --- | --- | --- |
| Program representation | Quotations remain ordinary lists; there is no retained AST or bytecode | Extends Joy's program-as-quotation model; conventional AST and bytecode pipelines mark the neighboring design space |
| Evaluation | One first-order loop over explicit tagged frames | A defunctionalized abstract machine, closest in spirit to CEK-style evaluators, adapted to a concatenative operand stack |
| Binding | Each reader-created word occurrence carries the id of one cell, which records its scope identity | Uses the placement principle of scope-carrying identifiers, scaled to one parent-chain scope because ecl has no macro-expansion scope sets |
| Data performance | Recursive semantic pervasion with specialized flat leaves and typed kernels | Applies the APL/J/K array instinct while preserving one semantics across physical representations |
| Memory | Precise atomic reference counts, ownership passing, copy-on-write, and uniqueness reuse | Shares the reuse insight of precise-RC systems such as Perceus; structural acyclicity keeps precise counting sufficient |
| Fast phrases | Guarded recognition of a closed set of source phrases | Shares the dispatch economics of interpreter superinstructions; each recognition is ephemeral and the source definition remains authoritative |
| Concurrency | Green fibers in a structured task tree, serviced cooperatively or by a fixed worker pool | Gives tasks the nested lifetimes of structured concurrency |
| Live publication | Immutable directory snapshots, immutable definitions, and deferred reclamation | Combines the removal/reclamation separation of RCU with Erlang-like coexistence of old and current module code |
| Authority | Opaque owners and narrow operation-specific capabilities | Uses object-capability attenuation inside a trusted native process whose extensions remain part of the memory-safety boundary |

The design has one performance thesis: keep dispatch unsurprising and amortize
it over substantial operations on flat data. A change to code representation or
dispatch revises that thesis. Performance work normally belongs in
representations, kernels, and bounded drivers, with release-mode evidence
recorded in `PERFORMANCE.md`.

## 1. The Session is the runtime boundary

`Session` is the internal interpreter boundary and the root of every runtime
lifetime. It is an opaque, movable handle to heap-stable `SessionCore` state.
The CLI, repository tests, and tools use one build-private runtime aggregation.
There is no supported interface for Zig applications to construct or drive ECL.
The separate `ecl-native` SDK supports the other direction: ECL calls trusted
Zig extensions through semantic facades and the native ABI.

That state owns:

- the host allocator and `ReleaseDomain`;
- the core and session environments;
- the module registry and native-module owner;
- the persistent operand stack;
- the source-span archive;
- the scheduler and root task scope; and
- immutable or explicitly synchronized views of host services such as
  arguments, environment variables, standard input, output, diagnostics, TLS
  trust, project configuration, and module search paths. Filesystem roots and
  admission belong to a Session-owned authority; bundled network and process
  state belongs to the native-module owner.

Grouping these objects under one owner correlates every dependent lifetime.
Values, module views, source cursors, task records, and deferred destruction all
lead back to the same allocation and reclamation root. Callers receive that
pairing as one fact, while worker code receives a narrower authority that can
advance bounded reclamation and cannot drain or destroy the root.

### Units are transactions on the persistent stack

`Session.runUnit` evaluates one submission. A root unit is the only unit whose
restored entry stack a program observes, so it is the only one that copies its
entry: one `RootTransaction` checkpoints the Session's operand stack, moves it
into a root `Fiber` with a root scope and inherited service capabilities, and
on every exit hands the Fiber's stack back. A committed unit's resulting stack
becomes the Session's next persistent stack; a parse error, language error, or
allocation failure restores the checkpoint.

The transaction covers the operand stack. Output already written, native side
effects, filesystem changes, and other host effects remain committed. The
Session restores the values it owns and leaves effects owned by other systems
to those systems.

The same unit abstraction supports calculator input, script execution,
applications launched by combinators, and spawned tasks. A constructed unit
starts on an empty stack. Only a port transfer can put values on a new unit's
stack, and it does so atomically with the ownership move: the transfer
reserves the child's stack while it prepares, and pushes the ports when it
commits, so a child holds a port only once its scope owns it and an aborted
transfer leaves the stack empty. A body that needs values carries them: a
stack value stored into a list enters as data, so `values (q) cat` builds the
unit's whole input, and that copy is itself budgeted. `@defm` re-homes every
word of the body it receives, however the body was built.

Task construction remains in the core vocabulary. The embedded `task` module
exposes handle observation, waiting, and cancellation through the same scheduler
capabilities as core constructors; loading the module grants no additional authority.

### Host state is captured or capability-gated

A Session captures the host environment once, records whether standard input
remains available as data, and owns any TLS or path overrides needed by its
Fibers. The CLI captures its startup directory and environment snapshot once
and shares those inputs across every execution entrypoint. One private CLI
runtime owns writer buffers, writers, named-root storage, and its Session. It
is initialized at its final address and remains there until Session teardown
releases every borrow. Failed construction retains no live Session. Project
root discovery begins at that startup directory.

Host operations are exposed to executing code through narrow facades. A Fiber
may enqueue work, write through the console, load through the module loader, or
use immutable host configuration. It cannot reach the raw Session, allocator,
registry, scheduler lifecycle, or reclamation root. Observation, execution,
mutation, and teardown are distinct authorities.

Every initialized Session has the same complete runtime shape. Its constructor
requires I/O, output and diagnostic writers, a startup directory, an environment
snapshot, scheduler configuration, and an explicit command mode. Evaluation and
language tests differ only in test facilities. Filesystem, process, and network
services are unconditional. Filesystem authority belongs to the Session; process
and network descriptors use the common native-instance owner.

Inherited context distinguishes prelude bootstrap from runtime execution.
Both phases require a module registry. The bootstrap phase builds the core
before a Session is published; it is not a reduced Session. Runtime context
requires the native loader and complete service access, including a Console
with output and diagnostic writers. Context is copied into descendants without changing module-loading order. All access borrows
Session-owned state, which survives until tasks, modules, and retirement work
have settled. Shared test fixtures keep isolated directories, streams, and
explicit environment inputs alive through Session teardown.

Monotonic and wall clocks always exist at runtime. The CLI uses real clocks;
manual monotonic and fixed or anchored wall clocks, cooperative scheduling, and
TLS verification overrides are internal deterministic-testing inputs. They
confer no permissions and introduce no command-line modes.

The dependency-neutral `startup_environment.zig` owns validated environment
entries and backing bytes together with their allocator. Session owns the
read-only metadata snapshot and startup directory through evaluation shutdown.
The bundled process SDK instance independently owns its immutable startup
configuration and queue, capture, and live-resource limits. That configuration
holds no environment: a child's environment is exactly its specification's
dictionary, so the Session snapshot reaches a child only through values a
program read with `getenv`.
Executable and working-directory syntax is validated at the process boundary;
the operating system determines access. Fibers obtain only ordinary registered
process capabilities, never process-group identifiers or native owner access.

The filesystem owner opens configured roots once and owns their handles and
admission limits until all Session work and retirement have joined. Invalid
roots or limits fail Session construction with `InvalidHostConfig`, distinctly
from allocation failure, with a diagnostic stating the reason. Root authority
remains the retained descriptor after a rename. Fibers receive only an opaque
access capability, never the owner.

Direct filesystem drivers own validated inputs, descriptor leases, operation
admission, and partial outputs. Directory, staging, enumeration, lock, and writer
resources use nominal adapters over the shared scope-owned port lifecycle.
A directory lease prevents closure while admitted work still uses its descriptor.
Successful and failed filesystem calls retain their result until their bounded
cleanup cursor releases temporary handles and admission. The next call cannot
observe quota occupied solely by its predecessor's queued cleanup. Filesystem
drivers share this completion protocol; abandoned execution hands
the same cursor to bounded retirement, including failed construction before
resource publication.

Admission is a FIFO counting semaphore that waits rather than fails. A path
operation queues past the limit, holding no lease while it waits, and a
released slot passes directly to the oldest queued request, so no newcomer
overtakes the queue. Only host work that runs to completion without waiting on
another operation holds a slot: open writers, cursors, and stages hold none,
and a lock gives its slot back before polling contention. No slot holder can
therefore wait on a queued request, and the queue cannot deadlock. A queued
request is its own readiness source; the scheduler ends that registration
before the request resumes or retires.

Directory descendants inherit staging dependencies independently of task
ownership. Ordinary directory closure leaves independently acquired children
alive. Staging sealing stops admission and joins dependent children and leases
before publication. Stream append claims use the shared FIFO writer lane with bounded admission.
Sealing waits for already-admitted chunks; abandoning
an admitted append prevents later publication. Publication is serialized with
resource cancellation under the owning lifecycle lock. Successful publication
needs no result allocation and cleanup cannot roll it back.

The tar parser holds no filesystem authority. Extraction is ECL over the parser
and the public `fs` staging words, so atomic publication has exactly one
implementation and the archive inherits its confinement, admission, and
rollback rather than restating them. Parsing remains bounded work.

Root-scope closure participates in the ordinary ready/retirement arbitration
when a configured worker pool has not started. Cleanup never depends on lazily
allocating workers: a root-only program can own filesystem resources without
having spawned a task or parked, and cancellation must still join every member.

Incremental enumerations share directory-resource scope ownership and permanent
staging dependencies. The cursor owns a fixed-size host iterator; advancing it
reserves one entry and copies its bounded name under the lifetime lock. Result
materialization then owns that copy, so neither another reader nor closure can
invalidate its bytes. Enumeration performs no directory-sized collection or
cleanup, and its nominal resource type cannot be used as a directory root.

Tar reading returns the shared parser's validated members as ordinary
values and owns no resource after it completes. Each member's path and contents
are copied in bounded steps; a partly built element belongs to the operation, so
cancellation releases it with the rest of the document.

Advisory locks share the fixed-handle resource lifetime with directory handles,
while their nominal backend types keep lock values out of root acquisition.
An acquisition driver owns an unlocked descriptor while waiting; nonblocking
lock attempts alternate with scheduler timer waits. Publication consumes that
descriptor into scope ownership, and every failed or cancelled acquisition
closes it through driver retirement. No worker blocks waiting for another
application to release a lock. Successful timer wakes preserve their requesting
driver, as readiness wakes do; failed wakes retire it before error propagation.

Clocks are two runtime inputs with different shapes. The scheduler owns
monotonic time as one `MonotonicClock` tagged union, selected at construction
from internal clock configuration: the `host` variant carries the Session's origin
instant and reads the process awake clock; the `manual` variant is an opaque
`ManualClock` whose reading is whole milliseconds and whose only mutation is a
compare-exchange advance with checked addition, refusing a step that would
leave the range without touching the stored value. It moves through
`Scheduler.advanceManualClock`, a method on the host-root handle that the
`WorkerScheduler` facade does not expose, so no evaluated word can move time.
Every deadline capture, arbitration check, timer wake, and `clock.now` sample
reads `WorkerScheduler.now`, so the whole Session agrees on one "now". The wall clock is a separate
`machine.WallClock` union on the runtime context: realtime I/O, a fixed value,
or a base anchored to the monotonic clock. CLI construction selects realtime;
the other variants support deterministic tests independently of TLS time.

### Shutdown follows the ownership graph

Session teardown first stops execution and closes task and external-resource
creation. It then retires root scopes, including cancellation and direct-child
reap for every process member, before retiring native instances; every
filesystem continuation is retired with the scheduler, so no
handle, staging entry, or quota reservation can still reference an owner when
its root handles close. Stacks, module generations, source provenance, and
native pins follow in dependency order, with bounded retirement drained while
the owners needed by that work are still alive. The allocator is destroyed
last.

That order is an architectural invariant. A pin, cursor, lease, callback, or
task that releases through a domain cannot outlive the domain. Teardown must
close new lifetime creation, settle every descendant, and only then destroy the
authority that issued those lifetimes.

## 2. Source becomes executable data

Most interpreters lex text, build an AST, compile another representation, and
execute that result. ecl stops earlier. Its reader produces `Value`s, and a
list of those values is already executable code.

### Lexing and reading are resumable

`lexer.zig` owns UTF-8 cursor movement, spans, token classification, and lexical
diagnostics. `reader_cursor.zig` validates UTF-8, tokenizes the submission,
recognizes delimited lists and dictionaries, interns symbols and words, and
materializes the resulting values. Every stage is an explicit cursor. A heap work stack
carries nested source independently of the Zig call stack, and a scheduler
caller may advance the reader a bounded amount at a time.

Synchronous hosts call a blocking facade that drives the same reader
continuation to completion. CLI, scheduler, and test entry points therefore
share one parser semantics.

Numeric classification consumes one byte per cursor step. Decimal floats keep
only a bounded significant-digit prefix and a sticky bit, then round once to
binary64 through a bounded normalized token. The terminal conversion never
rescans user-sized input or scales separately rounded significand and exponent
values. Exponent saturation accounts for the original token length so a long
fraction and its cancelling exponent still denote the same value. Source
literals and string-to-number conversions share this classification boundary.

The reader distinguishes three outcomes:

- a complete root quotation;
- an incomplete submission, used by the REPL to request more physical lines; or
- a parse diagnostic.

Lexical state belongs to the reader. `PendingSubmission` carries accumulated
bytes and the tokenizer state derived from exactly those bytes. The line editor
asks that state whether a submission is complete and stays independent of
quote, string, character, and comment recognition.

### Words resolve when they run

The root program and every quotation are lists. Evaluation has three cases:

- a non-symbol value is appended to the operand stack;
- a symbol occurrence invokes the definition it resolves to when it is
  reached; and
- applying a quotation evaluates its elements by the same rule.

A symbol is one representation whichever position it occupies: its interned
name plus a link to the root it resolves in. The reader links it for the root
the text was written in, `symbol`, `intern`, and `qualify` link it for the root
of the activation that builds the symbol, and a symbol the implementation
builds for itself (an error-dict key, a trace entry) leaves zero and means
core. Equality and hashing ignore the link. A quoted occurrence, the reader's
`` `x ``, carries a quote flag above every id beside its ordinary link:
dispatch pushes the symbol with the link and without the flag, and the printer
writes the flag as the quote where it is read back, on a list element; a
symbol on its own or in a dict entry prints bare, since it is the symbol as
data either way. The flag has one other producer: a value that enters a list
or a dict other than by the reader enters as data. `value.datum` sets the flag on a symbol, the
Fiber's `popDatum` applies it to every stack value a word stores into a list
cell (`cons`, the collectors of `each`, `zip-with`, `scan`, and `unfold`), the
captures of a whole stack (`stack`, `infra`, and a unit's success outcome)
apply it to each value, the dict materializer applies it to every key and
value it stores, and a native that assembles a list of symbols for itself
(`exports`, `source.declarations`, an error's `trace`, `json.parse`)
applies it as it writes. Copies between lists carry each occurrence as written,
and `effect` returns an annotation as written, since it is parsed text.
Running a symbol a quotation pushes is `execute`'s job, so there is no word that inserts a
runtime value as code. Nothing else distinguishes "code" from "data": a
locals declaration rewrites only its body's own unquoted top-level
occurrences, since a symbol inside a nested list or dict is the symbol it
spells. A symbol list is always a generic spine, since no leaf holds a link.

Program construction produces ordinary values and never triggers compilation.
Concatenating quotations produces another ordinary list, runnable as built:
nothing binds it, and nothing sits beside it. Dispatch runs what each word's
cell answers when the word is reached, and a publication keeps the cells it
can change true, so the language keeps its reflective center and its single
value representation and a replacement reaches running code. ecl still
concentrates its optimization budget on the array operations that dominate
useful data work.

### Locals syntax lowers once, at read time

Locals declarations are the one general source lowering. `locals.zig` validates
local names and rewrites local loads into private core operations over a
Fiber-owned locals stack. A local may not cross into a nested quotation; source
must use explicit quotation construction such as `cons` when it wants value
capture. Slots are a declaration the reader writes for itself: a list's slots
lower as the names `.x` through its highest slot, and since no symbol is spelled
that way, a slot cannot capture a word the body writes.

The lowering produces ordinary forms consumed directly by the frame machine.
This keeps the machine point-free and local lifetime visible: the lowered
prefix moves inputs into locals, indexed reads retrieve them, and a final
operation drops the region. The three backend names are reserved from every
publication, so they can only mean their core primitives. A lowered operation
carries its count or index in its link with a locals flag, so dispatch runs it
directly without resolving it; one written as ordinary text resolves like any
word. The reader preserves source spans for the produced forms,
keeping diagnostics anchored to the user's source.

A binder's failure belongs to whoever wrote it, which the lowered operation
cannot identify. An activation therefore records the word whose body it runs,
set only when dispatch enters that body. The trace word cannot serve: a tail
position clears it, and an application may borrow a word for attribution.

The trace word travels with its call site and attribution as one activation
value, so no path can move one without the others. The call site is the
calling code and form index, held the way the caller held that code: a
caller still suspended beneath lends it, and a caller retired by a tail call
transfers its reference rather than releasing it, so entering a word costs no
reference count and a tail-recursive loop holds one site. An application
frame owns the activation its quotations run under and lends it to each.
A helper word's activation attributes failures in its body to its call site;
a word tail-called from that body takes the helper's call site, because the
frame that would have pointed there no longer exists. Every call writes an
activation and copies an evaluation, so both are size-bounded: the
activation packs its hold's address beside its tag, and an evaluation's
optional frame indices use a sentinel rather than a flag word. The helper mark is a
property of the quotation's archive slot, read once when `def` seals the
word, so it retires with the header and never reaches value equality.

### Source metadata lives on a separate code plane

Executable values do not carry file names, line numbers, or slices of source.
`spans.zig` owns a Session-local source archive keyed by identities assigned to
reader-built list headers. The archive retains:

- source buffers and source names;
- element and container spans;
- source slices used by reflection.

A module body's re-scoped copy inherits its source's spans, so an error raised
in the module points at the text that was read.

The distinction is load-bearing. Value equality and hashing ignore provenance.
Runtime-built or copy-on-write-rebuilt quotations naturally have no source
entry, so their errors omit position and preserve the precision of the
available evidence.
Moving or destroying a value cannot leave a raw source pointer behind. Source
slices retain their backing allocation, while cursors over independently
published module and environment storage hold the registry view that keeps
that storage.

Only the archive that read a code object may assign or interpret its code
identity. Absorption validates a complete reader result before publication,
then transfers the root, spans, and source into archive ownership. This makes
failure and cancellation ownership explicit on both sides of the commit.

### Formatting is a separate source path

`formatter.zig` builds a formatter-only CST that retains comments, trivia, and
delimiters, then lowers it to a Wadler/Oppen-style document and renders that
document iteratively. The ordinary reader validates host source, and the
formatter discards that executable result without scheduling it. The dedicated
CST gives formatting a lossless source-preservation mechanism while runtime
provenance stays focused on diagnostics.

Formatting is one budgeted cursor, because `see` formats a user-sized
definition inside a unit's turn. Scanning, parsing, layout, documentation
normalization, and rendering each charge the lent budget per codepoint, part,
or document node. The parse runs twice so every sequence is allocated at its
exact size, and each sequence is indexed by its neighbours before layout, so
no part's layout decision rescans a run of trivia. Host tools drive the same
cursor to completion.

## 3. Values and storage

The machine moves one closed `Value` union. The layout is fixed at 16 bytes:
integers, floats, Unicode scalars, symbols, and word references are inline;
lists, dictionaries, tasks, and ports carry kind-specific
opaque handles. External code inspects handles through their public semantic surfaces.
Allocation and mutation require capabilities issued by `heap.zig`.
The precommit source audit compares this closed Zig tag universe exactly with
the `ValueType` declarations in `design/formal/values.pant`; a kind added to
either side without the other is rejected before the generated specification
can drift.

### Lists have semantic unity and physical specialization

A list is represented either as a generic spine of boxed `Value`s or as a flat
leaf of one element representation:

- bytes and integers;
- floats;
- one-, two-, or four-byte Unicode scalars; or
- interned symbol identifiers.

Ordinary value-list construction profiles elements and selects the narrowest
valid form; code roots and tooling may explicitly request a generic spine.
Strings are character leaves, so ASCII text occupies one byte per scalar while
indexing remains constant time. A byte leaf is also the compact representation
of an ordinary integer list whose elements fit `0...255`; an operation whose
result no longer fits builds it in a wider form.

A list is one allocation: its header followed by its elements. Capacity is
fixed when the list is allocated, so a list never grows or relocates its
elements in place; an operation that needs more room builds a new list. The
only in-place change of representation is a same-width retag of a uniquely
owned list, which keeps the allocation's size.

The representation tag is a construction fact. Semantic operations switch
exhaustively over the closed representation set, so every operation handles
representation directly. ECL code has no raw leaf-memory or generic mutable
payload capability. Host code that needs binary bytes receives a retaining read
capability whose lifetime keeps the list alive.

The arrangement follows the array-language instinct that homogeneous data
deserves homogeneous storage, while retaining the concatenative rule that any
list may also be a quotation. Generic spines are the universal fallback; flat
leaves optimize storage and execution through the same machine.

### Dictionaries preserve insertion and ignore it for identity

`dict.zig` stores parallel key, value, and cached-hash vectors. Iteration keeps
insertion order as a representation choice; the language promises only that
every enumeration of one dictionary value agrees. Equality and hashing treat a dictionary as an unordered
mapping, so the dictionary hash combines entry hashes commutatively. Small
dictionaries use linear search; larger ones add an index without changing the
ordered vectors.

Numeric hashing agrees with numeric equality, including mixed integer/float
comparisons. Character leaves share the same per-codepoint hash as generic
character lists. Shared equality and hashing cursors process typed string
buffers in charged, bounded ranges, including strings nested inside other
values. Their source borrows remain valid through the owning caller, and
string traversal needs no per-character work-stack frames. Scalar children
complete within their parent's bounded transition; only structural descent
requires another work-stack slot. Dictionary
construction is resumable because hashing, duplicate
detection, and materialization can all depend on user-sized input.

Dictionary batch selectors traverse only their outer key list. Each lookup or
update compares a whole value through the shared bounded dictionary cursor;
string and composite keys never become nested selectors. Dictionary assignment
uses the same bounded rebuild for core `put` and `dict.put`. Borrowed-pair
materialization keeps its source alive through completion or retirement and
copies entries incrementally.

### Symbols are process-lifetime names

Symbols and words share one append-only intern table and distinct value tags.
Interned IDs are an in-process representation only: persistence and the native
ABI carry spelling bytes and intern them in the receiving process.

The table makes reads cheap and lets word occurrences fit in one value cell.
It lives for the process lifetime and is shared by every Session, so a spelling
interned anywhere stays interned everywhere and exhausting the table starves
every reader in the process. Growth is therefore a language-level invariant
rather than a limitation to document: the table grows only through reading
source (including `parse`), the module loaders, and the one word whose purpose
is to grow it, `intern`. Every other path from data to a name is lookup-only.
`symbol` converts a string only to a spelling that already exists, and words
that materialize values from external bytes — JSON, CSV, directory listings,
environment variables, HTTP headers — produce strings, never symbols. A new
data-facing word that emits a symbol from input violates this invariant even
when its inputs are small.

### Ownership passing makes precise reference counting useful

Heap objects use atomic reference counts. The operand stack owns every value it
contains, so ordinary push and pop transfer ownership without changing a
count. Operations such as `dup` that create another owner increment the count;
containers and environments retain values they store.

This discipline preserves meaningful uniqueness. When a list's every reference
belongs to one call, that call's result may take over the list's storage
instead of allocating. The decision is made in one place, the typed kernel
executor, for every kernel at once: a kernel declares only its structure (its
result's representation and length, and which operands its loop never reads
after storing over the same position) and receives a result that is fresh or
an operand's buffer, writing through it the same way. The executor adopts an
operand the call owns, counting each operand position the same list occupies
and requiring the kernel's promise at all of them, so `x x +` reuses `x` while
`x x at` does not. A producer outside the executor asks the same function.
Publishing the result consumes the nominal `Unique*` capability that decision
issues; the source audit confines that capability to the heap and the
executor, so no operation claims a buffer for itself, and no caller performs an
unchecked count test followed by a raw mutable cast. A shared input, an
incompatible element width, or too little capacity takes the allocate path.

The broad idea resembles precise-reference-counting reuse systems such as
Perceus, but ecl applies it directly to an interpreter value stack. The
Acquire uniqueness read matters: it synchronizes with another thread's final
Release drop before reuse begins.

### Acyclic ownership replaces a cycle collector

There is no tracing collector. Lists and dictionaries are built bottom-up;
ordinary words retain scope identities; and module ownership uses opaque homes,
views, and non-owning directory identities. Those representation constraints
keep environment cycles outside the value graph. A proposed value or binding
edge must be reviewed against the acyclicity argument. The known exception is a
task whose result contains its own handle; that creates one bounded self-cycle
that the current runtime cannot reclaim.

### Destruction is deferred and bounded

Dropping the last reference detaches a typed retirement item into the Session's
`ReleaseDomain` in constant work. The host or scheduler later advances graph
destruction in bounded slices.
An object that owns no references and needs no retirement hook, such as a
leaf list without code provenance, has no graph; its destruction is already
constant work, so its final release performs it instead of enqueuing it.
Graph destruction charges one unit per edge, and an object being destroyed
stays with the drainer until it is finished or the slice's budget is spent.

`HostOwner` is the only authority that can drain the domain synchronously.
Executing Fibers receive a facade that can release, enqueue, and advance bounded
retirement, but cannot blockingly destroy the Session's graph. This keeps a
nominally constant scheduler turn from hiding an unbounded recursive free.

Port reference lifetime is intentionally distinct from external-resource
lifetime. A port heap object retains a process cell so terminal observations
remain safe. A separate `ControllerGroup` owns the spawning `TaskScope`
membership and execution leases, including cancellation setup before a
supervisor starts. Quiescence requires a retired process group and all leases
to return. Final lease retirement publishes reaped readiness, returns capacity,
and drops the execution reference before scope detachment. Startup rollback
and joined controller jobs use that same boundary. Value and readiness
references remain independent of controller quiescence.
Dropping the last port value cannot orphan a live child, retaining a port
cannot detach it from scope closure, and Session teardown joins controller
jobs before releasing their owners.

Which scope holds that membership can change. A live external resource is a
member of exactly one task scope at a time, and a closed one is a member of
none; the membership a port holds is the whole of what its owning scope owns
on its behalf. `@give` is the only thing that moves one, and it moves it as a
transaction against the scope of a fiber being constructed: the destination is
attached while the origin still holds its own membership, so the resource is
never unowned and is never reachable by the new fiber before that fiber's scope
owns it, and the swap becomes permanent only once the spawn can no longer
fail. A refused or abandoned move detaches the destination's membership and
leaves the origin's untouched. Every port kind implements this, which the heap
requires at compile time so no port can become one that cannot be moved.

## 4. Words, environments, and modules

Values answer “what data is this?” The binding system answers “which
definition does this word occurrence denote?” It answers each time the
occurrence is reached. Knowing where a name resolves is fixed by the
occurrence; selecting which definition it denotes is decided against the
current definitions.

### The word occurrence carries its cell

Definitions live in roots: the session, each module, and core. A word's
link is the id of a cell in a table the Session's `Env` owns. A cell records
where the word was written: the `RootId` of the root and its spelling. One
root and spelling always yield the same cell, so a link stands for a place
rather than for one occurrence. `Env` is the only minter of cells, and every
producer of words obtains links through a linker built for one root. The
reader links each occurrence as it reads it; a module construction body is
relinked to its module's name; a word built at run time is linked as the
activation that built it would have written it; and one the implementation
builds for itself links to nothing and means core. Copying,
moving, or splicing a word copies its link, so a single quotation may contain
words from several places.

This is a syntactic closure that captures resolution context and no values:

- a linked word resolves in the root it was written in, falling back to core;
- the quotation containing it has no single captured environment.

Putting context on the identifier is what makes ordinary list concatenation
correct. A quotation-wide environment would lose the origins of words spliced
from different sources. The design takes its cue from Bawden and Rees's
syntactic closures and Flatt's scope-carrying identifiers, but ecl has no macro
expansion and no nested scopes, so one root per identifier is the whole
context.

Cells are appended and neither move nor die before the `Env`, and their ids
are issued monotonically below the link's flag bits. Reading a cell from its
id is an index, with no hash and no lock; finding the cell for a place is a
keyed lookup that only producers of links pay.

What a spelling is as a word is a function of its bytes: a plain name, `core.`
and a name, a module name and a binding name, or none of these. The intern
table decides it once, in the bounded steps that intern the spelling and
before the spelling's id exists, along with each dotted prefix and segment,
which share the spelling's stored bytes. A cell copies the answer when it is
minted, and a word with no cell reads it from its name.

Root ids are issued monotonically and never reused, because a cell holds a
bare id and no reference. Core, the session, and each module name have one id
for the life of the `Env`. A module's root is its name, never an image: every
registration of the name shares the id and the cells written under it, and a
word written in a module denotes whatever the name registers when the word is
reached.

### Definitions are immutable

A `Definition` is one closed choice — a source body, an in-tree builtin
callback, or a validated native callable — together with its effect,
documentation, visibility, source slice, module-local name, and root. Nothing about
it changes once it is created; replacing a name publishes a different
definition. A definition is sealed by its constructor, so every holder of one
holds code that execution, publication, and reflection can read, and a
directory never holds an entry that is not one. Creating a definition reads
nothing of its body's words; each resolves when it is reached, so a body may
call itself or a word defined later.

A module's definition carries its root by value: the scope of the module's
name, and what the unit that registered it could register, which marks a
standard-library module. An activation of the definition is built from its
root alone, so a definition holds nothing of the image that owns it.

Ownership follows the root. Core's definitions live as long as the `Env`.
Every other definition is counted. The session's directory owns one reference
to each top-level definition, and a module image owns one to each of its own;
an image is owned in turn by the directories that map it and by its
construction. Replacing a definition or a registration
therefore reclaims the old one once the last directory that reaches it is
reclaimed and nothing else holds it. Two rules keep running code safe. Within
a turn, the turn is a reader of the registry's directories, so whatever it
read from one stays valid until it ends. Across turns a holder owns a
reference: an activation running a body holds its definition, a tail call
secures the callee before it retires the caller, and a flattened list and
reflection each hold the definition they refer to. A word's cell holds none.

### One resolver, at dispatch

The resolver resolves one word: by its link to a root, then the root's
directory and core, or, for a dotted spelling, a module registration and its
public entry; `core.` selects core alone. It scans no spelling: it begins at
the lookup the word's spelling was decided to select. A module root is looked up by name
in the captured snapshot, and the word in that image's directory, private
names included; an unregistered name leaves core alone. A name alias is followed through the
same resolver, as the module holding it would resolve it, and one whose module
is `core` as the spelling `core.x`; Brent's algorithm
detects a cycle without bounding the length of an acyclic chain.

A module name means one registration wherever a word naming it was written
or runs, so the answer is a function of the cell's root and name alone. A miss
on an unregistered module is one a load might cure; the load runs and the
lookup is made again.

The resolver has one mode and no construction state: it answers with a
published definition or a miss, and nothing that is not yet published is
visible to it.

Every evaluation — top-level source, a definition's body, a quotation applied
at run time — resolves each word when it is reached, so a definition made by
one form is visible to the next and a replacement reaches the next dispatch of
the word anywhere, even partway through a body or an iteration. Nothing checks
a word before it is reached: publishing a definition and sealing a module read
no body, an unresolved word fails where it is reached, and a body pays only
for the modules it calls. Explicit lookups — `execute` and reflection — use
the same resolver against the current view.

### A cell answers what its word resolves to

A cell holds, beside its place, the definition its word resolves to now, or
nothing; for a builtin that belongs to no module it also holds the builtin's
code. Invariant: a filled cell holds exactly what the resolver answers for the
cell's root and name against the current directory, at every instant
a fiber can read it. A cell borrows. Directories and images own definitions,
and a turn's standing as a reader is what keeps one read from a cell alive.

The registry is the one writer of cells, by an authority `Env` hands out once,
and every store is made under its writer lock:

- the first resolution of a linked word fills its cell, unless the directory
  it resolved against is no longer current or a registration is in progress;
- a top-level definition empties the session's cells of its name, publishes,
  and stores them, in one critical section, and an import leaves them empty;
  and
- a registration empties every cell it can change, which is every cell but a
  `core.` name and a plain name written in core, before it commits.

A session name can only change the session's own plain cells of that name: no
import or dotted name leads into the session. A registration works in bounded
steps of its own cursor, each emptying a fixed number of cells under the lock.
It first closes fills, and they stay closed until it commits or is abandoned,
so no cell holds an answer read from the directory it replaces; a definition
published meanwhile stores an answer no registration changes. An empty cell
costs a lookup and nothing else, and refills on its word's next use. Core's
cells are stored as core is built, by the bootstrap fiber alone.

### One snapshot is the publication view

The registry's directory snapshot is the Session's publication view. It maps
module names to images and the session's top-level names to definitions
and name aliases. A resolution captures one snapshot and resolves its session and qualified names against it across scheduler
turns, so it never answers from two publication states. Core's directory is
fixed when core is sealed and an image's when the image is sealed, so neither
needs capturing.

Every mutation — a top-level definition, an import, a registration,
a reload — is one bounded cursor: snapshot the current directory, build a
successor with the edit applied, and publish it under the
writer lock if the snapshot is still current; otherwise discard it and start
over. Concurrent writers therefore cannot lose each other's updates. The
directory's maps are persistent tries keyed by name identity: a successor
copies only the nodes on the edited name's path and shares the rest with its
snapshot, so an edit costs the trie's bounded depth, not the session's size. A
superseded snapshot stays chained behind its successor until no reader that
could have loaded it remains; it then releases its roots, and each node no other snapshot shares
retires as its own owner, one per step. A discarded candidate takes the same
path.

Every publication advances the Session's publication counter, which its
registry owns, before its first store a reader can see and again after its
last. What a reader keeps under a value read between publications is therefore
outdated before the next publication shows, and a definition a publication
makes readable is read under a later value than any read before it existed.
The counter's parity says whether a publication is between those two
advances, and a stack summary takes nothing from a cell while one is: words
read on both sides of a store say nothing together, and the value they would
be kept under outlasts the store. The counter is never reused and holds no snapshot; it only keys what fibers remember. It is
per Session so that one Session's publications never change what another's
fibers reuse, and so what a fiber allocates is a function of its own run.

### Every reader asks the cell

Dispatch, `execute`, idiom recognition, and stack summaries learn what a word
denotes one way: from the word's cell, and from the resolver when the cell is
empty, whose answer the registry is then asked to keep there. A fiber keeps no
resolution of its own, so no reader can hold an answer the cells have given
up. Dispatch and `execute` resolve an empty cell in bounded steps and may load
a module; a reader that looks before the word runs resolves it in one call
and reads a miss as a word it knows nothing of.

A word with no link has a cell too: the one for its spelling written in core,
which is the place the resolver gives such a word. It is found,
or minted, when the word runs, by the keyed lookup every producer of links
pays, so the word then runs as a linked one does.

What these readers get is borrowed for the turn (§9) and is not kept past it.
What a fiber remembers of a source word across turns holds no definition: the
summary of the word's body, in a table of constant size found
by the definition's address and good for one value of the publication counter. Under
one value an address read from a cell or a directory is one definition's:
another definition can take the address only once the first is reclaimed, and
it becomes readable only in a publication, which advances the counter first.

### An execution site is the current root

An activation runs in one root, and its `ExecutionSite` is that root's scope
id, the same id the words written there carry. The scope is
where the activation's own definitions land. Core, the session, and each
module name have one id for the life of the `Env`; an id is a label, not
counted and never retired, and the `Env` answers which root it denotes. When
an activation's root is a module's, that module is the one whose code is
running, and the site derives it from the root instead of carrying it: an
activation cannot run in one module's root as another module, or as none.
Core's root is the bootstrap fiber's, which alone holds the authority to
publish into core while it is built.

No site and no definition refers to an image; the one frame that holds one is
a construction boundary, which owns the image its body stages until the body
completes and sealing takes it. The few readers that
need an image find it. A definition word finds the image being staged through
the open construction boundary whose image has the current root, and
reflection finds the module's current registration by name, in a view it
holds.

A module word runs in its module's root. Every other word runs at its
caller's site unchanged, and so does a quotation applied as a value, by
`apply`, a combinator, `@attempt`, or a resumed load. A task runs in its
spawner's root; a protected test invocation runs as its module. A fiber
records which of these its root activation is as one tagged value.

Whether definitions may land follows from the fiber and the root alone. A
task may not define in the session, because it runs in its spawner's root
without owning it; a module's root admits definitions only while its
construction stages them, whichever fiber runs it. No combinator application
or `@attempt` changes either, so whether a word may define never depends on
which combinator reached it, and a site is nothing but the root id.

A site carries no authority. What `@defm` may register is the fiber's
registrant: the unit it is running. Entering a registering load sets it to
what that load may register, a found file or the standard library, and
leaving the load, by completing or unwinding, restores the value its frame
saved; a `@load` boundary does the same with ordinary code. A task starts as
ordinary code. Nothing per word or per evaluation carries it, so dispatch,
`execute`, and resumed lookups pay nothing for it, and a prelude wrapper
lends no authority: it runs in its caller's unit.

This is a recurring architectural rule: correlated ownership, liveness, and
authority facts cross a boundary as one nominal value.

### A module is sealed once per generation

A module image is created with its name, by `@defm` or by a loader that has
validated the name. The name is part of the image's identity: registration consumes
the sealed image and publishes it under that name, so no image is ever
registered under a second one. An image refers to the scope of its name, and its construction body runs in
that scope, as the module's code does once registered. While its construction body runs, `def`, `defp`, `import`, and
`importp` stage names in the image; nothing staged is visible, so the body
cannot run a definition it has made. When the body completes, the module is
sealed: the staged names become the image's directory, and a name staged
twice fails construction. Sealing reads no body. The image
is owned by its construction frame while the body runs and by the sealing work
after it, and either discards it on failure, so a failure never registers part
of a module. A construction body that leaves values on its stack is refused
before sealing, so no image carries state out of its body.

Module documentation is a property of the image, like its name. A source
construction consumes its annotation before the body runs, a native
loader takes it from the validated descriptor, and a builtin loader from its
manifest entry; each records it on the unpublished image, which owns that
reference until it retires. Reload therefore never inherits documentation, and
`module-doc` reads whichever generation the name selects when it runs, exactly as
a qualified call does.

Registration publishes the sealed image, and the directory that maps it owns
it; a replaced image is reclaimed with the last directory that maps it. Code
of a replaced generation keeps running, held by its activations, and each word
it reaches resolves in the generation registered then, as a qualified name
does. A construction body's
own words follow the same rule, so they see the generation being replaced, or
core alone when the name is new. Publication stays separate from reclamation,
as in read-copy-update.

The reserved qualifier `core` is decided before any registry work. When the
resolver splits a dotted spelling and the module segment is exactly `core`, it
looks the binding segment up in core directly, so `core.dup` reaches the
primitive from a session or image that has shadowed `dup`. Core is not an image
and gains no module lifecycle by being nameable: the registry refuses the exact
name `core`, which is the single boundary that owns registry names, so no later
registration can capture the qualifier.

### Module search is scanned once

A Session owns its search path and at most one catalog scanned from it, both
for the Session's life. The first lookup that misses the registry and the
embedded library scans as ordinary bounded work of the fiber that needs it,
one directory entry, and at most one bounded file read and inert parse, per
step; it publishes the catalog with a compare-and-swap, so racing scans
converge on the first published and the rest are discarded. A published
catalog is immutable apart from each file's loaded flag. A failed scan is
published too, so every later lookup reports the same bound.

The scan shares the reader's inert declaration scanner with public source
inspection. It observes adjacent top-level forms without executing code or
descending into containers. A file's declarations are ordered by nominal
module-name ID for bounded membership checks, and finding a name inspects
each declaration once.

A found file loads under its own loading lease, and is recorded loaded only
after every module it declares is found registered, so a racing request waits
for it and `ecl test` never runs it twice. A registration made before a load
failed stays, as one made by a failing `@load` does. No runtime component
reads package manifests, locks, or cache metadata.

An import is a directory entry that refers to its target by module name and
binding name. Publishing one loads no module and reads no other directory; the
resolver follows the entry when its word is reached, and loads the target then.
A load therefore never waits on a module that imports from it, and modules that
import from each other need no loading order.

Installed-application dispatch looks only beneath the executable's installation
prefix, before Session construction. An application directory's `main.ecl` is
the entry source, and the directory is the Session's whole search path; the
startup directory remains the caller's.
This keeps application resolution independent of project discovery without
granting a separate execution mode or application-specific runtime authority.

Application metadata publication uses the same staged-file owner as ordinary
filesystem writes. Its create-or-replace commit performs one descriptor-relative
rename after sealing the complete contents. Before commit, cancellation and
failure leave staging owned by the driver for retirement; after commit, the
destination owns the published contents and cancellation cannot undo it.

A found file registers only the modules it declares, so the Session's one
registry holds every registration and no name has a second, file-local
meaning.

### Loading resumes a lookup

A word referring to an unregistered module suspends the
lookup that reaches it, or a primitive, while
the loader searches the embedded standard-library manifest and then the
search path according to `ENVIRONMENT.md`. The
continuation says how to resume: dispatch the exact word again, replay a
primitive whose operands it restores, or only load. Each resumes against a
view that holds what the load published, and none of it is part of the
language contract.

Root test discovery enumerates the project root's declaring files rather
than public module names. Source-only requests and qualified requests share
file loading leases and the loaded flag, so discovering an already loaded file
does not evaluate it again; each verifies its declared publications.
Test authority spans the registry, so a test descriptor's module and test name
identify its registration.

## 5. The frame machine

`machine.zig` is a first-order abstract machine. Its state is a current
quotation and instruction index, an operand stack, an explicit frame stack, an
execution site, and at most one active work driver. The explicit frames carry
the ecl continuation independently of the Zig call stack.

The closest standard description is a defunctionalized CEK machine: control is
the current quotation, the environment is the `ExecutionSite`, and the
continuation is a tagged `Frame`. ecl adds its visible operand stack and the
application, scheduler, module, and error boundaries required by the language.

Only the machine edits the continuation. Its own subsystems — module loading,
module construction, and failure delivery — live outside `machine.zig` and
need more of the continuation than a primitive may have: opening a load or
construction boundary, running a registering source in place of its caller,
taking the pending failure and unwinding. Each reaches those operations
through an opaque view of the Fiber (`Loading`, `Construction`, `Unwinding`)
that only the machine mints. A work driver declares the view it needs as the
first parameter of its `advance`; the public start paths hold only the Fiber
and refuse such a driver at compile time, so a view is obtained only from the
machine or from a driver already holding it.

### Explicit frames carry continuation

`Frame` is one exhaustive tagged union. Its variants represent:

- suspended evaluation;
- invocation-effect completion checks;
- combinator and isolated-application continuations;
- resumption after qualified loading; and
- transactional boundaries such as `@attempt`, module construction, and
  stateful application.

Each variant owns exactly the fields meaningful in that phase. Transitions
consume one state and construct another, giving continuation modes,
publication phases, and teardown an exhaustive representation.

A module word's call is checked when the word calling it was written outside
the word's module, wherever it runs: the boundary is fixed by the word, like
everything else about it. Declared effects at a module boundary belong to the language invocation, not
to an implementation callback's return. Input contracts are validated before
execution; the frame stack owns output checking until successful completion.
Builtin and native invocations retain a suspended caller beneath that check.
Their current activation is tagged as an invocation rather than source
dispatch, so it carries the calling context without authority to execute the
caller's remaining forms. Driver replacement, parking, and nested quotations
all complete above the same boundary. Loader replay can dispatch only the
retried invocation before returning to it. Failure and cancellation unwind
the boundary without checking successful outputs; native transactions own no
separate effect-check lifecycle.

Because continuations are explicit, the machine can suspend, move a Fiber to
another worker, unwind incrementally, and guarantee language tail calls without
depending on Zig's calling convention.

### The evaluation loop has one order

Each pass through the loop performs the first applicable action:

1. complete pending task-join or park resumption work;
2. return `parked` when an external result is required;
3. advance an installed work driver;
4. honor a requested process exit;
5. resume a saved frame when no quotation is current;
6. check fuel and cancellation at a safe point;
7. return from a completed quotation; or
8. fetch and dispatch one form.

That ordering is part of the machine's design. A driver completes before the
parent evaluation resumes; cancellation is observed at bounded safe points;
and frame resumption cannot accidentally dispatch past work installed by the
continuation.

Dispatch itself has two cases. Non-word forms transfer a retained value to the
operand stack. A word whose cell is filled runs what the cell answers: a
builtin of no module straight from the code the cell holds, and any other
definition by scheduling its source body, invoking its builtin, or starting
its native call. Dispatch reads no publication counter and no state of the
fiber but the way to the cells, in every phase, the bootstrap included. A word
with an empty cell or none first resolves through the explicit-lookup driver,
which fills the cell, and then takes the same invocation path.

### Tail position reuses control

A non-tail call saves the current evaluation in a frame. A tail call replaces
the current `(code, ip, site)` state, securing the callee's owner first. Combinators mark their documented tail
positions in the same continuation machinery, so tail recursion and iteration
consume constant frame space. `linrec` applies the same quotations at every
level, so its pending post-recursion work is a count under one frame rather
than a retained continuation per descent.

Proper tail behavior is therefore a guarantee of the language machine,
independent of host-compiler optimization.

### Applications isolate stack contracts

Higher-order combinators run quotations through application frames. An
application records its stack window, execution context, resumption callback,
and the source quotation selected for any effect failure. Drivers that iterate
`each`, `fold`, `scan`, stateful operations, or user-defined recursion share
that stack protocol.

The window is a nominal value derived from a real stack depth. A callback
cannot pair an arbitrary base with a count, and a nested application that
suspends carries the exact continuation it must resume.

An application declares how its quotation meets the stack beneath it: in place
on the caller's stack, isolated behind a hard floor, or measured over a soft
floor, one that gives way where a hard floor refuses.
The three differ only in that floor, so they share one launch vocabulary,
used when the application starts and for each quotation it applies next, and
the floor and everything that moves it have one owner, `floor.zig`.

A measured application's substack starts empty, and an operand check that
comes up short makes the floor admit the missing values: the frame retains
a copy of each and the floor lowers to include it, so a quotation's
footprint is the sum of what its words required, which is the stack effect
it presents from outside. Every operand check compares against one guard
depth. That depth is the floor unless an admitted original has been returned to
the substack; those are recorded by position and consumed by the first check
that reaches them. Only an implicit restore returns originals: a guard
test's or a cleave quotation's, where the combinator consumed nothing. A copy
records whether the floor beneath holds the same value as an original,
because it admitted it for this floor or it was already one of its returned
originals, and an implicit restore puts such a value back as the floor
beneath's returned original. A word that puts values back (`dip`, `dip-n`,
`above`, `below`) is an ordinary stack operation and produces them, so its
effect under a soft floor is the effect of the shuffle it replaces. One
bounded finalize serves every measured word.
It sweeps the returned originals out of the region, places the region (kept
beneath or above the restored originals, dropped for a guard's test,
collected for a cleave), and pushes the originals back in order, in place on
the stack. A spread's quotation keeps what it consumed, so its region is
collected and its originals are let go instead. The guards therefore keep no checkpoint: a test takes what it
requires and the finalize gives it back. Soft floors nest by chaining
through the floor beneath, and the hard floor beneath them all is where
underflow still happens. Whatever sets a floor over another, whether a
boundary, an isolated application, or a measured one, keeps the floor beneath as
one value, a hard depth or a soft floor, so a boundary or isolated
application inside a soft floor stops it admitting while it is open and restores
it when it closes. A frame alternates its applications between a soft floor its
context keeps in place and the caller's stack by specifying the launch of each,
so a guard runs its tests and actions under one frame.

A quotation's footprint can also be read before it runs. A stack summary
is the exact count of values a quotation takes from beneath and leaves,
composed from its words: a literal, a builtin whose declared effect is exact,
a lowered locals operation, a source word's body, and a combinator applied to
literal quotations under that combinator's own rule. One walk reads a
quotation this way, following which values are literals the code pushed
through the words that only move them and through locals, and each
combinator's rule is stated there once. A summary is that walk keeping
nothing of a value but its place; a scalar program (§7) is the same walk
keeping a register. Any other word has no
summary: a word that reaches itself, a native word, and a word whose call is
checked because it was written outside the module that defines it, whose
check reports the depth it found. Which words those are is fixed by the words
themselves, so a summary is a function of the quotation and the publication,
wherever the quotation runs. So does any quotation or
body past a constant size, so the walk is bounded by a constant and an absent
summary is always a correct answer. A summary depends on what the words it
read resolve to, so nothing keeps one past a publication, and a redefinition,
of a word or of anything its body reaches, is read as redefined. A body's
summary is remembered by the fiber for its definition. A
quotation's is remembered by the fiber for the quotation, in a table of
constant size whose entries hold their quotations: a fiber may keep that many
quotations alive that it would otherwise have let go. It is an optimization and nothing observes it: what acts
on one must leave the stack, the failures, and every enclosing floor's
accounting as the soft floor would have. A cleave or spread whose
quotations all have summaries, with their inputs in reach, runs each in place
over copies of the inputs it consumes and removes the consumed inputs once at
the end. The other
measured words keep the floor, where reading a summary costs as much as the
admitting it would replace.

### A list may run flattened

A quotation literal that reaches a core combinator directly is not a value
anything else can see, so applying it and running its forms where the
combinator stands compute the same thing. The first time a fiber enters a code
list at a site it rewrites the phrases of this kind into one flattened list and
remembers it for the publication, in a table of constant size beside its
summaries; later entries run the flattened list. The words
inside an expanded quotation stay ordinary forms and resolve when they are
reached. Core is built with every list as written.

Flattening is an optimization and nothing observes it. Three things carry
that:

- Each flattened phrase begins with a guard. When the list was flattened under
  an earlier publication, when the values the expansion takes for itself are
  not in reach, or when a tail application is owed the evaluation's tail
  authority, the guard runs the phrase as it was written and passes over the
  expansion. A guard therefore never fails; whatever the written phrase would
  have reported is what is reported.
- Beside the flattened list is a record of where each form was written. Every
  position the machine reports from a running list is read through it, so a
  failure, a call site and a source name are the written quotation's.
- A flattened list keeps running after a form that ended every list it was
  written in, where the evaluations of those lists would have been exhausted
  and handed their activation on. Suspended there it lends its activation and
  is traced under no word, so a failure's trace holds the words it would have.

`apply` needs nothing but the quotation. `dip` holds its protected value in a
local across the quotation, and a read of a local counts back from the newest
binding, so `dip` is flattened only when the quotation has a stack summary:
code with one leaves no local of its own bound. The rewrite looks at a list
once, so it reads a quotation's counts under its own bound on length, longer
than the one a remembered summary is kept under. For the same reason a local is
taken to hold the literal it was bound to only across forms that have
summaries. A cleave or spread needs what each quotation consumes and leaves as
well, so every quotation must have a summary, and it holds its inputs in locals
as `dip` holds its one. After each of its quotations it checks the publication and
fails as a cleave running by its summaries does, since a summary read under one
publication says nothing of a quotation run under another. The measured words
`above` and `below` are flattened the same way, by what the summary says their
quotation consumes, and make the same check: written, they find that out as the
quotation runs and have nothing to check.

A call of a source word is flattened too when quotation literals are its
arguments and the body can run in place without anyone telling: it runs where
its caller does, is reported as itself, does not reach itself, and binds locals
only as its first form, where the guard stands for the word's own check of its
arity. The body is put in place of the call with those arguments ahead of it,
and a local the body binds to one of them counts as that literal where the body
applies it. The record keeps, for each word inlined, what its activation would
have said, and a failure's trace is read from it: each inlined word around the
failing form, then the evaluation's own, each present when an evaluation of
one of its lists would still exist.

Within a publication a place in the table keeps the first list that took it,
and a second list that lands there runs as written, so a record leaves the
table only when the publication moves. One that may still be running then
waits until the fiber's evaluations have come back beneath the lowest height it
was entered at, when nothing can refer to it, and is retired then. That is a
fact about the fiber's own stack, so what a fiber allocates and frees stays a
function of its own run. The waiting records are bounded as the table is:
while they are at their bound the table takes no new publication and lists run
as written. A fiber therefore holds a constant number of records however long
it runs at one height, and releasing them is bounded work.

A quotation applied as a value runs under the provenance applying gives it and
binds its locals as no word's body. Run in place it would take the enclosing
list's provenance and be part of whatever body that list is. So a list whose
provenance applying would change keeps its phrases as written, and a quotation
that binds locals is expanded only behind a guard that its summary shows can
never leave the binding short.

Only a list a reader made from source is looked at. A list a program builds as
it runs is a new list each time, which the table could only look at and
forget.

### Failure is a bounded machine transition

Language errors are ordinary dictionary values at observation boundaries, but
the live Fiber carries a compact internal `EclErr`. On failure, one
`FailureDriver`:

1. walks explicit frames to collect the language trace and each entry's
   call site;
2. resolves module-local diagnostic spellings;
3. asks the source archive for each call site and for the failure's
   location, moved out through any helper activations;
4. materializes the error dictionary; and
5. unwinds frames, locals, and operands in bounded steps.

`@attempt` is an explicit catch boundary that converts the result to an
`{ok ...}` or `{err ...}` envelope. Without such a boundary, the Fiber fails
and the Session restores its stack checkpoint. No host exception or host stack
frame becomes public error data.

## 6. Bounded work is the execution currency

Every operation whose cost can scale with user input must expose resumable
progress. This includes reading, hashing, equality, rendering, list and
dictionary construction, pervasion, sorting, imports, module loading,
work, error unwinding, cancellation walks, and destruction.

The rule is stronger than “check cancellation in long loops”: there must be no
long loop or recursive cleanup hidden inside one nominal scheduler step.

### Cursors make continuation state explicit

Small algorithms return `poll.Progress(T)` with `pending` or `complete`.
Streaming algorithms add `item`. Nested traversals store their work in
non-relocating chunk stacks or lists. Machine-integrated operations install a
typed `WorkDriver`, which owns its cursor, temporary values, source location,
and cleanup behavior across yields.

One `WorkBudget` is threaded through nested work. A child returns its unused
allowance to its parent, so the whole nested operation remains within one
scheduler quantum.

Host-side and provably bounded construction or observation may drive a cursor
synchronously. Worker paths retain the cursor state and yield it back to the
scheduler.

### Construction avoids relocation in cancellable paths

Known-size results allocate exactly once and fill in bounded ranges. Results
whose final representation emerges during traversal use fixed chunks, then
perform one polled materialization pass. This keeps cancellable algorithms away
from repeated relocation or rehashing while they partially own user data.

Consuming APIs state what happens on every exit. An owned input is moved into a
driver, returned to the caller, or retired, making append and publication
ownership exact under failure.

A driver replacement prepares its successor with independent input ownership
before retiring the installed continuation. Installation then cannot fail.
The driver's declared storage policy selects retirement at compile time:
only inline-capable field-owned drivers can release an inline slot, while
address-stable self-owned drivers retire their complete allocated state.

### Boundedness includes retirement

Reclamation competes for scheduler service like evaluation. Final references
detach O(1) retirement records; release cursors later walk the graph. The
scheduler arbitrates between ready execution and retirement so a continuously
ready program cannot strand memory, and a large retired graph cannot make
cancellation latency proportional to the whole graph.
The release domain charges each newly retired owner until its final step,
including while a drainer holds it and across continuation requeues. Above a
backlog watermark, root and worker schedulers withhold ordinary evaluation
slices. Throttled evaluations wait in FIFO order outside the runnable queue.
Each wake owns a reserved slice admission, so newcomers cannot consume it;
outstanding admissions are bounded by the executor count, including the root.
Cancellation withdraws a pressure waiter without acquiring admission. Wait
delivery and terminal task work remain runnable. Root and worker evaluation
use the same admission protocol, and relieving pressure wakes idle executors.
An admitted evaluation makes at least one transition, then yields at machine
step boundaries if pressure has risen. Thus in-flight producers cannot keep
allocating for an entire instruction quantum after the backlog fills, and a
reserved admission always carries progress even if pressure rises again.
Already admitted slices and descendants of retired owners may add work; the
watermark bounds accumulation across evaluation turns, not live program data
or the size of an individual retired graph. Retirement is runnable destruction
of unreachable owners, never a wait for an evaluating task to release a borrow.

Retirement has its own object-work quantum, independent of scalar kernel
polling. Backpressure, rather than a ratio between those quanta, prevents
producers from continually outrunning reclamation. Root and worker turns
attempt retirement without waiting behind another drainer, then return to
execution and control; blocking host settlement joins remaining work at the
public turn boundary.
The domain grants one execution claim for destruction. Queued work owned by
that claim is not eligible for another executor. Enqueue and claim release
coordinate availability under the domain queue lock; wake delivery occurs
after unlocking. Continuations coalesce their wakes until claim release,
while relieving evaluation backpressure remains an independent wake event.
Worker parking checks availability under the scheduler lock, so publication
of available work either precedes that check or wakes the parked worker.

Cold Sessions and blocking public turns also settle or transfer retirement.
Memory left after readers drain must be bounded by live or peak simultaneous
state, independently of the number of historical publications.

## 7. Pervasion, kernels, and guarded idioms

The general frame machine defines evaluation. Bulk array operations move flat
data through closed typed kernels while scalar behavior and the generic
recursive path remain authoritative.

### Pervasion owns shape descent

Primitive scalar operations extend over lists and dictionaries according to
the language's conformability rules. Generic pervasion walks nested values with
bounded cursors. Collection owners centralize selection, traversal order, shape
preservation, and dictionary behavior for every caller.

Transposition owns only its first two axes. Its validation cursor checks
immediate row kinds and widths in bounded turns, then materializes columns
while retaining each cell as a whole value. It never asks the recursive shape
cursor to validate cell contents. Recursive rectangularity remains the contract
of `shape`; table conversion supplies the known output width when an empty
axis cannot carry it in a list value.

When descent reaches a specialized flat leaf, a typed kernel runs it through
`support.Kernel`; any other shape takes the operation's generic path. The
source audit holds the kernel files to that: a function that starts a driver
itself fails the build unless it is listed as structural, with its reason.

Unary and binary kernel selection produce opaque static plans binding operand
classes, result storage, and the specialized loop. Shared preparation acquires the
readers and output from that plan for both direct and nested pervasion; callers
cannot choose a loop independently of its storage contract. Only reachable
class and shape combinations instantiate loops. Allocation, ownership transfer,
and driver setup stay outside the operation-by-representation expansion, while
the bounded element loops retain their concrete types: the executor is
instantiated once per result representation and broadcast shape, and a plan
contributes only its loop, so a new storage class multiplies loops and never
executors. A class pair on which an operation faults at every element is not
reachable. An operation whose result does not depend on operand order compiles
one loop per unordered pair: the other order, and a broadcast scalar on the
left, run that loop with exchanged operands. Sharing depends on shape and on
the real-first policy: when a real operand meets an integer leaf, the real-first
policy decides the mirrored order, and a scalar-and-leaf pair whose operation
mirrors neither order keeps a separate loop for each broadcast shape. Where
loops are shared, a loop's vector width is a function of the pair rather than
its order.
Sequential reductions use the same separation: a static plan admits accumulator
classes that stabilize after at most one scalar operation, and owns selection
for both the recognition guard and entry. A transitioning seed participates in
the first operation with its original type; its result, not a pre-conversion,
establishes the stable accumulator. That step shares the fiber's work budget and
occupies its original scan position. The driver owns only stable state, without
changing reduction order, scalar faults, or consumed inputs. Empty reductions
and singleton `fold1` bypass this transition as they bypass the reducer itself.

A reduction whose accumulator is itself a list steps through pervasion. After
its first step, a fold owns each intermediate accumulator and hands that
ownership to the step's cursor rather than lending it. The cursor then owns the
value on every outcome: an admitted root leaf may be claimed as the step's
output buffer, and an unclaimed root is retired with the cursor. Only the root
operand is offered; a descended element belongs to its spine. Borrowed seeds and
retained scan outputs are only lent.

### Scalar semantics remain the oracle

Typed loops implement the same conversions, overflow rules, fault indices,
float bit behavior, equality, and output representation as scalar evaluation.
They decide output width before the first write or retain enough evidence to
report the same first fault. Ordered folds and stable comparisons preserve
their semantic order in typed storage.

Flat inputs are borrowed through retaining `LeafReader` capabilities, or, in a
kernel run by `support.Kernel`, read as `heap.leafElements` views under the
references the executor holds: the caller's while the kernel runs inline, the
driver's own once it continues past its turn. Outputs are built through
single-publication `LeafWriter`s or through a claimed unique input whose
element width is compatible. Mutable access and its ownership proof arrive
together as one capability.

`support.Kernel` is the one place that decides whether a typed kernel runs
inline or as a driver. A kernel defines what one range computes; the executor
charges it, holds its operands, abandons its output on a fault, and publishes
it, so the decision and its bookkeeping are written once. A search declares
`done` and stops at its answer; a kernel whose work depends on an earlier
pass, such as `where`'s fill after its count or `grade`'s merge passes,
declares `next` and runs in phases, each its own position space. Inside pervasion a
kernel that cannot finish in its turn is boxed behind a small type-erased
driver in the cursor's frame. Only the operation's own root operand may become
the output there: an element held only by its spine would pass the
uniqueness claim, and reusing it would take the spine's buffer.

Faulted blocks replay through shared scalar semantics before any block output
is published. Replay reads retained input capabilities in logical order; a
reused buffer's owned root preserves its original representation until final
publication, even when the result changes numeric kind at the same byte width.
Sharing this cold path does not add work outside the already charged block.
A fresh `LeafWriter` buffer aliases no input and is unread until `finish`, so a
vector block may be computed in it before its faults are known. A claimed input
buffer is written over its own operands: each position is stored only after its
operands are read and, for a checked operation, after its vector is known clean,
so the replay begins at the first faulting vector, whose operands are intact.
Nothing else can observe a claimed input, which was solely owned and is only
released when its operation fails.

A vector block's fault mask is exactly the scalar fault set, tested once per
block, so a replay always finds the fault it is sent for. Float arithmetic can
keep it exact cheaply because its only fault is a NaN result.

Scalar broadcasting reads a repeated operand in stride-zero style, avoiding an
array of copies. SIMD is permitted only behind a closed policy whose scalar
prologue, vector blocks, tail, and fault reporting preserve the same contract.

### Idiom recognition is guarded, source-preserving fusion

Some compact quotations express a useful bulk operation but would otherwise
decompose it back into many interpreter steps. `idioms.zig` matches a small
closed table of quotation shapes against quotations offered at selected
combinator boundaries and against the words that follow a phrase-heading
builtin.

Recognition applies only to user code. No definition's body is a pattern: an
operation whose fused path would cover every input it accepts is a builtin, so
a reflected source definition is always the code that runs. Recognition
therefore never stands in for a definition's frame, and a fault inside a
recognized application is reported at the user's own word.

Recognition is guarded by binding identity. Every named token in the pattern
must denote, from where it was written, the builtin the entry expects from
the core or standard-library modules.
Shadowing, escaped code from another module, wrong literal shape, or any other
mismatch selects the combinator's generic path. A quotation is checked when it
is offered, against the definitions current then, since user scopes can
change. An iteration over a finite collection remembers what recognition made
of a phrase its quotation offered, and that answer, like every other a fiber
keeps, is good for one value of the publication counter.

Every site uses one matcher over one table. Recognition always happens when a
frozen word executes, whether the code around it was written inline, passed to
a combinator, built by `cons`, or held in a definition, so a phrase cannot
be recognized in one of those places and missed in another.

A builtin can head a phrase continued by the words after it in the same code:
`list [rows columns] reshape sum` folds the columns of the list's one buffer
instead of building the rows `sum` would fold, and `x (q) cons apply` or
`x (q) cons dip` runs `q` with `x` on the stack, as calling `(x q...)` would,
without building that quotation. This holds for every head because `cons`
stores its head as data: a symbol enters as a quoted occurrence, which the
built quotation would push. Every kernel family binds its
words through one comptime wrapper derived from the table: a word that heads
phrases asks, as its primitive starts, whether the words after it continue
one, as a combinator offers its quotation; every other word keeps its
primitive unchanged and pays nothing. A phrase entry is the only change a new
phrase needs, and a head that is not a kernel word fails to compile. A
primitive reached other than as the word being dispatched declines. The following words
are checked when the phrase runs, against the current definitions, so a user
definition of `sum` takes effect for the phrase and it then runs as written. The
phrase consumes those words instead of dispatching them, so it asks their
cells as dispatch would, and a phrase on every iteration costs one cell read
per word. A word reached other than
from a source position, a phrase split across a definition, or a shape the fold
cannot take runs the words as written. A fault inside the phrase is reported
as the last following word's own.

Numeric arithmetic has one compiled form, the scalar program: a run of numeric
or char constants, stack words, and core numeric operations compiled to a
straight-line function over registers, executed a block at a time through the
typed kernels. It is compiled by the walk that reads a stack summary (§5),
so a program admits exactly the combinators over literals a summary reads,
`if` aside: a quotation literal one of them applies is
compiled where the combinator stands, consuming and leaving what the paging
floor would have counted, so the program holds its operations and no
application; a fault inside one reports the quotation it was written in.
Locals are registers under other names. A source word has no place in a
program: nothing a fault could report would keep its body alive. Every numeric word reads a char as its codepoint, so a char
input or constant is an int to the program; a char the program passes through
unread remains a char. A quotation offered to `each`, `zip-with`, `fold`, `fold1`, or
`scan` compiles whole, over the inputs the combinator seeds, and is observed as
the quotation applied per element: an element's first fault is met before the
next element starts. Only an offered quotation compiles. Arithmetic written
in straight-line code runs its words one at a time, because finding a run
there means inspecting the following words on every dispatch, which costs
more than one pass over the operands saves. A register that varies along
the list has the class its operation gives outside a program, so a mask stays
one byte per position and a program's result has the representation its words
would have produced one at a time. A register that does not vary is an int or
a real.

A `(constant match?)` quotation offered to `stencil` writes the mask of
windows that match the constant without building the windows. It applies
only where every window can be decided flat, element against element with no
structure to walk, and where `stencil` would apply the quotation at least
once; any other list, width, or constant keeps the generic route.

The `(len) each` list idiom reads stored child lengths into a typed result
under the normal work budget; dictionary inputs retain generic `each`
semantics, and invalid elements retain the source word's failure site.
A binary numeric word offered alone to `fold`, `fold1`, or `scan` over an int
seed and int or byte lanes, boolean words included, runs as one typed
sequential loop. It gives the results and first fault of the scalar authority;
any other shape runs the generic route. A scan of a word whose result is 0
or 1 is a mask and is stored as one. Recognized `fold1` reductions retain the original input and
start after its first element; they never materialize a tail. An empty fold
preserves its seed and a singleton `fold1` preserves its sole value without
invoking the reducer. A reduction over rows applies a whole row in one charged
step when the accumulator and the row are typed leaves of one class and
length and the operation keeps that class. Each element goes through the
scalar authority, so results and the first fault, with its element index, are
the per-row cursor's; a row the remaining budget cannot pay for takes the
cursor. Arbitrary quotations retain generic application semantics.
For an offered quotation the guard result lives for that application and is
discarded afterward, so redefinition receives a fresh check.

This has the role of a superinstruction—one checked phrase becomes one more
substantial host operation—but preserves the properties ecl cares about:

- every reflected source definition is the code that runs;
- which definition each word denotes is decided exactly as binding decides it;
- generated and spliced quotations need no recompilation; and
- the generic path is always available as a differential oracle.

Builtins remain appropriate for irreducible representation or host-authority
operations. Compact language logic belongs in the prelude or source modules.
Recognition fuses the small set of phrases in user code whose measured cost
justifies it; it never stands in for a source definition.

## 8. Scheduling and structured concurrency

A `Fiber` is a green execution context. A submission, the prelude, a task body,
or host-driven loading gets one. `@attempt`, `@load`, and module construction run as
boundary frames inside the fiber, so one fiber carries a stack of nested units.
A fiber's role is one tagged value: a root fiber may define, and a task fiber
may not and records the constructor that built it. No fiber can be a defining
task or a constructed root.
The scheduler may run Fibers cooperatively on the calling thread or on a fixed
worker pool; both modes use the same machine, queues, wait protocol, task tree,
and retirement domain.
Cooperative mode gives deterministic tests and allocation-failure testing
the same semantics as worker execution.
Ready work and retirement alternate when both are available. Seeded exploration
randomizes the order within pairs of turns, servicing both classes in each pair;
neither class can be passed over for more than two contested turns.

### The policy is a functional core with an imperative shell

`scheduler_core.zig` defines closed state machines for Fiber execution, waits,
registration, task scopes, evaluation admission, and the executor's choice
between ready work and retirement. Given a state and an event, it returns the
only legal decision. `scheduler.zig` owns mutexes, atomics, queues, workers,
timer infrastructure, and the effects of those decisions. `turn_core.zig` does
the same for a fiber's turn: the budget charge, whether more work may start,
whether a cancellable completion observes cancellation before handing
execution onward, and what the Fiber does after a driver steps or yields,
where every yield states whether the driver parked, waits on something outside
its own work, or is settling work that must not observe cancellation.

This split makes invalid transitions visible to exhaustive switching and keeps
locking policy out of semantic decisions. Verification also exercises the real
shell, publication ordering, and reclamation paths under workers and
sanitizers.

### Fuel and drivers define safe points

Each Fiber has dispatch fuel. Fetching a form spends fuel, and so does resuming
a finished application continuation; a long primitive spends bounded work
through its driver. At exhaustion the machine checks cancellation and yields.
A scheduler slice therefore has a bound independent of the total source or
collection size, including for a body that dispatches no form.
A fiber has one kernel budget per turn for its logical work. Every cursor takes
the budget it is lent and hands the same budget to the cursors it drives, so
nested work cannot begin an allowance of its own, and a hand-off is charged
by the cursor that does the work rather than ahead of it. Byte writes are
bounded before backend I/O by the allowance remaining after encoding, and
charge for the bytes moved. Exhausting the
budget ends the turn, including when a driver completes or delivers output;
no successor driver or evaluation runs on an exhausted allowance. An ordinary
cancellable completion settles exhaustion with a cancellation poll before
handing execution onward, even when the body to follow is empty. The next
turn begins with a fresh quantum, and the charge that exhausts it polls
cancellation. Only an owner creates a budget: the
machine for a fiber's turn, the scheduler and the port builder for their own
steps, and a blocking helper, for work no fiber owns, over an input its caller
bounds.

A driver distinguishes progress from waiting. An unfinished step keeps the turn
while the budget lasts; a driver that must wait for another fiber, the host, or
a slot's turn ends it. Bounded host I/O transfers explicitly end the turn even
without parking; compute progress and host yields are distinct driver results.
A cursor of many small steps therefore costs one turn rather than one per
step, and a wait never spends the budget polling. A slice reports the two
endings apart: an exhausted fiber is still runnable, so the root starts its next
turn without offering its host thread, while a root that stopped to wait,
settle, or relieve backpressure yields the thread, unless its own retirement
turn left work, which is then the progress it waits for. Root fairness comes from
releasing and re-acquiring admission each turn, not from the host yield. The
machine observes cancellation before each driver step, so the rule is not a
driver's to restate; a driver whose step must run regardless, or must act
before observing it, declares that it owns the observation. Work
that must finish regardless of cancellation, such as a failure unwind or a
completion's cleanup or retirement and output delivery after state publication,
draws on the budget but always ends the turn when it is spent rather than
continuing through a charge that could observe cancellation.
Failure entry detaches any installed native driver before unwinding frames.
A suspended driver owns the stack handoff it needs. It cannot keep a mutable
slice of the operand stack while another continuation runs, and a park request
defines who owns its payload until delivery, cancellation, or teardown.

### Tasks form a lifetime tree

Spawned tasks register atomically under a `TaskScope`. A scope cannot finish
until its descendants finish; cancellation propagates through the tree; and
closing a scope stops new children before teardown advances. This is the
structured-concurrency rule that lets a parent own the resources its children
borrow.

Scopes, fibers, and units are different granularities. A `TaskScope` exists
in exactly two places: the session root, shared by every root fiber and closed
only at exit, and each `TaskRecord`. `@attempt` and module construction are
boundary frames inside the fiber that runs them: a stack floor that failure
truncates to, taking no checkpoint and owning no task scope. `@load` opens the same
kind of boundary over a source file once it is read. Combinator applications
open no scope and no boundary. A spawn
registers under the nearest enclosing scope, so a task started inside an
`@attempt` outlives it. The constructor primitives refuse while a
module-construction boundary is open anywhere in the frame stack, so an image
never owns a task and modules stay pure code.

Task handles refer to write-once task records. Construction, active execution,
and published terminal results are distinct tagged states. The task becomes
reachable after its execution and parent membership are stable. A cancelled
ready task is prevented from dispatching, and cancellation itself performs no
allocation.

Every `TaskRecord` owns a `Mailbox`: a separately counted object created with
the cell and closed in the terminal transition, before the fiber's stack is
released. The mailbox never points back at the cell or its result, and an
`` `address `` value holds a mailbox reference and nothing else, so addresses
travel through mailboxes without closing a cycle. Handles are refused on
`task.send` by a bounded walk under the sender's work budget that enters only
generic spines and dictionaries and accepts a flat specialized list in one
step. Mailbox waits are external-readiness cells on the wait-set arbitration
below, keyed for a message or for space, with their own resume family so a
deadline resumes the receiving driver and becomes a value rather than a raised
error.

Waits use explicit wait sets for one task, any task, a join, or a deadline.
Setup publishes the wait only after all registrations are ready. Completion,
cancellation, and timeout contend through one arbitration state, so exactly one
result owns delivery and cleanup.

A parked root owns a separate completion rendezvous with exactly one observer.
Publishing its resume and returning to the observer synchronize on that
rendezvous's lock, so publication finishes before waiter storage can be reused.
Idle executor threads cannot consume its notification.
Worker-pool roots wait for completion without competing for the executor queue,
while cooperative roots continue servicing bounded work until completion.

External readiness uses the same arbitration rather than a parallel scheduler.
`external.zig` supplies nominal type-erased readiness and scope-member
handles whose callbacks state ownership on registration, failed registration,
wake loss, cancellation, and detach; a scope membership is the scheduler's own
member node, the one consuming detach authority. Ports and resources compare
owning scopes through an opaque scope identity and never refer to the scope type.
A process pipe or terminal event may wake a Fiber, but scheduler code never
imports process backend types. Detaching an
external member first unlinks it, then releases every list, token, and
cancellation-cursor reference and the member capability itself; only that
node's final release decrements the scope's child count and publishes
quiescence. Scheduler and allocator teardown therefore cannot overtake the
cleanup performed by a membership callback.

Process and network registrations share one keyed wait-list lifetime protocol.
Each registration retains its backend and wake target until consuming
cancellation. Notification delivers the wake while the registration is still
linked under the backend lock, then unlinks it; cancellation cannot release
either owner during delivery. Backend predicates and wake reasons remain local
to the resource whose state they observe.

Process pipes and sockets use the same fixed-capacity byte queue and bounded
transfer drivers. A read owns its active reader through materialization. A
write's encoding and transfer phases each own the ordered write ticket;
completion consumes it and leaves only buffer cleanup. Backend adapters map
resource failures and readiness into those shared transitions, preserving
backend-specific error data and shutdown semantics.

A native work driver that must wait carries its driver and park request in one
exhaustive continuation variant. This is the external equivalent of the task
join/work cleanup states: no side-band pointer can outlive the stack window or
be deinitialized twice when readiness races cancellation. A deadline timeout
clears any attached work driver before publishing its result.

Process cells own exhaustive constructing, running, closing, terminal, and
reaped phases, independently from a private process-group authority with
`running`, `grace`, `kill_issued`, and `retired` variants. Only its nominal
`OwnedGroup` payload contains the child handle and PGID. A transition consumes
that payload before signaling; the grace timer carries only the matching
escalation identity, and `kill_issued` and `retired` permit no further signal.
Separate bounded stdin, stdout, and stderr queues let each pipe advance
independently. A full queue pauses only its producer; a background wait
publishes one immutable `Child.Term`. POSIX children are created as
process-group leaders. The supervisor observes leader termination with
`waitid(..., WNOWAIT)`, performs the consuming TERM-to-KILL cleanup, and reaps
the leader only afterward. The waitable leader pins its PID slot, so the PGID
cannot be reused while cleanup retains it.
Descendant cleanup and abortive resource closure are distinct termination requests.
An escalation carries its nominal identity without acquiring authority to discard
output. Natural-exit output remains backpressured until readers drain it. The
immutable leader result becomes observable after accepted stdin settles, without
waiting for output consumers; joined resource retirement still waits for every
pipe activity. The runtime activity group owns one process-cell pin across startup,
all joined jobs, and synchronous cancellation setup. Callback return retires
borrowed activity; backends never receive a separately releasable lease.
Root retirement closes activity admission and carries the completed outcome
until the last activity drains. The runtime then publishes reaped state and
returns live capacity under the cell lock, releases its execution pin, and
detaches scope membership. Startup rollback follows the same transition, so
an outstanding cancellation callback delays capacity return even when no root
thread started. Observing reaped state ends the native process resource’s
execution lifetime. Reaping the group leader therefore
cannot suppress group cleanup or publish scope quiescence while cleanup still
owns process-group authority. Stdin independently transitions
through `open`, `closing`, `closed_cleanly`, or `broken`; `proc.run` cannot
publish success until it observes a terminal stdin state, so a late background
EPIPE remains observable even after all input entered the bounded queue.
The ECL `proc.run` composition uses separate tasks for input, each output
stream, and a registered wait exchange. It observes task completion in arrival
order, so a failed collector or pipe operation cannot be hidden behind a
blocked sibling. A containing task owns the resource, and task cancellation
joins that ownership before the caller sees a deadline or transport failure.
Capture retains bounded chunks and materializes the final byte lists through
ordinary resumable list operations. Deadlines use the scheduler's shared
clock and task wait arbitration.

Every `proc.write` call acquires its nominal write ticket when the call reaches
the primitive, before resumable byte validation and encoding. A driver owns
exactly that ticket until completion or abandonment, so later calls cannot
overtake an earlier call while it yields. An optional process deadline stores
presence separately from its duration: absence is unlimited, while a present
zero duration expires immediately.

The `host` builtin is classified with host-backed standard-library primitives.
Startup-directory observation borrows immutable storage from the Session's
metadata snapshot; it cannot mint launch authority. Executable-path observation
uses the host I/O interface and a fixed path buffer. A self-owned, address-stable
driver retains either borrow while bounded UTF-8 materialization is pending,
and retires partial output through the ordinary scheduler release domain.

### Filesystem operations use direct bounded drivers

Filesystem words dispatch directly to runtime drivers. Input encoding, path
validation, traversal, transfer, result construction, and retirement carry
resumable state under the ordinary scheduler allowance. Scalar metadata does
not pass through ECL wrapper calls or native message builders. Persistent
filesystem resources use the shared port lifecycle and create no controller
threads. Native socket and process implementations keep their SDK execution.

The confined resolver opens or inspects one path component relative to retained
handles with no-follow semantics. Symlink expansion charges its path budget
before copying bounded chunks; parent traversal cannot pop the root. Linux and
macOS share traversal, with platform-specific atomic no-clobber and exchange
rename primitives. An unavailable primitive fails instead of falling back to
check-then-overwrite publication.

Transfers copy at most 64 KiB per step. Enumeration batches contain at most 256
entries and 64 KiB of names; collection and ordering use bounded runtime
cursors. Error construction discards partial private outputs before publishing
the stable reason vocabulary with public operation and original root/path context.

Writers own private sibling files. Aborting removes unpublished contents;
commit seals admission and publishes atomically after flushing completed data.
The stream quota counts all chunks. Whole-value writes retain their original
transfer limit independently of the streaming limit. Resolver retirement closes
one descriptor per step and releases operation admission last.

Recursive creation reinspects missing parents after creation. Recursive removal
uses a descriptor-relative, allocation-free flattening cursor, performing one
entry operation per step. Cancellation preserves confinement but does not roll
back removals. Private staging rollback uses the same bounded cleanup protocol,
including when construction never publishes a resource.

### Network resources use registered controllers

Session construction validates network resource limits and creates a network
owner. Requested addresses are parsed and normalized before binding. The owner
derives allocation and retirement from the Session host and outlives retained
resource identities. Workers receive its opaque access capability. Resource
initialization, accept, and socket I/O execute through host-owned controllers.

The common resource service owns controller lanes, scope membership,
cancellation, and joined cleanup. Its network adapter owns typed listener or
connection state. Listener initialization binds the socket and starts its
acceptor before the initialized resource becomes visible. The private prepared
state owns rollback; the accepting state owns the socket, wake descriptors,
and registry entry together. Closing wakes the acceptor and retains that
bundle until controller return. Retirement first detaches the acceptor under
the listener lock, then destroys its storage outside that lock. Terminal publication follows descriptor
closure and quota return, so joined cleanup permits rebinding. An acceptor
failure closes its resource instead of silently restarting it.

Both task scopes and resource-dependent activity groups publish initial
membership and ownership atomically, with storage prepared before locking.
The backend's activity belongs to the service's group. Transferring the service
changes scope ownership without detaching that activity or its cleanup duty.
The service joins the group before cleanup becomes observable. An initialization
failure before group attachment still closes and joins the private backend.

An accept exchange occupies its FIFO lane through cancellation acknowledgement
and controller return. Address operations progress on a separate lane. The
acceptor consumes the kernel backlog only for an outstanding slot with
connection capacity available. Prepared slot storage is allocated outside the
listener lock; linking and admission under the lock do not allocate. A slot's
exhaustive state owns candidate storage through waiting, failure, or closure,
an accepted socket and its reservation, or no payload after consumption. Slot
removal moves that payload out under the lock and reclaims it after unlocking. A waiting
slot consumes no connection capacity. Failed and cancelled handoffs dispose
of their own payload exactly once.

An accepted socket carries its close authority, quota reservation, and immutable
local and peer addresses together. The accept exchange moves it into a new
common resource with no listener dependency. The new service initializes the
connection backend in its own activity group. Until result publication, the
exchange's provisional group owns that resource. `port.result` atomically
publishes it into the receiving scope; failed publication leaves provisional
ownership intact. Closing the listener cannot close a claimed independent
connection or consume a completed exchange's result.

Connection state distinguishes prepared, running, stopping, and terminal
execution. Its controller owns a nonblocking socket, a wake pipe, and bounded
receive and send rings. Producers and readers use readiness capabilities and
hold no worker while parked. One reader may wait per input endpoint. Writer
permits carry FIFO turns, including through resumable byte validation; each
call remains contiguous. Finishing output rejects new writers while preserving
admitted turns and queued bytes, and sends directional EOF only after they
drain. Peer EOF leaves buffered input readable and the reverse direction open.

Graceful shutdown refuses new writes, drains accepted output, and then shuts
the socket down. Abortive closure discards queued output and interrupts polling
through the wake pipe. A transport failure records one terminal reason and
wakes observers; buffered input precedes that failure. Socket retirement closes
descriptors and releases connection capacity only once, independently of the
remaining identity references. No worker holds a descriptor outside this owner.

The acceptor registry lends only live wake pipes. It removes a record before
closing those descriptors. Returning connection capacity wakes quota-blocked
acceptors without taking their listener mutexes. The registry mutex is a leaf
in the lock order; no listener or connection mutex is acquired beneath it.
Session teardown joins resource scopes and settles retained values before
retiring the network SDK instance and its common native executor.

### Absolute deadlines govern timer races

Timeouts capture an absolute deadline before lazy timer startup. Every
competitor revalidates against that deadline before committing a winner. An
already expired or already terminal wait completes from its entry state and
leaves timer infrastructure dormant.

The timer thread and indexed heap are created lazily. Blocking host I/O runs on
workers, making pool capacity the explicit bound around an OS call.

Timer state holds `Deadline` values, never raw timestamps. The only
constructor is `MonotonicClock.deadlineAfter`, a checked factory that refuses
an instant the clock can never report — past the i96 nanoseconds of a host
timestamp, past i64 milliseconds for the manual clock — so an unreachable
deadline cannot enter the heap. A `TimerNode` carries its deadline only inside
its `linked` membership; a detached node has no instant to misread. Both
timed primitives ask the scheduler to check the deadline before parking and
raise `` `overflow `` from the word itself; the registration path repeats the
check and, should the clock cross the boundary in between, selects the
`overflow` wake reason.

`clock.sleep` is the same wait with nothing to wait for but the clock. It is
its own `ParkRequest` variant and `WaitKind`, owns no task value, registers no
task record, and reaches the timer arm of `WaitSet.advanceSetup` through the
ordinary states. Park results are typed by operation: `ParkResume` has one
family per request kind — `task_wait`, `sleep`, `external`, plus the root-only
`scope_closed` — and `WaitSet.materializeResume` switches first on the wait
kind and then on the wake reason, so a sleep can only produce a `SleepResume`
(elapsed, cancelled, io, overflow, out_of_memory) and a task wait can
only produce a `TaskWaitResume`. The machine's resume switch is exhaustive per
family, which is what lets a cancelled sleep say it was sleeping and a
cancelled readiness wait say it was awaiting host readiness rather than
borrowing the task-wait wording. Cancellation, `Io`, and allocation failure
flow through the identical arbitration, and delivery retires the timer entry
through the same `removeTimer` before the owner is woken. A zero duration is
already expired when the deadline is captured, so the fiber parks and is
re-enqueued without the timer thread.

Every clock read inside the scheduler goes through `WorkerScheduler.now`.
Under a `manual` clock the timer thread never waits with a host deadline: it
blocks on its wake event, which `advanceManualClock` sets after storing the new
reading, and re-reads the clock after every wake, so an advance that lands
before the event is reset is seen by the following heap check and one that
lands after is seen through the event. Shutdown is unchanged: root-scope close
cancels sleeping tasks, their waits retire their timer entries, and the heap is
destroyed only after the timer thread has joined.

### Scheduling is nondeterministic; joins define deterministic observations

Workers may execute ready Fibers in any order. Determinism is restored where
the language specifies an order: join materialization, indexed `any` results,
and collection assembly. A cooperative executor can choose its ready order
from a seed, so that a result which should not depend on scheduling can be
checked against many orders. Random kernels use explicit key/counter addressing so
parallel scheduling does not silently change a deterministic stream; host
entropy is a separately authorized boundary.

The executor shares service among task dispatch, wait delivery, cancellation,
and retirement. No class may monopolize a worker indefinitely, and the root
blocking turn settles retirement even when the worker pool has not started or
is otherwise idle.

## 9. Publication and reclamation

Environments, bindings, module directories, generations, task results, and
stateful module stacks all publish information read concurrently. They use one
common pattern:

1. build and validate an unreachable candidate;
2. acquire the narrow writer or publication lock;
3. verify the expected current state;
4. publish initialized metadata and the reachable pointer in O(1);
5. detach the old version;
6. unlock; and
7. enqueue typed bounded retirement.

Locks protect validation and the commit. Allocation, user-code execution,
recursive destruction, and calls into the shared reclamation domain happen
outside those locks.

### Readers own evidence of liveness

Readers pair every immutable pointer with evidence that its allocation remains
alive:

- a captured view, for what is read from its snapshot across turns, including
  a module generation and its directory;
- a running turn, for what the turn read from a directory or a word's cell;
- an evaluation's hold on its definition; or
- a source slice that retains its backing allocation.

A running turn is itself a reader of the registry's directories. A fiber
announces one reader when its turn begins and withdraws it on every exit, and
holds none while parked or queued. Nothing superseded during a turn is
reclaimed before the turn ends, so what the turn read from a directory needs
no further evidence within it. A cell extends that to a pointer read with no
view at all: a cell is emptied before the directory owning its answer is
superseded, in the same critical section or ahead of it, and the store
and the read are sequentially consistent like the publisher's own, so a turn
either reads what the store left or is counted by the flip that would reclaim
what it read.

Directory readers are counted by epoch, so reclamation never needs an instant
with no reader. The publisher has two epochs, one current, and a reader counts
itself under the epoch it finds current. A writer, and any reader that empties
its epoch, may flip the epoch under the writer lock when the other epoch has
no reader. A directory superseded while an epoch was current is reclaimed only
after a flip away from that epoch and a flip back, and one of those two flips
waits for every reader that could have loaded it. Reclamation thus lags a
supersession by at most two flips, each bounded by the turns running when it
happens; a held view is a reader of its epoch for as long as it is held.

Observation capabilities return metadata or cursors over a held view. They do not expose
raw homes, mutable scopes, owner factories, or an upgrade path to execution.
Upgrading, when legal, consumes a distinct owner-issued capability.

### Publication state is tagged ownership

Multi-phase handoffs use tagged unions whose variants own exactly the metadata
valid in that phase. Examples include provisional versus published module
registrations, constructing versus active versus terminal tasks, and draft
versus committed state applications.

This representation may be larger than a flag plus nullable fields. Frame and
state size ceilings move with an explanation when that space is required to
encode the invariant.

### Memory ordering belongs to each publisher

Every lock-free multi-field publication documents its happens-before relation.
Writers initialize payload and count metadata before publishing a reachable
head. Readers announce, acquire, and validate in the order paired with
replacement and reclamation. Each weaker ordering requires a proof for that
publisher; debug assertions serve only as secondary checks.

The RCU analogy supplies the removal/reclamation split. The local proof covers
ecl's specific combination of reference counts, reader epochs, views,
mutex-protected commits, and deferred cursors.

## 10. Standard code and native extensions

The interpreter starts with a small trusted core, then builds most vocabulary
as ordinary ecl definitions and modules.

### Prelude and standard modules retain source authority

`prelude.ecl` is embedded and evaluated during Session construction to populate
core. It runs through the ordinary frame machine in a root whose
storage is the core-building authority; core is then sealed before any
ordinary unit starts. `stdlib.zig` is a compile-time manifest of embedded
source and host-backed modules. Embedded modules win before filesystem search,
so a stray file cannot silently replace shipped code, and their names are
reserved like `core`: only embedded loading registers them, so user code
cannot replace one. That exemption belongs to embedded
code, not to its dynamic extent: a quotation a stdlib word applies runs with
ordinary provenance. A qualified stdlib name therefore
resolves to the same module from every scope, which is what lets prelude and
stdlib bodies call one another without depending on their caller.

The placement rule is:

- use source for compact language logic;
- use a builtin when the operation requires representation access or host
  authority ecl cannot express, or when a fused path would serve every input
  the word accepts; and
- use guarded idiom recognition for user quotations a combinator applies,
  where measured bulk performance needs a fused path and the generic path
  remains for every other quotation.

Hosted modules combine source definitions with narrowly registered builtins.
Their manifest, documentation, effects, provenance, and module requirements
are validated before publication. Core and hosted builtin words use one
complete declaration carrying implementation, spelling, effect, and
documentation. Installation validates that declaration and publishes its
metadata directly; primitive families own their declarations, and kernel
spellings remain owned by their closed operation enums. The source audit
checks semantic spelling conventions across all classified production sources;
documentation completeness and effect syntax are compile-time requirements,
for a builtin module's own documentation as for each of its words.
Validated static descriptors carry those declarations into a shared runtime
installation path, which retains declaration order and the same ownership and
failure cleanup contract. One slot grammar validates every effect: the
compile-time check of builtin effect text and the runtime check of definition
annotations and native descriptors drive the same per-level rules. A nested
quotation effect is a single element of its enclosing effect, so the top-level
separator index alone fixes a word's arity and nested effects never reach the
boundary check.

Port operation declarations bind documentation, typed handlers, lanes, and
supported exchange endpoints together. Built-in and extension bridges derive
selectors from the same ABI-independent declaration types. Registered lane
metadata is authoritative; controller invocation does not select a second lane.
Both bridges dispatch the handlers carried by those declarations. Extension
modules generate their selector bindings from the registered declarations;
public names may differ from local endpoint names without coordinating IDs.
Named endpoint references generate private masks before publication, rejecting
resource-owned or repeated endpoints in an operation's exchange set.
Controller endpoint borrows fix their issuing kind, owner, transport, and
direction at acquisition and expire at controller return. Their opaque types
expose only the matching directional operations. Transport outcomes distinguish
EOF, cancellation, and failure; buffered accepted data precedes failure.
A complete controller byte write holds one shared FIFO writer admission across
bounded chunks. A transport-owned wake epoch closes the gap between a pending
write and its blocking wait, including cancellation and predecessor completion.
Structured construction uses one bounded controller driver for typed backends
and the extension bridge. Sending, returning a result, and creating a child
complete their prerequisite validation within that driver. The ABI carries
semantic construction requests, not interpreter or builder advancement states;
cancellation is checked between construction quanta before publication.
Construction requires opaque invocation authority minted by the controller lane. Each public mutation settles its bounded internal work before returning;
worker code cannot construct this controller facade or obtain its advancement
state.

Each Session I/O service owns its registered library instance and a complete
I/O backend.
A module candidate publishes sealed capabilities as literal word
bodies and pins its instance until publication or abandonment. Capability
values retain that identity independently of service cleanup. Factory and selector
facades share their sealed registration storage; the registration owns the instance
pin and descriptor index without a separately allocated dispatch wrapper. Module registration
binds the Session I/O backend inside the adapter, so module loading does not
select a resource backend. Retained issuer metadata has no backend discriminator.
Factories register through one opaque opening
interface: bounded configuration validation precedes admission, resumable
openings own partial work, and resource initialization precedes stack publication.
A capacity rejection may invoke a descriptor-owned bounded diagnostic lifecycle
without reserving another resource or controller. Its typed opening owns the
request, native state, diagnostic continuation, instance pin, and retirement
record before publication. Reporting joins that private state; cancellation
transfers it to bounded reclamation while retaining the same instance lifetime.
A rejected opening has no resource-creation, endpoint, or commit authority.
The opening borrows its factory and validated request until retirement. It derives
its scheduler from the calling scope and never receives an interpreter callback.
Bounded diagnostic details retain their values before the request retires. Factory
failures, resource initialization, and exchange results use the same diagnostic
observation representation. Rejected openings own their diagnostic state directly.
Resource initialization and exchange results own immutable capability-free
error dictionaries through final release, independently of backend cleanup or
ordinary result discard. Terminal observations borrow that storage under their
issuer lifetime; interpreter failures retain the bounded entries before releasing
the observing driver. Commit freezes both result and diagnostic publication.
A stream failure is distinct from resource closure: a declared activity may fail
all resource transports while the backend retains admission to report its terminal
state. Output buffers and terminal EOF retain their existing observation order.
Activity supervision may finish input admission or stop output production without
acquiring data authority. Finishing joins admitted writer turns; stopping ends
those turns immediately while retaining the accepted prefix and terminal facts.
Cooperative initialization owns its construction continuation until completion
or joined cancellation, including every partial validation and diagnostic value.
Controller, cooperative, and rejected-opening construction share value-request
decoding while retaining separate publication authority and execution progression.

The bundled `proc.core` descriptor uses the public native SDK instance lifecycle
for immutable process configuration and admission. Process resource metadata
pins its issuing instance through final reclamation.
Connection metadata carries the same issuer lifetime. Its outgoing transport
distinguishes open, finishing, and EOF: finish closes admission, existing writer
permits preserve their turns, and the controller ends that direction after both
the writer lane and byte ring empty. Incoming progress is independent.
An endpoint projects a declared direction only after validating that instance
and the resource kind. Its retained resource pin grants no scope ownership.
Endpoint adapters register through one semantic interface for built-in and
third-party resources. Registration binds typed adapter callbacks behind an
opaque endpoint selector and one directional endpoint capability. The common
endpoint boundary has no backend-family discriminator: it consumes byte
progress, bounded capacity, readiness, and runtime message queues. ABI
translation belongs to the native adapter. Common byte drivers own validation
and transfer continuations; transports own shared reader exclusion, writer
admission, and FIFO ordering. A write permit pins its transport independently
and consumes both its turn and prepared interface storage on finish or
cancellation. Adapter references are consumed only after successful capability
publication, so failed registration leaves cleanup with the caller.

Resources use the same registered lifecycle interface for every adapter.
The core dispatches close, graceful shutdown, cleanup readiness, and ownership
transfer without inspecting backend types. Registration derives allocation
authority from the resource owner and seals a nominal adapter identity for
adapter-side projection. A resource explicitly grants either direct ownership
or provisional publication support. Atomic handoff consumes only the latter
capability's ownership projection; it has no knowledge of native libraries or
built-in resource layouts. Publication snapshots retain the common resource
handle as well as its adapter reference, so releasing the last language value
cannot invalidate an in-flight handoff.

Registered operation selectors validate their issuing resource before request
validation, then return an admitted exchange or admission readiness through
the same interface for every adapter. Exchange capabilities seal their
adapter identity, own one execution reference, and expose only cancellation,
cleanup, and completion interests. Result observation and claiming go directly
through the common result owner. Neither operation admission nor exchange
observation dispatches on a backend family or uses backend readiness codes.

Maintained applications own their policy and enter through ordinary ECL
execution searching their installation directory. Package locks, installed
packages, and source selection are application data. The core inert
record decoder is shared only by general metadata schemas.

The Git extension owns its native allocations, scratch repository, and joined
cleanup through the public port lifecycle. Libgit2 global options are serialized;
requests never modify the interpreter's environment or working directory.
Cooperative cancellation, finite network waits, and accounting bounds do not
provide process isolation or a hard termination deadline. Large archives travel
through byte endpoints; structured results carry the resolved commit.

`http.server` shows the shape of a protocol module in source over host ports:
one effect boundary, a single private word that validates and encodes a whole
response before writing it, which the source audit holds to that one call
site. Malformed response values stay ordinary data; malformed wire output is
unreachable.

`fs` uses Session-owned filesystem authority and direct runtime drivers for
bounded operations and joined resource cleanup. Tar extraction shares those
filesystem facilities. `net` and `proc` are ECL modules over registered factory,
operation, and endpoint capabilities. The bundled network descriptor uses the
public native ABI and owns its immutable limits, socket state, and admission
counts in a Session-local SDK
instance. Listener and connection kinds have separate lifetimes: accepted
connections retain their instance independently of the listener. Declared byte
activities drain accepted output and join before socket disposal. No Session
network owner or interpreter-facing socket adapter exists. The bundled process
descriptor likewise owns its native child, pipe, and supervision state through
the SDK instance and common resource lifecycle.
The process `run` composition owns a child scope, drains both outputs alongside
input and completion tasks, applies bounded capture and an optional task deadline,
and joins that scope before returning or raising an error.

### The native ABI is narrow and transactional

Distribution extensions participate in the exhaustive production-source audit.
Each classified source is embedded from its classified path, so diagnostics and
rule enforcement cannot diverge through independently maintained source lists.
Their build graph supplies only the public SDK, compiler target metadata, and
native dependencies; the
import audit rejects interpreter imports. The Git snapshot extension runs as an
ordinary registered port. Its controller invocation owns the complete native
object graph and private scratch repository through joined teardown. One
library admission lock covers libgit2 initialization, global configuration and
allocator selection, fetch, export, and destruction. Cancellation is checked
while waiting for admission and throughout cooperative backend work; it never
releases ownership before the controller has joined. Backend allocation budgets
and deadlines do not establish process isolation or hard termination bounds.

A native artifact describes one module. The loader validates its descriptor,
module name, exported definitions, effects, documentation, callbacks, and
requested capabilities before constructing its immutable definitions. A
native library remains loaded for the Session lifetime; there is no native hot
reload.

Each loaded descriptor may own typed extension state. Initialization advances
through bounded loader slices before any binding becomes visible. Its image
and native memory authority are reserved before initialization begins; failed
or cancelled construction transfers that same ownership to retirement. Final
instance retirement follows all invocation, resource, controller-join, and
registered-capability pins. State retirement uses the common bounded retirement
domain, including for instances that never published a binding; it admits no new
native allocations. The host joins that work before unloading the image.

Host configuration is copied and sorted during Session construction. Instance
initialization finds a module's configuration by name in that immutable index,
with bounded binary lookup; it selects no image, which the ordinary loader
finds.

A suspendable native call owns two pieces of state across its yields: a fixed,
pointer-free continuation record, and variable-length scratch bytes drawn from
its instance's native memory. Both belong to the call's transaction, which
holds an instance pin for its whole life and releases the scratch before that
pin however the call ends, so the instance's accounting outlives every
allocation charged to it. Extension code sees only the bytes for one turn and
keeps offsets, never addresses, in its continuation.

Host registration policy is copied and sorted during Session construction.
Name resolution and instance publication use the same immutable index, with
bounded binary lookup. A registered static descriptor enters the ordinary loader
and owns the same instance lifecycle as a dynamic image.

Host configuration is bound to a loaded instance by the module's name. An extension sees only its immutable
configuration bytes and its own native storage authority; no extension-facing
lookup accepts a module name. Resource-open arguments cannot replace this
configuration. Native storage accounting is serialized by its issuing instance.
An explicit instance resource policy owns independent capacity and controller
storage; instances without a policy retain the shared native-extension budget.
Both policies use the same resource lifecycle and return capacity after joining.
A private resource owner derives its execution mode from its validated descriptor.
Cooperative-only owners carry no controller executor or controller job reservation;
only they may admit resources without a numeric resource ceiling. Controller-capable
owners reserve a finite executor budget before publication. These alternatives
share the same admission gate, ownership transfers, and joined retirement.
Instance budgets inherit the Session's admission gate, so shutdown also closes
child creation. The shared gate outlives every instance resource owner.
Endpoint capacity policy belongs to the initializing instance state. The host
validates each override against that descriptor's resource byte endpoints and
its issuing owner's ceiling. Completion consumes the initializing state and seals
the policy before resource publication; failed initialization retires the same
policy storage. Resource transport construction derives capacity from this owner,
so independent Session policies cannot alter each other or resize live streams.

The exact wire ABI is the callback's sole interpreter surface. It contains:

- read-only value and nested-path views;
- an output builder constrained by the declared stack effect;
- a host table containing only requested capabilities; and
- a typed rescheduling result for work that continues beyond one leaf call.

Port views carry only their value kind. Forwarding retains the opaque heap
identity in the invocation's candidate table, including for a bounded path
inside an aggregate; it grants no backend access or scope ownership authority.
Nested reads and forwarding share one metered path resolver. Candidates remain
invocation-local, while aggregate builders own values retained across yields.
Tasks and modules remain unavailable as native value views.

Heap port capabilities distinguish factories, operation selectors, endpoint
selectors, resources, exchanges, and endpoints. The role is part of the opaque
heap representation and is checked together with backend identity before payload
projection. Only resource and exchange roles carry scope-transfer authority;
borrowed roles retain permitted use and issuer lifetime without acquiring an
independent scope membership. Their constructors cannot supply transfer hooks.
All resource producers use the owning resource constructor.

The structured-message validation boundary retains an immutable root while a
resumable traversal checks each occurrence. Its opaque handle exposes a value
only after the complete traversal succeeds. Words, tasks, and modules are
rejected recursively; nodes, portable scalar/text bytes, and capability
attachments have independent budgets. Repeated references are charged at every
occurrence, so shared aggregate storage cannot bypass transport limits. Failed
validation is terminal, and retirement enqueues both the root and traversal
storage without walking the input synchronously. Validation grants no scope
publication or ownership-transfer authority. Initial requests, messages, and
terminal results all cross this boundary before delivery.

Native port definitions are copied and validated with the module descriptor.
An operation selector owns a validated, immutable set of choices with one entry
per resource kind. Each choice binds its operation, lane, endpoint permissions,
and finalization mode together. Admission selects only a resource from that same
instance and passes the complete choice to the common lifecycle; it cannot combine
metadata from different kinds. Descriptor retirement owns the copied choice set.

Their identity is the pinned module instance and validated definition index;
names are descriptive metadata. Typed SDK adapters expose backend state only
to controller callbacks. Validated definitions distinguish callable words from
registered factories and selectors. Capability bindings are single-value
quotations in the immutable module image; each capability independently pins
its issuing instance. Repeated lookup shares that identity. Selectors carry
validated resource kinds, fixed operation lanes, and endpoint permissions;
registration rejects duplicate endpoint identities and undeclared permissions
before publishing any binding.

Resource lifecycle dispatch uses an opaque registered semantic interface
(port_resource.zig). A borrowed lifecycle capability requires a retained port
identity throughout its use. Each adapter reports joined cleanup through the
common controller service.
Connection cleanup readiness is distinct from send-ring drainage: returning the
last accepted byte to the kernel does not prove the socket controller has joined.
Common close and shutdown drivers park on cleanup readiness for every backend.

HTTP exchanges share controller groups, external scope membership, terminal
failures, and byte transport with ports, without creating language port values or
participating in capability transfer. The Session's opaque HTTP service owns
configuration, admission, and execution authority; inherited runtime context
carries submission access. Each admitted request progresses from preparation to
owned active input, joined response, and consumed response. Execution and Fiber
materialization transfer one response representation whose bounded retirement
also owns request storage; failure and success use the same cleanup contract. One host controller
exclusively owns the cancellable I/O future. Scheduler cancellation only changes
state and signals that controller and transport; workers never await or cancel
futures. Joined publication follows both I/O completion and controller join.
Request admission survives all borrowers and bounded response retirement, and
Session teardown joins scope members before destroying the service, TLS inputs,
or reclamation root. The source audit classifies this service with controller
infrastructure and excludes I/O future construction from work-driver steps.

An HTTP invocation captures one absolute scheduler deadline before preparation.
Runnable work and success publication recheck it. Deadline-bearing external
waits install the same timer arbitration before registering readiness, including
already-ready sources; progress never establishes a new deadline. Untimed
external waits retain their existing behavior. Network execution receives owned
bytes and immutable service inputs. Encoded bytes are counted before decompression
and decoded bytes afterward, including redirect bodies; an accounting allocator
bounds backend scratch separately from allocation failure. The Fiber drains
bounded transport during execution into fixed chunks and performs one polled,
exact-size materialization. HTTP retains its own header normalization and ordinary
dictionary/text/byte-list construction, with no port-message node limits.

Registered byte endpoints use a shared bounded transport (port_bytes.zig).
An exchange owns its pipes; each attenuated endpoint retains the exchange and
exposes only its declared direction. A sealed descriptor index resolves endpoint
permissions without scanning a module during admission. Pipe construction
precedes admission, so allocation failure cannot publish a partial transport.
Scheduler-facing pipes and blocking controller authority are distinct opaque
capabilities. The shared writer lane orders complete calls, a reader claim
excludes overlapping reads, and explicit transport phases distinguish pending
finish, stable EOF, and failure. Finish preserves admitted writer turns; failure
preserves accepted output unless cleanup is abortive. Cancellation wakes blocked
transport independently of the operation lane. Copies are bounded per turn,
and endpoint drivers use the shared resumable byte-transfer machinery.

Every byte transport uses the same monotonic stream phase for pending finish,
EOF, and failure. Accepted bytes precede its terminal fact. Once established,
EOF or failure cannot be replaced by a later resource error or cleanup. Process
outputs record terminal facts separately, so failure of another pipe cannot
rewrite an output that has finished. TCP receive EOF likewise survives closing
the resource and borrowing another endpoint.

Message endpoints use `port_messages.zig`, with bounded queues and one shared
resource byte budget. Unique delivery ownership is distinct from retained
observation. A validated envelope carries its capacity reservation through
controller receipt and forwarding, preventing an input producer from consuming
the capacity needed to forward that same message. Scheduler receivers prepare
their event and reserve stack capacity before claiming the queue's delivery;
failed preparation leaves queue ownership intact. Budget readiness has its own
mutex and generation, so returning shared capacity never locks another queue.
Terminal failure preserves accepted output; abortive cleanup detaches queued
messages and unclaimed results before retiring their graphs outside publication
locks. This breaks capability cycles through an exchange's own messages or
result. Scope membership remains until controller return and this retirement
handoff have completed.

The `port` vocabulary is an embedded ECL module over the host operations in
`port.core`. Its non-streaming call composition uses the same exchange result
claim and cleanup boundary as explicit callers. It observes the result through
an inline error boundary and closes the exchange before forwarding that outcome,
without introducing a second task-scope owner for returned resources.

Configuration and initial requests cross a bounded validation boundary before
resource creation or operation admission. A nominal validated view grants
retention of their immutable roots. Controllers receive only read-only wire
views with bounded paths, never heap handles or allocator authority. Root
retirement follows the containing resource or exchange lifetime.

Ordinary native words may forward opaque port values. Registered factories,
operations, and endpoints grant resource authority through the common API;
host-owned exchange identities carry suspended controller work independently
of ordinary native invocations.
Cancellation notification is a bounded concurrent callback; initialization,
execution, and cleanup belong to host-owned controllers. Initialization precedes
all lane execution, and cleanup follows every lane executor’s completion.

The native resource owner reserves Session capacity before attaching a provisional
cell to its scope. Initialization cannot run before the heap identity, membership,
and controller lifetime are owned. Opening publishes an initialized resource
to its caller; failed opening closes and joins provisional startup. Ordered lanes use the same FIFO ticket boundary
as network and process writers. A ticket holds its lane through cancellation
until execution acknowledges reuse and returns, or the resource closes. The
operation phase is the authority for dispatch and cancellation; no independent
active-operation pointer can disagree with it. Native
kinds' registered operation selectors declare lanes, validated against a
bounded, state-independent classifier. The
host partitions the total admission budget across lanes so a saturated lane
cannot consume another lane's progress capacity. Declared byte and message
endpoints separate scheduler execution from controller blocking. Every exchange
owns a validated structured request and only its declared endpoint transports.
Every admitted controller operation has a heap exchange identity and independent
scope membership. Retaining or forwarding an exchange preserves its identity
without changing that ownership. Forwarding shares
use, while `@give` moves ownership through the same bounded batch protocol as
resources. Abortive cleanup retains the scope membership until controller
return, including recovery acknowledgement. The lane's post-return transition
settles that membership outside both operation and resource locks. Readiness
registration observes terminal state under the same mutex as notification.
Lane admission starts in a preparation state that owns its FIFO reservation
but cannot execute. Opaque admission storage is allocated before acquiring the
publication lock; capacity rejection retains that uninitialized candidate.
Publishing the exchange handle and scope membership makes
the ticket dispatchable. Cancellation can retire an unpublished reservation,
and a late publication cannot restore it or invoke the backend.
Endpoint borrows retain a tagged resource or exchange lifetime, independently
of the original heap handle. Resource transports are prepared before startup
and survive exchange retirement. Closure wakes their blocked transport, and
the root controller discards queued capabilities before scope detachment so
self-referential resource messages cannot prevent final reclamation.
Controller transport waits borrow a monotonic cancellation latch from their
invocation. Ticket cancellation publishes that latch before notifying resource
queues and their shared budget, without changing persistent endpoint state.
Wait predicates check the latch under the same transport lock as notification;
acknowledgement and controller return still govern lane reuse.

Native controllers build messages through a host-owned construction stack.
Its fixed capacity derives from the message node limit, and its owning heap
buffer retires abandoned roots without a synchronous graph walk. Aggregate
materialization, symbol insertion, validation, and removal of consumed inputs
advance in bounded steps. A completed validator grants publication authority;
partial construction has none. Native code receives neither heap storage nor
allocator authority, and controller return retires its construction state.
Reply endpoint construction projects only a declared, admitted message input
of the current exchange. The resulting sender pins that exchange's identity
without transferring its ownership or extending its operational lifetime.
Native-to-ECL requests therefore use the same bounded message and cancellation
paths as ordinary traffic, with no interpreter re-entry authority.

Native terminal failures distinguish runtime allocation exhaustion from bounded
domain error data. Endpoint transport preserves that distinction through
buffered output and completion; cleanup retains its normal join obligations.
The common result owner carries an immutable terminal fact separately from its
available, claimed, or discarded value. Adapters publish terminal facts only
after controller return and cancellation settlement; ABI errors are translated
before reaching this owner. Completion observation remains repeatable, while
claiming consumes an available terminal value under the receiving scope and
result locks. Replacing or discarding an envelope detaches it under the result
lock and retires it after unlocking. Queue delivery and result claims share one scope-first publication transaction.
Delivery owns observation, output preparation, and claim arbitration; drivers
receive only values, readiness, EOF, or terminal transport failures. A changed
snapshot requires reacquisition. Revoked child authority instead detaches the
undeliverable envelope under the source lock and transfers its cleanup to
bounded retirement after unlocking. It can never leave that envelope available
as a retry candidate. A scope that has begun closing refuses a claim without
consuming its source. The receiving Fiber reserves stack capacity before that
transition, so allocation failure cannot consume a result without publishing it.
The driver's completion carries that reservation with its owned output; only
the machine loop commits it after driver retirement, without further allocation.

An external-child scope owns provisional resources and separately
represents permanent parent dependencies. It admits only external members and
queues the scheduler's bounded cancellation cursor; native controllers cannot
use it to re-enter ECL. Closing pins its parent until every child's final
retirement has propagated. A resource's controller joins its dependency scope
before destroying backend state, while an exchange retains its task-scope
membership until its provisional-child scope is closed.
The permanent dependency attachment owns both its scope membership and its
issuing parent identity. Controller parent-state projection validates that
attachment's module and nominal registered resource identity. Each native kind
owns a distinct identity token pinned by its module instance; names describe
kinds but cannot authorize typed state projection or child creation. Descriptor
validation rejects missing or duplicate tokens. Detaching consumes the attachment only
after child cleanup and controller join; consequently even a child's destruction
callback may use the borrowed native parent state. Independent resources carry
no parent-state authority, and scope transfer preserves the attachment.
Controller failures carry both a terminal cause and an operation or resource
disposition. A resource failure retires its failing exchange before closing
the resource and interrupting dependent children. This preserves the exchange's
accepted output and repeatable terminal observation while preventing subsequent
admission. Cleanup remains asynchronous to the reporting controller and joins
all dependent work before backend destruction.
Exchange retirement follows its own ownership state. Resource closure marks
only outstanding lane members for abort; it cannot retroactively discard a
completed exchange's result or buffered output. Terminal observation, result
claiming, and explicit exchange cleanup therefore remain independent of the
issuing resource's cleanup timing.
Closed group metadata keeps its allocation authority independently of the
scheduler facade: a final controller-retirement pin may outlive task-scope
quiescence, but cannot require scheduler access for destruction.

Validated roots carry a bounded attachment index. Results and queued messages
retain that index with their immutable root. The common resource boundary owns
their publication protocol. Only a resource registered with provisional ownership
support grants the ownership projection needed for atomic publication. Already published
resources remain shared uses when carried by a message or result.
Claims snapshot unpublished child
identities, prepare destination memberships outside locks, and revalidate under
the receiving scope, source, provisional scopes, and child locks. Scope and
child locks have stable identity ordering. A successful transition replaces
all provisional memberships together; stale snapshots grant no destination
authority. Replaced memberships and pins retire after unlocking. Published
capabilities are ordinary shared uses and acquire no new ownership on receipt.
Cancellation carries the issuing scope identity and revalidates its authority
under the resource's lifetime lock. A cursor retaining an old membership cannot
cancel a resource after ownership has moved, even before deferred unlinking.
Only owner-issued creation installs dependency membership; scope transfer cannot
reparent a resource. Heap identity release closes unpublished resources, while
controller, scope, and readiness pins release metadata without changing use.

Cooperative operation phases may continue within one executor turn. The turn
lends a consumable allowance capped by the instance callback grant and the
executor’s remaining work. Extension work and transitions between callback,
result publication, and operation retirement spend that allowance. Explicit
yield, parking, dependencies, cancellation unwind, or exhaustion ends the
turn. Each materialization advance retains its separate construction bound;
spending callback credits cannot prevent pending construction from progressing.
Publication and cleanup ownership are reserved before execution is reachable.

Graceful shutdown closes operation admission and runs one registered callback
on an independently reserved control lane. Its terminal outcome is stable.
Abortive close interrupts that callback through the same bounded cancellation
path as other backend work. The root joins both operation and control lanes
before cleanup; callback return alone never grants cleanup authority.

Closing cancels active and queued work and prevents further admission. Cancelling
only a queued operation removes that operation. Active cancellation either
closes the cell or invokes its declared recovery protocol. Recovery requires
explicit acknowledgement of reusable state; returning without it closes every
lane. Close overrides recovery and interrupts all active streams. Lane executors
are joined before controller cleanup, and the root controller is joined before
scope detachment.
The internal port executor owns typed jobs and their execution guards. Its
retirement queue accepts only completed jobs and joins each before invoking its
retirement callback; a blocked backend cannot hold up another job's retirement.
Retirement callbacks perform bounded release and never wait for other jobs.
Executor shutdown closes admission and joins the reaper after all callbacks
have returned. Reusable job records are reserved against the owner's resource
limits before cancellation can require them; submission and retirement do not
allocate after preparation. Unused records need no initialization walk. One
additional record covers the retirement callback returning live capacity.
Network polling, process supervision, stream I/O, timers, and native callbacks
all submit typed jobs to this boundary. The native byte ABI is an adapter,
not the representation of built-in operations. Only running jobs receive the
capability to run and await child lanes; worker submission authority cannot
join or destroy executors.
The resource owner joins completed controllers outside ECL workers, so scope
teardown can await cleanup without blocking a worker. Closed heap identities retain
their module pin independently of backend cleanup. Session shutdown closes creation,
settles resources and calls, and releases native images only after those lifetimes.

External resource publication uses the shared scope-attachment boundary.
Membership storage for a batch of up to sixteen resources is prepared before
publication locks are acquired. Under the receiving scope lock, one owner-issued
guard validates the source and commits every membership with the source
ownership transition. Cancellation can observe the whole batch or none of it.
Prepared allocation failure and a changed snapshot release pins outside both
scope and source locks without consuming the delivery. Terminal rejection
removes the undeliverable source instead. Provisional publication is an opaque
service-owned capability with provisional, published, and revoked states.
Revocation is terminal; its retained group pin grants reclamation lifetime only.
The transaction orders group closure against destination attachment and consumes
publication authority on success, before the former owner can cancel through
its replaced membership. An already-published identity is shared without
reattachment, including when an older snapshot's group has since closed. Its
ownership state distinguishes provisional attachment from released ownership;
a release racing initial attachment consumes the eventual membership instead of
resurrecting a closed resource. Attachment and detachment occur outside the
resource lock, while membership publication and backend startup revalidation
use that lock. The creator retains the provisional cell until publication or
backend rollback completes.

Every native child holds a parent dependency during initialization, even when
its published lifetime will be independent. A distinct initialization-only
borrow permits native storage handoff without exposing it as ECL configuration.
Successful initialization consumes that temporary membership before publishing
readiness; failed construction retains it through joined cleanup. Lifetime
borrows require a dependent child and remain valid through its retirement.
Neither scope transfer nor an independent child's publication can upgrade the
temporary borrow into a lifetime dependency.

Native input-state leases are minted only during resource initialization and
validate both the declared kind and registered instance. The borrower owns a
bounded collection of opaque leases; each lease binds its issuing cell, native
state lifetime, and joined release. Temporary initialization collections and
resource-lifetime collections retire at their respective ownership boundaries.
Issuers close lease admission with resource admission and wait for existing loans
before private cleanup or finalizer execution. Because an unpublished initializer
can only borrow already initialized resources and operations cannot add persistent
loans, resource dependencies remain acyclic. Closing an issuer does not revoke an
admitted loan; the borrower's scope and resource lifecycle drive its retirement.
Inherited native children retain an ancestor group independently from their
temporary initialization-parent membership. Successful initialization consumes
only the temporary membership; failed initialization retains both through joined
retirement. The inherited group grants lifetime and cancellation authority without
exposing ancestor state, so intermediate resource closure cannot invalidate or
cancel descendants attached to the ancestor. Group pins and membership detachment
belong to the common resource lifecycle.
Cooperative child construction reserves a readiness registration before child
publication. The suspended invocation owns both that registration and its
provisional child through initialization, replacement, or failed construction.
Its distinct parked state waits for readiness through the common activity group;
it does not retain a controller or repeatedly dispatch an unfinished child.
Cancellation joins notification before releasing either lifetime pin.

All registered resources bind scope ownership and terminal publication to a
runtime-owned activity group. Its provisional state owns startup rollback; successful submission transfers the root into the
executor. Draining owns the root outcome and every outstanding activity until
all jobs have joined and all borrowed callbacks have returned. Only that
transition can publish terminal facts, drop the group's execution pin, and
detach scope memberships. The backend does not supply an independent reference
or a claimed quiescence condition at completion. Retained value references
remain independent of this execution lifetime. A listener's acceptor joins before terminal detachment.

An ordered controller lane binds its resource lock and owns admission,
dispatch, and queue retirement. Opaque prepared storage is allocated outside
the resource lock for both operations and writers. Admission under that lock
validates capacity, initializes and links the node without allocation, and pins
the operation or resource until retirement. Rejected admission retains the
prepared storage for reuse or destruction after unlocking. There is no
externally held unadmitted ticket and no independent
lane argument on cancellation or completion. An operation payload and its ticket share one allocation and reference count.
Queue and observer ownership independently keep that allocation alive; only
their final release destroys the payload and ticket. A writer allocation pins
its admitted resource until both its turn and permit ownership end. A resumable
callback retains its queue position and execution ownership between slices.
An active invocation owns a reversible or committed phase independently of its
slice progress. Granting commit authority and accepting cancellation share the
lane lock order. Committed execution keeps its terminal fact while yielded
retirement remains joined; cancellation cannot convert it into an aborted
invocation or release its queue ownership early.
Reversible suspended work remains cancellable and must resume to settle its private state
before queue retirement; dropping an observer does not discard that work.
Invocation state distinguishes suspended work from returned callbacks, so
cancellation cannot mistake a scheduling boundary for terminal completion.
Cooperative resources reserve a scheduler continuation and timer capacity before
publication. Ready slices share the scheduler's normal arbitration; parking
owns a cancellable timer pin, and notifications during execution survive the
transition to a wait. Completion returns the reservation before releasing the
execution pin. Retained, finished resource values therefore do not retain
scheduler authority or require it for destruction. Startup rollback
also relinquishes unused reservations before retiring the group's publication;
failed publication has the same post-retirement lifetime as completed work.

The common controller service validates lane capacity, admits prepared
exchanges, supplies admission readiness, sequences initialization and graceful
shutdown, interrupts outstanding operations, and joins execution and dependent
children before cleanup becomes observable. Declared resource activities share
that reserved startup and join protocol. Each byte endpoint has at most one
activity owner; every endpoint acquisition and transport access checks the
invocation's validated endpoint set. Activity return publishes stream completion
or failure before backend cleanup. Adapter state supplies typed
backend work and transport; ABI descriptors and operation codes remain outside
this lifecycle. Admission preparation owns its result and resource pin before
acquiring the publication lock, and rejection retires them after unlocking.
A sealing operation atomically ends admission when it takes its queue position.
The common service settles earlier work and dependent children before dispatching
its finalizer. Sealing never reopens on failure; failed private state remains
owned until joined resource cleanup. Finalizers reserve immutable, capability-free
result storage before the lane grants irreversible-work authority. Result mutation
is unavailable after reservation, and resource cancellation preserves committed
execution and its terminal result while joining all remaining slices.
Fallible irreversible work may reserve a bounded set of immutable failure
alternatives alongside success output. The exchange owns each report and its
diagnostic envelope through final release. After commit, selection validates an
opaque token against that exchange and changes only the selected alternative;
it neither allocates nor mutates published values. Joined terminal observation
uses that selected report and retains its diagnostics even after resource close.
Structured native message grants belong to the registered instance. Factory and
operation capabilities retain the issuer's immutable validation limits, and native
builders derive the same grant from their resource owner. Message footprint and
construction stack capacity are separate bounds: copying a large validated
aggregate occupies one stack slot. Byte-list materialization owns a bounded
copy and advances incrementally. Chunked symbol construction owns an exactly
sized staging buffer until complete UTF-8 validation and interning settle;
partial input never borrows native memory across callbacks. Every construction
phase carries its own joined cleanup. No request can choose its own policy or
increase another instance's budget; ordinary extension defaults remain unchanged.
Instance work quanta use a bounded count-minus-one representation, so every
value denotes 1 through 65,536 units. The common context starts each cooperative
slice from its issuer's callback grant, including initialization and retirement;
construction owners derive their separate materialization grant from the same
instance. Neither callback inputs nor resource-specific adapters select policy.
The native descriptor selects controller or cooperative execution exhaustively.
Cooperative resources use one serial resumable lane and reserve their scheduler
continuation before publication. Operation state retains its construction owner
across yields; its separate builder capability can advance materialization only
in bounded slices. The cooperative ABI withholds blocking stream and send
callbacks. Callback completion first settles result construction, then bounded
private operation retirement, before the shared lane publishes a terminal fact.
Resource retirement follows operation and dependent-child settlement. Failed
initialization retains its resource and error in the factory driver until joined
cleanup returns capacity, so catching the failure cannot race its cleanup.

TCP resources use the same service and exchange owners. Their adapters bind
listening sockets during initialization and prepare operation storage before
publication locks. An accepted socket moves with its connection quota into a
provisional child resource owned by the accepting exchange. Claim publication
transfers the resource into the receiving scope without a listener dependency.
The service owns backend activity through a dependent group and joins it before
resource cleanup becomes observable. Both task scopes and dependent groups use
one atomic initial-membership publication boundary.

The process SDK parses an owned specification before native startup. Its three
pipe activities and supervisor belong to the common resource activity group,
so resource transfer also transfers responsibility for joining them. Process
exit and resource closure are separate terminal facts: exit and settled input
complete wait operations, while closure joins all output and retires capacity.
Natural exit preserves accepted output until readers drain. Explicit termination
stops stream admission and preserves the accepted output prefix while native
pipes drain through EOF. Group signaling and the authorization to reap share a
mutex-protected transition; the terminated leader remains waitable until the
final group signal, preventing signal delivery to a reused process identity.
The SDK instance outlives all retained resources and their joined reclamation.

Concrete native resource and exchange owners carry scope membership,
cancellation settlement, provisional child ownership, terminal results, and
readiness. Native backend state supplies ABI execution and transport; lifecycle
owners make cleanup wait for lane retirement and child closure. These owners
share controller lanes, scope transfer, and reclamation with direct resources
without a second generic backend interface.

Callback operations expose observation and cancellation handles. The runtime
claims the active turn under the resource and operation locks, lends an
invocation-local running capability, and completes execution only when the
callback returns. Executor ownership is recorded under the operation mutex and
ends before acquiring the resource lock for queue retirement. Cancellation
cannot interrupt a returned callback still awaiting retirement. All execution
state observation, cancellation, and acknowledgement share the operation mutex.
Only that borrowed capability can acknowledge active
cancellation. Callback cancellation can request acknowledgement or resource
closure; it cannot select the synchronous writer-release policy. Queue removal,
successor promotion, notifications, and release of the queue pin follow one
runtime-owned transition. Cancellation and completion still arbitrate under
the locks; ownership prevents callers from completing through another lane
or freeing an operation that its queue still owns.

Network and process writers receive a distinct permit that derives writes,
readiness, and retirement from its admitted resource. Incremental calls retain
the turn until finish or cancellation; retiring a queued writer preserves the
active writer. Retiring an active writer acknowledges that enqueueing has
stopped. Accepted bytes remain resource-owned, and socket duplex progress and
process stdin/stdout/stderr progress continue independently. Flush, process
reaping, stream EOF, and resource cleanup are separate observations. Native
callbacks may still mutate backend state after task cancellation, so their
lane requires acknowledgement and callback return before reuse.

Port capacity lives in factory-owned resource storage, bound to its issuing
owner and release policy. Initialization borrows the cell being constructed;
the factory returns capacity and storage on failure. No separately copyable
quota token exists. Terminal retirement returns the allocation’s capacity once;
retained metadata keeps the allocation and its allocator without retaining quota.
Limits and release milestones remain backend-specific: connection capacity
wakes blocked acceptors, process capacity follows reaping, listener capacity
follows socket closure, and native capacity follows controller joining.
Retaining a closed value does not retain a live-capacity reservation.

Network, process, and native ports share the same scope-transfer boundary.
Backends supply their locked lifetime predicate and ownership location; the
shared protocol prepares destination storage outside publication locks, then
revalidates the origin under the destination scope and resource locks before
linking cancellation authority and recording the transfer together. Rejected
preparation never grants the destination authority, even temporarily. Commit
and rollback consume the resulting ownership transition. Backend
shutdown retains its own execution model while using the common ownership,
readiness, and byte-ring representations.

The machine presents the callback a transactional input window. A successful
return validates and commits the declared outputs. Failure restores the ecl
operand stack, while external effects performed by the callback remain
external effects.

Capability negotiation follows the same attenuation principle as systems such
as WASI: authority must be passed explicitly and can be narrowed. Native
modules remain trusted machine code in the interpreter process, so extension
correctness is part of the process's memory-safety boundary.

The public author SDK is a separate Zig module root under `src/native/`, which
prevents an extension from importing interpreter internals as an accidental
API. ABI declarations use the exact C calling convention and variadic shape of
their foreign prototypes.

## 11. Values become output

Evaluation has two observable output paths. Explicit I/O words write during
execution through the Session's console. Otherwise the host receives a
`UnitOutcome` and may render the Session stack or an error value after the unit
finishes.

### Rendering is iterative and has two policies

`print.zig` uses one explicit action worklist, keeping value depth off the host
stack. Canonical rendering is complete, single-line, and free of elision; values
with a readable syntax round-trip through it. Display rendering is for people
at the REPL or `io.pp`: it may lay rectangular rows on separate lines and
replaces very large lists or strings with a count-bearing marker before scanning
their full shape.

The renderer reads semantic values through collection APIs whose capabilities
keep storage alive across suspension. Error rendering is the rendering of an
ordinary error dictionary; source fields appear when the source archive
supplied them.

### The console owns terminal policy

All terminal output goes through `console.zig`. That boundary owns serialized
whole writes, escaping, terminal geometry, row planning, and cursor placement.
Editor redraw capabilities accept typed terminal actions and validated display
payloads.

The console asks the terminal or host for facts it can know and enables only
features supported by those facts. An unmeasurable terminal selects the
canonical line reader. A measurable terminal derives cursor placement through
bounded redraw from the kernel's terminal facts.

This is an instance of the owning-boundary rule: the sink that writes bytes
owns escaping for every producer upstream.

The standard streams are port endpoints (`standard_streams.zig`), the same
`Endpoint` the network and process resources hand out. A Session owns one
input device and two output devices for its whole life, publishes each as one
endpoint value on first use, and releases the values after its scheduler has
stopped; they are not resources, so no task scope owns them and nothing
closes them. Input reads are host reads on the calling worker, so a reader
never parks and the device registers no readiness. Output permits take FIFO
turns: a permit behind the head parks through the ordinary readiness
registration and is woken when the head retires, so one call's bytes stay
contiguous across scheduler interleaving. The console serializes whole writes
beneath that, which is also where the text words write, so a text write may
land between the chunks of a concurrent byte write but never inside one.

### The REPL is a host around the same Session

TTY detection in `main.zig` is the only path that constructs the line editor.
The editor owns UTF-8 edit storage and cursor movement; the reader owns lexical
completeness; the Session owns name observation; and the console owns terminal
effects. Opaque capabilities join those layers without exposing the Session or
pairing unrelated bytes and offsets.

The REPL accumulates physical lines into one `PendingSubmission`, calls the same
`Session.runUnit` used by scripts, and prints the same display rendering a host
could request. Ctrl-C discards the pending submission while preserving the Session;
stack values, definitions, modules, and history survive into the next
successful turn.

Non-TTY stdin, files, `-e`, explicit output words, and formatting are CLI
policies around these shared Session surfaces.

## 12. Cross-cutting architectural rules

The components above share a small set of rules. These are the rules a design
change must preserve or explicitly revise.

### Put an invariant at its owner

A cross-cutting policy has one owning boundary. The console owns escaping, the
lexer owns lexical state, collection storage owns self-aliasing writes, the
module registry owns generation publication, and the release domain owns
deferred destruction. Callers receive a type or operation that already embeds
the policy.

### Make authority and phase nominal

Use opaque handles, nominal IDs, validated factories, capability values,
typestate, tagged unions, and exhaustive switches. A public Zig struct with a
private field type remains constructible through inferred literals, so genuine
encapsulation uses an opaque representation and validated factory.

Invalid combinations of allocator and reclamation root, scope and liveness,
module image and state slot, stack base and continuation mode, or provisional
and published metadata should be unrepresentable in every optimization mode.

### State ownership on success and failure

A consuming operation documents whether it takes, returns, publishes, or
retires its input on every exit. Builders, publication cursors, native calls,
module construction, and driver installation follow this rule. Cancellation
must be able to retire a continuation by walking its owned fields without
reconstructing what phase it reached.

### Bound work by user input, including cleanup

Every user-sized traversal, materialization, unwind, cancellation walk, and
destruction is a cursor or bounded chunk. Exact-size output and fixed chunks are
preferred to relocation in cancellable paths. Reaching the final reference or
holding a publication lock never grants permission to do an unbounded walk.

Registered native parsers access input through bounded scalar copies.
Exact-size bulk builders write directly into typed leaves. Forward generic builders expose only their initialized prefix;
reverse builders initialize placeholders under the work budget before writes.
Contiguous text construction retains its decoding state in the output builder,
validates input bounds and hints, and commits exactly one append on completion. Publication and abandonment share the
transaction's normal bounded retirement protocol. An append that yields has
not consumed its input; allocation failure terminates the call and leaves all
partial storage owned by that transaction. Native continuation records contain
only scalar state, tagged scalar unions, and fixed buffers, with an 8 KiB ceiling to accommodate bulk
decoding without granting guest allocation authority. Generic
initialization, typed writes, and retirement all remain bounded separately
from the initial input scan.

Grouping owns a fixed-capacity hash index sized from the row count. Index
initialization, structural hashing, collision comparison, stable index scatter,
and dictionary construction are independently resumable. Composite row identity
is read through pinned columns; only distinct keys acquire materialized lists.
Grouped reduction walks top-level selectors directly and retains its operands
through comparison and output publication, preserving selector order without
gathering temporary value lists.

Flat integer selectors gather whole cells from typed and generic source lists.
Generic gathers retain their source and selectors until completion, own only
the initialized output prefix, and materialize through the shared list boundary
so narrowing remains identical to general indexing. Traversal, publication,
and retirement remain separately bounded.

### Separate publication from reclamation

Build before the lock, commit in constant time, and retire after unlocking.
A reader uses snapshot-owned storage within its turn, whose reader epoch keeps
it, or across turns under a view it holds. Residual retired memory must be bounded after delayed readers release
and settlement runs.

### Enforce architecture with the strongest available mechanism

The order of preference is:

1. make invalid code fail to type-check;
2. use compile-time validation and exhaustive switching;
3. use the AST-aware source audit for rules Zig's type system cannot express;
4. test behavior through public or production-connected interfaces.

Maintained ECL module directories, including application libraries, share the
parser-based terminal-registration check. Entry scripts live outside those
directories. Canonical formatting applies to both application and library
sources.

Behavioral tests exercise runtime or public interfaces. Source audits prove
source shape.

## 13. Verification strategy

Verification assigns each architectural claim to its strongest proof surface.

| Claim | Proof surface |
| --- | --- |
| Closed representations and phase machines | Zig types, opaque factories, `comptime` registries, exhaustive switches, and layout assertions |
| Repository and source-shape rules | The recursive AST-aware source audit over every classified first-party Zig file, plus the prelude layout audit |
| Language behavior | Runtime and CLI tests through `Session`, the executable, native fixtures, and checked snapshots |
| Filesystem confinement | Public `Session` tests over temporary directories with named-root, symlink-escape, staging-residue, cancellation, and concurrent-winner cases, plus the resolver's own component tests |
| Fast paths are unobservable | Differential tests comparing idiom-enabled and generic execution, and typed-leaf versus boxed-spine execution |
| Bounded work | Safe-point counts, fault-index tests, cancellation cases, memory ceilings, and large public workloads |
| Ownership under failure | Focused allocator-failure injection plus the initialized-Session OOM gate |
| Concurrent publication and lifetime | One- and many-worker suites, delayed-reader retention tests, cancellation/reload properties, and Linux TSan |
| Parser, editor, scheduler, and native robustness | Separate production-connected fuzz targets, with PTY tests for kernel-owned terminal behavior |

The ordinary local gate is `zig build precommit`; iteration may use
`zig build check` and targeted public behavior. The exact local, CI,
release-candidate, OOM, TSan, allocator, fuzz, and PTY procedures live in
[`agent-guides/testing.md`](../agent-guides/testing.md). Keeping those procedures
centralized lets test topology evolve independently of the interpreter
architecture.

Performance evidence comes from ReleaseSafe or ReleaseFast builds. A report
records target, optimization mode, workload, and repeated measurements.

## Design lineage and further reading

These references locate the choices above in the wider implementation field.

- Manfred von Thun, [*The Joy Programming Language*](https://hypercubed.github.io/joy/html/j00ovr.html), for quotation, concatenation, and programs as stack transformations.
- Robert Nystrom, [*Crafting Interpreters: A Map of the Territory*](https://craftinginterpreters.com/a-map-of-the-territory.html), for the source, AST, bytecode, and machine-code paths neighboring ecl's direct quotation execution.
- Roberto Ierusalimschy, Luiz Henrique de Figueiredo, and Waldemar Celes, [*The Implementation of Lua 5.0*](https://www.lua.org/doc/sblp2005.pdf), for a compact account of a register-bytecode VM and its representation tradeoffs.
- John C. Reynolds, [*Definitional Interpreters for Higher-Order Programming Languages*](https://homepages.inf.ed.ac.uk/wadler/papers/papers-we-love/reynolds-definitional-interpreters-1972.pdf), Matthias Felleisen and Daniel P. Friedman, [*Control Operators, the SECD-Machine, and the Lambda-Calculus*](https://scholarworks.iu.edu/dspace/items/d85303cb-faee-4396-bf56-b03b35758a47), and Jeremy Gibbons, [*Continuation-Passing Style, Defunctionalization, Accumulations, and Associativity*](https://ora.ox.ac.uk/objects/uuid:6e2d6de6-b01f-4263-bf12-3568bc3d8df0), for the path from recursive evaluators through CEK-style machines to first-order continuations.
- Alan Bawden and Jonathan Rees, [*Syntactic Closures*](https://doi.org/10.1145/62678.62687), and Matthew Flatt, [*Binding as Sets of Scopes*](https://popl16.sigplan.org/details/POPL-2016-papers/12/Binding-as-Sets-of-Scopes), for attaching binding context to syntax and identifiers.
- Philip Wadler, [*A Prettier Printer*](https://homepages.inf.ed.ac.uk/wadler/papers/prettier/prettier.pdf), for the document algebra used by source formatting.
- Justin Slepak, Olin Shivers, and Panagiotis Manolios, [*The Semantics of Rank Polymorphism*](https://arxiv.org/abs/1907.00509), for a modern formal account of the array-language family whose pervasive operations inform ecl.
- Alex Reinking, Ningning Xie, Leonardo de Moura, and Daan Leijen, [*Perceus: Garbage Free Reference Counting with Reuse*](https://www.microsoft.com/en-us/research/uploads/prod/2021/06/perceus-pldi21.pdf), for precise ownership accounting and reuse under reference counting.
- M. Anton Ertl and David Gregg, [*Optimizing Indirect Branch Prediction Accuracy in Virtual Machine Interpreters*](https://doi.org/10.1145/780822.781162), for superinstructions and the dispatch economics shared by guarded idioms.
- Nathaniel J. Smith, [*Notes on Structured Concurrency*](https://vorpus.org/blog/notes-on-structured-concurrency-or-go-statement-considered-harmful/), for task lifetimes that nest like ordinary control flow.
- Linux kernel documentation, [*What is RCU?*](https://www.kernel.org/doc/html/latest/RCU/whatisRCU.html), for separating publication/removal from later reclamation.
- Erlang/OTP, [*Compilation and Code Loading*](https://www.erlang.org/doc/system/code_loading.html), for concurrent execution of old and current module generations.
- WASI, [*Design Principles*](https://github.com/WebAssembly/WASI/blob/main/docs/DesignPrinciples.md), for explicit, attenuated host capabilities and the rejection of ambient authority.
