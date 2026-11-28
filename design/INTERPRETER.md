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
manipulate as data. Each word is resolved when execution reaches it, against
the definitions that are current at that moment. Each place where a word is
written has a cell that caches the result of that resolution, and every
publication keeps the cached result correct. There is no bytecode,
native-code, or JIT-compiled tier. The rest of the architecture makes that
model safe under replacement, array specialization, concurrency,
cancellation, and live module reload.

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
  exhausts its work budget or its fuel, waits, or finishes.
- **Task**: A fiber that a task constructor created, together with the task
  record that tracks it (`scheduler.TaskRecord`).
- **Task scope**: The set of live tasks that must finish before their parent
  finishes (`scheduler.TaskScope`). The session has one root task scope, and
  each task record has its own task scope. In this repository, "scope"
  without a qualifier means a task scope.
- **Mailbox**: The bounded message queue that a task record owns
  (`mailbox.Mailbox`). An `address` value refers to a mailbox.
- **Stack transaction**: A nested unit boundary (`@attempt`, `@load`, or
  module construction) that checkpoints the operand stack and restores it on
  failure, but owns no tasks.
- **Admission**: Reserving a place in a bounded queue or limit before work
  runs. Examples are the scheduler's evaluation admission
  (`scheduler.Admission`), the filesystem's limit on live path operations,
  and lane admission for port operations.
- **Safe point**: A position where a fiber checks for cancellation and may
  yield, such as a work-budget poll in a kernel loop or a frame boundary.
- **Scheduler shell**: The scheduler code in `scheduler.zig` that performs
  the commands that the pure transition functions in `scheduler_core.zig`
  decide.

### Names and resolution

- **Root**: A namespace that holds definitions: core, the session, or one
  module name (`env.Root`). Each root has one `env.RootId` for the lifetime
  of the `Env`. Other uses of the word take a qualifier: root unit, root fiber, root task scope, filesystem root.
  The language contract (`design/SPEC.md`) and the docstrings call a root a
  **namespace**.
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
- **Fill**: The act of storing into a cell the definition that a lookup
  found, so that later dispatches of the word skip the lookup
  (`modules.Registry.fillCell`). While a registration is emptying cells,
  fills are closed, and the registry refuses them.
- **Slot**: An implicit local in ECL source, written `.x`, `.y`, or `.z`
  (`design/SPEC.md`). "Slot" has no other meaning in this repository.
- **Locals lowering**: The rewrite, at read time, of a list that declares
  locals or uses slots. The rewritten list starts with an operation that
  moves the locals off the operand stack, and each read of a local becomes an
  operation that pushes it.

### Modules

- **Module image**: One module's sealed directory, together with the
  module's name and documentation (`modules.ModuleImage`). While a
  construction body is filling it, it is an `OwnedImage`.
- **Seal**: To finish a directory so that it can never change. Sealing an
  image turns its staged names into its immutable directory. Core is sealed
  when bootstrap finishes.
- **Registration**: The binding of a module name to a sealed image. To
  register an image is to publish it under its module name, which makes it
  the name's current generation.
- **Generation**: One registered image of a module (`modules.Generation`).
  Each registration of a module name creates a new generation.
- **Registrant**: The set of module names that the running unit may
  register (`modules.Registrant`).
- **Registry**: The object that owns the session's published snapshots, and
  the only writer of cells (`modules.Registry`).
- **Loading lease**: The exclusive right of one owner to load one module
  name or one found source file (`modules.LoadingLease`). A second request
  from the same owner is a cycle, and a request from another owner waits.
- **Superseded**: Describes a snapshot, directory, or image that is no
  longer current because a later publication or registration replaced it. A
  superseded object can still be held by readers; retirement happens later.
- **Native library**: The loaded code of a native extension: a shared
  library that the system loader opened, or a statically linked descriptor.
  A pin on it keeps the code loaded. A native library is not a module image.

### Publication and reclamation

- **Snapshot**: One published state of the registry: the map from module
  names to images, and the session's directory (`modules.Snapshot`).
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
- **Publication counter**: The session's count of registry publications.
  The registry increments it before and after each publication, so it is
  odd while a publication is in progress. Fibers use it as the key of the
  results they cache, such as stack summaries and flattened lists.
- **Host owner**: The host-side owner of a release domain
  (`heap.HostOwner`). Only the host owner can drain the domain with
  blocking, through the `HostCleanup` capability that it issues. Worker
  threads receive only the release domain.
- **Pin**: A counted reference that keeps an object alive, such as a native
  library or a process record, without granting ownership or use of it.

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
  and returns `poll.Progress(T)`. One call is a **step**.
- **Work driver**: A cursor installed on a fiber's machine
  (`machine.WorkDriver`). A work driver owns its temporary values and its
  cleanup across yields. "Driver" alone means a work driver.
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
- **Application**: One run of a combinator's quotations under one
  application frame, together with the combinator state that resumes after
  each quotation (`machine.Application`).
- **Stack floor**: The lowest operand-stack depth that a word may reach
  (`floor.zig`). A **hard floor** is fixed, and a read below it is a stack
  underflow; boundaries and isolated applications set hard floors. A **soft
  floor** belongs to a measured application. When a word needs a value from
  beneath a soft floor, the fiber **admits** the value: it lowers the floor
  over the value and keeps a copy, called an **original**, which the
  application restores when its quotation finishes.
- **Measured application**: An application whose quotation runs over a soft
  floor, so that the quotation consumes exactly the values its words
  require. `above`, `below`, guard tests, and cleave quotations run this
  way when no stack summary is available.
- **Stack summary**: The exact numbers of values that a quotation consumes
  from beneath it and leaves, computed from its words before it runs
  (`stack_summary.zig`). A summary is valid only for the publication it was
  computed in.
- **Flattened list**: A copy of a code list in which quotation literals
  passed directly to core combinators, and some calls of source words, are
  expanded in place behind guards (`flatten.zig`). A fiber caches flattened
  lists for one publication.
- **Resolution plan**: The record that a finite-iteration combinator keeps
  for the word positions of its quotation. For each position it holds the
  idiom match for the current publication (`resolution_plan.zig`).
- **Inline driver storage**: Fixed storage inside a fiber in which a
  short-lived work driver can be built instead of being allocated.
  Correctness never depends on the storage being free.
- **Leaf**: A list stored as one flat, typed array of unboxed elements
  (bytes, 64-bit integers, 64-bit floats, or characters). Kernels loop over
  leaves.
- **Generic spine**: The list representation that holds boxed values. It
  can hold any value, including nested lists.
- **Kernel quantum**: The number of elements that a kernel loop processes
  between two polls of the work budget. Each poll is a safe point.
- **Replay**: Running a faulted block of a typed kernel again, element by
  element, through the scalar operation, so that the reported failure
  (index, kind, and message) matches the generic path.
- **Scalar program**: A run of numeric or character constants, stack words,
  and core numeric operations, compiled into a straight-line function and
  run one block at a time through the typed kernels.
- **Phrase head**: The first word of an idiom's source phrase. Only kernel
  words can be phrase heads.
- **Materializer**: A cursor that builds an ECL list, string, or dictionary
  from host data in bounded steps.

### External resources

- **Port**: A value that refers to an external resource, such as a process,
  a socket, or a file. A task scope owns each port.
- **Controller**: The thread that runs a port's blocking jobs
  (`port_controller.zig`).
- **Factory and selector**: Port values that a library exports. A factory
  opens a resource of one kind. An operation selector or an endpoint
  selector chooses an operation or an endpoint of that kind. No task scope
  owns them.
- **Exchange**: A port value for one admitted operation on a resource.
  `port.begin` returns it, a task scope owns it, and it holds the
  operation's endpoints and its terminal result.
- **Endpoint**: A port value for one direction of a resource or an
  exchange: a byte stream, or a message sender or receiver. A program
  obtains it with `port.endpoint`, and it closes with its source.
- **Lane**: A FIFO queue of a resource's operations that runs them in order
  (`port_controller.Lane`). Different lanes of one resource progress
  independently.
- **Provisional ownership**: The state of a child resource that an exchange
  created but that no program has claimed yet. A successful claim transfers
  the child to the receiving task scope.
- **External group**: A scheduler object that holds provisional external
  resources and dependencies on behalf of a task scope
  (`scheduler.ExternalGroup`).
- **Readiness object**: An object that owns an `external.WaitList` and
  reports when a waiting fiber may proceed, such as a mailbox, a pipe, a
  queue, or a port record. A **readiness source** describes one readiness
  condition on a readiness object, and a fiber parks on it.
- **Filesystem root**: A directory, selected by a symbol such as `'cwd` or
  by a directory resource, beneath which filesystem words resolve relative
  paths.
- **Stage**: A private sibling directory that `fs.stage-dir` creates and
  that `fs.commit-dir` publishes atomically at its destination.


## The system at a glance

A host creates a `Session`, then passes it source one submission at a time. A
submission is a REPL logical line or a whole script. The path through the
implementation is:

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

Each box is a runtime boundary that cooperates with the others. Reading creates
ordinary runtime values. Every word is resolved when execution reaches it, and
nothing checks the word before then. A primitive may install a resumable
driver, and a driver may yield to the scheduler many times before it produces a
value. The `Session` owns every component from the first step to the last.

The main components are these:

| Component | Responsibility | Primary implementation |
| --- | --- | --- |
| Session | Lifetime root, persistent operand stack, host services, and unit transaction | `session.zig` |
| Reader and source archive | Turn source into executable values while retaining optional diagnostic spans | `lexer.zig`, `reader_*.zig`, `locals.zig`, `spans.zig` |
| Value heap | Values, specialized list storage, dictionaries, ownership, and reclamation | `value.zig`, `heap.zig`, `list.zig`, `dict.zig`, `intern.zig` |
| Names and modules | Resolution at dispatch, immutable definitions, roots, module images, and generations | `env.zig`, `binder.zig`, `modules.zig` |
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
| Binding | Each word occurrence that the reader creates holds the id of one cell, and the cell records the root the word was written in | Attaches binding context to each identifier, as Flatt's scope sets do, but reduces that context to one root because ecl has no macro expansion |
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

Because one owner holds all of these objects, every lifetime that depends on
them ends in the same place. Values, module views, source cursors, task
records, and deferred destruction all lead back to the same allocator and
reclamation root. Callers therefore receive the allocator and the reclamation
root together, as one value. Worker code receives a narrower authority, which
can advance bounded reclamation but cannot drain or destroy the root.

### Units are transactions on the persistent stack

`Session.runUnit` evaluates one submission. A program can observe a restored
entry stack only for a root unit, so a root unit is the only unit that copies
its entry stack. One `RootTransaction` does this in three steps:

1. It checkpoints the Session's operand stack.
2. It moves that stack into a root `Fiber`, together with the root task scope
   and the inherited service capabilities.
3. On every exit, it returns the Fiber's stack to the Session.

When the unit commits, its resulting stack becomes the Session's next
persistent stack. When the unit fails with a parse error, a language error, or
an allocation failure, the transaction restores the checkpoint.

The transaction covers the operand stack. Output already written, native side
effects, filesystem changes, and other host effects remain committed. The
Session restores the values it owns and leaves effects owned by other systems
to those systems.

The same unit abstraction supports calculator input, script execution,
applications launched by combinators, and spawned tasks. A constructed unit
starts with an empty stack. Only a port transfer can put values on a new
unit's stack, and the transfer does so atomically with the ownership move.
First, the transfer reserves space on the child's stack while it prepares.
Then, when it commits, it pushes the ports. As a result, a child holds a port
only after the child's task scope owns that port, and an aborted transfer
leaves the stack empty. A body that needs values must contain them. A stack
value that is stored into a list enters the list as data, so `values (q) cat`
builds the unit's whole input, and the work budget is charged for that copy.
`@defm` relinks every word of the body it receives, however the body was
built.

Task construction remains in the core vocabulary. The embedded `task` module
provides handle inspection, waiting, and cancellation through the same
scheduler capabilities that the core constructors use. Loading the module
grants no additional authority.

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
with output and diagnostic writers. Context is copied into descendants without
changing module-loading order. All access to Session-owned state is borrowed,
and that state survives until tasks, modules, and retirement work have
settled. Shared test fixtures keep isolated directories, streams, and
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
cleanup cursor releases temporary handles and admission. As a result, the next
call never finds quota that is held only by its predecessor's queued cleanup.
Filesystem drivers share this completion protocol. When execution is
abandoned, the driver passes the same cursor to bounded retirement, and this
includes failed construction before resource publication.

Admission is a FIFO counting semaphore that waits rather than fails. When the
limit is reached, a path operation joins the queue and holds no lease while it
waits. A released admission permit passes directly to the oldest queued request, so a new
request never moves ahead of the queue. Only host work that runs to completion
without waiting on another operation holds a permit. Open writers, cursors, and
stages hold none, and a lock acquisition gives its permit back before it polls
for contention. Therefore no permit holder can wait on a queued request, and the
queue cannot deadlock. A queued request is its own readiness source, and the
scheduler ends that registration before the request resumes or retires.

Directory descendants inherit staging dependencies independently of task
ownership. Ordinary directory closure leaves independently acquired children
alive. Staging sealing stops admission and joins dependent children and leases
before publication. Stream append claims use the shared FIFO writer lane with
bounded admission. Sealing waits for already-admitted chunks; abandoning an
admitted append prevents later publication. Publication is serialized with
resource cancellation under the owning lifecycle lock. Successful publication
needs no result allocation and cleanup cannot roll it back.

The tar parser holds no filesystem authority. Extraction is ECL over the parser
and the public `fs` staging words, so atomic publication has exactly one
implementation and the archive inherits its confinement, admission, and
rollback rather than restating them. Parsing remains bounded work.

Closing the root task scope takes part in the ordinary arbitration between
ready work and retirement when a configured worker pool has not started.
Cleanup never depends on workers that are allocated lazily, because a program
that runs only in the root unit can own filesystem resources without spawning
a task or parking, and cancellation must still join every member.

Incremental enumerations share directory-resource scope ownership and permanent
staging dependencies. The cursor owns a fixed-size host iterator. Each advance
of the cursor reserves one entry and copies the entry's bounded name while it
holds the lifetime lock. Result materialization then owns that copy, so neither
another reader nor closure can invalidate its bytes. Enumeration performs no
directory-sized collection or cleanup, and its nominal resource type cannot be
used as a directory root.

Tar reading returns the shared parser's validated members as ordinary
values and owns no resource after it completes. Each member's path and contents
are copied in bounded steps. A partly built element belongs to the operation,
so cancellation releases it with the rest of the result.

Advisory locks share the fixed-handle resource lifetime with directory handles,
while their nominal backend types keep lock values out of root acquisition.
An acquisition driver owns an unlocked descriptor while waiting; nonblocking
lock attempts alternate with scheduler timer waits. Publication consumes that
descriptor into scope ownership, and every failed or cancelled acquisition
closes it through driver retirement. No worker blocks waiting for another
application to release a lock. Successful timer wakes preserve their requesting
driver, as readiness wakes do; failed wakes retire it before error propagation.

Clocks are two runtime inputs with different shapes. The scheduler owns
monotonic time as one `MonotonicClock` tagged union, which is selected at
construction from internal clock configuration. The union has two variants:

- The `host` variant holds the Session's origin instant and reads the
  process's awake clock.
- The `manual` variant is an opaque `ManualClock`. Its reading is a whole
  number of milliseconds. Its only mutation is an advance by compare-and-swap
  with checked addition, and the advance refuses a step that would leave the
  range without changing the stored value. Only
  `Scheduler.advanceManualClock` advances it. That method belongs to the
  host-root handle, and the `WorkerScheduler` facade does not expose it, so no
  evaluated word can move time.

Every deadline capture, arbitration check, timer wake, and `clock.now` sample
reads `WorkerScheduler.now`, so every part of the Session uses the same
current time. The wall clock is a separate `machine.WallClock` union on the
runtime context. Its variants are realtime I/O, a fixed value, and a base
anchored to the monotonic clock. CLI construction selects realtime. The other
variants support deterministic tests, independently of TLS time.

### Shutdown follows the ownership graph

Session teardown runs in this order:

1. It stops execution and closes the creation of tasks and external
   resources.
2. It retires the root task scope. This includes cancellation, and a reap of
   the direct child of every process member.
3. It retires native instances. Every filesystem continuation has already been
   retired with the scheduler, so no handle, staging entry, or quota
   reservation can still refer to an owner when that owner's root handles
   close.
4. It releases stacks, module generations, source provenance, and native pins
   in dependency order. Bounded retirement is drained while the owners that
   the retirement work needs are still alive.
5. It destroys the allocator.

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
materializes the resulting values. Every stage is an explicit cursor. A heap
work stack holds nested source independently of the Zig call stack, so a
scheduler caller may advance the reader a bounded amount at a time.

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

Lexical state belongs to the reader. `PendingSubmission` holds the accumulated
bytes and the tokenizer state derived from exactly those bytes. The line editor
queries that state to decide whether a submission is complete. As a result, the
line editor does not recognize quotes, strings, characters, or comments
itself.

### Words resolve when they run

The root program and every quotation are lists. Evaluation has three cases:

- a non-symbol value is appended to the operand stack;
- a symbol occurrence invokes the definition that it resolves to when
  execution reaches it; and
- applying a quotation evaluates its elements by the same rule.

A symbol has one representation in every position: its interned name and a
link to the root that it resolves in. Three kinds of producer set the link:

- The reader links a symbol for the root that the text was written in.
- `symbol`, `intern`, and `qualify` link a symbol for the root of the
  activation that builds it.
- A symbol that the implementation builds for itself, such as an error-dict
  key or a trace entry, has a zero link, which means core.

Equality and hashing ignore the link.

A quoted occurrence, which the reader produces from `` `x ``, has a quote flag
set beside its ordinary link. The flag bit lies above every cell id. When
dispatch reaches a quoted occurrence, it pushes the symbol with the link and
without the flag. The printer writes the flag as the quote only on a list
element, where the printed text is read back as an occurrence. A symbol on its
own or in a dict entry prints without the quote, because in either position it
is the symbol as data.

The flag has one other producer: a value that enters a list or a dict other
than through the reader enters as data. These operations set the flag:

- `value.datum` sets it on a symbol.
- The Fiber's `popDatum` sets it on every stack value that a word stores into
  a list element (`cons`, and the collectors of `each`, `zip-with`, `scan`,
  and `unfold`).
- The operations that capture a whole stack (`stack`, `infra`, and a unit's
  success outcome) set it on each value.
- The dict materializer sets it on every key and value that it stores.
- A native that assembles a list of symbols for itself (`exports`,
  `source.declarations`, an error's `trace`, `json.parse`) sets it as it
  writes.

A copy from one list to another copies each occurrence as written. `effect`
also returns an annotation as written, because the annotation is parsed text.
A program that wants to run a symbol that a quotation pushed calls `execute`,
so no word inserts a runtime value as code. Nothing else distinguishes code
from data. For example, a locals declaration rewrites only the unquoted
occurrences at the top level of its own body, because a symbol inside a
nested list or dict is only the symbol that it spells. A list of symbols is
always stored as a generic spine, because no flat leaf can hold a link.

Program construction produces ordinary values and never triggers compilation.
Concatenating quotations produces another ordinary list, which can run as it
was built: nothing binds the list, and no other structure is stored beside it.
When execution reaches a word, dispatch runs the definition that the word's
cell holds, or resolves the word when the cell is empty. Every publication
keeps correct each cell that it can change. As a result, the language keeps its
reflective center and its single value representation, and a replacement takes
effect in running code. ecl concentrates its optimization budget on the array
operations that dominate useful data work.

### Locals syntax lowers once, at read time

Locals declarations are the only general source lowering. `locals.zig`
validates local names and rewrites local loads into private core operations
over a locals stack that the Fiber owns. A local may not cross into a nested
quotation, so source that wants to capture a value must construct the
quotation explicitly, for example with `cons`. Slots are a declaration that the
reader writes for itself: a list's slots lower as the names `.x` through its
highest slot. Because no symbol is spelled that way, a slot cannot capture a
word that the body writes.

The lowering produces ordinary forms, which the frame machine consumes
directly. This keeps the machine point-free and keeps the lifetime of locals
visible. First, the lowered prefix moves inputs into locals. Next, indexed
reads retrieve them. Finally, one operation drops the region. The three
backend names are reserved in every publication, so they can only denote
their core primitives. A lowered operation stores its count or index in its
link together with a locals flag, so dispatch runs it directly without
resolving it. The same name written as ordinary text resolves like any other
word. The reader preserves source spans for the produced forms, so diagnostics
point at the user's source.

A failure in a binder belongs to the word whose body contains the binder, and
the lowered operation cannot identify that word. An activation therefore
records the word whose body it runs, and dispatch sets that record only when
it enters the body. The trace word cannot serve this purpose, because a tail
position clears it and an application may attribute its work to another word.

The trace word, the call site, and the attribution are stored together in one
activation value, so no code path can move one of them without the others.
The call site is the calling code and form index, held in the same way that
the caller held that code:

- A caller that is still suspended beneath the callee gives borrowed access
  to the code.
- A caller that a tail call retires transfers its reference instead of
  releasing it.

As a result, entering a word changes no reference count, and a tail-recursive
loop holds one call site. An application frame owns the activation that its
quotations run under, and each quotation borrows it. A helper word's
activation attributes failures in its body to the helper's call site. A word
that is tail-called from that body takes the helper's call site, because the
frame that would have pointed there no longer exists. Every call writes an
activation and copies an evaluation, so both have a bounded size. The
activation packs the address that it holds beside its tag, and an evaluation
marks absent frame indices with a sentinel value instead of a separate flag
word. The helper mark is a property of the quotation's entry in the source
archive, and `def` reads it once when it seals the word. The mark is
therefore retired with the list header and never affects value equality.

### Source metadata lives on a separate code plane

Executable values do not carry file names, line numbers, or slices of source.
`spans.zig` owns a Session-local source archive keyed by identities assigned to
reader-built list headers. The archive retains:

- source buffers and source names;
- element and container spans;
- source slices used by reflection.

The relinked copy of a module body keeps the spans of its source, so an error
raised in the module points at the text that was read.

This separation matters for three reasons. First, value equality and hashing
ignore provenance. Second, a quotation that is built at run time, or rebuilt by
copy-on-write, has no source entry, so its errors omit the position instead of
reporting a position that the evidence does not support. Third, moving or
destroying a value cannot leave a raw source pointer behind. Source slices
retain their backing allocation, and cursors over independently published
module and environment storage hold the registry view that keeps that storage
alive.

Only the archive that read a code object may assign or interpret that object's
code identity. Absorption first validates a complete reader result before
publication, and then transfers the root, spans, and source into archive
ownership. This makes ownership under failure and cancellation explicit on
both sides of the commit.

### Formatting is a separate source path

`formatter.zig` builds a formatter-only CST that retains comments, trivia, and
delimiters, then lowers it to a Wadler/Oppen-style document and renders that
document iteratively. The ordinary reader validates host source, and the
formatter discards that executable result without scheduling it. The dedicated
CST gives formatting a lossless source-preservation mechanism while runtime
provenance stays focused on diagnostics.

Formatting is one cursor that charges a work budget, because `see` formats a
user-sized definition inside a unit's turn. Scanning, parsing, layout,
documentation normalization, and rendering each charge the budget that the
caller passes, per codepoint, part, or document node. The parse runs twice so
that every sequence is allocated at its exact size. Before layout, each
sequence is indexed by its neighbours, so no layout decision for a part
rescans a run of trivia. Host tools drive the same
cursor to completion.

## 3. Values and storage

The machine moves values of one closed `Value` union. The layout is fixed at
16 bytes. Integers, floats, Unicode scalars, and symbols are stored inline.
Lists, dictionaries, tasks, ports, and addresses hold kind-specific opaque
handles. External code inspects a handle through its public semantic
interface. Allocation and mutation require capabilities that `heap.zig`
issues. The precommit source audit checks that this closed set of Zig tags
matches the `ValueType` declarations in `design/formal/values.pant` exactly.
As a result, the audit rejects a kind that is added to one side without the
other, before the generated specification can drift.

### Lists have semantic unity and physical specialization

A list is represented either as a generic spine of boxed `Value`s or as a flat
leaf of one element representation:

- bytes;
- integers;
- floats; or
- one-, two-, or four-byte Unicode scalars.

Ordinary list construction profiles the elements and selects the narrowest
valid form. Code roots and tooling may request a generic spine explicitly.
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
every enumeration of one dictionary value agrees. Equality and hashing treat a
dictionary as an unordered mapping, so the dictionary hash combines entry
hashes commutatively. Small dictionaries use linear search; larger ones add an
index without changing the ordered vectors.

Numeric hashing agrees with numeric equality, including mixed integer/float
comparisons. Character leaves share the same per-codepoint hash as generic
character lists. Shared equality and hashing cursors process typed string
buffers in charged, bounded ranges, including strings nested inside other
values. Their borrowed sources remain valid because the owning caller holds
them, and string traversal needs no work-stack frame per character. A scalar
child is completed within its parent's bounded transition, and only
structural descent needs another work-stack entry. Dictionary construction is
resumable, because hashing, duplicate detection, and materialization can all
depend on user-sized input.

Dictionary batch selectors traverse only their outer key list. Each lookup or
update compares a whole value through the shared bounded dictionary cursor;
string and composite keys never become nested selectors. Dictionary assignment
uses the same bounded rebuild for core `put` and `dict.put`. Borrowed-pair
materialization keeps its source alive through completion or retirement and
copies entries incrementally.

### Symbols are process-lifetime names

Symbols use one append-only intern table. Interned IDs are an in-process
representation only: persistence and the native ABI transmit spelling bytes,
and the receiving process interns them.

The table makes reads cheap and lets a word occurrence fit in one 16-byte
value. The table lives for the whole process and every Session shares it. As a
result, a spelling interned anywhere stays interned everywhere, and when the
table is exhausted, no reader in the process can intern a new spelling. The set
of paths that grow the table is therefore a language-level invariant, not a
limitation to document. The table grows only through three paths: reading
source (including `parse`), the module loaders, and `intern`, the one word
whose purpose is to grow it. Every other path from data to a name only looks up
existing spellings. `symbol` converts a string only to a spelling that already
exists, and words that materialize values from external bytes (JSON, CSV,
directory listings, environment variables, HTTP headers) produce strings, never
symbols. A new data-facing word that produces a symbol from its input violates
this invariant, even when its inputs are small.

### Ownership passing makes precise reference counting useful

Heap objects use atomic reference counts. The operand stack owns every value it
contains, so ordinary push and pop transfer ownership without changing a
count. Operations such as `dup` that create another owner increment the count;
containers and environments retain values they store.

This discipline keeps uniqueness meaningful. When every reference to a list
belongs to one call, that call's result may take over the list's storage
instead of allocating new storage. One place makes this decision for every
kernel: the typed kernel executor. A kernel declares only its structure: its
result's representation and length, and which operands its loop never reads
after it stores over the same position. The kernel then receives a result
buffer that is either fresh or an operand's buffer, and it writes through
either one in the same way. The executor reuses an operand that the call owns
only if the kernel's declaration holds at every operand position that the same
list occupies. For example, `x x +` reuses `x`, but `x x at` does not. A
producer outside the executor calls the same function. Publishing the result
consumes the nominal `Unique*` capability that the decision issues. The source
audit confines that capability to the heap and the executor, so no operation
claims a buffer for itself, and no caller performs its own unchecked count test
and then casts to a raw mutable pointer. A shared input, an incompatible
element width, or too little capacity makes the call allocate a new result.

The general idea resembles reuse in precise reference-counting systems such
as Perceus, but ecl applies it directly to an interpreter value stack. The
uniqueness read uses Acquire ordering, because it must synchronize with
another thread's final Release decrement before reuse begins.

### Acyclic ownership replaces a cycle collector

There is no tracing collector. Three representation constraints keep
environment cycles outside the value graph:

1. Lists and dictionaries are built bottom-up.
2. A word occurrence holds a cell id, which is not a reference.
3. A definition holds its module's root by value, never a reference to an
   image, and module ownership otherwise uses views and directory identities
   that own nothing.

A proposed new edge between values or bindings must be reviewed against this
acyclicity argument. The known exception is a task whose result contains its
own handle. That task creates one bounded self-cycle, which the current
runtime cannot reclaim.

### Destruction is deferred and bounded

Dropping the last reference moves a typed retirement item into the Session's
`ReleaseDomain` in constant work. Later, the host or the scheduler advances
the destruction of the object graph in bounded slices. An object that owns no
references and needs no retirement hook, such as a leaf list without code
provenance, has no graph. Its destruction is already constant work, so its
final release destroys it immediately instead of enqueuing it. Graph
destruction charges one unit per edge. The drainer keeps an object that it is
destroying until the object is finished or the slice's budget is spent.

`HostOwner` is the only authority that can drain the domain synchronously.
Executing Fibers receive a facade that can release, enqueue, and advance
bounded retirement, but that cannot destroy the Session's graph with
blocking. This prevents a scheduler turn, which is nominally constant work,
from hiding an unbounded recursive free.

The lifetime of a port reference is intentionally separate from the lifetime of
the external resource. A port heap object retains a process record, so that
later inspection of the terminal state remains safe. A separate
`ControllerGroup` owns the spawning `TaskScope` membership and execution
leases, including cancellation setup before a supervisor starts. Quiescence
requires a retired process group and all leases to return. Final lease
retirement publishes reaped readiness, returns capacity, and drops the
execution reference before scope detachment. Startup rollback and joined
controller jobs use that same boundary. Value and readiness references remain
independent of controller quiescence. Dropping the last port value cannot
orphan a live child, retaining a port cannot detach it from scope closure, and
Session teardown joins controller jobs before releasing their owners.

The task scope that holds that membership can change. A live external
resource is a member of exactly one task scope at a time, and a closed
resource is a member of none. The membership that a port holds is everything
that its owning task scope owns on the port's behalf. `@give` is the only
operation that moves a membership. It moves the membership as a transaction
against the task scope of a fiber that is being constructed:

1. It attaches the resource to the destination scope while the origin scope
   still holds its own membership. Therefore the resource is never unowned,
   and the new fiber cannot reach it before the new fiber's scope owns it.
2. It makes the exchange permanent only after the spawn can no longer fail.

A refused or abandoned move detaches the destination's membership and leaves
the origin's membership unchanged. Every port kind implements this move, and
the heap requires it at compile time, so no port kind can lack it.

## 4. Words, environments, and modules

A value records what data it is. The binding system determines which
definition a word occurrence denotes, and it makes that determination each
time execution reaches the occurrence. The occurrence fixes where its name is
resolved. The definitions that are current at that moment decide which
definition it denotes.

### A word occurrence holds its cell's id

Definitions belong to roots: the session, each module, and core. A word's
link is the id of a cell in a table that the Session's `Env` owns. A cell
records where the word was written: the `RootId` of the root, and the name.
One root and name always produce the same cell, so a link refers to a place
rather than to one occurrence. `Env` is the only component that creates
cells, and every producer of words obtains links through a linker built for
one root. The producers link words as follows:

- The reader links each occurrence as it reads it.
- A module construction body is relinked to its module's root.
- A word built at run time is linked as the activation that built it would
  have written it.
- A word that the implementation builds for itself has a zero link, which
  means core.

Copying, moving, or splicing a word copies its link, so a single quotation may
contain words from several places.

This is a syntactic closure that captures resolution context and no values:

- a linked word resolves in the root it was written in, falling back to core;
- the quotation containing it has no single captured environment.

Putting context on the identifier is what makes ordinary list concatenation
correct. A quotation-wide environment would lose the origins of words spliced
from different sources. The design takes its cue from Bawden and Rees's
syntactic closures and Flatt's identifiers that hold sets of scopes, but ecl
has no macro expansion and no nested lexical scopes, so one root per
identifier is the whole binding context.

Cells are only appended. A cell never moves, and it is not freed before the
`Env` is torn down. Cell ids are issued in increasing order, below the link's
flag bits. Finding a cell from its id is an index computation, with no hash
and no lock. Finding the cell for a place is a keyed lookup, and only the
producers of links perform it.

The kind of a spelling, as a word, depends only on its bytes. A spelling is a
plain name, `core.` followed by a name, a module name followed by a binding
name, or none of these. The intern table decides the kind once, in the bounded
steps that intern the spelling, before the spelling's id exists. In the same
steps it interns each dotted prefix and segment, which share the spelling's
stored bytes. A cell copies the kind when the cell is created, and a word with
no cell reads the kind from its name.

Root ids are issued in increasing order and are never reused, because a cell
holds a bare root id and no reference to the root. Core, the session, and
each module name have one id for the life of the `Env`. A module's root is
its name, never an image. Therefore every registration of the name shares the
root id and the cells written under it, and a word written in a module
denotes whatever the name's registration provides when execution reaches the
word.

### Definitions are immutable

A `Definition` holds one body from a closed set of choices (a source body, an
in-tree builtin callback, or a validated native callable), together with its
effect, documentation, visibility, source slice, module-local name, and root.
Nothing about a definition changes after it is created. Replacing a name
publishes a different definition. A definition's constructor seals it, so
every holder of a definition holds code that execution, publication, and
reflection can read, and a directory never holds a definition that is not
sealed. Creating a definition reads none of its body's
words. Each word is resolved when execution reaches it, so a body may call
itself or a word that is defined later.

A module's definition holds its root by value. The root consists of the root
id of the module's name, the module name, and the registrant of the unit that
registered the module. The registrant marks a standard-library module. An
activation of the definition is built from this root alone, so a definition
holds nothing of the image that owns it.

Ownership follows the root. Core's definitions live as long as the `Env`.
Every other definition is reference-counted. The session's directory owns one
reference to each top-level definition, and a module image owns one reference
to each of its own definitions. In turn, an image is owned by the registry
snapshots that map it and by its construction. Therefore, when a definition or a
registration is replaced, the old one is reclaimed after the last directory
that reaches it is reclaimed, provided that nothing else holds it. Two rules
keep running code safe:

1. Within a turn, the turn is a reader of the registry's snapshots, so
   whatever the turn read from a directory stays valid until the turn ends.
2. Across turns, a holder owns a reference. An activation that runs a body
   holds its definition. A tail call secures the callee before it retires the
   caller. A flattened list and a reflection operation each hold the
   definition that they refer to.

A word's cell holds no reference.

### One resolver, at dispatch

The resolver resolves one word. It follows the word's link to a root, and
then looks the name up in that root's directory and then in core. For a dotted
spelling, it instead looks up a module registration and then the public entry
in that registration. A `core.` prefix selects core alone. The resolver scans
no spelling: it starts at the lookup that the intern table selected for the
spelling's kind. For a module root, the resolver looks the module up by name
in the captured snapshot, and then looks the word up in that image's
directory, including private names. If the module name is not registered, the
resolver looks only in core. The resolver follows a name alias through the
same resolver, in the way that the module holding the alias would resolve it.
It resolves an alias whose module is `core` as the spelling `core.x`. Brent's
algorithm detects a cycle of aliases without bounding the length of an
acyclic chain.

A module name refers to the same registration wherever a word that refers to
it was written or runs, so the result of a resolution depends only on the
cell's root and name. When a lookup misses because a module is not
registered, a load might supply that module. In that case the load runs, and
then the lookup is repeated.

The resolver has one mode and no construction state. It returns a published
definition or a miss, and it cannot find anything that is not yet published.

Every evaluation resolves each word when execution reaches it. This holds for
top-level source, for a definition's body, and for a quotation applied at run
time. As a result, a definition made by one form is visible to the next form,
and a replacement takes effect at the next dispatch of the word anywhere,
even partway through a body or an iteration. Nothing checks a word before
execution reaches it. Publishing a definition and sealing a module read no
body, an unresolved word fails where execution reaches it, and a body does the
work of loading only the modules that it calls. Explicit lookups, which are
`execute` and reflection, use the same resolver against the current view.

### A cell caches what its word resolves to

Beside its place, a cell holds the definition that its word currently
resolves to, or null. For a builtin that belongs to no module, the cell also
holds the builtin's code.

Invariant: at every instant at which a fiber can read a filled cell, the cell
holds exactly the definition that the resolver would return for the cell's
root and name against the current directory.

A cell does not own its definition, so access through a cell is borrowed.
Directories and images own definitions, and a turn's registration as a reader
keeps alive a definition that the turn read from a cell.

The registry is the only writer of cells. It writes them with an authority
that `Env` issues once, and it makes every store while it holds its writer
lock. The stores happen in three situations:

1. The first resolution of a linked word fills its cell, unless the directory
   that it resolved against is no longer current or a registration is in
   progress.
2. A top-level definition empties the session's cells for its name,
   publishes, and stores the new definition in those cells, all in one
   critical section. An import leaves the cells empty.
3. Before it commits, a registration empties every cell that it can change.
   That is every cell except one for a `core.` name or for a plain name
   written in core.

A session name can change only the session's own plain cells for that name,
because no import or dotted name leads into the session. A registration works
in bounded steps of its own cursor, and each step empties a fixed number of
cells while it holds the lock. First, the registration stops fills, and fills
stay stopped until the registration commits or is abandoned. Therefore no
cell holds a definition read from the directory that the registration
replaces. A definition that is published in the meantime stores a definition
that no registration changes. An empty cell costs one lookup and nothing
else, and the cell is filled again the next time its word is used. Core's
cells are stored while core is built, and only the bootstrap fiber stores
them.

### One snapshot is the publication view

The registry's snapshot is the Session's publication view. It maps
module names to images and the session's top-level names to definitions
and name aliases. A resolution captures one snapshot and resolves its session
and qualified names against that snapshot across scheduler turns, so a
resolution never combines two publication states. Core's directory is fixed
when core is sealed, and an image's directory is fixed when the image is
sealed, so neither needs to be captured.

Every mutation is one bounded cursor. The mutations are a top-level
definition, an import, a registration, and a reload. Each cursor runs these
steps:

1. It takes a snapshot of the current directory.
2. It builds a successor directory with the edit applied.
3. It takes the writer lock. If the snapshot is still current, it publishes
   the successor. Otherwise it discards the successor and starts over from
   step 1.

Concurrent writers therefore cannot lose each other's updates. The
directory's maps are persistent tries keyed by name identity. A successor
copies only the nodes on the edited name's path and shares the rest with its
snapshot, so an edit costs the trie's bounded depth, not the session's size.
A superseded snapshot stays chained behind its successor until no reader that
could have loaded it remains. Then the snapshot releases its roots, and each
node that no other snapshot shares is retired as its own owner, one node per
step. A discarded candidate is reclaimed in the same way.

Every publication advances the Session's publication counter twice: once
before its first store that a reader can see, and once after its last store.
The registry owns the counter. As a result, anything that a reader keeps under
a counter value read between publications is outdated before the next
publication becomes visible. A definition that a publication makes readable is
always read under a later counter value than any value read before the
definition existed. The counter's parity indicates whether a publication is
between its two advances. While one is, a stack summary takes nothing from a
cell, because words read on both sides of a store are not consistent with each
other, and the counter value that the summary would be kept under outlasts the
store. The counter is never reused and holds no snapshot. It serves only as
the key for what fibers remember. The counter belongs to one Session so that
one Session's publications never change what another Session's fibers reuse,
and so that what a fiber allocates depends only on its own run.

### Every reader reads the cell

Dispatch, `execute`, idiom recognition, and stack summaries all find out what
a word denotes in one way. They read the word's cell. When the cell is empty,
they call the resolver and then ask the registry to store the result in the
cell. A fiber keeps no resolution of its own, so no reader can hold a
resolution that the cells have discarded. Dispatch and `execute` resolve an
empty cell in bounded steps and may load a module. A reader that inspects a
word before the word runs resolves it in one call, and it treats a miss as a
word about which it knows nothing.

A word with no link also has a cell: the cell for its spelling written in
core, which is the place that the resolver assigns to such a word. When the
word runs, this cell is found or created by the same keyed lookup that every
producer of links performs, and then the word runs as a linked word does.

What these readers obtain is borrowed for the turn (§9), and it is not kept
past the turn. What a fiber remembers about a source word across turns holds
no definition. It is the summary of the word's body, stored in a table of
constant size, found by the definition's address, and valid for one value of
the publication counter. Under one counter value, an address read from a cell
or a directory belongs to one definition. Another definition can occupy that
address only after the first is reclaimed, and the new definition becomes
readable only through a publication, which advances the counter first.

### An execution site is the current root

An activation runs in one root, and its `ExecutionSite` is that root's
`RootId`, which is the same id that the words written in that root hold. The
activation's own definitions are stored in that root. Core, the session, and
each module name have one id for the life of the `Env`. An id is a label: it
is not reference-counted and is never retired, and the `Env` records which
root it denotes. When an activation's root belongs to a module, that module is
the one whose code is running. The site derives the module from the root
instead of storing it separately, so an activation cannot run in one module's
root as another module, or as no module. Core's root is the bootstrap fiber's
root, and only the bootstrap fiber holds the authority to publish into core
while core is built.

No site and no definition refers to an image. The only frame that holds an
image is a construction boundary. The boundary owns the image that its body
stages until the body completes and sealing takes the image. The few readers
that need an image find it in one of two ways. A definition word finds the
image being staged through the open construction boundary whose image has the
current root. Reflection finds the module's current registration by name, in
a view that it holds.

A module word runs in its module's root. Every other word runs at its caller's
site unchanged. A quotation applied as a value also runs at the caller's site,
whether `apply`, a combinator, `@attempt`, or a resumed load applies it. A
task runs in its spawner's root, and a protected test invocation runs as its
module. A fiber records which of these cases its root activation is, as one
tagged value.

Whether an activation may store definitions depends only on the fiber and the
root. A task may not define words in the session, because it runs in its
spawner's root without owning that root. A module's root accepts definitions
only while the module's construction stages them, whichever fiber runs the
construction. No combinator application and no `@attempt` changes either
condition. Therefore whether a word may define never depends on which
combinator reached it, and a site is only the root id.

A site holds no authority. What `@defm` may register is decided by the fiber's
registrant, which belongs to the unit that the fiber is running. Entering a
registering load sets the registrant to what that load may register: a found
file or the standard library. Leaving the load, by completing or by
unwinding, restores the value that the load's frame saved. A `@load` boundary
does the same for ordinary code. A task starts as ordinary code. No word and
no evaluation stores the registrant, so dispatch, `execute`, and resumed
lookups spend nothing on it. A prelude wrapper therefore grants no authority,
because it runs in its caller's unit.

This is a recurring architectural rule: facts about ownership, liveness, and
authority that depend on each other cross a boundary as one nominal value.

### A module is sealed once per generation

A module image is created with its name, either by `@defm` or by a loader
that has validated the name. The name is part of the image's identity.
Registration consumes the sealed image and publishes it under that name, so no
image is ever registered under a second name. An image refers to the root of
its name, and its construction body runs in that root, as the module's code
does after registration. While the construction body runs, `def`, `defp`,
`import`, and `importp` stage names in the image. Nothing staged is visible,
so the body cannot run a definition that it has made. When the body
completes, the module is sealed: the staged names become the image's
directory, and a name that was staged twice makes construction fail. Sealing
reads no body. While the body runs, the construction frame owns the image.
After the body completes, the sealing work owns it. Either owner discards the
image on failure, so a failure never registers part of a module. A
construction body that leaves values on its stack is refused before sealing,
so no image takes state out of its body.

Module documentation is a property of the image, like its name. Each kind of
construction obtains the documentation from its own source:

- A source construction consumes its annotation before the body runs.
- A native loader takes the documentation from the validated descriptor.
- A builtin loader takes it from its manifest entry.

Each records the documentation on the unpublished image, and the image owns
that reference until the image is retired. Therefore a reload never inherits
documentation, and `module-doc` reads whichever generation the name selects
when `module-doc` runs, exactly as a qualified call does.

Registration publishes the sealed image, and the directory that maps the image
owns it. A replaced image is reclaimed with the last directory that maps it.
Code of a replaced generation keeps running, because its activations hold it.
Each word that this code reaches resolves in the generation that is registered
at that moment, as a qualified name does. A construction body's own words
follow the same rule, so they resolve in the generation being replaced, or in
core alone when the name is new. Publication stays separate from reclamation,
as in read-copy-update.

The reserved qualifier `core` is handled before any registry work. When the
resolver splits a dotted spelling and the module segment is exactly `core`,
it looks the binding segment up directly in core. Therefore `core.dup` reaches
the primitive even from a session or image that has shadowed `dup`. Core is
not an image, and being nameable does not give it a module lifecycle. The
registry refuses the exact name `core`, and the registry is the single
boundary that owns registry names, so no later registration can capture the
qualifier.

### Module search is scanned once

A Session owns its search path and at most one catalog scanned from that path,
and it keeps both for its whole life. The first lookup that misses both the
registry and the embedded library starts the scan. The scan runs as ordinary
bounded work of the fiber that needs it. Each step reads one directory entry
and performs at most one bounded file read and one inert parse. The scan
publishes the catalog with a compare-and-swap, so when scans race, the first
published catalog is kept and the others are discarded. A published catalog
is immutable, except for each file's loaded flag. A failed scan is also
published, so every later lookup reports the same exceeded bound.

The scan uses the reader's inert declaration scanner, which public source
inspection also uses. The scanner reads adjacent top-level forms without
executing code and without descending into containers. A file's declarations
are ordered by nominal module-name ID, so membership checks are bounded, and
finding a name inspects each declaration once.

A found file loads under its own loading lease. The file is recorded as
loaded only after every module that it declares has been registered.
Therefore a racing request waits for the load, and `ecl test` never runs the
file twice. A registration made before a load failed remains, as a
registration made by a failing `@load` does. No runtime component reads
package manifests, locks, or cache metadata.

An import is a directory entry that refers to its target by module name and
binding name. Publishing an import loads no module and reads no other
directory. The resolver follows the entry when execution reaches the word, and
loads the target at that time. Therefore a load never waits on a module that
imports from it, and modules that import from each other need no loading
order.

Installed-application dispatch looks only beneath the executable's
installation prefix, and it does so before Session construction. An
application directory's `main.ecl` is the entry source, and the directory is
the Session's whole search path. The startup directory remains the caller's.
This keeps application resolution independent of project discovery, and it
grants no separate execution mode and no application-specific runtime
authority.

Application metadata is published through the same staged-file owner as
ordinary filesystem writes. Its create-or-replace commit performs one
descriptor-relative rename after the complete contents are sealed. Before the
commit, cancellation and failure leave the staging owned by the driver, which
retires it. After the commit, the destination owns the published contents, and
cancellation cannot undo the commit.

A found file registers only the modules it declares, so the Session's one
registry holds every registration and no name has a second, file-local
meaning.

### Loading resumes a lookup

When a lookup or a primitive reaches a word that refers to an unregistered
module, it is suspended. Meanwhile the loader searches the embedded
standard-library manifest and then the search path, as `ENVIRONMENT.md`
describes. The continuation records how to resume, in one of three ways:

- dispatch the exact word again;
- replay a primitive, after restoring the primitive's operands; or
- only load.

Each way resumes against a view that holds what the load published. None of
these mechanisms is part of the language contract.

Test discovery for the project root enumerates the root's files that declare
modules, rather than the public module names. Requests for source only and
qualified requests share the file loading leases and the loaded flag, so
discovering a file that is already loaded does not evaluate it again. Each
request verifies the publications that the file declares. Test authority
covers the whole registry, so a test descriptor's module and test name
identify its registration.

## 5. The frame machine

`machine.zig` is a first-order abstract machine. Its state is a current
quotation and instruction index, an operand stack, an explicit frame stack, an
execution site, and at most one active work driver. The explicit frames hold
the ecl continuation independently of the Zig call stack.

The closest standard description is a defunctionalized CEK machine: control is
the current quotation, the environment is the `ExecutionSite`, and the
continuation is a tagged `Frame`. ecl adds its visible operand stack and the
application, scheduler, module, and error boundaries required by the language.

Only the machine edits the continuation. Three of its own subsystems live
outside `machine.zig`: module loading, module construction, and failure
delivery. These subsystems need more access to the continuation than a
primitive may have. They must open a load or construction boundary, run a
registering source in place of its caller, and take the pending failure and
unwind. Each subsystem performs those operations through an opaque view of
the Fiber (`Loading`, `Construction`, or `Unwinding`), and only the machine
creates these views. A work driver declares the view that it needs as the
first parameter of its `advance`. The public start paths hold only the Fiber
and refuse such a driver at compile time. Therefore code can obtain a view
only from the machine or from a driver that already holds one.

### Explicit frames hold the continuation

`Frame` is one exhaustive tagged union. Its variants represent:

- suspended evaluation;
- invocation-effect completion checks;
- combinator and isolated-application continuations;
- resumption after qualified loading; and
- transactional boundaries such as `@attempt`, module construction, and
  stateful application.

Each variant owns exactly the fields that are meaningful in its phase. A
transition consumes one state and constructs another, so continuation modes,
publication phases, and teardown all have an exhaustive representation.

A call of a module word is checked when the calling word was written outside
the called word's module, wherever the call runs. The word itself fixes this
boundary, as it fixes everything else about the word. Declared effects at a
module boundary belong to the language invocation, not to the return of an
implementation callback. Input contracts are validated before execution, and
the frame stack owns output checking until successful completion. Builtin and
native invocations keep a suspended caller beneath that check. Their current
activation is tagged as an invocation rather than as source dispatch, so it
holds the calling context without the authority to execute the caller's
remaining forms. Driver replacement, parking, and nested quotations all
complete above the same boundary. Loader replay can dispatch only the retried
invocation before it returns to that invocation. Failure and cancellation
unwind the boundary without checking successful outputs, and native
transactions have no separate lifecycle for effect checks.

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

That ordering is part of the machine's design. Because of it, a driver
completes before the parent evaluation resumes, cancellation is checked at
bounded safe points, and frame resumption cannot dispatch past work that the
continuation installed.

Dispatch itself has two cases. A form that is not a word moves a retained
value to the operand stack. A word whose cell is filled runs the definition
that the cell holds. For a builtin that belongs to no module, dispatch runs
the code that the cell holds directly. For any other definition, dispatch
schedules its source body, invokes its builtin, or starts its native call. In
every phase, including bootstrap, dispatch reads no publication counter, and
the only fiber state that it reads is the handle to the cells. A word whose
cell is empty, or that has no cell yet, is first resolved through the
explicit-lookup driver, which fills the cell. Then the word takes the same
invocation path.

### Tail position reuses control

A non-tail call saves the current evaluation in a frame. A tail call replaces
the current `(code, ip, site)` state, after it first secures the callee's
owner. Combinators mark their documented tail positions in the same
continuation machinery, so tail recursion and iteration consume constant frame
space. `linrec` applies the same quotations at every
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
suspends holds the exact continuation that it must resume.

An application declares how its quotation uses the stack beneath it. There
are three modes:

- in place, on the caller's stack;
- isolated, behind a hard floor; or
- measured, over a soft floor. Where a hard floor refuses a read below it, a
  soft floor admits the value instead.

The three modes differ only in the floor, so they share one launch
vocabulary. That vocabulary is used when the application starts and for each
quotation that it applies next. The floor, and everything that moves it, has
one owner: `floor.zig`.

A measured application's substack starts empty. When an operand check finds
too few values, the floor admits the missing values: the frame retains a copy
of each one, and the floor is lowered to include it. As a result, a
quotation's footprint is the sum of what its words required, which is the
stack effect that the quotation presents from outside.

Every operand check compares against one guard depth. That depth is the floor,
unless an admitted original has been returned to the substack. Returned
originals are recorded by position, and the first check that reaches one
consumes it. Only an implicit restore returns originals. An implicit restore
happens after a guard's test or a cleave's quotation, where the combinator
consumed nothing. A copy records whether the floor beneath holds the same
value as an original, either because the floor beneath admitted the value for
this floor or because the value was already one of the floor beneath's
returned originals. An implicit restore puts such a value back as a returned
original of the floor beneath. A word that puts values back (`dip`, `dip-n`,
`above`, `below`) is an ordinary stack operation that produces those values,
so its effect under a soft floor is the effect of the shuffle that it
replaces.

One bounded finalize step serves every measured word. It runs in three steps,
in place on the stack:

1. It removes the returned originals from the region.
2. It places the region. The region is kept beneath or above the restored
   originals, dropped after a guard's test, or collected for a cleave.
3. It pushes the originals back in order.

A spread's quotation keeps what it consumed, so a spread's region is
collected and its originals are released instead. Therefore the guards keep
no checkpoint: a test takes what it requires, and the finalize step gives it
back.

Soft floors nest: each one is chained to the floor beneath it, and underflow
still happens at the hard floor beneath them all. Whatever sets a floor over
another floor keeps the floor beneath as one value, either a hard depth or a
soft floor. This holds for a boundary, an isolated application, and a
measured application alike. Therefore a boundary or an isolated application
inside a soft floor stops that soft floor from admitting values while the
boundary or application is open, and restores it when it closes. A frame
alternates its applications between a soft floor that its context keeps in
place and the caller's stack, by specifying the launch mode of each
application. In this way a guard runs its tests and its actions under one
frame.

A quotation's footprint can also be read before the quotation runs. A stack
summary is the exact count of values that a quotation takes from beneath and
the count that it leaves. The summary is composed from the quotation's words.
A word contributes to a summary if it is a literal, a builtin whose declared
effect is exact, a lowered locals operation, a source word (through its
body), or a combinator applied to literal quotations (under that
combinator's own rule). One walk reads a quotation in this way. The walk
tracks which values are literals that the code pushed, through the words that
only move values and through locals, and the walk states each combinator's
rule once. A summary is that walk keeping nothing of a value but its
position. A scalar program (§7) is the same walk keeping a register for each
value.

Any other word has no summary. This includes a word that reaches itself, a
native word, and a word whose call is checked because it was written outside
the module that defines it, since that check reports the depth that it found.
The words themselves determine which words these are, so a summary depends
only on the quotation and the publication, wherever the quotation runs. A
quotation or body larger than a constant size also has no summary. Therefore
the walk is bounded by a constant, and an absent summary is always a correct
result.

A summary depends on what the words that it read resolve to, so nothing keeps
a summary past a publication, and a redefinition of a word, or of anything
that its body reaches, takes effect in the next summary. The fiber remembers
a body's summary for its definition. The fiber remembers a quotation's
summary for the quotation, in a table of constant size whose entries hold
their quotations. As a result, a fiber may keep alive that many quotations
that it would otherwise have released.

Summaries are an optimization, and no program can detect them. Code that acts
on a summary must leave the stack, the failures, and the accounting of every
enclosing floor exactly as the soft floor would have left them. A cleave or a
spread whose quotations all have summaries, and whose inputs are within
reach, runs each quotation in place over copies of the inputs that the
quotation consumes, and removes the consumed inputs once at the end. The
other measured words keep the soft floor, because for them reading a summary
costs as much as the admission that it would replace.

### A list may run flattened

When a quotation literal is passed directly to a core combinator, no other
code can reach that quotation as a value. Therefore applying the quotation and
running its forms in the combinator's position compute the same result. The
first time a fiber enters a code list at a site, it rewrites the phrases of
this kind into one flattened list. The fiber remembers the flattened list for
the current publication, in a table of constant size beside its summaries,
and later entries run the flattened list. The words inside an expanded
quotation stay ordinary forms and are resolved when execution reaches them.
Core is built with every list as written.

Flattening is an optimization, and no program can detect it. Three mechanisms
ensure this:

- Each flattened phrase begins with a guard. The guard runs the phrase as it
  was written, and skips the expansion, in three cases: when the list was
  flattened under an earlier publication, when the values that the expansion
  takes for itself are not within reach, or when a tail application must
  receive the evaluation's tail authority. A guard therefore never fails, and
  any failure reported is the one the written phrase would have reported.
- Beside the flattened list is a record of where each form was written. The
  machine reads every position that it reports from a running list through
  this record, so a failure, a call site, and a source name all refer to the
  written quotation.
- A flattened list keeps running after a form that ended every list it was
  written in. At that point the evaluations of those lists would have been
  exhausted and would have passed their activation on. When the flattened list
  is suspended at such a point, it gives borrowed access to its activation and
  is traced under no word, so a failure's trace holds the same words that it
  would have held without flattening.

`apply` needs nothing except the quotation. `dip` holds its protected value
in a local across the quotation, and a read of a local counts back from the
newest binding. Therefore `dip` is flattened only when the quotation has a
stack summary, because code with a summary leaves no local of its own bound.
The rewrite reads a list once, so it reads a quotation's counts under its own
bound on length, which is longer than the bound under which a remembered
summary is kept. For the same reason, a local is treated as holding the
literal that it was bound to only across forms that have summaries. A cleave
or a spread also needs what each quotation consumes and leaves, so every one
of its quotations must have a summary, and it holds its inputs in locals as
`dip` holds its one value. After each of its quotations, it checks the
publication, and it fails in the same way as a cleave that runs by its
summaries, because a summary read under one publication says nothing about a
quotation run under another. The measured words `above` and `below` are
flattened in the same way, according to what the summary says their quotation
consumes, and they make the same check. When they run as written, they
measure what the quotation consumes while it runs, so they have nothing to
check.

A call of a source word is also flattened when its arguments are quotation
literals and its body can run in place without any observable difference. The
body can run in place when it runs where its caller runs, is reported as
itself, does not reach itself, and binds locals only as its first form, where
the guard takes the place of the word's own arity check. The body is put in
place of the call, with those arguments ahead of it, and a local that the body
binds to one of those arguments counts as that literal where the body applies
it. For each inlined word, the record keeps what its activation would have
recorded, and a failure's trace is read from the record: first each inlined
word around the failing form, then the evaluation's own word. Each entry is
present when an evaluation of one of its lists would still exist.

Within one publication, a position in the table keeps the first list that
took it, and a second list that maps to the same position runs as written.
Therefore a record leaves the table only when a new publication occurs. A
record that may still be running then waits until the fiber's evaluations
have returned below the lowest height at which the record was entered. At
that point nothing can refer to the record, and it is retired. This condition
depends only on the fiber's own stack, so what a fiber allocates and frees
depends only on its own run. The waiting records have the same bound as the
table. While they are at their bound, the table does not move to a new
publication, and lists run as written. A fiber therefore holds a constant
number of records however long it runs at one height, and releasing them is
bounded work.

A quotation applied as a value runs under the provenance that applying gives
it, and it binds its locals as part of no word's body. If it ran in place, it
would take the enclosing list's provenance and become part of whatever body
that list belongs to. Therefore a list whose provenance would change keeps its
phrases as written. A quotation that binds locals is expanded only behind a
guard that, according to its summary, can never leave the binding short of
values.

Only a list that the reader made from source is considered. A list that a
program builds while it runs is a new list each time, so the table could only
read it once and discard it.

### Failure is a bounded machine transition

Language errors are ordinary dictionary values wherever a program can read
them, but the live Fiber holds a compact internal `EclErr`. On failure, one
`FailureDriver` performs these steps:

1. walks explicit frames to collect the language trace and each entry's
   call site;
2. resolves module-local diagnostic spellings;
3. looks up in the source archive the span of each call site, and the
   failure's location after moving it out through any helper activations;
4. materializes the error dictionary; and
5. unwinds frames, locals, and operands in bounded steps.

`@attempt` is an explicit catch boundary that converts the result to an
`{ok ...}` or `{err ...}` envelope. Without such a boundary, the Fiber fails
and the Session restores its stack checkpoint. No host exception or host stack
frame becomes public error data.

## 6. All work is bounded

Every operation whose cost can grow with user input must make resumable
progress. This includes reading, hashing, equality, rendering, list and
dictionary construction, pervasion, sorting, imports, module loading, error
unwinding, cancellation walks, and destruction.

The rule is stronger than “check cancellation in long loops”: there must be no
long loop or recursive cleanup hidden inside one nominal scheduler step.

### Cursors make continuation state explicit

Small algorithms return `poll.Progress(T)` with `pending` or `complete`.
Streaming algorithms add `item`. Nested traversals store their work in
non-relocating chunk stacks or lists. Machine-integrated operations install a
typed `WorkDriver`, which owns its cursor, temporary values, source location,
and cleanup behavior across yields.

One `WorkBudget` is passed through all nested work. A child returns its
unused allowance to its parent, so the whole nested operation stays within one
scheduler quantum.

Host-side construction or inspection, and construction or inspection that is
provably bounded, may drive a cursor synchronously. Worker paths retain the
cursor state and yield to the scheduler.

### Construction avoids relocation in cancellable paths

A result of known size is allocated exactly once and filled in bounded ranges.
A result whose final representation is known only after traversal is built in
fixed chunks, followed by one polled materialization pass. This keeps
cancellable algorithms away from repeated relocation or rehashing while they
partially own user data.

Consuming APIs state what happens on every exit. An owned input is moved into a
driver, returned to the caller, or retired, making append and publication
ownership exact under failure.

A driver replacement prepares its successor, with independent ownership of its
inputs, before it retires the installed continuation. Installation therefore
cannot fail. The driver's declared storage policy selects the retirement path
at compile time. Only a driver that can be stored inline and is owned through
a field can release the inline driver storage. A self-owned driver with a stable address
retires its complete allocated state.

### Boundedness includes retirement

Reclamation competes with evaluation for scheduler service. A final release
detaches a retirement record in O(1) work, and release cursors later walk the
graph. The scheduler arbitrates between ready execution and retirement for two
reasons: a program that is always ready to run must not prevent memory from
being reclaimed, and a large retired graph must not make cancellation latency
proportional to the size of the whole graph.

Backpressure works as follows:

1. The release domain counts each newly retired owner as backlog until the
   owner's final step. The count includes the time while a drainer holds the
   owner and the time across continuation requeues.
2. When the backlog is above a watermark, the root and worker schedulers stop
   granting ordinary evaluation slices. Throttled evaluations wait in FIFO
   order outside the runnable queue.
3. Each wake owns a reserved slice admission, so a new evaluation cannot take
   it. The number of outstanding admissions is bounded by the number of
   executors, including the root.
4. Cancellation removes a waiter from the pressure queue without acquiring
   admission. Wait delivery and terminal task work remain runnable.
5. Root and worker evaluation use the same admission protocol, and relieving
   the pressure wakes idle executors.
6. An admitted evaluation makes at least one transition. After that, it
   yields at the next machine step boundary if the pressure has risen.

As a result, producers that are already running cannot keep allocating for a
whole instruction quantum after the backlog fills, and a reserved admission
always makes progress even if the pressure rises again. Slices that were
already admitted, and descendants of retired owners, may still add work. The
watermark therefore bounds the accumulation across evaluation turns. It does
not bound live program data or the size of one retired graph. Retirement is
runnable destruction of unreachable owners. It never waits for an evaluating
task to end a borrowed access.

Retirement has its own quantum of object work, independent of scalar kernel
polling. Backpressure, not a ratio between those quanta, prevents producers
from continually outrunning reclamation. Root and worker turns attempt
retirement without waiting behind another drainer, and then return to
execution and control. Blocking host settlement joins the remaining work at
the public turn boundary.

The domain grants one execution claim for destruction, and no other executor
may take queued work that this claim owns. Enqueue and claim release update
the work's availability while they hold the domain queue lock, and wakes are
delivered after the lock is released. Continuations combine their wakes into
one until the claim is released, but relieving evaluation backpressure remains
a separate wake event. A worker checks availability under the scheduler lock
before it parks, so a publication of available work either happens before
that check or wakes the parked worker.

Sessions whose worker pool has not started, and blocking public turns, also
settle retirement or transfer it. The memory that remains after readers drain
must be bounded by the live state or the peak simultaneous state, independently
of the number of past publications.

## 7. Pervasion, kernels, and guarded idioms

The general frame machine defines evaluation. Bulk array operations move flat
data through closed typed kernels while scalar behavior and the generic
recursive path remain authoritative.

### Pervasion owns shape descent

Primitive scalar operations extend over lists and dictionaries according to
the language's conformability rules. Generic pervasion walks nested values with
bounded cursors. Collection owners centralize selection, traversal order, shape
preservation, and dictionary behavior for every caller.

Transposition owns only its first two axes. Its validation cursor checks the
kinds and widths of the immediate rows in bounded turns, and then
materializes columns, keeping each element as a whole value. It never calls
the recursive shape cursor to validate element contents. Recursive
rectangularity remains the contract of `shape`. Table conversion supplies the
known output width when an empty axis cannot record that width in a list
value.

When descent reaches a specialized flat leaf, a typed kernel processes it
through `support.Kernel`, and any other shape takes the operation's generic
path. The source audit enforces this rule on the kernel files: a function in
them that starts a driver itself fails the build, unless it is listed as
structural, with its reason.

Unary and binary kernel selection produce opaque static plans. A plan binds
operand classes, result storage, and the specialized loop together. Shared
preparation acquires the readers and the output from that plan, for both
direct and nested pervasion, so callers cannot choose a loop independently of
its storage contract. Loops are instantiated only for class and shape
combinations that can be reached. Allocation, ownership transfer, and driver
setup stay outside the expansion over operations and representations, while
the bounded element loops keep their concrete types. The executor is
instantiated once per result representation and broadcast shape, and a plan
contributes only its loop. Therefore a new storage class adds loops but never
adds executors. A class pair on which an operation faults at every element is
treated as unreachable.

An operation whose result does not depend on operand order compiles one loop
per unordered pair. The other order, and a broadcast scalar on the left, run
that loop with the operands exchanged. Whether a loop is shared depends on the
shape and on the real-first policy. When a real operand meets an integer leaf,
the real-first policy decides the mirrored order, and a pair of a scalar and a
leaf whose operation mirrors neither order keeps a separate loop for each
broadcast shape. Where loops are shared, a loop's vector width depends on the
pair rather than on its order.

Sequential reductions use the same separation. A static plan accepts
accumulator classes that become stable after at most one scalar operation, and
the plan selects the path for both the recognition guard and the entry. A
seed whose class will change takes part in the first operation with its
original type, and the result of that operation, not a conversion made
beforehand, determines the stable accumulator. That step shares the fiber's
work budget and keeps its original scan position. The driver owns only stable
state, and it does not change the reduction order, the scalar faults, or the
consumed inputs. Empty reductions and a singleton `fold1` skip this
transition, as they skip the reducer itself.

A reduction whose accumulator is itself a list steps through pervasion. After
its first step, a fold owns each intermediate accumulator, and it transfers
that ownership to the step's cursor instead of giving the cursor borrowed
access. The cursor then owns the value on every outcome. An admitted root
leaf may be claimed as the step's output buffer, and an unclaimed root is
retired with the cursor. Only the root operand is passed this way, because a
descended element belongs to its spine. Borrowed seeds and retained scan
outputs are only lent to the cursor.

### Scalar semantics remain the oracle

Typed loops implement the same conversions, overflow rules, fault indices,
float bit behavior, equality, and output representation as scalar evaluation.
A typed loop either decides the output width before its first write, or
retains enough information to report the same first fault. Ordered folds and
stable comparisons preserve their semantic order in typed storage.

Flat inputs are read in one of two ways. Outside `support.Kernel`, they are
borrowed through retaining `LeafReader` capabilities. In a kernel that
`support.Kernel` runs, they are read as `heap.leafElements` views under the
references that the executor holds: the caller's references while the kernel
runs inline, and the driver's own references after the kernel continues past
its turn. Outputs are built through `LeafWriter`s, which publish once, or
through a claimed unique input whose element width is compatible. Mutable
access and the proof of its ownership are always delivered together as one
capability.

`support.Kernel` is the only place that decides whether a typed kernel runs
inline or as a driver. A kernel defines what one range computes. The executor
charges the work, holds the operands, abandons the output on a fault, and
publishes the output, so the decision and its bookkeeping are written once. A
search declares `done` and stops when it finds its result. A kernel whose work
depends on an earlier pass, such as `where`'s fill after its count or
`grade`'s merge passes, declares `next` and runs in phases, and each phase has
its own position space. Inside pervasion, a kernel that cannot finish in its
turn is wrapped in a small type-erased driver in the cursor's frame. In that
case only the operation's own root operand may become the output, because an
element that only its spine holds would pass the uniqueness claim, and
reusing that element would take the spine's buffer.

Faulted blocks are replayed through the shared scalar semantics before any
block output is published. The replay reads the retained input capabilities
in logical order. The owned root of a reused buffer keeps its original
representation until final publication, even when the result changes numeric
kind at the same byte width. Sharing this rarely used path adds no work
outside the block that was already charged. A fresh `LeafWriter` buffer
aliases no input and is not read until `finish`, so a vector block may be
computed in that buffer before its faults are known. A claimed input buffer
is written over its own operands. Each position is stored only after its
operands are read and, for a checked operation, only after its vector is
known to have no fault. Therefore the replay begins at the first faulting
vector, whose operands are intact. No other code can read a claimed input,
because the operation owned it alone, and the input is released only when the
operation fails.

A vector block's fault mask equals the scalar fault set exactly, and it is
tested once per block, so a replay always finds the fault that triggered it.
Float arithmetic can keep the mask exact at low cost, because its only fault
is a NaN result.

Scalar broadcasting reads a repeated operand in stride-zero style, avoiding an
array of copies. SIMD is permitted only behind a closed policy whose scalar
prologue, vector blocks, tail, and fault reporting preserve the same contract.

### Idiom recognition is guarded, source-preserving fusion

Some compact quotations express a useful bulk operation, but without help the
interpreter would split that operation back into many steps. `idioms.zig`
matches a small closed table of quotation shapes against two kinds of
candidate: the quotations passed to selected combinators, and the words that
follow a builtin that can begin a phrase.

Recognition applies only to user code. No definition's body is a pattern,
because an operation whose fused path would cover every input it accepts is a
builtin. Therefore a reflected source definition is always the code that
runs, recognition never replaces a definition's frame, and a fault inside a
recognized application is reported at the user's own word.

Recognition is guarded by binding identity. Every word in the pattern must
denote, from where it was written, the builtin that the table entry expects
from the core or standard-library modules. Shadowing, code that escaped from
another module whose bindings differ, a literal of the wrong shape, or any
other mismatch selects the combinator's generic path. A quotation is checked
when it is passed, against the definitions that are current at that moment,
because user definitions can change. An iteration over a finite collection
remembers the recognition result for a phrase that its quotation passed. Like
every other result that a fiber keeps, that result is valid for one value of
the publication counter.

Every site uses one matcher over one table. Recognition always happens when a
core word executes, whether the code around it was written inline, passed to
a combinator, built by `cons`, or held in a definition. Therefore a phrase
cannot be recognized in one of those places and missed in another.

A builtin can begin a phrase that the words after it in the same code
continue. For example, `list [rows columns] reshape sum` folds the columns of
the list's one buffer instead of building the rows that `sum` would fold. As
another example, `x (q) cons apply` or `x (q) cons dip` runs `q` with `x` on
the stack, as calling `(x q...)` would, without building that quotation. This
holds for every first element, because `cons` stores its first element as
data: a symbol enters as a quoted occurrence, which the built quotation would
push.

Every kernel family binds its words through one comptime wrapper derived from
the table. When the primitive of a word that can begin a phrase starts, it
checks whether the words after it continue a phrase, in the same way that a
combinator passes its quotation to the matcher. Every other word keeps its
primitive unchanged and spends nothing on this check. A new phrase needs only
a phrase entry, and an entry whose first word is not a kernel word fails to
compile. A primitive that is reached other than as the word being dispatched
does not attempt a match. The following words are checked against the current
definitions when the phrase runs, so a user definition of `sum` takes effect
for the phrase, which then runs as written. The phrase consumes those words
instead of dispatching them, so it reads their cells as dispatch would, and a
phrase on every iteration costs one cell read per word. The words run as
written in three cases: a word reached other than from a source position, a
phrase split across a definition, and a shape that the fold cannot take. A
fault inside the phrase is reported as a fault of the last following word.

Numeric arithmetic has one compiled form, the scalar program. A scalar program
is a run of numeric or char constants, stack words, and core numeric
operations, compiled to a straight-line function over registers and executed
one block at a time through the typed kernels. The walk that reads a stack
summary (§5) also compiles scalar programs. Therefore a program accepts
exactly the combinators over literals that a summary reads, except `if`. A
quotation literal that one of those combinators applies is compiled in the
combinator's position, and it consumes and leaves what the soft floor would
have counted. As a result, the program holds the quotation's operations and
no application, and a fault inside such a quotation reports the quotation it
was written in. Locals are registers under other names. A source word cannot
appear in a program, because nothing that a fault could report would keep the
word's body alive.

Every numeric word reads a char as its codepoint, so a char input or constant
is an int inside the program. A char that the program passes through without
reading it remains a char. A quotation passed to `each`, `zip-with`, `fold`,
`fold1`, or `scan` is compiled whole, over the inputs that the combinator
supplies, and it behaves exactly as the quotation applied per element: the
first fault of an element is raised before the next element starts. Only a
quotation passed to one of these combinators is compiled. Arithmetic written
in straight-line code runs its words one at a time, because finding a run
there would mean inspecting the following words on every dispatch, and that
costs more than one pass over the operands saves. A register whose value
varies along the list has the class that its operation produces outside a
program. Therefore a mask stays one byte per position, and a program's result
has the representation that its words would have produced one at a time. A
register whose value does not vary is an int or a real.

A `(constant match?)` quotation passed to `stencil` writes the mask of windows
that match the constant without building the windows. It applies only where
every window can be decided on flat data, comparing element with element with
no structure to walk, and where `stencil` would apply the quotation at least
once. Any other list, width, or constant takes the generic path.

The `(len) each` list idiom reads the stored lengths of the children into a
typed result under the normal work budget. Dictionary inputs keep the
generic `each` semantics, and invalid elements keep the source word's failure
site.

A binary numeric word passed alone to `fold`, `fold1`, or `scan`, over an int
seed and int or byte lanes, runs as one typed sequential loop. This includes
the boolean words. The loop produces the same results and first fault as the
scalar semantics, and any other shape takes the generic path. A scan of a word
whose result is 0 or 1 produces a mask and is stored as one. A recognized
`fold1` reduction keeps the original input and starts after its first element,
so it never materializes a tail. An empty fold returns its seed, and a
singleton `fold1` returns its sole value, without invoking the reducer.

A reduction over rows applies a whole row in one charged step when the
accumulator and the row are typed leaves of one class and length, and the
operation keeps that class. Each element goes through the scalar semantics,
so the results and the first fault, with its element index, are the same as
the per-row cursor's. A row that the remaining budget cannot pay for is
processed by the per-row cursor instead. Arbitrary quotations keep the generic
application semantics. For a quotation passed to a combinator, the guard
result lives only for that application and is discarded afterward, so a
redefinition is checked again.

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

A `Fiber` is a green execution context. A submission, the prelude, a task
body, and host-driven loading each get one. `@attempt`, `@load`, and module
construction run as boundary frames inside the fiber, so one fiber holds a
stack of nested units. A fiber's role is one tagged value. A root fiber may
define words. A task fiber may not, and it records the constructor that built
it. Therefore no fiber can be a task that defines words or a root that a
constructor built.

The scheduler may run Fibers cooperatively on the calling thread or on a fixed
worker pool. Both modes use the same machine, queues, wait protocol, task
tree, and retirement domain, so cooperative mode gives deterministic tests and
allocation-failure tests the same semantics as worker execution. When both
ready work and retirement are available, they alternate. Seeded exploration
randomizes the order within each pair of turns, and it services both classes
in each pair, so neither class can be passed over for more than two contested
turns.

### The policy is a functional core with an imperative shell

`scheduler_core.zig` defines closed state machines for Fiber execution, waits,
registration, task scopes, evaluation admission, and the executor's choice
between ready work and retirement. Given a state and an event, it returns the
only legal decision. `scheduler.zig` owns mutexes, atomics, queues, workers,
timer infrastructure, and the effects of those decisions. `turn_core.zig`
does the same for a fiber's turn. It decides the budget charge, whether more
work may start, whether a cancellable completion checks for cancellation
before it passes execution on, and what the Fiber does after a driver steps or
yields. Every yield states one of three reasons: the driver parked, the driver
waits on something outside its own work, or the driver is settling work that
must not be interrupted by cancellation.

This split lets exhaustive switches reject invalid transitions, and it keeps
locking policy out of semantic decisions. Verification also tests the real
shell, publication ordering, and reclamation paths under workers and
sanitizers.

### Fuel and drivers define safe points

Each Fiber has dispatch fuel. Fetching a form spends fuel, and so does
resuming a finished application continuation. A long primitive spends bounded
work through its driver. When the fuel is exhausted, the machine checks for
cancellation and yields. A scheduler slice therefore has a bound that is
independent of the total size of the source or of a collection, even for a
body that dispatches no form.

A fiber has one kernel budget per turn for its logical work. Every cursor takes
the budget that its caller passes and passes the same budget to the cursors
that it drives. Therefore nested work cannot start an allowance of its own, and
work is charged by the cursor that does it, when it does it, never in advance
by a cursor that hands it on. Before backend I/O, a byte write is limited to
the allowance that remains after encoding, and it is charged for the bytes
moved. Exhausting the budget ends the turn, including when a driver completes
or delivers output, so no successor driver or evaluation runs on an exhausted
allowance. An ordinary cancellable completion handles exhaustion by polling for
cancellation before it passes execution on, even when the body that follows is
empty. The next turn begins with a fresh quantum, and the charge that exhausts
the quantum polls for cancellation. Only an owner creates a budget. The owners
are the machine, for a fiber's turn; the scheduler and the port builder, for
their own steps; and a blocking helper, for work that no fiber owns, over an
input whose size its caller bounds.

A driver distinguishes progress from waiting. An unfinished step keeps the
turn while the budget lasts. A driver that must wait for another fiber, for
the host, or for its turn at an admission permit ends the turn. A bounded host I/O
transfer explicitly ends the turn even without parking, because compute
progress and a host yield are distinct driver results. A cursor of many small
steps therefore costs one turn rather than one turn per step, and a wait never
spends the budget on polling.

A slice reports these two endings separately. An exhausted fiber is still
runnable, so the root starts its next turn without giving up its host thread.
A root that stopped to wait, to settle, or to relieve backpressure yields the
thread, unless its own retirement turn left work, because that work is then
the progress it waits for. Fairness for the root comes from releasing and
reacquiring admission on each turn, not from the host yield.

The machine checks for cancellation before each driver step, so a driver does
not repeat that rule. A driver whose step must run regardless of
cancellation, or must act before the check, declares that it performs the
check itself. Some work must finish regardless of cancellation, such as a
failure unwind, a completion's cleanup or retirement, and output delivery
after state publication. That work draws on the budget, but it always ends
the turn when the budget is spent, instead of continuing through a charge that
could check for cancellation. Failure entry detaches any installed native
driver before it unwinds frames. A suspended driver owns the stack handoff
that it needs. It cannot keep a mutable slice of the operand stack while
another continuation runs, and a park request defines who owns its payload
until delivery, cancellation, or teardown.

### Tasks form a lifetime tree

Spawned tasks register atomically under a `TaskScope`. A task scope cannot
finish until its descendants finish, cancellation propagates through the
tree, and closing a task scope stops new children before teardown advances.
This is the structured-concurrency rule that lets a parent own the resources
that its children borrow.

Task scopes, fibers, and units are different granularities. A `TaskScope`
exists in exactly two places: the session's root task scope, which every root
fiber shares and which closes only at exit, and each `TaskRecord`. `@attempt`
and module construction are boundary frames inside the fiber that runs them.
Such a boundary is a stack floor to which a failure truncates the stack; it
takes no checkpoint and owns no task scope. `@load` opens the same kind of
boundary over a source file after the file is read. Combinator applications
open no task scope and no boundary. A spawn registers under the nearest
enclosing task scope, so a task started inside an `@attempt` outlives the
`@attempt`. The constructor primitives refuse to run while a
module-construction boundary is open anywhere in the frame stack, so an image
never owns a task and modules stay pure code.

Task handles refer to write-once task records. Construction, active
execution, and published terminal results are distinct tagged states. The
task becomes reachable after its execution and its parent membership are
stable. A cancelled task that is ready to run is prevented from dispatching,
and cancellation itself performs no allocation.

Every `TaskRecord` owns a `Mailbox`. The mailbox is a separately
reference-counted object. It is created with the task record and closed in
the terminal transition, before the fiber's stack is released. The mailbox
never points back at the task record or its result, and an `` `address ``
value holds a mailbox reference and nothing else. Therefore addresses can
travel through mailboxes without creating a cycle. `task.send` refuses task
handles. It finds them with a bounded walk under the sender's work budget,
which enters only generic spines and dictionaries and accepts a flat
specialized list in one step. Mailbox waits are external-readiness
registrations on the wait-set arbitration described below. Each one is keyed
for a message or for space and has its own resume family, so an expired
deadline resumes the receiving driver and produces a value instead of raising
an error.

Waits use explicit wait sets for one task, any task, a join, or a deadline.
Setup publishes the wait only after all registrations are ready. Completion,
cancellation, and timeout contend through one arbitration state, so exactly one
result owns delivery and cleanup.

A parked root owns a separate completion rendezvous with exactly one waiting
thread. Publishing the root's resume and returning to the waiting thread
synchronize on that rendezvous's lock, so publication finishes before the
waiter's storage can be reused. Idle executor threads cannot consume its
notification.
Worker-pool roots wait for completion without competing for the executor queue,
while cooperative roots continue servicing bounded work until completion.

External readiness uses the same arbitration rather than a parallel scheduler.
`external.zig` supplies nominal type-erased readiness and scope-member
handles whose callbacks state ownership on registration, failed registration,
wake loss, cancellation, and detach. A task-scope membership is the
scheduler's own member node, which holds the one consuming detach authority.
Ports and resources compare owning task scopes through an opaque scope
identity and never refer to the task-scope type. A process pipe or terminal
event may wake a Fiber, but scheduler code never imports process backend
types. Detaching an external member happens in this order:

1. The member is unlinked.
2. Every list, token, and cancellation-cursor reference is released, and so is
   the member capability itself.
3. Only the node's final release decrements the task scope's child count and
   publishes quiescence.

Therefore scheduler and allocator teardown cannot run ahead of the cleanup
that a membership callback performs.

Process and network registrations share one lifetime protocol for keyed wait
lists. Each registration retains its backend and its wake target until a
consuming cancellation. Notification delivers the wake while the registration
is still linked under the backend lock, and only then unlinks it, so
cancellation cannot release either owner during delivery. Backend predicates
and wake reasons remain local to the resource whose state they test.

Process pipes and sockets use the same fixed-capacity byte queue and bounded
transfer drivers. A read owns its active reader through materialization. A
write's encoding and transfer phases each own the ordered write ticket;
completion consumes it and leaves only buffer cleanup. Backend adapters map
resource failures and readiness into those shared transitions, preserving
backend-specific error data and shutdown semantics.

A native work driver that must wait stores its driver and park request in one
variant of the exhaustive continuation union. This is the external equivalent
of the task join/work cleanup states: no side-band pointer can outlive the
stack window or be deinitialized twice when readiness races cancellation. A
deadline timeout clears any attached work driver before publishing its result.

A process record has exhaustive phases: constructing, running, closing,
terminal, and reaped. Independently, a private process-group authority has the
variants `running`, `grace`, `kill_issued`, and `retired`. Only its nominal
`OwnedGroup` payload contains the child handle and the PGID. A transition
consumes that payload before it sends a signal. The grace timer holds only the
matching escalation identity, and `kill_issued` and `retired` permit no
further signal.

Separate bounded stdin, stdout, and stderr queues let each pipe advance
independently. A full queue pauses only its producer. A background wait
publishes one immutable `Child.Term`. POSIX children are created as
process-group leaders. The supervisor handles leader termination in three
steps:

1. It detects leader termination with `waitid(..., WNOWAIT)`.
2. It performs the consuming TERM-to-KILL cleanup of the group.
3. Only then does it reap the leader.

Until it is reaped, the leader keeps its PID reserved, so the PGID cannot
be reused while cleanup retains it.

Descendant cleanup and abortive resource closure are distinct termination
requests. An escalation holds its nominal identity without acquiring the
authority to discard output. Output after a natural exit remains subject to
backpressure until readers drain it. The immutable leader result becomes
readable after accepted stdin settles, without waiting for output consumers,
but joined resource retirement still waits for every pipe activity. The
runtime activity group holds one pin on the process record across startup,
all joined jobs, and synchronous cancellation setup. Callback return retires
borrowed activity, and backends never receive a lease that they could release
separately.

Root retirement closes activity admission and keeps the completed outcome
until the last activity drains. Then the runtime publishes the reaped state
and returns live capacity under the record's lock, releases its execution pin,
and detaches the task-scope membership. Startup rollback follows the same
transition, so an outstanding cancellation callback delays the return of
capacity even when no root thread started. Reading the reaped state ends the
execution lifetime of the native process resource. Therefore reaping the group
leader cannot suppress group cleanup, and it cannot publish task-scope
quiescence while cleanup still owns process-group authority.

Stdin moves independently through the states `open`, `closing`,
`closed_cleanly`, and `broken`. `proc.run` cannot publish success until it
reads a terminal stdin state, so a late background EPIPE is still reported
even after all input entered the bounded queue. The ECL `proc.run`
composition uses separate tasks for input, for each output stream, and for a
registered wait exchange. It handles task completions in the order in which
they arrive, so a blocked sibling cannot hide a failed collector or pipe
operation. A containing task owns the resource, and task cancellation joins
that ownership before the caller receives a deadline or transport failure.
Capture retains bounded chunks and materializes the final byte lists through
ordinary resumable list operations. Deadlines use the scheduler's shared clock
and task wait arbitration.

Every `proc.write` call acquires its nominal write ticket when the call
reaches the primitive, before resumable byte validation and encoding. A driver
owns exactly that ticket until completion or abandonment, so a later call
cannot overtake an earlier call while the earlier call yields. An optional
process deadline stores its presence separately from its duration. An absent
deadline is unlimited, and a present zero duration expires immediately.

The `host` builtin is classified with the host-backed standard-library
primitives. Reading the startup directory borrows immutable storage from the
Session's metadata snapshot, and it cannot create launch authority. Reading
the executable path uses the host I/O interface and a fixed path buffer. A
self-owned driver with a stable address retains either borrowed value while
bounded UTF-8 materialization is pending, and it retires partial output
through the ordinary scheduler release domain.

### Filesystem operations use direct bounded drivers

Filesystem words dispatch directly to runtime drivers. Input encoding, path
validation, traversal, transfer, result construction, and retirement keep
resumable state and run under the ordinary scheduler allowance. Scalar metadata does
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
state owns rollback, and the accepting state owns the socket, the wake
descriptors, and the registry entry together. Closing wakes the acceptor and
retains those three objects until the controller returns. Retirement first
detaches the acceptor under the listener lock, and then destroys its storage
outside that lock. Terminal publication follows descriptor closure and quota
return, so after joined cleanup the address can be bound again. An acceptor
failure closes its resource instead of silently restarting it.

Both task scopes and resource-dependent activity groups publish initial
membership and ownership atomically, with storage prepared before locking.
The backend's activity belongs to the service's group. Transferring the service
changes scope ownership without detaching that activity or its cleanup duty.
The service joins the group before cleanup becomes observable. An initialization
failure before group attachment still closes and joins the private backend.

An accept exchange occupies its FIFO lane through cancellation acknowledgement
and controller return. Address operations progress on a separate lane. The
acceptor consumes the kernel backlog only for an outstanding accept permit
with connection capacity available. Prepared permit storage is allocated
outside the listener lock; linking and admission under the lock do not
allocate. A permit's exhaustive state owns candidate storage through waiting, failure, or closure,
an accepted socket and its reservation, or no payload after consumption. Permit
removal moves that payload out under the lock and reclaims it after unlocking. A waiting
permit consumes no connection capacity. Failed and cancelled handoffs dispose
of their own payload exactly once.

An accepted socket holds its close authority, its quota reservation, and its
immutable local and peer addresses together. The accept exchange moves it into a new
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
permits hold FIFO turns, including during resumable byte validation, so the
bytes of each call remain contiguous. Finishing output rejects new writers
while preserving admitted turns and queued bytes, and sends directional EOF
only after they drain. Peer EOF leaves buffered input readable and the reverse
direction open.

Graceful shutdown refuses new writes, drains accepted output, and then shuts
the socket down. Abortive closure discards queued output and interrupts polling
through the wake pipe. A transport failure records one terminal reason and
wakes observers; buffered input precedes that failure. Socket retirement closes
descriptors and releases connection capacity only once, independently of the
remaining identity references. No worker holds a descriptor outside this owner.

The acceptor registry gives borrowed access only to live wake pipes, and it
removes a record before it closes that record's descriptors. Returning
connection capacity wakes acceptors that are blocked on quota without taking
their listener mutexes. The registry mutex is a leaf in the lock order, so no
listener or connection mutex is acquired while it is held. Session teardown
joins the task scopes that own resources and settles retained values before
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
deadline cannot enter the heap. A `TimerNode` holds its deadline only inside
its `linked` membership, so a detached node has no instant that could be
misread. Both timed primitives call the scheduler to check the deadline before
they park, and they raise `` `overflow `` from the word itself. The
registration path repeats the check. If the clock crosses the boundary between
the two checks, the registration path selects the `overflow` wake reason.

`clock.sleep` is the same wait, with nothing to wait for except the clock. It
has its own `ParkRequest` variant and `WaitKind`, owns no task value, registers
no task record, and reaches the timer branch of `WaitSet.advanceSetup`
through the ordinary states. Park results are typed by operation. `ParkResume`
has one family per request kind: `task_wait`, `sleep`, `external`, and the
root-only `scope_closed`. `WaitSet.materializeResume` switches first on the
wait kind and then on the wake reason. Therefore a sleep can produce only a
`SleepResume` (elapsed, cancelled, io, overflow, out_of_memory), and a task
wait can produce only a `TaskWaitResume`. The machine's resume switch is
exhaustive per family. Because of this, the error from a cancelled sleep
reports that the fiber was sleeping, and the error from a cancelled readiness
wait reports that the fiber was waiting for host readiness, instead of both
using the wording for a task wait. Cancellation, `Io`, and allocation failure
go through the same arbitration, and delivery retires the timer entry through
the same `removeTimer` before the owner is woken. A zero duration has already
expired when the deadline is captured, so the fiber parks and is enqueued
again without the timer thread.

Every clock read inside the scheduler goes through `WorkerScheduler.now`.
Under a `manual` clock, the timer thread never waits with a host deadline.
Instead, it blocks on its wake event, which `advanceManualClock` sets after it
stores the new reading, and it reads the clock again after every wake.
Therefore the next heap check reads an advance that happens before the event
is reset, and the event delivers an advance that happens after the reset.
Shutdown is unchanged. Closing the root task scope cancels sleeping tasks,
their waits retire their timer entries, and the heap is destroyed only after
the timer thread has joined.

### Scheduling is nondeterministic; joins define deterministic observations

Workers may execute ready Fibers in any order. Determinism is restored where
the language specifies an order: join materialization, indexed `any` results,
and collection assembly. A cooperative executor can choose its ready order
from a seed, so that a result that should not depend on scheduling can be
checked against many orders. Random kernels address their output by an
explicit key and counter, so parallel scheduling does not silently change a
deterministic stream. Host entropy is a separate boundary that needs its own
authority.

The executor shares service among task dispatch, wait delivery, cancellation,
and retirement. No class may monopolize a worker indefinitely, and the root
blocking turn settles retirement even when the worker pool has not started or
is otherwise idle.

## 9. Publication and reclamation

Environments, bindings, module directories, generations, and task results all
publish information that other threads read concurrently. They use one common
pattern:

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

A running turn is itself a reader of the registry's snapshots. A fiber
registers one reader when its turn begins and removes that registration on
every exit, and it holds no registration while it is parked or queued.
Nothing superseded during a turn is reclaimed before the turn ends, so
whatever the turn read from a directory needs no further evidence of liveness
during the turn. A cell extends this guarantee to a pointer that was read
with no view at all. The argument has three parts:

1. What the cell holds: a pointer to a definition that a directory owns.
2. Who writes and reads it: the registry writes the cell under its writer
   lock, and fibers read it during their turns. The store and the read are
   sequentially consistent, like the publisher's own operations.
3. Why the pointer stays valid. The registry empties the cell before the
   directory that owns its definition is superseded, either in the same
   critical section or earlier. So a turn either reads what the store left
   in the cell, or the epoch flip that would reclaim the definition counts
   the turn as a reader, and that flip waits for the turn to end.

Snapshot readers are counted by epoch, so reclamation never needs an instant
with no reader. The publisher has two epochs, and one of them is current. A
reader counts itself under the epoch that is current when it starts. A
writer, and any reader that leaves its epoch with no readers, may flip the
epoch under the writer lock when the other epoch has no reader. A directory
superseded while an epoch was current is reclaimed only after a flip away
from that epoch and a flip back, and one of those two flips waits for every
reader that could have loaded the directory. Reclamation therefore lags a
supersession by at most two flips, and each flip waits at most for the turns
that are running when it happens. A held view counts as a reader of its epoch
for as long as it is held.

Inspection capabilities return metadata, or cursors over a held view. They do
not expose raw module roots, mutable directories, owner factories, or a way to
upgrade to execution. An upgrade, where one is allowed, consumes a distinct
capability that an owner issues.

### Publication state is tagged ownership

Multi-phase handoffs use tagged unions whose variants own exactly the metadata
valid in that phase. Examples include provisional versus published module
registrations, constructing versus active versus terminal tasks, and draft
versus committed state applications.

This representation may be larger than a flag plus nullable fields. When that
space is required to encode the invariant, the size ceilings for frames and
state are raised, together with an explanation.

### Memory ordering belongs to each publisher

Every lock-free publication of more than one field documents its
happens-before relation. Writers initialize the payload and the count metadata
before they publish a reachable head. Readers register, acquire, and validate
in the order that matches replacement and reclamation. Each weaker ordering
requires a proof for that publisher, and debug assertions serve only as
secondary checks.

The comparison with RCU explains the split between removal and reclamation.
The proof for each publisher covers ecl's specific combination of reference
counts, reader epochs, views, mutex-protected commits, and deferred cursors.

## 10. Standard code and native extensions

The interpreter starts with a small trusted core, then builds most vocabulary
as ordinary ecl definitions and modules.

### Prelude and standard modules retain source authority

`prelude.ecl` is embedded and evaluated during Session construction to
populate core. It runs through the ordinary frame machine in a root whose
storage is the core-building authority, and core is then sealed before any
ordinary unit starts. `stdlib.zig` is a compile-time manifest of embedded
source modules and host-backed modules. Embedded modules take precedence over
filesystem search, so a stray file cannot silently replace shipped code. Their
names are also reserved, like `core`: only embedded loading registers them, so
user code cannot replace one. That exemption belongs to embedded code, not to
everything that embedded code runs: a quotation that a stdlib word applies
runs with ordinary provenance. A qualified stdlib name therefore resolves to
the same module from every root, and this is what lets prelude and stdlib
bodies call one another without depending on their caller.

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
complete declaration that contains the implementation, spelling, effect, and
documentation. Installation validates that declaration and publishes its
metadata directly. Primitive families own their declarations, and the closed
operation enums own the kernel spellings. The source audit checks semantic
spelling conventions across all classified production sources. Documentation
completeness and effect syntax are compile-time requirements, both for a
builtin module's own documentation and for each of its words. Validated
static descriptors pass those declarations to a shared runtime installation
path, which keeps the declaration order and the same contract for ownership
and failure cleanup. One effect-element grammar validates every effect: the compile-time
check of builtin effect text and the runtime check of definition annotations
and native descriptors apply the same rules at each level. A nested quotation
effect is a single element of its enclosing effect, so the index of the
top-level separator alone fixes a word's arity, and nested effects never reach
the boundary check.

Port operation declarations bind documentation, typed handlers, lanes, and
supported exchange endpoints together. Built-in and extension bridges derive
selectors from the same ABI-independent declaration types. Registered lane
metadata is authoritative; controller invocation does not select a second lane.
Both bridges dispatch the handlers that those declarations contain. Extension
modules generate their selector bindings from the registered declarations;
public names may differ from local endpoint names without coordinating IDs.
Named endpoint references generate private masks before publication, and the
masks reject resource-owned or repeated endpoints in an operation's exchange
set. A controller's borrowed endpoint fixes its issuing kind, owner,
transport, and direction when it is acquired, and it expires when the
controller returns. Their opaque types
expose only the matching directional operations. Transport outcomes distinguish
EOF, cancellation, and failure; buffered accepted data precedes failure.
A complete controller byte write holds one shared FIFO writer admission across
bounded chunks. A transport-owned wake epoch closes the gap between a pending
write and its blocking wait, including cancellation and predecessor completion.
Structured construction uses one bounded controller driver for typed backends
and the extension bridge. Sending, returning a result, and creating a child
complete their prerequisite validation within that driver. The ABI transmits
semantic construction requests, not the advancement states of the interpreter
or the builder. Cancellation is checked between construction quanta before
publication. Construction requires an opaque invocation authority that the
controller lane creates. Each public mutation settles its bounded internal
work before it returns, and worker code cannot construct this controller
facade or obtain its advancement state.

Each Session I/O service owns its registered library instance and a complete
I/O backend. A module candidate publishes sealed capabilities as literal word
bodies, and it pins its instance until publication or abandonment. Capability
values retain that identity independently of service cleanup. Factory and
selector facades share their sealed registration storage. The registration
owns the instance pin and the descriptor index, without a separately
allocated dispatch wrapper. Module registration binds the Session I/O backend
inside the adapter, so module loading does not select a resource backend.
Retained issuer metadata has no backend discriminator. Factories register
through one opaque opening interface. Under that interface, bounded
configuration validation precedes admission, resumable openings own their
partial work, and resource initialization precedes stack publication.
A capacity rejection may invoke a descriptor-owned bounded diagnostic lifecycle
without reserving another resource or controller. Its typed opening owns the
request, native state, diagnostic continuation, instance pin, and retirement
record before publication. Reporting joins that private state; cancellation
transfers it to bounded reclamation while retaining the same instance lifetime.
A rejected opening has no resource-creation, endpoint, or commit authority.
The opening borrows its factory and validated request until retirement. It derives
its scheduler from the calling task scope and never receives an interpreter callback.
Bounded diagnostic details retain their values before the request retires. Factory
failures, resource initialization, and exchange results use the same
representation for reading diagnostics. Rejected openings own their
diagnostic state directly. Resource initialization and exchange results own
immutable, capability-free error dictionaries through final release,
independently of backend cleanup or ordinary result discard. A read of a
terminal state borrows that storage under the issuer's lifetime, and an
interpreter failure retains the bounded entries before it releases the
reading driver. Commit freezes publication of both the result and the
diagnostics. A stream failure is distinct from resource closure: a declared
activity may fail all resource transports while the backend keeps its
admission so that it can report its terminal state. Output buffers and
terminal EOF keep their existing order for readers.
Activity supervision may finish input admission or stop output production without
acquiring data authority. Finishing joins admitted writer turns; stopping ends
those turns immediately while retaining the accepted prefix and terminal facts.
Cooperative initialization owns its construction continuation until completion
or joined cancellation, including every partial validation and diagnostic value.
Controller, cooperative, and rejected-opening construction share value-request
decoding while retaining separate publication authority and execution progression.

The bundled `proc.core` descriptor uses the public native SDK instance lifecycle
for immutable process configuration and admission. Process resource metadata
pins its issuing instance through final reclamation. Connection metadata has
the same issuer lifetime. Its outgoing transport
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
cleanup, and completion interests. Reading and claiming a result go directly
through the common result owner. Neither operation admission nor reading an
exchange dispatches on a backend family or uses backend readiness codes.

Maintained applications own their policy and enter through ordinary ECL
execution searching their installation directory. Package locks, installed
packages, and source selection are application data. The core inert
record decoder is shared only by general metadata schemas.

The Git extension owns its native allocations, scratch repository, and joined
cleanup through the public port lifecycle. Libgit2 global options are serialized;
requests never modify the interpreter's environment or working directory.
Cooperative cancellation, finite network waits, and accounting bounds do not
provide process isolation or a hard termination deadline. Large archives are
transmitted through byte endpoints, and structured results contain the
resolved commit.

`http.server` is an example of the shape of a protocol module written in
source over host ports. It has one effect boundary: a single private word that
validates and encodes a whole response before writing it, and the source
audit restricts that word to its one call site. Malformed response values
stay ordinary data, and malformed wire output cannot be produced.

`fs` uses Session-owned filesystem authority and direct runtime drivers for
bounded operations and joined resource cleanup. Tar extraction shares those
filesystem facilities. `net` and `proc` are ECL modules over registered factory,
operation, and endpoint capabilities. The bundled network descriptor uses the
public native ABI, and it owns its immutable limits, socket state, and
admission counts in a Session-local SDK instance. Listener and connection
kinds have separate lifetimes, so accepted connections retain their instance
independently of the listener. Declared byte activities drain accepted output
and join before the socket is disposed of. No Session network owner and no
interpreter-facing socket adapter exists. The bundled process descriptor
likewise owns its native child, pipe, and supervision state through the SDK
instance and the common resource lifecycle. The process `run` composition
owns a child task scope. It drains both outputs alongside the input and
completion tasks, applies bounded capture and an optional task deadline, and
joins that task scope before it returns or raises an error.

### The native ABI is narrow and transactional

Distribution extensions participate in the exhaustive production-source audit.
Each classified source is embedded from its classified path, so diagnostics and
rule enforcement cannot diverge through independently maintained source lists.
Their build graph supplies only the public SDK, compiler target metadata, and
native dependencies, and the import audit rejects interpreter imports. The Git
snapshot extension runs as an ordinary registered port. Its controller
invocation owns the complete native object graph and private scratch repository
through joined teardown. One library admission lock covers libgit2
initialization, global configuration and allocator selection, fetch, export,
and destruction. Cancellation is checked while waiting for admission and
throughout cooperative backend work; it never releases ownership before the
controller has joined. Backend allocation budgets and deadlines do not
establish process isolation or hard termination bounds.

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
pin however the call ends. Therefore the instance's accounting outlives every
allocation charged to it. Extension code can access the bytes only for one
turn, so it keeps offsets, never addresses, in its continuation.

Host registration policy is copied and sorted during Session construction.
Name resolution and instance publication use the same immutable index, with
bounded binary lookup. A registered static descriptor enters the ordinary loader
and owns the same instance lifecycle as a dynamic image.

Host configuration is bound to a loaded instance by the module's name. An
extension can access only its immutable configuration bytes and its own native
storage authority, and no extension-facing lookup accepts a module name.
Resource-open arguments cannot replace this configuration. Native storage
accounting is serialized by its issuing instance. An explicit instance
resource policy owns independent capacity and controller storage, and
instances without a policy use the shared native-extension budget. Both
policies use the same resource lifecycle and return capacity after joining. A
private resource owner derives its execution mode from its validated
descriptor. Owners that are only cooperative have no controller executor and
no controller job reservation, and only they may admit resources without a
numeric resource ceiling. Owners that can use controllers reserve a finite
executor budget before publication. These alternatives share the same
admission gate, ownership transfers, and joined retirement.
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

Port views expose only their value kind. Forwarding retains the opaque heap
identity in the invocation's candidate table, including for a bounded path
inside an aggregate; it grants no backend access or scope ownership authority.
Nested reads and forwarding share one metered path resolver. Candidates remain
invocation-local, while aggregate builders own values retained across yields.
Tasks and modules remain unavailable as native value views.

Heap port capabilities distinguish factories, operation selectors, endpoint
selectors, resources, exchanges, and endpoints. The role is part of the opaque
heap representation and is checked together with backend identity before
payload projection. Only the resource and exchange roles hold authority to
transfer task-scope ownership. Borrowed roles keep their permitted use and the
issuer's lifetime without acquiring an independent task-scope membership. Their
constructors cannot supply transfer hooks. All resource producers use the
owning resource constructor.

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
its issuing instance. Repeated lookup shares that identity. Selectors hold
validated resource kinds, fixed operation lanes, and endpoint permissions, and
registration rejects duplicate endpoint identities and undeclared permissions
before it publishes any binding.

Resource lifecycle dispatch uses an opaque registered semantic interface
(port_resource.zig). A borrowed lifecycle capability requires a retained port
identity throughout its use. Each adapter reports joined cleanup through the
common controller service. Connection cleanup readiness is distinct from
draining the send ring, because handing the last accepted byte to the kernel
does not prove that the socket controller has joined.
Common close and shutdown drivers park on cleanup readiness for every backend.

HTTP exchanges share controller groups, external scope membership, terminal
failures, and byte transport with ports, without creating language port values or
participating in capability transfer. The Session's opaque HTTP service owns
configuration, admission, and execution authority, and the inherited runtime
context holds submission access. Each admitted request progresses from
preparation to owned active input, then to a joined response, and then to a
consumed response. Execution and Fiber materialization transfer one response
representation, whose bounded retirement also owns the request storage, so
failure and success use the same cleanup contract. One host controller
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
read access. A validated envelope holds its capacity reservation through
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
claim and cleanup boundary as explicit callers. It reads the result through
an inline error boundary and closes the exchange before forwarding that outcome,
without introducing a second task-scope owner for returned resources.

Configuration and initial requests cross a bounded validation boundary before
resource creation or operation admission. A nominal validated view grants
retention of their immutable roots. Controllers receive only read-only wire
views with bounded paths, never heap handles or allocator authority. Root
retirement follows the containing resource or exchange lifetime.

Ordinary native words may forward opaque port values. Registered factories,
operations, and endpoints grant resource authority through the common API.
Host-owned exchange identities hold suspended controller work independently
of ordinary native invocations. Cancellation notification is a bounded
concurrent callback, and initialization, execution, and cleanup belong to
host-owned controllers. Initialization precedes
all lane execution, and cleanup follows every lane executor’s completion.

The native resource owner reserves Session capacity before it attaches a
provisional resource record to its task scope. Initialization cannot run before
the heap identity, the membership, and the controller lifetime are owned.
Opening publishes an initialized resource to its caller, and a failed opening
closes and joins the provisional startup. Ordered lanes use the same FIFO
ticket boundary as network and process writers. A ticket holds its lane through
cancellation until execution acknowledges reuse and returns, or the resource
closes. The operation phase is the authority for dispatch and cancellation, so
no independent pointer to the active operation can disagree with it. The
registered operation selectors of native kinds declare lanes, which are
validated against a bounded classifier that does not depend on state. The host
partitions the total admission budget across lanes, so a saturated lane cannot
consume another lane's capacity for progress. Declared byte and message
endpoints separate scheduler execution from controller blocking. Every exchange
owns a validated structured request and only its declared endpoint transports.
Every admitted controller operation has a heap exchange identity and
independent scope membership. Retaining or forwarding an exchange preserves its
identity without changing that ownership. Forwarding shares use, while `@give`
moves ownership through the same bounded batch protocol as for resources.
Abortive cleanup retains the scope membership until controller return,
including recovery acknowledgement. The lane's post-return transition settles
that membership outside both operation and resource locks. Readiness
registration reads the terminal state under the same mutex as notification.
Lane admission starts in a preparation state that owns its FIFO reservation but
cannot execute. Opaque admission storage is allocated before acquiring the
publication lock, and a capacity rejection retains that uninitialized
candidate. Publishing the exchange handle and the task-scope membership makes
the ticket dispatchable. Cancellation can retire an unpublished reservation,
and a late publication cannot restore it or invoke the backend. Endpoint
borrows retain a tagged resource or exchange lifetime, independently of the
original heap handle. Resource transports are prepared before startup and
survive exchange retirement. Closure wakes their blocked transport, and the
root controller discards queued capabilities before scope detachment so
self-referential resource messages cannot prevent final reclamation. Controller
transport waits borrow a monotonic cancellation latch from their invocation.
Ticket cancellation publishes that latch before notifying resource queues and
their shared budget, without changing persistent endpoint state. Wait
predicates check the latch under the same transport lock as notification;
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
The common result owner holds an immutable terminal fact separately from its
available, claimed, or discarded value. Adapters publish terminal facts only
after controller return and cancellation settlement, and ABI errors are
translated before they reach this owner. Reading the completion remains
repeatable, while claiming consumes an available terminal value under the
receiving task scope's lock and the result lock. Replacing or discarding an
envelope detaches it under the result lock and retires it after unlocking.
Queue delivery and result claims share one publication transaction, which
takes the task scope first. Delivery owns reading, output preparation, and
claim arbitration, and drivers receive only values, readiness, EOF, or
terminal transport failures. A changed
snapshot requires reacquisition. Revoked child authority instead detaches the
undeliverable envelope under the source lock and transfers its cleanup to
bounded retirement after unlocking. It can never leave that envelope available
as a retry candidate. A task scope that has begun closing refuses a claim without
consuming its source. The receiving Fiber reserves stack capacity before that
transition, so allocation failure cannot consume a result without publishing it.
The driver's completion holds that reservation together with its owned output,
and only the machine loop commits it, after driver retirement and without
further allocation.

An external group (`scheduler.ExternalGroup`) owns provisional resources and
separately represents permanent parent dependencies. It admits only external
members and queues the scheduler's bounded cancellation cursor, and native
controllers cannot use it to re-enter ECL. Closing an external group pins its
parent until every child's final retirement has propagated. A resource's
controller joins its dependency group before it destroys backend state, while
an exchange retains its task-scope membership until its provisional group is
closed. The permanent dependency attachment owns both its scope membership and
its issuing parent identity. Controller parent-state projection validates that
attachment's module and nominal registered resource identity. Each native kind
owns a distinct identity token pinned by its module instance; names describe
kinds but cannot authorize typed state projection or child creation. Descriptor
validation rejects missing or duplicate tokens. Detaching consumes the
attachment only after child cleanup and controller join; consequently even a
child's destruction callback may use the borrowed native parent state.
Independent resources hold no parent-state authority, and task-scope transfer
preserves the attachment. Controller failures report both a terminal cause and
an operation or resource disposition. A resource failure retires its failing
exchange before closing the resource and interrupting dependent children. This
preserves the exchange's accepted output and its repeatable terminal result
while it prevents later admission. Cleanup remains asynchronous to the
reporting controller and joins all dependent work before backend destruction.
Exchange retirement follows its own ownership state. Resource closure marks
only outstanding lane members for abort; it cannot retroactively discard a
completed exchange's result or buffered output. Reading the terminal state,
claiming the result, and explicit exchange cleanup therefore remain independent
of the issuing resource's cleanup timing. Closed group metadata keeps its
allocation authority independently of the scheduler facade: a final
controller-retirement pin may outlive task-scope quiescence, but cannot require
scheduler access for destruction.

Validated roots hold a bounded attachment index. Results and queued messages
retain that index with their immutable root. The common resource boundary owns
their publication protocol. Only a resource registered with provisional ownership
support grants the ownership projection needed for atomic publication.
Resources that are already published remain shared uses when a message or a
result contains them. A claim runs in three steps. First, it takes a snapshot
of the unpublished child identities. Second, it prepares destination
memberships outside locks. Third, it revalidates while it holds the locks of
the receiving task scope, the source, the provisional groups, and the
children. Task-scope and child locks have stable identity ordering. A successful transition replaces
all provisional memberships together; stale snapshots grant no destination
authority. Replaced memberships and pins retire after unlocking. Published
capabilities are ordinary shared uses and acquire no new ownership on receipt.
Cancellation holds the identity of the issuing task scope and revalidates its
authority under the resource's lifetime lock. A cursor that retains an old
membership cannot cancel a resource after ownership has moved, even before
the deferred unlinking. Only creation that an owner issues installs a
dependency membership, and task-scope transfer cannot give a resource a new
parent. Releasing the heap identity closes unpublished resources, while
releasing controller, task-scope, and readiness pins releases metadata
without changing use.

Cooperative operation phases may continue within one executor turn. The turn
passes a consumable allowance, capped by the instance callback grant and by the
executor's remaining work. Extension work, and the transitions between the
callback, result publication, and operation retirement, spend that allowance.
An explicit yield, parking, a dependency, a cancellation unwind, or exhaustion
ends the turn. Each materialization advance retains its separate construction
bound; spending callback credits cannot prevent pending construction from
progressing. Publication and cleanup ownership are reserved before execution is
reachable.

Graceful shutdown closes operation admission and runs one registered callback
on an independently reserved control lane. Its terminal outcome is stable.
Abortive close interrupts that callback through the same bounded cancellation
path as other backend work. The root joins both operation and control lanes
before cleanup; callback return alone never grants cleanup authority.

Closing cancels active and queued work and prevents further admission.
Cancelling only a queued operation removes that operation. Cancelling an active
operation either closes the resource or invokes the resource's declared
recovery protocol. Recovery requires explicit acknowledgement of reusable
state; returning without it closes every lane. Close overrides recovery and
interrupts all active streams. Lane executors are joined before controller
cleanup, and the root controller is joined before scope detachment. The
internal port executor owns typed jobs and their execution guards. Its
retirement queue accepts only completed jobs and joins each before invoking its
retirement callback; a blocked backend cannot hold up another job's retirement.
Retirement callbacks perform bounded release and never wait for other jobs.
Executor shutdown closes admission and joins the reaper after all callbacks
have returned. Reusable job records are reserved against the owner's resource
limits before cancellation can require them; submission and retirement do not
allocate after preparation. Unused records need no initialization walk. One
additional record covers the retirement callback returning live capacity.
Network polling, process supervision, stream I/O, timers, and native callbacks
all submit typed jobs to this boundary. The native byte ABI is an adapter, not
the representation of built-in operations. Only running jobs receive the
capability to run and await child lanes; worker submission authority cannot
join or destroy executors. The resource owner joins completed controllers
outside ECL workers, so task-scope teardown can wait for cleanup without
blocking a worker. Closed heap identities retain their module pin independently
of backend cleanup. Session shutdown closes creation, settles resources and
calls, and releases native libraries only after those lifetimes.

External resource publication uses the shared boundary for attaching to a
task scope. Membership storage for a batch of up to sixteen resources is
prepared before the publication locks are acquired. Under the receiving task
scope's lock, one guard that an owner issued validates the source and commits
every membership together with the source's ownership transition.
Cancellation therefore finds either the whole batch or none of it. A failed
prepared allocation and a changed snapshot both release pins outside the
task-scope and source locks, without consuming the delivery. Terminal rejection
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
use that lock. The creator retains the provisional resource record until
publication or backend rollback completes.

Every native child holds a parent dependency during initialization, even when
its published lifetime will be independent. A distinct initialization-only
borrow permits native storage handoff without exposing it as ECL configuration.
Successful initialization consumes that temporary membership before publishing
readiness; failed construction retains it through joined cleanup. Lifetime
borrows require a dependent child and remain valid through its retirement.
Neither task-scope transfer nor an independent child's publication can turn
the temporary borrow into a lifetime dependency.

Native input-state leases are created only during resource initialization,
and each one validates both the declared kind and the registered instance.
The borrower owns a bounded collection of opaque leases. Each lease binds its
issuing resource record, the lifetime of the native state, and the joined
release. Temporary initialization collections and
resource-lifetime collections retire at their respective ownership boundaries.
Issuers close lease admission with resource admission and wait for existing loans
before private cleanup or finalizer execution. Because an unpublished initializer
can only borrow already initialized resources and operations cannot add persistent
loans, resource dependencies remain acyclic. Closing an issuer does not revoke an
admitted loan, because the borrower's task scope and resource lifecycle drive
its retirement.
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

All registered resources bind task-scope ownership and terminal publication
to an activity group that the runtime owns. The group's provisional state owns
startup rollback, and a successful submission transfers the root into the
executor. Draining owns the root outcome and every outstanding activity until
all jobs have joined and all borrowed callbacks have returned. Only that
transition can publish terminal facts, drop the group's execution pin, and
detach task-scope memberships. The backend does not supply an independent
reference or a claimed quiescence condition at completion. Retained value
references remain independent of this execution lifetime. A listener's
acceptor joins before terminal detachment.

An ordered controller lane binds its resource lock and owns admission,
dispatch, and queue retirement. Opaque prepared storage is allocated outside
the resource lock for both operations and writers. Admission under that lock
validates capacity, initializes and links the node without allocation, and pins
the operation or resource until retirement. Rejected admission retains the
prepared storage for reuse or destruction after unlocking. No unadmitted
ticket is held outside the lane, and cancellation and completion take no
separate lane argument. An operation payload and its ticket share one
allocation and one reference count. The queue's ownership and the reading
caller's ownership each keep that allocation alive independently, and only
their final release destroys the payload and the ticket. A writer allocation pins
its admitted resource until both its turn and permit ownership end. A resumable
callback retains its queue position and execution ownership between slices.
An active invocation owns a reversible or committed phase independently of its
slice progress. Granting commit authority and accepting cancellation share the
lane lock order. Committed execution keeps its terminal fact while yielded
retirement remains joined; cancellation cannot convert it into an aborted
invocation or release its queue ownership early.
Reversible suspended work remains cancellable, and it must resume to settle
its private state before queue retirement. Dropping the reading caller's
ownership does not discard that work.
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
children before the cleanup becomes visible to callers. Declared resource
activities share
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
it neither allocates nor mutates published values. A joined read of the
terminal state uses that selected report and retains its diagnostics even
after the resource closes.
Structured native message grants belong to the registered instance. Factory and
operation capabilities retain the issuer's immutable validation limits, and native
builders derive the same grant from their resource owner. Message footprint and
construction stack capacity are separate bounds: copying a large validated
aggregate occupies one stack position. Byte-list materialization owns a bounded
copy and advances incrementally. Chunked symbol construction owns an exactly
sized staging buffer until complete UTF-8 validation and interning settle;
partial input never borrows native memory across callbacks. Every construction
phase has its own joined cleanup. No request can choose its own policy or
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
transfers the resource into the receiving task scope without a listener
dependency. The service owns backend activity through a dependent group and
joins that group before resource cleanup becomes visible to callers. Both task
scopes and dependent groups use one atomic initial-membership publication
boundary.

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

Concrete native resource and exchange owners hold task-scope membership,
cancellation settlement, provisional child ownership, terminal results, and
readiness. Native backend state supplies ABI execution and transport; lifecycle
owners make cleanup wait for lane retirement and child closure. These owners
share controller lanes, task-scope transfer, and reclamation with direct resources
without a second generic backend interface.

Callback operations expose handles for reading and for cancellation. The
runtime claims the active turn under the resource and operation locks, gives
the callback borrowed access to a running capability that is local to the
invocation, and completes execution only when the callback returns. Executor
ownership is recorded under the operation mutex and ends before acquiring the
resource lock for queue retirement. Cancellation cannot interrupt a returned
callback that is still waiting for retirement. Reading the execution state,
cancellation, and acknowledgement all use the operation mutex. Only that
borrowed capability can acknowledge the cancellation of an active operation.
Callback cancellation can request acknowledgement or resource closure; it
cannot select the synchronous writer-release policy. Queue removal, successor
promotion, notifications, and release of the queue pin follow one runtime-owned
transition. Cancellation and completion still arbitrate under the locks;
ownership prevents callers from completing through another lane or freeing an
operation that its queue still owns.

Network and process writers receive a distinct permit that derives writes,
readiness, and retirement from its admitted resource. Incremental calls retain
the turn until finish or cancellation; retiring a queued writer preserves the
active writer. Retiring an active writer acknowledges that enqueueing has
stopped. Accepted bytes remain resource-owned, and socket duplex progress and
process stdin/stdout/stderr progress continue independently. Flush, process
reaping, stream EOF, and resource cleanup are separate events for readers. Native
callbacks may still mutate backend state after task cancellation, so their
lane requires acknowledgement and callback return before reuse.

Port capacity lives in factory-owned resource storage, bound to its issuing
owner and release policy. Initialization borrows the resource record being
constructed, and the factory returns capacity and storage on failure. No
separately copyable quota token exists. Terminal retirement returns the
allocation’s capacity once; retained metadata keeps the allocation and its
allocator without retaining quota. Limits, and the events that release
capacity, remain backend-specific: connection capacity wakes blocked acceptors,
process capacity follows reaping, listener capacity follows socket closure, and
native capacity follows controller joining. Retaining a closed value does not
retain a live-capacity reservation.

Network, process, and native ports share the same boundary for task-scope
transfer. Backends supply their locked lifetime predicate and their ownership
location. The shared protocol first prepares destination storage outside the
publication locks. It then revalidates the origin under the destination task
scope's lock and the resource lock, and finally links cancellation authority
and records the transfer together. Rejected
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

The console queries the terminal or the host for the facts that it can
determine, and it enables only the features that those facts support. An
unmeasurable terminal selects the canonical line reader. A measurable terminal
derives cursor placement through bounded redraw from the kernel's terminal
facts.

This is an instance of the owning-boundary rule: the sink that writes bytes
owns escaping for every producer upstream.

The standard streams are port endpoints (`standard_streams.zig`), of the same
`Endpoint` type that the network and process resources return. A Session owns
one input device and two output devices for its whole life. It publishes each
device as one endpoint value on first use, and it releases the values after
its scheduler has stopped. The devices are not resources, so no task scope
owns them and nothing closes them. An input read is a host read on the calling
worker, so a reader never parks and the device registers no readiness. Output
permits take FIFO turns: a permit behind the head of the queue parks through
the ordinary readiness registration and is woken when the head retires.
Therefore one call's bytes stay contiguous even when the scheduler
interleaves fibers. Beneath the permits, the console serializes whole writes,
and the text words also write at that level. As a result, a text write may
appear between the chunks of a concurrent byte write, but never inside one.

### The REPL is a host around the same Session

TTY detection in `main.zig` is the only path that constructs the line editor.
The editor owns UTF-8 edit storage and cursor movement. The reader owns
lexical completeness, the Session owns the listing of visible names, and the
console owns terminal effects. Opaque capabilities connect those layers
without exposing the Session and without pairing unrelated bytes and offsets.

The REPL accumulates physical lines into one `PendingSubmission`, calls the same
`Session.runUnit` used by scripts, and prints the same display rendering a host
could request. Ctrl-C discards the pending submission but keeps the Session,
so stack values, definitions, modules, and history survive into the next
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

Invalid combinations of allocator and reclamation root, task scope and
liveness, execution site and running module, stack base and continuation mode,
or provisional and published metadata should be unrepresentable in every
optimization mode.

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
Exact-size bulk builders write directly into typed leaves. Generic builders
that fill forward expose only their initialized prefix, and builders that fill
in reverse initialize placeholders under the work budget before any write.
Contiguous text construction keeps its decoding state in the output builder,
validates input bounds and hints, and commits exactly one append on
completion. Publication and abandonment share the transaction's normal
bounded retirement protocol. An append that yields has not consumed its
input. An allocation failure ends the call and leaves all partial storage
owned by that transaction. Native continuation records contain only scalar
state, tagged scalar unions, and fixed buffers. Their ceiling is 8 KiB, which
is large enough for bulk decoding without granting the extension any
allocation authority. Generic initialization, typed writes, and retirement
each remain bounded separately from the initial input scan.

Grouping owns a fixed-capacity hash index sized from the row count. Index
initialization, structural hashing, collision comparison, stable index scatter,
and dictionary construction are independently resumable. Composite row identity
is read through pinned columns; only distinct keys acquire materialized lists.
Grouped reduction walks top-level selectors directly and retains its operands
through comparison and output publication, preserving selector order without
gathering temporary value lists.

Flat integer selectors gather whole elements from typed and generic source lists.
Generic gathers retain their source and selectors until completion, own only
the initialized output prefix, and materialize through the shared list boundary
so narrowing remains identical to general indexing. Traversal, publication,
and retirement remain separately bounded.

### Separate publication from reclamation

Build before the lock, commit in constant time, and retire after unlocking.
A reader uses storage that a snapshot owns either within its turn, where the
turn's reader epoch keeps the storage alive, or across turns, under a view
that it holds. After delayed readers release their registrations and
settlement runs, the remaining retired memory must be bounded.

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
