# ecl — interpreter architecture

## 0. Purpose and authority

This document states the invariants of the ecl interpreter, the representation
that enforces each invariant, and the reason for each choice. It does not define
what a program can observe. Three other documents are authoritative for
contracts, and this document cites them instead of restating them:

| Document | Authoritative for |
| --- | --- |
| [SPEC.md](SPEC.md) | Observable language behaviour |
| [STDLIB.md](STDLIB.md) | The shapes, limits, and failures of each shipped word |
| [ENVIRONMENT.md](ENVIRONMENT.md) | Modules, packages, host data, native modules, and the `ecl` command |

When an implementation choice described here conflicts with one of those
contracts, the contract wins and this document is wrong. Recorded performance
measurements belong in [PERFORMANCE.md](PERFORMANCE.md), which states no
contract.

The interpreter has one execution model. A program is a quotation, and a
quotation is an ordinary list value that programs can also build, inspect, and
pass around as data. The interpreter runs those same list values. Each word is
resolved when execution reaches it, against the definitions that are current at
that moment (§6.2). There is no bytecode, native-code, or JIT-compiled tier. The
rest of the architecture exists to keep that one model correct under
redefinition, array specialization, concurrency, cancellation, and module
reload.

## 1. Terms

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
- **Scheduler executor**: A thread that runs fibers and advances
  retirement: the host thread while it drives a root unit, or a scheduler
  worker. The documents do not use "executor" alone, because the kernel
  executor and the controller pool are different things.

### Names and resolution

- **Root**: A namespace that holds definitions: core, the session, or one
  module name (`env.Root`). Each root has one `env.RootId` for the lifetime
  of the `Env`. Other uses of the word take a qualifier: root unit, root fiber,
  root task scope, filesystem root.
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
  image turns its recorded names into its immutable directory. Core is sealed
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
- **Module instance**: One loaded native module: a pin on its native
  library, its validated descriptor, its host configuration, and its
  native-memory account (`native_module.ModuleInstance`). Pins on the module
  instance keep it alive.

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
- **Drain claim**: The right of one thread to destroy a release domain's
  queued owners for one bounded step (`heap.ReleaseDomain.ExecutionClaim`).
  At most one drain claim exists for a domain at a time. It is unrelated to
  claiming an exchange's result.
- **Drain**: To run retirement until the release domain's queue is empty.
  Only a host owner may drain with blocking (`heap.HostCleanup.drain`).
- **Borrowed**: Describes access to a value without holding a reference to
  it. Each borrowed access is valid only for a stated extent, such as a turn
  or the life of a view.
- **Publication counter**: The session's count of registry publications.
  The counter starts at 1, and the registry increments it before and after
  each publication. Therefore it is even while a publication is in progress
  and odd otherwise. Fibers use it as the key of the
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
- **Kernel executor**: The one generic driver that runs every typed kernel
  (`kernel_support.Kernel`). It decides whether the kernel runs inline or as
  a driver, how its work is charged, which references hold its operands, and
  when its output is published or abandoned.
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
- **Controller pool**: The controller threads of one `port_controller.Owner`,
  together with the reaper thread that joins them. Scheduler workers hold
  only its submission handle (`port_controller.Executor`), which cannot join
  a thread or destroy the pool.
- **Execution group**: The object that runs one resource's controller jobs
  or cooperative steps, and joins them before the resource's terminal fact is
  published (`port_controller.Group`).
- **Terminal fact**: The final outcome of a byte transport or an exchange,
  such as end of stream, failure, or completion (`port_bytes.StreamPhase`,
  `port_result.Result`). Once published, a terminal fact never changes.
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

## 2. The system at a glance

### 2.1 A submission passes through one pipeline from source bytes to output

The `ecl` command creates one Session and passes it source one submission at a
time. A submission is one REPL logical line or one whole script (see SPEC,
*Starting a unit*). The submission then moves through these stages:

```text
source bytes
    │
    ▼
UTF-8 lexer and resumable reader ──► source archive (provenance)
    │  quotation values
    ▼
frame machine ─────────────► names, cells, and module images
    │
    ├──────────────────────► primitives and guarded idioms
    │                                 │
    │                                 ▼
    │                         typed array kernels
    │
    ├──────────────────────► work drivers and the task scheduler
    │                                 │
    │                                 ▼
    │                         ports and external resources
    ▼
values and error values
    │
    ▼
printer and console
```

First, the reader produces ordinary list values, and it records where each list
came from in the source archive. Then the frame machine runs those values. A
primitive may install a work driver, and the driver may yield to the scheduler
many times before it produces a value. Finally, the printer renders the result,
and the console writes it. The Session owns every object in every stage (§3).

### 2.2 Each subsystem has one set of files that owns it

The table groups the source files under `src/` by the section of this document
that describes them.

| Subsystem | Files | Section |
| --- | --- | --- |
| Host and Session | `main.zig`, `session.zig`, `startup_environment.zig`, `internal.zig` | §3 |
| Reading and provenance | `lexer.zig`, `reader.zig`, `reader_cursor.zig`, `reader_types.zig`, `locals.zig`, `spans.zig`, `formatter.zig`, `doc.zig` | §4 |
| Values and storage | `value.zig`, `heap.zig`, `list.zig`, `dict.zig`, `intern.zig`, `equal.zig`, `text_buffer.zig` | §5 |
| Names, publication, and modules | `env.zig`, `binder.zig`, `snapshot.zig`, `modules.zig`, `module_construction.zig`, `module_search.zig`, `module_lookup.zig`, `load.zig`, `module_prims.zig`, `definition_prims.zig`, `reflection.zig` | §6 |
| Frame machine | `machine.zig`, `prims.zig`, `combinators.zig`, `floor.zig`, `stack_summary.zig`, `flatten.zig`, `lower.zig`, `failure.zig`, `error_value.zig`, `driver_completion.zig` | §7 |
| Bounded work | `poll.zig`, `turn_core.zig` | §8 |
| Kernels and idioms | `kernels.zig`, `kernel_*.zig`, `idioms.zig`, `resolution_plan.zig` | §9 |
| Scheduling and tasks | `scheduler.zig`, `scheduler_core.zig`, `external.zig`, `park.zig`, `mailbox.zig`, `task_prims.zig` | §10 |
| Ports | `port_*.zig`, `native_port.zig`, `byte_ring.zig`, `standard_streams.zig` | §11 |
| Filesystem and HTTP services | `filesystem_port.zig`, `filesystem_stream.zig`, `directory_resource.zig`, `directory_stage.zig`, `directory_order.zig`, `resource_issuer.zig`, `http_service.zig` | §11 |
| Standard code and native modules | `prelude.zig`, `prelude.ecl`, `stdlib.zig`, `stdlib/`, `native_module.zig`, `native_descriptor.zig`, `native_call.zig`, `native/` (the `ecl-native` SDK) | §12 |
| Output, console, and REPL | `print.zig`, `console.zig`, `line_editor.zig` | §13 |
| Verification | `tests/`, `test_prims.zig`, `source_audit.zig`, `fuzz_root.zig`, `oom_root.zig` | §14 |

The directories under `extensions/` are native extensions, not interpreter
components. Each is built against the `ecl-native` SDK and uses the same native
ABI that a third-party extension uses (§12). The process extension
(`extensions/proc`) and the network extension (`extensions/net`) are linked into
the executable. The Git extension (`extensions/git`) is a separate `.eclmod`
artifact that module search finds like any other native module.

### 2.3 ecl combines known techniques into one design

| Concern | ecl's choice | Relationship to prior art |
| --- | --- | --- |
| Program representation | Quotations remain ordinary lists. There is no retained AST and no bytecode. | Extends Joy's model of programs as quotations. Conventional AST and bytecode pipelines are the neighbouring designs. |
| Evaluation | One first-order loop over explicit tagged frames | A defunctionalized abstract machine adapted to a concatenative operand stack (§7) |
| Binding | Each word occurrence holds the id of the cell for its place, and the place records the root the word was written in | Attaches binding context to each identifier, as Flatt's scope sets do, but reduces the context to one root because ecl has no macro expansion |
| Data performance | Recursive pervasion, with flat typed leaves and typed kernels | Applies the APL, J, and K approach while keeping one semantics across every physical representation |
| Memory | Precise atomic reference counts, ownership passing, copy-on-write, and reuse of uniquely referenced storage | Shares the reuse insight of precise reference-counting systems such as Perceus. Values are acyclic by construction, so precise counting reclaims everything. |
| Fast phrases | Guarded recognition of a closed set of source phrases | Shares the dispatch economics of interpreter superinstructions. Each recognition is temporary, and the source definition remains the reference behaviour. |
| Concurrency | Green fibers in a structured task tree, run cooperatively or by a fixed worker pool | Gives tasks the nested lifetimes of structured concurrency |
| Live publication | Immutable directory snapshots, immutable definitions, and deferred reclamation | Combines the separation of removal from reclamation in RCU with Erlang's coexistence of old and current module code |
| Authority | Opaque owners and narrow capabilities, one per operation | Uses object-capability attenuation inside a trusted native process. Native extensions remain inside the memory-safety boundary. |

The design has one performance thesis: keep dispatch simple and predictable, and
spread its cost over large operations on flat data. A change to the code
representation or to dispatch revises that thesis. Therefore performance work
normally belongs in representations, kernels, and work drivers.

## 3. The Session and its units

### 3.1 The Session owns every runtime lifetime

Every object that the interpreter creates while it runs a program has an owner
that leads back to one Session. `session.Session` is an opaque handle to
heap-stable state, and that state holds:

- one `heap.HostOwner`, which holds the allocator and the release domain;
- the environment, the module registry, the persistent operand stack, and the
  source archive;
- the scheduler and the root task scope;
- the native-module owner, including the bundled process and network module
  instances;
- the filesystem owner, the HTTP owner, the module search path, the environment
  snapshot, the standard stream devices, and the console.

The state stores the host owner and no separate allocator or release domain
(`heap.requireSingleHostOwner` checks this at compile time), so the two always
come from the same owner. §5.6 states which code may drain the release domain.
The `ecl` command is the only host: `internal.zig` collects the interpreter's
files into one build-private module for the executable, the tests, and the
tools, and there is no supported interface for a Zig program to drive a Session.

### 3.2 A root unit is a transaction on the persistent operand stack

The contract for units is in SPEC, *Units and the transactional stack*.
`Session.runUnit` runs one submission as a root unit. A root unit is the only
unit whose restored stack a program can read afterward, so it is the only unit
that copies its entry stack. `RootTransaction` does the work in three steps:

1. `begin` saves a checkpoint of the Session's operand stack and moves the stack
   into a new root fiber.
2. The scheduler runs the fiber. If the unit succeeds, the transaction commits.
3. `finish` restores the checkpoint unless the unit committed, and then moves
   the fiber's stack back to the Session.

Every exit from a root unit passes through `finish`, so no failure path can skip
the restore. The checkpoint covers only values that the Session owns, because
the Session cannot undo output, files, processes, or other effects that other
systems own. Before `runUnit` returns, it drains the release domain, so the
retirement that the unit caused, including superseded snapshots that no reader
holds, finishes before the host continues. A unit that a program constructs,
such as a task or an `@attempt` body, does not copy a stack (SPEC, *A unit's
initial stack*).

### 3.3 Running code reaches host services only through narrow capabilities

A fiber never holds the Session. Each fiber holds a `machine.InheritedContext`,
which the Session builds once and every spawned fiber copies from its parent.
The context holds the registry, the module search path, and a phase:

- The `bootstrap` phase holds no runtime services. Only the bootstrap fiber uses
  it, while core is being built during Session construction, before the Session
  is returned to the host.
- The `runtime` phase holds the native loader, the console, the filesystem and
  HTTP access capabilities, the wall clock, the environment snapshot, the
  standard stream devices, and the arguments.

The context gives no fiber the authority to drain the release domain (§5.6) or
to destroy what the Session owns. A fiber's scheduler handle is a
`scheduler.WorkerScheduler`, which can spawn tasks and read the clock, but
cannot start or stop the scheduler or advance a manual clock. Every runtime
service is borrowed from the Session, which keeps it alive until every task,
module image, and retirement has settled (§3.5).

Every Session has the same complete set of services, so filesystem, process, and
network words need no separate grants (ENVIRONMENT, *The `ecl` command*).
`Session.init` returns `InvalidHostConfig`, with a reason in
`session.InitDiagnostic`, for an invalid host input, so that a configuration
error is never reported as an allocation failure. The Session captures its host
inputs once: it copies the environment entries that the command listed, and
`getenv` reads only that copy (`startup_environment.Snapshot`), so no primitive
races with a change to the process environment.

### 3.4 Time comes from clocks that only the host can change

The scheduler owns one monotonic clock, and the runtime context holds one wall
clock; ENVIRONMENT, *Clocks*, states what programs can read from them. The
monotonic clock (`scheduler.MonotonicClock`) reads either the host's awake clock
or a manual test clock, and only the host-side
`scheduler.Scheduler.advanceManualClock` moves the manual clock. Every deadline,
timer wake, and `clock.now` reads `WorkerScheduler.now`, so the whole Session
uses one current time, and under the manual clock nothing reads host time. The
wall clock (`machine.WallClock`) has the variants `host`, `fixed`, and
`anchored`. The command always selects the host clocks, and the other variants
exist only as deterministic test inputs.

### 3.5 Shutdown releases each lifetime before the owner that issued it

`Session.deinit` runs on the host thread and destroys every object before it
destroys the authority that issued the object. It first closes native calls, so
that no new native lifetime can start. Then it shuts down the scheduler, which
cancels and joins every task and closes every port that the root task scope
owns; after that, no other thread creates or releases a lifetime. Next it
releases the remaining Session state and drains the release domain while the
native owner that issued their pins is still alive. Finally it destroys the
native owner, the filesystem owner, and the host owner, which holds the
allocator. Each step settles every lifetime that depends on an owner before it
destroys that owner, so a pin, cursor, callback, or task is never released
through an owner that no longer exists. The doc comment on `Session.deinit`
gives the labelled argument and the exact steps.

## 4. Source becomes executable data

Most interpreters lex text, build an abstract syntax tree, and compile it to
another representation before they execute it. ecl stops earlier. The reader
produces `Value`s, and a list of those values is already executable code; no
later stage binds, compiles, or annotates it. SPEC, *Source language*, defines
the text that the reader accepts.

### 4.1 The reader holds no state on the native call stack between steps

Reading is a cursor (`reader_cursor.ReadCursor`). Each stage of reading, from
UTF-8 validation through tokenizing, recognizing delimiters, interning symbols,
and building values, is an explicit state of the cursor, and nested source is
held on a heap work stack. A synchronous host calls `reader.read`, which
advances the same cursor to completion. Therefore the command line, the
scheduler, and the tests share one parser, and a deeply nested submission cannot
overflow the native stack. Number classification follows the same rule:
`lexer.ClassifyCursor` keeps only a bounded prefix of a decimal significand, so
conversion never rescans a token whose length the user controls, and
string-to-number conversion uses the same classifier.

A read returns a complete root quotation, an incomplete submission, or a parse
diagnostic (`reader_types.ReadResult`). `reader.PendingSubmission` holds the
bytes of a partial submission together with the tokenizer state derived from
exactly those bytes, as one opaque value, so a state can never be paired with
the wrong bytes. The line editor asks this value whether a position lies inside
a string, a character, or a comment, so it contains no second scanner that could
disagree with the reader.

### 4.2 A word occurrence holds its link inside the symbol value

Every symbol has one representation in every position: an interned name and a
32-bit link (`value.Symbol`) that records where the occurrence was written
(§6.1). The link is stored in the symbol, not in the enclosing list, because
each occurrence is resolved on its own. This is what makes splicing work: `cat`
copies `Value`s, so each occurrence in the result keeps the link that it was
given. The link fits in the 16-byte `Value` because the name uses four of its
eight payload bytes. Equality, hashing, and printing ignore the link, so the
link never changes a symbol's identity.

### 4.3 The quote flag is the only mark that separates code from data

A quoted occurrence is an ordinary symbol whose link has `value.quote_flag` set.
The reader sets the flag for `` `x ``. When dispatch reaches a quoted
occurrence, it pushes the symbol without the flag, which is the same value that
`(x) first` pushes.

The flag has one other producer: a value that enters a list or a dictionary
other than through the reader enters as data. `value.datum` is the single rule
that does this. It sets the flag on a symbol and returns every other value
unchanged, and every operation that stores a runtime value into a list element
or a dictionary entry applies it, from `cons` and the collecting combinators to
every list that native code builds. A copy from one list to another keeps each
occurrence as it was written. Therefore no word inserts a runtime value as code,
and a program that wants to run a symbol that a list pushed calls `execute`. No
leaf can store a link, so a list that contains a symbol is always a generic
spine.

### 4.4 A locals declaration is lowered once, while the list is read

Locals are the only general source lowering. `locals.LowerCursor` rewrites a
list that declares locals or uses slots into ordinary forms that use no names:
one operation moves the locals off the operand stack, each read becomes an
operation that pushes a local, and a last operation drops the locals. The header
of `locals.zig` describes the rewrite and why its operations cannot be redefined
or captured. The lowering is done at read time for two reasons. First, the frame
machine stays point-free: it has no environment of named variables. Second, the
lifetime of a local is visible in the code as a load and a drop.

### 4.5 Executable values hold no source positions

Provenance lives on a separate plane. `spans.SpanArchive` is a Session-local
archive keyed by the code identities that the reader assigns to the list headers
it builds, and it holds the source buffers, the spans, and the source slices
that reflection returns. Therefore value equality and hashing ignore provenance,
and moving or destroying a value cannot leave a raw source pointer behind. A
quotation built at run time has no archive entry, so its errors omit the
position instead of reporting one that the evidence does not support. The
relinked copy of a module body keeps the spans of its source (§6.1), so an error
raised in a module points at the text that was read.

Only the archive that read a code object may assign or interpret that object's
code identity, and one host owner has exactly one archive
(`spans.SpanArchiveOwner`). Execution receives a `spans.SpanArchive` view that
can read, absorb, locate, and relink, but cannot register, drain, or destroy the
archive. `spans.SpanArchive.AbsorbCursor` transfers a complete reader result
into archive ownership in one adoption phase, so ownership is defined on both
sides of that commit, including under failure and cancellation.

### 4.6 Formatting preserves every byte of trivia through its own syntax tree

The formatter keeps comments, whitespace, and delimiters, which the reader
discards, so `formatter.Cursor` parses source into its own syntax tree and
renders it as a Wadler/Oppen-style document (ENVIRONMENT, *Source formatting*).
A separate tree is used because lossless preservation is the formatter's whole
purpose, while runtime provenance needs only spans. `formatter.format` first
validates the source with the ordinary reader, so the formatter never accepts
source that the reader rejects.

## 5. Values and storage

The machine moves values of one closed union, `value.Value`, whose size is fixed
at 16 bytes by a compile-time check. Integers, floats, characters, and symbols
are stored inline. Lists, dictionaries, tasks, ports, and addresses are opaque
handles to heap objects (`value.ListHandle` and its siblings), and only
`heap.zig` creates these handles or converts them back to headers. The source
audit checks that the members of `value.Tag` match the value types that
`design/formal/values.pant` declares.

### 5.1 A list's storage form never changes what the list means

A list is stored either as a generic spine of boxed `Value`s or as a leaf of one
unboxed element type (`value.HeapKind`): bytes, 64-bit integers, 64-bit floats,
or one-, two-, or four-byte characters. Construction profiles the elements
(`list.ListProfile`) and selects the narrowest form that holds all of them. For
example, ASCII text uses one byte per character while indexing stays constant
time, and `[1 2 3]` is a byte leaf. An operation whose result no longer fits a
form builds the result in a wider form.

A list is one allocation, and its capacity is fixed when it is allocated, so a
list never grows or moves its elements in place. The only in-place change of
representation is a retag of a uniquely held list between two kinds whose
elements have the same size, because the block is freed with a length computed
from the kind's element size. Semantic operations switch exhaustively over the
closed set of kinds, so every operation handles every representation, and no ECL
code can reach raw leaf memory. Host code that needs the bytes of a list
receives a `heap.LeafReader`, which holds a reference to the list for as long as
the reader exists.

### 5.2 A dictionary's entry order is part of its identity

A dictionary's entries are ordered, and the order is part of the value (SPEC,
*Equality and ordering*). The representation stores the entries in that order,
in parallel lists of keys, values, and cached key hashes (`value.DictPayload`).
Equality and hashing (`equal.zig`) therefore treat a dictionary as its key list
followed by its value list: two dictionaries match when both lists match
positionally, and the dictionary hash combines the two list hashes in order.
Numeric hashing agrees with numeric equality, and a character leaf hashes each
character as a generic list of characters does, so a key matches whatever
storage form it has.

`dict.Materializer` is the only traversal that constructs a dictionary, so
duplicate-key detection and the lookup index follow one policy whichever caller
builds the dictionary.

### 5.3 Only source, module loading, and `intern` add spellings to the intern table

Symbols are interned in one append-only table (`intern.zig`) that lives for the
whole process and that every Session shares. An interned id never leaves the
process: persistence and the native ABI transmit spelling bytes, and the
receiving process interns them.

Nothing is ever removed from the table, and its capacity is fixed, so when the
table is full, no reader in the process can intern a new spelling. For this
reason the set of paths that grow the table is a language-level invariant. The
table grows only through reading source (including `parse`), the module loaders,
and `intern`, the one word whose purpose is to grow it. Every other path from
data to a name only looks up spellings that already exist: `symbol` converts a
string only to a spelling that is already interned, and words that decode
external bytes, such as JSON, CSV, directory listings, environment variables,
and HTTP headers, produce strings, never symbols. A new word that produces a
symbol from its input breaks this invariant, even when the input is small.

### 5.4 A buffer is reused only when one call holds every reference to it

Heap objects use atomic reference counts. The operand stack owns every value it
contains, so push and pop transfer ownership without changing a count, and an
operation that creates another owner, such as `dup`, increments the count. This
discipline keeps uniqueness meaningful: when every reference to a list belongs
to one call, that call's result may take over the list's storage.

One function makes this decision for every producer: `kernel_support.adopt`. A
kernel declares only the representation and length of its result and which
operand positions its loop never reads after it stores over the same position.
An operand is reused only if the call holds every reference to it and every
position that the same list occupies is declared overwritable. For example,
`x x +` reuses `x`, but `x x at` does not. The decision issues a nominal
capability, `heap.UniqueLeafAdoption`, which the result consumes when it is
published, and the source audit confines that capability to `heap.zig` and
`kernel_support.zig`. Therefore no caller tests a count and then casts to a
mutable pointer. The uniqueness test reads the count with Acquire ordering,
because it must synchronize with another thread's final Release decrement before
reuse begins.

### 5.5 The value graph has no cycles

There is no tracing collector, so precise reference counting is sufficient only
if no reference cycle can form. Four representation constraints keep cycles out
of the value graph:

1. Lists and dictionaries are built bottom-up, so a container can refer only to
   values that existed before it.
2. A word occurrence holds a cell id (§6.1), which is not a reference.
3. A definition holds its module's root by value (`env.ModuleRoot`), never a
   reference to an image, and module ownership otherwise uses views and
   directory identities that own nothing (§6.6).
4. A task can never reach its own handle. A task's body is built before its
   handle exists, and neither a mailbox nor a port message accepts a value that
   contains a task handle (SPEC, *Mailboxes*; `mailbox.HandleCheck`).

A proposed new edge between values or bindings must be checked against these
four constraints.

### 5.6 Releasing a value never walks its graph

Releasing the last reference to an object does constant work: the release puts
the object on the Session's `heap.ReleaseDomain`. Later, the scheduler or the
host advances retirement in bounded steps, and each step releases one child of
one object. An object that holds no references, such as a leaf list without code
provenance, is destroyed at once instead of being queued.

Only `heap.HostOwner` can drain the domain with blocking, through the
`heap.HostCleanup` capability that it issues, and no fiber or worker thread
holds that capability. Fibers and worker threads hold only the
`heap.ReleaseDomain`, which can release, enqueue, and advance retirement by a
stated budget. Therefore a scheduler turn cannot hide an unbounded recursive
free. §8.3 describes how a backlog of retirement holds back new evaluation.

## 6. Names, publication, and reclamation

A word occurrence fixes where its name is resolved, and the definitions that are
current when execution reaches the occurrence decide what it denotes. The
language contract is in SPEC, *Bindings and namespaces* and *Modules*. The
general rules for publication and reclamation are in
[`agent-guides/runtime-architecture.md`](../agent-guides/runtime-architecture.md),
and this section states how the registry applies them.

### 6.1 A word occurrence holds the cell of the place where it was written

A word occurrence's link is the id of a cell, and the cell records the
occurrence's place: the root it was written in and its interned name. One place
always has the same cell, so a link identifies a place, not one occurrence.

- `env.RootId` is a plain number. The `Env` issues one id for core, one for the
  session, and one for each module name, and never reuses an id, because a cell
  holds a bare root id and no reference to the root: reusing an id would
  silently move every cell written under the old root to the new one. A module's
  root is its name, never an image, so every registration of a name shares the
  name's root id and its cells.
- `env.CellTable` holds one cell per place. Cells are only appended, never move,
  and are freed only when the `Env` is torn down, so finding a cell from its id
  is an index computation with no hash and no lock.
- `env.SymbolLinker` converts names into links for one root, and it is the only
  way to create a cell. The reader links each occurrence for the root it was
  read in, and module construction relinks a body to its module's root
  (`spans.SpanArchive.RelinkCursor`). `symbol`, `intern`, and `qualify` link a
  word for the current root of the activation that builds it. A word that the
  interpreter builds for itself, such as an error-dict key, has link zero, and
  it runs through the cell of its spelling written in core.

Copying, moving, or splicing a word copies its link, so one quotation may
contain words from several roots. The resolution context belongs to each
identifier rather than to the quotation, because list concatenation must keep
the origin of every spliced word. The kind of a spelling (plain,
`core.`-qualified, module-qualified, or malformed) depends only on its bytes
(`intern.Spelling`), and the intern table decides it once, so the resolver never
scans a spelling.

### 6.2 A definition is immutable, and one resolver finds it when execution reaches the word

`env.Definition` holds one sealed body from a closed set (`env.Definition.Code`:
source, builtin, or native) with its effect, documentation, visibility, source
slice, and root, and it never changes after it is created. Replacing a name
publishes a different definition. Creating a definition reads none of its body's
words, so a body may call itself or a word that is defined later. A module
definition holds its `env.ModuleRoot` by value, so a definition refers to
nothing in the image that owns it.

A core definition lives as long as the `Env` (`env.DefinitionRoot`). Every other
definition is reference-counted: the session's directory or its module image
holds one reference, snapshots hold images, and a cell holds none. Within a
turn, what the turn read from a directory or a cell stays valid until the turn
ends, because the turn is a reader of the registry's snapshots (§6.4). Across
turns, the holder owns a reference (`env.Owner`): an activation holds its
definition, a tail call takes the callee's reference before it releases the
caller's, and a flattened list or a reflection operation holds the definitions
that it refers to.

The resolver (`binder.Resolver`) resolves one word against one captured view, in
the order that SPEC, *Where a word resolves*, states, and it runs when execution
reaches the word, never earlier. An alias (`env.Alias`) is followed through the
same resolver, as the module that holds the alias would resolve it. Because the
result depends only on the place and the view, a module name refers to the same
registration wherever a word that refers to it was written or runs.

The resolver has one mode, no construction state, and returns a published
definition or a miss. Top-level source, a definition's body, a quotation applied
at run time, `execute`, and reflection all use it. Therefore a definition made
by one form is visible to the next form, a replacement takes effect at the next
dispatch of the word, an unresolved word fails only where execution reaches it,
and a body loads only the modules that it calls (§6.7).

### 6.3 A filled cell holds exactly what the resolver would return

At every instant at which a fiber can read a filled cell, the cell holds the
definition that the resolver would return for the cell's place against the
current snapshot, and that definition outlives the fiber's use of it. Dispatch,
`execute`, idiom recognition, and stack summaries all read the word's cell and
call the resolver only when the cell is empty. Only dispatch and `execute`
resolve an empty cell in bounded steps that may load a module. A reader that
inspects a word before it runs resolves it in one call against the current view
(`machine.Fiber.denoted`), never loads a module, and treats a miss as a word it
knows nothing about. A fiber keeps no resolution of its own, so no reader can
hold a resolution that the cells have discarded.

1. **What the structure holds.** A cell (`env.CellContent`) holds the definition
   that its place currently resolves to, or null when the cache is empty. When
   that definition is a builtin that belongs to no module, the cell also holds
   the builtin's code (`primitive`), which dispatch calls directly. The cell
   does not own the definition.
2. **Who writes and who reads.** After bootstrap, the registry is the only
   writer. It holds the only `env.CellPublisher`, which `Env.claimCells` issues
   once, and it makes every store under its writer lock. During bootstrap, the
   bootstrap fiber is the only fiber, and it alone writes core's cells. Any
   fiber reads cells during a turn, without a lock.
3. **Why the invariant holds.** The registry stores into cells in three
   situations:
   1. The first resolution of a word fills its cell
      (`modules.Registry.fillCell`), unless the view that the word was resolved
      against is no longer current or a registration has closed fills.
   2. A top-level definition, in one critical section, empties the session's
      cell for its name, publishes, and stores the new definition in that cell.
      An import leaves the cell empty.
   3. A registration closes fills, empties every cell except those of a `core.`
      spelling or of a plain name written in core, a fixed number per step, and
      then commits. Fills stay closed until it commits or is abandoned.

   A top-level definition can change only the session's plain cell for its name,
   because no import and no dotted spelling leads into the session. A
   registration empties every cell that it can change while no fill can
   reinstate a value from the snapshot that it replaces, and a fill stores only
   a value read from the current snapshot. Therefore no store leaves a cell
   disagreeing with the current snapshot. The definition stays alive because its
   owners are reclaimed only through the epochs of §6.4, and the comment on
   `env.CellContent` gives the ordering argument that connects cell stores to
   epoch flips, including why the cell's two fields may be read separately.

### 6.4 Every publication is one snapshot, and a superseded snapshot is reclaimed after two epoch flips

The registry's snapshot maps module names to images and the session's top-level
names to entries. A resolution captures one snapshot (`modules.View`) and
resolves against it across turns, so it never combines two publication states.
Each edit is one cursor (`modules.Registry.DefineCursor` or
`modules.Registry.RegistrationCursor`): it takes a view, builds a candidate
snapshot with the edit applied, and publishes the candidate under the writer
lock only if the view's snapshot is still current, starting again otherwise.
Concurrent edits therefore cannot lose each other's updates. A snapshot's maps
are persistent tries (`poll.PersistentMap`), so a candidate shares every
unchanged node with its predecessor, and building it costs the depth of the
edited map, not its size.

**Publication counter.** Each publication advances the Session's publication
counter before its first store that a reader can load and again after its last
(`modules.Registry.currentPublication`). Fibers key what they remember across
turns, such as stack summaries and flattened lists (§7.7, §7.8), by the counter,
so anything recorded under one value is outdated before the next publication
becomes visible. While a publication is in progress
(`modules.Registry.publishing`), a reader records nothing, because two cells it
reads may belong to different states. The counter belongs to one Session for two
reasons: one Session's publications never invalidate another's remembered
values, and what a fiber allocates and frees depends only on its own Session's
run, which keeps allocation deterministic per Session for the allocation-failure
tests.

**Readers.** Every pointer into the registry's state comes with evidence that
its allocation is alive: a held view, a running turn, a reference to the
definition, or a source slice that retains its backing allocation. A fiber holds
a turn lease (`modules.TurnLease`) for each turn and none while it is parked or
queued. Inspection capabilities expose no raw module root, no mutable directory,
and no way to upgrade to execution.

**Epochs.** Reclamation never needs an instant with no reader, because readers
are counted by epoch (`snapshot.Publisher`). The registry flips the epoch only
under its writer lock and only when the epoch it flips to has no readers. A
snapshot superseded while one epoch was current is reclaimed only by the second
flip after the supersession, and one of those two flips is a flip to the epoch
of any reader that holds the snapshot, so it waits until that reader leaves.
Reclamation therefore lags a supersession by at most two flips, and each flip
waits only for the readers that exist when it is attempted. The labelled
ordering argument is at the top of `src/snapshot.zig`.

### 6.5 An execution site is a root id, and authority to register belongs to the unit

An activation runs in one root, which is its execution site
(`machine.ExecutionSite`, an `env.RootId`), and it stores its definitions in
that root. The module is derived from the root id rather than stored beside it,
so an activation cannot run in one module's root as another module or as none. A
module word runs in its module's root. Every other word, and every quotation
applied as a value, runs at its caller's site. A task runs in its spawner's
root, and a protected test invocation runs as its module.

Whether an activation may define depends only on the fiber's role
(`machine.Role`) and the root. Only a root fiber may define in the session,
because a task fiber does not own its spawner's root. A module's root accepts
definitions, from any fiber, only while its construction records them. No site
and no definition refers to an image: the only frame that holds one is a module
construction boundary, which owns the image that its body fills.

A site holds no authority. What `@defm` may register (SPEC, *Where a word
resolves*) is decided by the fiber's registrant (`modules.Registrant`), which
belongs to the running unit. Entering a registering load sets the registrant for
that load, and leaving it, by completing or by unwinding, restores the value
that the load's frame saved. A `@load` boundary sets the registrant to
`ordinary` for its body and restores it in the same way, and a task starts as
ordinary code. No word stores the registrant, so dispatch does no work for it,
and a prelude wrapper grants no authority because it runs in its caller's unit.

### 6.6 A module image is sealed once, and each registration is a new generation

An image is created with its module name, and registration consumes the sealed
image, so no image is registered under a second name. While a construction body
runs, the construction boundary owns the image (`modules.OwnedImage`), and
`def`, `defp`, `import`, and `importp` record names in it. Nothing recorded is
visible, so the body cannot run what it has defined. Sealing turns the recorded
names into an immutable directory (`modules.SealedImage`), fails on a name
recorded twice, and reads no body. A body that leaves values on its stack is
refused before sealing, and each owner discards the image on failure, so a
failure never registers part of a module.

Registration publishes the image as the name's new generation
(`modules.Generation`), and a replaced image is reclaimed with the last snapshot
that maps it (§6.4). Code of a replaced generation keeps running, because its
activations hold their definitions, and each word it reaches resolves in the
generation registered at that moment, because the word's root is the module name
and not the image (SPEC, *Registering and re-registering*). As in
read-copy-update, publication is separate from reclamation.

A `core.` spelling resolves in core alone, and core has no module lifecycle. The
registry refuses the exact module name `core` before it builds a registration's
candidate (`intern.isReservedRegistryBytes`), and because the registry is the
one boundary that owns registry names, no registration can capture the
qualifier.

### 6.7 A Session scans its search path once, and a load resumes the suspended lookup

ENVIRONMENT, *Module search*, states the search path, the scan's bounds, and
which file supplies a module. The interpreter keeps three invariants:

- A Session owns at most one published catalog (`module_search.Catalog`). The
  scan runs as bounded work of the first fiber whose lookup misses, and it
  executes nothing. The published catalog never changes except for each file's
  loaded flag, and a scan that exceeds a bound is published too, so every later
  lookup reports the same failure.
- A found file loads under its own loading lease (`modules.LoadingLease`). It is
  recorded as loaded only after every module it declares is found registered,
  and only a live lease can create that authority (`modules.ArtifactCommit`).
  Automatic loads and test discovery share the leases and loaded flags, so no
  path evaluates a loaded file again.
- An import is a directory entry that refers to a module name and a binding
  name. Publishing it loads nothing, so a load never waits on a module that
  imports from it, and mutually importing modules need no loading order.

When a lookup or a primitive reaches a word whose module is not registered, the
operation is suspended while the loader runs the module's supplier. It then
resumes against a view that holds what the load published: it dispatches the
same word again, replays the primitive with its operands restored, or only
completes the load (`load.QualifiedLoadContinuation`). It resumes only after the
module is found registered, so the retry is bounded.

## 7. The frame machine

`machine.zig` is a first-order abstract machine. The state of each fiber is a
current evaluation (a quotation, an instruction index, an execution site, and an
activation), an operand stack, an explicit frame stack, and at most one
installed work driver. The closest standard description is a defunctionalized
CEK machine: the control is the current quotation, the environment is the
execution site (§6.5), and the continuation is the frame stack. ecl adds a
visible operand stack and the application, scheduler, module, and failure
boundaries that the language requires.

Only the machine changes a continuation. Module loading (`load.zig`), module
construction (`module_construction.zig`), and failure delivery (`failure.zig`)
need more access than a primitive has, so each receives an opaque view of the
fiber (`machine.Loading`, `machine.Construction`, or `machine.Unwinding`) that
only the machine creates. A work driver declares the view that it needs in the
signature of its `advance` function, and the public start paths refuse such a
driver at compile time (`machine.requireDriverAuthority`).

### 7.1 The continuation is an explicit, exhaustive union of frames

Every suspended computation is one variant of `machine.Frame`: a suspended
evaluation, an effect check, an application, the resumption after a qualified
load (§6.7), or a boundary for `@attempt`, `@load`, or module construction. Each
variant holds only the fields that are meaningful in its phase, and a transition
consumes one frame and constructs another, so a continuation's mode and phase
have an exhaustive representation instead of correlated fields. A frame is
appended through `machine.OwnedFrame`, which states who releases the frame's
values when the frame list cannot grow. Because the continuation is data and
never lives on the Zig call stack, the machine can suspend a fiber at any frame
boundary, move it to another worker thread, unwind it in bounded steps, and
guarantee tail calls without depending on the host compiler.

A call of a module word that was written outside that module is checked against
the word's declared effect (SPEC, *Definition annotations*). The check is an
effect-check frame beneath the callee, so it belongs to the language invocation
rather than to the return of a Zig callback. Failure and cancellation unwind the
frame without checking outputs.

### 7.2 One loop order decides every transition

`machine.loop` performs the first applicable action on each pass, in a fixed
order. Three properties of that order are design invariants:

1. The installed work driver advances before any saved frame resumes and before
   any form is dispatched, so a driver always completes before the evaluation
   beneath it continues. A driver that a resumed frame installs starts the next
   pass, so it also runs first.
2. Fuel is checked at one point, after drivers and frame resumption and before
   dispatch, so cancellation is checked at bounded safe points (§10.2).
3. A pending park request of any kind (a task wait, a sleep, a mailbox, or
   external readiness) makes the loop return `parked` before the driver
   advances, and retirement backpressure (§8.3) makes it yield, except on the
   first pass of a turn or for a cancelled fiber.

### 7.3 Dispatch reads only the word's cell

A form that is not a word is pushed with a new reference. A quoted occurrence
pushes its symbol without the quote flag. A lowered locals operation (§4.4) runs
directly from its link. A word whose cell (§6.3) is filled runs the definition
that the cell holds: a builtin that belongs to no module runs from the cell's
`primitive` field, and any other definition enters its source body, invokes its
builtin, or starts its native call. A word whose cell is empty starts the lookup
driver (§6.2), which fills the cell. In every phase, including bootstrap,
dispatch reads no publication counter, and the only fiber state that it reads is
the fiber's cell table (`env.WordCells`).

### 7.4 A tail call ends its caller before the callee starts

A call from an evaluation that has no forms left is a tail call: the machine
ends the caller and makes the callee the current evaluation, so the frame stack
does not grow. The callee's definition owner is retained before the caller ends,
because the caller's executable may hold the last reference to the callee.
Combinators mark their documented tail positions (SPEC, *Application contexts*)
in the same machinery.

The words that run a test quotation (`if`, `cond`, `while`, and `linrec`) share
one implementation of the test (`combinators.TestRun`). Each of them keeps the
calling evaluation suspended beneath its application, even when that evaluation
has no forms left (`machine.Fiber.beginKeepingCaller`). This has two effects.
First, when a test does not leave a 0/1 boolean, the failure is reported at the
form that called the word. Second, `if` and `cond` end their application once
they have chosen a quotation, and the calling evaluation then calls that
quotation itself, with the tail position and the tail authority that it had
before the test. As a result, recursion through the last quotation of an `if` or
a `cond` holds a constant number of frames.

### 7.5 An activation keeps a word's trace entry, call site, and attribution together

An activation (`machine.Activation`) stores the word that the trace reports, the
call site (the calling code and the index of the calling form), and the word's
attribution (`env.Attribution`) as one value, so no code path can move one of
them without the others. The activation holds the calling code as the caller's
evaluation held it (`machine.CallerCode`): borrowed while the caller stays
suspended beneath the callee, and moved from the caller after a tail call. As a
result, entering a word changes no reference count, and a tail-recursive loop
holds one call site.

A failure inside a helper is reported at the helper's call site (SPEC,
*Errors*), and the attribution `caller` represents this rule. A helper mark
lives in the source archive (§4.5), so it never affects value equality. An
activation also records whether its evaluation is the word's own body, because a
locals binder at the start of that body is the word's arity check, and its
failure is the word's failure.

### 7.6 An application's three modes differ only in their stack floor

Higher-order combinators run quotations through application frames
(`machine.Application`). The three application contexts in SPEC are three launch
modes (`machine.Launch`): in place, with no floor; isolated, behind a hard
floor; and measured, over a soft floor. One frame may choose a different mode
for each quotation; for example, a guard runs its tests measured and its actions
in place. An application's stack window is a nominal value
(`machine.StackWindow`) derived from a real stack depth, so a callback cannot
pair an arbitrary base with a count.

`floor.zig` is the only code that reads or moves a floor. A measured
application's substack starts empty, and when an operand check finds too few
values, the floor admits the missing values from beneath and keeps a copy of
each as an original. As a result, the quotation's footprint is the sum of what
its words required. Floors nest: whatever sets a floor over another floor keeps
the floor beneath as one value (`floor.Beneath`), and underflow happens only at
the lowest hard floor. A soft floor beneath a hard floor admits nothing while
the hard floor is open.

### 7.7 A stack summary is exact for the current publication, or absent

A stack summary is computed by the walk in `lower.zig`, which reads a
quotation's forms before they run. A literal, a builtin whose declared effect is
exact, a lowered locals operation, a source word (through its body), and a core
combinator applied to literal quotations each contribute counts. Any other word
makes the summary absent, including a word that reaches itself, a native word,
and a module word whose call is checked, because the check reports the depth
that it found. A quotation or body longer than a constant bound has no summary
either, so the walk is bounded, and an absent summary is always a correct
result.

A summary depends only on the quotation and on what its words resolve to in the
current publication, not on where the quotation runs, because the words
themselves decide which calls are checked. Therefore every cached summary is
keyed by the publication counter (§6.4). The fiber caches quotation summaries in
a fixed-size table whose entries hold their quotations (`stack_summary.Cache`),
and body summaries by definition (`stack_summary.Bodies`).

Code that acts on a summary must leave the stack, the failures, and every
enclosing floor exactly as the soft floor would have left them. A cleave, a
spread, and the words that run a test use summaries directly. When every
quotation of a cleave or a spread has a summary and the inputs are above the
hard floor, each quotation runs in place over copies of its inputs
(`CountedCleave`). When a test has a summary, it runs over copies of its inputs
too (`combinators.placeTest`). However, a test does not consume its inputs, so an
enclosing soft floor must not admit them. Therefore a test runs this way only
when its inputs are already above the innermost floor. For the same reason, a
quotation has no summary when it contains an `if` whose test reads deeper than
its branches consume. The other measured words keep the soft floor, because reading
a summary would cost as much as the admission that it replaces. §7.8 states the
one effect that a program can detect.

### 7.8 A flattened list reports the same failures, call sites, and traces as the list as written

When a quotation literal is passed directly to a core combinator, no other code
can reach the quotation as a value, so running its forms in the combinator's
position computes the same result. The first time a fiber enters a list read
from source at an execution site, `flatten.zig` rewrites such phrases into one
flattened list, which the fiber caches for the current publication. The words
inside an expanded quotation are still resolved when execution reaches them.
Core is built with every list as written, and a list built at run time is never
flattened, because it is a new list each time. Three mechanisms keep flattening
from changing what a failure reports:

1. Each flattened phrase begins with a guard, which runs the phrase as written
   when the list was flattened under an earlier publication, when the values
   that the expansion takes are not above the floor (for an `if`, when the
   current floor is a soft floor), or when a tail application
   must receive the evaluation's tail authority. A guard never fails, so any
   failure is the one the written phrase would have reported.
2. A record beside the flattened list (`flatten.Flattened`) states where each
   form was written, and the machine reads every position that it reports
   through this record.
3. A flattened list keeps running after a form that ended every list it was
   written in. The evaluations of those lists would already have ended there, so
   the flattened list holds its activation as borrowed and is traced under no
   word, and a failure's trace holds the same words as without flattening.

A phrase is expanded, and a call of a source word is inlined, only when the
expansion cannot change which locals are bound or what is traced; `flatten.zig`
states the conditions for each case. The cache holds a constant number of
records however long a fiber runs (`flatten.Cache`).

One effect of summaries and flattening is visible to a program. A cleave or
spread that runs by its summaries, and a flattened cleave, spread, `above`, or
`below`, whose expansion depends on summaries, check the publication after each
quotation (`machine.Fiber.recheckFlattened` for a flattened phrase). When a
publication occurs between two of its quotations, the phrase fails with `domain`
rather than running on counts read under another publication, although the list
as written, running over a soft floor, would not fail. A flattened
`if` does not check the publication, because a definition made by an unrelated
task must not make a conditional fail. Instead, its test runs above a hard floor
over copies of its inputs, so no redefinition can change the caller's values. If
a redefined word reads deeper than the summary states, it fails with
`underflow`. If the test leaves a different number of values, the `if` fails
with `domain`. A test that runs over copies of its inputs without being flattened
fails in the same two ways.

### 7.9 A failure unwinds in bounded steps through one driver

A live fiber holds a failure as a compact `machine.EclErr`, and a program
receives it only as an error dictionary (SPEC, *Errors*). On failure, the
machine installs one work driver (`failure.FailureDriver`). It first walks the
explicit frames to collect the trace and call sites, then resolves module-local
spellings and looks up each call site's span, moving the failure's location out
through every helper activation, and then builds the error dictionary. Finally
it unwinds the evaluation, the frames, the locals, and the operands, one per
step (`machine.Unwind`), to the boundary that catches the failure or to the
fiber's entry. An `@attempt` boundary converts the result into an `{ok ...}` or
`{err ...}` envelope. Without one, the fiber fails, and the Session restores the
root unit's checkpoint (§3.2). A deep failure therefore costs as many steps as
there are frames, and no host exception or host stack frame becomes error data.

## 8. Bounded work

Every operation whose cost can grow with user input makes resumable progress,
from reading, hashing, and rendering to module loading, error unwinding,
cancellation walks, and destruction. The rule is stronger than "check for
cancellation in long loops": no long loop and no recursive cleanup may run
inside one scheduler step. §10.2 states where a turn ends.

### 8.1 Every resumable operation is a cursor that charges its caller's work budget

A cursor holds all of its continuation state explicitly, and a nested traversal
stores its pending work in non-relocating storage (`poll.ChunkStack`) rather
than on the host call stack. An operation that runs on a fiber installs a work
driver (`machine.WorkDriver`), which owns its cursor, its temporary values, and
its cleanup across yields.

The work budget (`poll.WorkBudget`) belongs to an owner, and only an owner
creates one: the machine for each turn of a fiber, and the scheduler and the
port builder for their own steps. A blocking helper uses `poll.unbounded` only
for work that no fiber owns, over an input whose size its caller bounds. Every
other cursor charges the budget that its caller passes when it does the work,
and passes the same budget to the cursors that it drives. Nested work never
starts an allowance of its own, because a nested allowance would let one nested
operation run for a whole quantum inside a step that had already spent its
quantum. The type system ensures that a caller cannot pass a plain count, and
the source audit ensures that only the owners' files create a budget and that
only reviewed files call `poll.unbounded` or refer to the kernel quantum.
Host-side work, and construction whose size is provably bounded, may drive a
cursor to completion synchronously (`poll.drive`).

### 8.2 Construction never relocates state that a cancellable path partially owns

A cancellable algorithm never grows, rehashes, or moves a buffer that holds user
data it has only partly processed. A result whose size is known in advance is
allocated once and filled in bounded ranges (`heap.LeafWriter`). A result whose
final representation is known only after a traversal is collected in fixed
chunks and then built by one polled pass (`list.ValueMaterializer`).

Every consuming API states what happens to its input on every exit: the input is
moved into a driver, returned to the caller, or released for retirement, so
ownership is exact when an operation fails partway. A driver that replaces
itself builds its successor before it releases the installed driver, so
installing the successor cannot fail. Each driver declares one ownership policy
(`heap.DriverOwnership`), because cancellation must be able to release any
continuation by walking its owned fields, without reconstructing which phase it
had reached.

### 8.3 Reclamation cannot fall behind evaluation without bound

A program that is always ready to run must not prevent memory from being
reclaimed, and a large unreachable graph must not make cancellation latency
proportional to its size. The release domain and the scheduler enforce both
conditions together.

1. **What the structure holds.** A release domain (`heap.ReleaseDomain`) holds a
   queue of released owners, a count of owners that have been released but not
   yet destroyed (the backlog), and one drain claim. The backlog watermark is a
   threshold for admitting new evaluation, not a limit on live heap bytes.
2. **Who writes and who reads it.** A final release appends its owner to the
   queue in O(1) work and increments the backlog. The scheduler executor that
   holds the drain claim destroys queued owners in bounded steps, and it
   decrements the backlog at each owner's final step. The scheduler shell passes
   whether the backlog is at or above the watermark to the admission decisions
   in `scheduler_core.AdmissionPool`.
3. **Why the backlog stays bounded.**
   1. The backlog counts each owner from its release until its final step,
      including while a drainer holds it and across requeues of its
      continuation.
   2. While the backlog is at or above the watermark, no scheduler executor
      admits a new evaluation. Evaluations that are not admitted wait in FIFO
      order outside the runnable queue.
   3. A woken evaluation holds a reserved admission, so a new evaluation cannot
      take it. At most one admission is outstanding per scheduler executor,
      including the root.
   4. An admitted evaluation completes at least one transition, and then yields
      at the next machine step if the backlog has reached the watermark.
   5. Cancellation removes a waiter from the queue without taking an admission,
      and wait delivery and terminal task work remain runnable.
   6. When the backlog falls below the watermark, the domain wakes idle
      scheduler executors, and the root and the workers use the same admission
      protocol.

   As a result, a running producer cannot keep allocating for a whole quantum
   after the backlog fills, and an admitted evaluation always makes progress
   even if the backlog rises again. Evaluations that were already admitted, and
   the descendants of released owners, can still add work, so the watermark
   bounds accumulation across turns but not live program data or the size of one
   unreachable graph. Retirement never waits for an evaluating task to end a
   borrowed access, because retirement destroys only unreachable owners.

Backpressure, and not a ratio between quanta, prevents producers from outrunning
reclamation. §10.1 states how a scheduler executor chooses between ready work
and retirement, and the comment on `heap.ReleaseDomain` states how the drain
claim and its wakes are ordered.

## 9. Kernels and idioms

Kernels move flat data through closed, typed loops, and idioms run a few
recognized phrases as one operation. Both are optimizations: the scalar
semantics and the generic recursive path remain authoritative, and every fast
path produces the same values and the same first fault as the generic path
(SPEC, *Pervasion and conformability* and *Numbers*).

### 9.1 Pervasion descends shape in one place, and a typed kernel runs only at a flat leaf

Generic pervasion walks nested lists and dictionaries with bounded cursors
(`kernel_numeric.PervadeCursor`), and the collection that owns an operation
decides selection, traversal order, shape preservation, and dictionary alignment
once, for every caller. When the descent reaches a leaf, the kernel executor
runs a typed kernel over it, and every other shape takes the generic path. The
source audit fails the build when a function in a kernel file starts a work
driver itself. It lists a few structural functions as exceptions, because they
walk boxed spines, dictionaries, quotations, or nested structure that the kernel
executor does not model.

### 9.2 The kernel executor alone decides how a typed kernel runs

A kernel's specification defines only what one range of result positions
computes. The kernel executor (`kernel_support.Kernel`) decides everything else
once, for every kernel. A search declares `done` and stops at its result, and a
kernel whose later work depends on an earlier pass, such as `grade`'s merge
passes, declares `next` and runs in phases. Whether a result may take over an
operand's buffer is decided only by `kernel_support.adopt` (§5.4). Inside
pervasion, only the operation's own root operand may become the output, because
an element that only its spine holds would also pass the uniqueness check, and
reusing it would take the spine's buffer.

A kernel reads flat inputs through `heap.leafElements` views under the
references that the kernel executor holds, and builds its output in a
`heap.LeafWriter`, which publishes once, or in an adopted operand buffer. In
both cases, mutable access and the proof that the kernel owns the buffer are one
capability.

### 9.3 A plan binds operand classes, storage, and loop together

Kernel selection returns an opaque static plan that binds the operand classes,
the result storage, and the specialized loop, and both direct and nested
pervasion prepare their readers and output from that plan. Therefore no caller
can pair a loop with a different storage contract. A class pair on which an
operation faults at every element has no plan and takes the generic path. The
header of `kernel_numeric.zig` describes how plans share kernel executors.

A sequential reduction's plan accepts only an accumulator class that becomes
stable after at most one scalar step. A seed whose class will change takes part
in the first step with its original type, so the result of that step, and not a
conversion made beforehand, determines the stable accumulator.

### 9.4 Scalar semantics are the oracle, and a faulted block is replayed through them

A typed loop implements the same conversions, overflow rules, fault indices,
float bit behaviour, equality, and output representation as scalar evaluation.
It either decides the output width before its first write, or keeps enough
information to report the same first fault. Ordered folds and stable comparisons
keep their semantic order in typed storage.

A loop works in blocks. When a block faults, the kernel executor replays that
block element by element through the shared scalar operation before it publishes
any output of the block. Replay is correct for these reasons:

1. A vector block's fault mask (`kernel_flat.MaskedVector`) marks exactly the
   lanes that the scalar operation rejects, so a replay always finds the fault
   that triggered it.
2. A fresh `heap.LeafWriter` buffer aliases no input, and nothing reads it
   before `finish`, so a block may be computed there before its faults are
   known.
3. An adopted operand buffer is written over its own operands, but each position
   is stored only after its operands are read and, for a checked operation,
   after its vector is known to be fault-free. Therefore the operands of the
   first faulting vector are intact when the replay reads them.
4. No other code can read an adopted buffer, because the operation held its only
   reference, and the buffer keeps its original representation until the result
   is published.

A broadcast scalar is read at stride zero rather than copied. SIMD code is
permitted only behind a closed loop policy whose scalar prologue, vector blocks,
tail, and fault reporting keep this contract.

### 9.5 Idiom recognition is guarded by binding identity and never replaces a definition

An idiom is a phrase in user code that the interpreter would otherwise split
into many steps. A candidate is either a quotation passed to a selected
combinator, or the words that follow a kernel word that heads a phrase. Every
candidate goes through one matcher over one closed table (`idioms.registry`), so
a phrase is recognized wherever its core word runs: in inline code, in a
quotation passed to a combinator, in a list built by `cons`, or in a
definition's body. `idioms.zig` documents the entries.

Recognition is guarded by binding identity. Every word in a pattern must refer,
from where it was written, to the builtin of core or of a standard module that
the entry expects (`machine.Fiber.trustedBuiltin`). Shadowing, a module whose
bindings differ, a literal of the wrong shape, or any other mismatch selects the
generic path. The guard reads the words' cells when the phrase runs, because
user definitions can change. A kernel word heads a phrase only when it is the
word being dispatched. A finite iteration keeps its match result for each word
position in a `resolution_plan.ResolutionPlan`, valid for one value of the
publication counter (§6.4).

No pattern is a source definition, because an operation whose fused path would
cover every input it accepts belongs in a builtin (§12.3). As a result, every
reflected source definition is the code that runs, each word's definition is
decided exactly as resolution decides it (§6.2), and generated and spliced
quotations need no recompilation. A fault inside a recognized phrase is reported
at a word the user wrote, and the generic path remains available as a
differential oracle (`machine.IdiomMode.generic_only`).

### 9.6 Scalar programs are the one compiled form of numeric arithmetic

A scalar program is a quotation of numeric or char constants, stack words,
locals, and core numeric operations, compiled to a straight-line function over
registers (`kernel_numeric.ScalarProgram`) and run one block at a time through
the typed kernels. It is compiled by the same walk (`lower.zig`) that computes a
stack summary (§7.7), keeping a register for each value where a summary keeps
only its position. Therefore a program accepts exactly the combinators over
quotation literals that a summary reads, except `if` and `branch`, and compiles each applied
quotation literal at the combinator's position, so a fault reports the quotation
that the operation was written in. A source word cannot appear in a program,
because nothing that a fault would report keeps the word's body alive.

Only a quotation passed to `each`, `zip-with`, `fold`, `fold1`, or `scan` is
compiled. Straight-line arithmetic runs one word at a time, because finding a
run there would mean inspecting the following words on every dispatch. A
compiled quotation behaves exactly as the quotation applied per element: the
first fault of an element is raised before the next element starts, and the
result has the representation that the words would produce one at a time.

## 10. Scheduling and tasks

A host submission, a host-driven load, and each task body run on their own
fiber, whose role is one tagged value (`machine.Role`): `bootstrap`, `root`, or
`task`; §6.5 states which roles may define where. The scheduler runs fibers
cooperatively on the calling thread or on a fixed pool of workers
(`scheduler.Config`), and both modes use the same machine, queues, wait
protocol, task tree, and release domain. Therefore deterministic tests and
allocation-failure tests exercise the semantics of worker execution. The
language contract is SPEC, *Concurrency*.

### 10.1 The scheduler's policy is a set of pure transition functions

Every scheduling decision is a pure function from a state and one event to the
next state and one command. `scheduler_core.zig` defines closed state machines
for a fiber, a wait, a wait registration, a task scope, evaluation admission,
and a scheduler executor's choice between ready work and retirement. These
functions never allocate and know nothing about threads, locks, clocks, or
queues, and the scheduler shell performs their commands. `turn_core.zig` does
the same for one turn: given the budget and a driver's outcome, it returns
whether the fiber resumes the driver, ends the turn, yields, or parks. Because
the states are closed, exhaustive switches reject every invalid transition, and
locking policy stays out of semantic decisions.

A scheduler executor that has both ready work and retirement available
alternates between them (`scheduler_core.chooseExecutorTurn`), so neither an
always runnable task nor a reclamation backlog starves the other. The seeded
explored scheduler (`scheduler_core.chooseExploredExecutorTurn`) tries both
orders of each contested pair and still chooses each kind at least once in every
three contested choices. Retirement backpressure on admission is §8.3.

### 10.2 A turn ends at a safe point after bounded work

A turn has a bound that does not depend on the size of the source or of any
collection. Fuel bounds dispatch: dispatching a form spends one unit, and so
does resuming a finished application, so even a body that dispatches nothing
spends fuel. When the fuel runs out, the machine checks for cancellation and the
turn ends. The work budget bounds the work drivers (§8.1).

A driver step reports progress or a yield (`turn_core.Outcome`), and a step that
made progress keeps the turn while the budget lasts. A yield states one reason
(`turn_core.Yield`). A `settle` yield, which means that work that must finish
regardless of cancellation spent the budget, ends the turn without a
cancellation check, because that check could abandon work that must finish. The
machine checks for cancellation before every step of an ordinary driver, so no
driver repeats the rule, and a driver whose step must run despite cancellation
declares so (`machine.DriverCancellation`). A suspended driver never keeps a
mutable slice of the operand stack while another continuation runs.

A root unit whose fuel ran out starts its next turn without giving up its host
thread. Other scheduler executors still progress, because the root releases
evaluation admission after each turn and acquires it again in first-come order.
A root unit that yielded for an outside reason gives up the processor, unless
its own retirement quantum left work, because that work is then the progress it
waits for.

### 10.3 Every task belongs to one task scope, and a task scope finishes after its members

A spawned task registers atomically under a task scope (`scheduler.TaskScope`).
A task scope cannot finish until every member has finished, cancellation
propagates down the tree, and a closing task scope cancels any child that
arrives after the close. This rule lets a parent own the resources that its
children use. Task scopes exist in exactly two places: the session's root task
scope, which every root fiber shares, and the task scope inside each task record
(`scheduler.TaskRecord`). A stack transaction owns no task scope, so a spawn
registers under the nearest enclosing one. The task constructors refuse to run
while a module-construction boundary is open, so an image never owns a task.

A task record is written once: construction, execution, and the published
terminal result are distinct tagged states, and the scheduler publishes the task
handle only after the execution and the parent membership are stable. A
cancelled task that is ready to run is stopped before dispatch. Cancellation
allocates nothing, because each task record embeds the queue entry and the
cursor that cancellation uses, and the cursor walks the tree in bounded steps.

A task scope also holds external members (§11.2). The scheduler links each
member as a node (`scheduler.ExternalNode`) and returns the one detach authority
(`external.ScopeMembership`) to the backend only after the node is linked, and
backends compare task scopes only through an opaque identity
(`external.ScopeIdentity`). A task scope cannot become quiescent while a
member's cleanup is still running, because only the release of a node's last
reference, after the backend has detached the member, decrements the task
scope's child count. The labelled argument is on `scheduler.ExternalNode`.

### 10.4 A mailbox never refers back to its task

Every task record owns one separately reference-counted mailbox
(`mailbox.Mailbox`), which is closed in the terminal transition, before the
fiber's stacks are released. The mailbox holds no pointer to the task record or
its result, and an `address` value holds a mailbox reference and nothing else,
so an address can travel through any mailbox without creating a reference cycle
(§5.5 states why a task handle cannot). A mailbox is a readiness object with one
key for a message and one for space, so a sender and a receiver can wait on it
at once.

### 10.5 Exactly one result owns a wait's delivery and cleanup

A parked fiber waits on a wait set (`scheduler.WaitSet`) for one task, any of
several tasks, a deadline, a sleep, external readiness, or a mailbox. Setup runs
in bounded steps and publishes the wait only after every registration is in
place. Completion, cancellation, timeout, readiness, and failure then contend
through one arbitration state (`scheduler_core.Wait`): the first candidate is
selected, and only the selected result is delivered and cleans up. A
registration linked into a task record has its own states
(`scheduler_core.Registration`), so cleanup and delivery may happen in either
order without leaving a pointer to freed memory.

External readiness uses the same arbitration, not a parallel scheduler.
`external.zig` holds the only types that the scheduler and a backend share, and
it contains no process, file-descriptor, or socket types. A readiness object
keeps its waits in an `external.WaitList`, and a wake runs while the wait is
still linked under the object's mutex, so cancellation cannot release the wait's
references during delivery. A waiting driver and its park request are one value
(`machine.NativeContinuation`), so no separate pointer to the driver can outlive
it or be destroyed twice when readiness races cancellation. Park results are
typed by request (`park.ParkResume`), and the wait set chooses the variant from
the wait kind before it reads the wake reason, so a sleep can produce only a
sleep result.

A parked root unit waits on its own completion object (`scheduler.RootWaiter`),
which has exactly one waiting thread, so an idle worker cannot consume its
notification. A worker-pool root blocks on that object, but a cooperative root
keeps running the other fibers until its own wait completes, because otherwise
no thread would run the fiber that completes it.

### 10.6 A deadline is an absolute instant that the clock can reach

Timer state holds `scheduler.Deadline` values, never raw timestamps (§3.4
describes the clocks). Their only constructor,
`scheduler.WorkerScheduler.deadlineAfter`, refuses an instant that the clock can
never report, so an unreachable deadline cannot enter the timer heap and wait
forever. A timed wait captures its absolute deadline before the timer thread
starts, and every competitor checks the deadline again before it commits a
winner, so a delay in starting the timer can neither extend a timeout nor let a
later completion win over it. `clock.sleep` is the same wait with only the clock
to wait for.

### 10.7 Scheduling order is unspecified, and only joins define an order

Workers may run ready fibers in any order. Determinism is restored where the
language specifies an order: the materialization of a join, the index that
`task.await-any` returns, and the order of `@each` results (SPEC, *Spawning and
awaiting tasks*). The explored cooperative scheduler
(`scheduler.Config.cooperative_explored`) chooses its ready order from a seed,
so a test can check a result against many orders, while evaluation admission
stays first-come because that order is promised. Random draws do not depend on
scheduling either, because the generator state is an explicit key and counter
(`kernel_random.zig`).

## 11. External resources

Every external resource that a program holds is a port. SPEC, *External ports
and processes*, states the observable contract, and ENVIRONMENT states the host
limits. The native ABI belongs to §12, and the Session's shutdown order to §3.5.

### 11.1 Only a resource or an exchange can hold ownership

A port value has one of six roles: factory, operation selector, endpoint
selector, resource, exchange, or endpoint (`heap.PortRole`). Only the `resource`
and `exchange` variants hold the function that prepares a move between task
scopes, so `heap.preparePortTransfer` refuses every other role with `NotOwner`
without consulting the backend. The reason is that ownership is an obligation to
close the resource and join its cleanup, and a role that has no field for the
transfer function cannot acquire that obligation through a backend callback. A
backend checks the role together with its own nominal identity before it reads
its payload.

### 11.2 A live resource is a member of exactly one task scope, and only `@give` moves it

A port value and its resource have separate lifetimes. The value holds a
reference that keeps the resource's terminal state readable and grants nothing
else. The resource records its owner in an `external.Ownership` union
(`provisional`, `none`, `owned`, `transferring`), so "live with no owner" and
"closed with a move pending" have no representation. As a result, dropping the
last value cannot orphan a live resource, and retaining a value cannot keep the
resource out of its owner's closure.

`@give` (SPEC, *Ownership*) moves up to sixteen ports into the task scope of a
fiber under construction (`task_prims.GiveCursor`). The argument that the
resource is never unowned:

1. **What is held.** During a move, `Ownership` is `transferring` and holds both
   the origin membership and the destination membership.
2. **Who writes it.** Only the `heap.PortTransfer` that
   `heap.preparePortTransfer` returns can commit or abort the move, and the
   first commit or abort consumes it. Every transition of `Ownership` happens
   under the resource's lifetime lock.
3. **Why the invariant holds.** First, preparation attaches the destination
   while the origin still holds its membership, and it reserves room on the
   child's operand stack. Then the spawn proceeds to the point after which it
   cannot fail. Finally, commit detaches the origin and pushes the ports. An
   abort instead detaches the destination and leaves the origin unchanged. In
   every case the resource has an owner, and the child cannot reach a port
   before its task scope owns it. Cancellation compares the cancelling task
   scope with the current membership under the lifetime lock, so a cursor that
   still refers to the detached origin cannot cancel a moved resource.

`heap.createOwnedPort` requires every owning payload type to declare the three
transfer steps at compile time, so no port kind can lack the move.

### 11.3 Every resource follows one lifecycle: admission, execution, join

Every resource that a native descriptor defines, whether bundled (`net`, `proc`)
or third-party, runs on one record (`port_service.Resource`), and no backend can
reorder its phases. Filesystem resources share only the lifecycle interface
(`port_resource.Resource`, `port_transfer.ScopeTransfer`) and run without
controllers (§11.7).

1. **Admission.** Opening reserves capacity from the issuer before the record
   joins a task scope. An operation enters a FIFO lane (`port_controller.Lane`).
2. **Initialization.** The backend initializes only after the heap identity, the
   task-scope membership, and the execution group exist. A failed opening closes
   and joins its startup state before the failure reaches the program.
3. **Execution.** Each lane runs its operations in order, and lanes progress
   independently. The execution group runs work on the controller pool, or as
   bounded scheduler steps for a descriptor that declares cooperative execution.
4. **Cancellation.** Closing stops admission and cancels queued and active
   operations, and a lane is reused only after the callback has acknowledged
   cancellation and returned. When a callback is told that its resource has
   closed, its operation is cancelled in the same step, so an operation that
   stopped early never completes as a success (`Ticket.observeCancellation`).
5. **Join.** The execution group publishes the terminal fact, releases its
   execution reference, and detaches the task-scope memberships only after every
   job has returned and every lane has been joined.

Scheduler workers hold only the controller pool's submission handle, so no
worker joins a controller thread, and closing a task scope never blocks a worker
(`port_controller.zig`).

### 11.4 A child resource stays provisional until one claim publishes it

An exchange can create a child resource, such as an accepted connection. Until a
program claims the exchange's result, an external group
(`scheduler.ExternalGroup`) that belongs to the exchange holds the child, and a
`port_resource.PublicationAuthority` records whether the child is `provisional`,
`published`, or `revoked`. A claim (`port_resource.Publication.deliver`)
publishes the result and every provisional child in one transaction under the
receiving task scope's lock (`scheduler.WorkerScheduler.publishExternalBatch`).
Therefore a cancellation finds the whole batch or none of it, and a stale
snapshot or a failed allocation leaves the result available. The receiving fiber
reserves its stack space first, so an allocation failure cannot consume a result
without pushing it.

### 11.5 A terminal fact, once published, never changes

A byte transport records its progress in a `port_bytes.StreamPhase` (`open`,
`finishing`, `eof`, `failed`) that only moves forward, so a later failure or
cleanup cannot replace `eof` or `failed`, and bytes accepted before a failure
are delivered before it. An exchange's result (`port_result.Result`) keeps the
terminal fact separate from the value: the fact is repeatable to read, and the
value can be claimed at most once. Adapters publish the fact only after the
controller has returned and cancellation has settled. Closing the issuing
resource aborts only outstanding lane members, so it cannot discard a completed
exchange's result or buffered output.

### 11.6 Byte and message endpoints share one bounded transport

Every byte endpoint, whether of a file stream, a socket, a process pipe, or a
native resource, uses `port_bytes`. A transport has two opaque faces: a
`port_bytes.Pipe` on which fibers park, and a `port_bytes.Controller` on which
controller threads block, so a scheduler worker never blocks and a controller
never parks. One reader may be pending. A writer holds one FIFO turn across
every chunk of its call, so each call's bytes stay contiguous.

All message queues of one resource share one byte budget
(`port_messages.Budget`) with its own lock, so returning capacity never takes
another queue's lock. Abortive cleanup detaches queued messages and unclaimed
results before releasing them, which breaks the reference cycle that forms when
a message contains its own exchange (§5.5).

The Session owns three standard stream devices for its whole life
(`standard_streams.Devices`), and `stream.in`, `stream.out`, and `stream.err`
return the same endpoint values every time (SPEC, *Byte endpoints*). No task
scope owns the devices, so nothing closes them and `@give` cannot move them.
They follow the reader and writer rules of every other byte endpoint, so the
stream words need no console case.

### 11.7 Filesystem work runs on bounded drivers under one FIFO admission

The filesystem owner (`filesystem_port.FilesystemOwner`) opens the configured
roots once, at Session construction, and keeps their handles until all Session
work has joined. Fibers receive only `external.FilesystemAccess`. The resolver
(`filesystem_port.Resolver`) opens one component per step with no-follow
semantics, relative to the retained handle. It copies a symbolic link's target
into its own bounded input, and a `..` in that target pops the resolver's own
stack of opened directories. The retained handle is therefore the only
authority, and no path is turned back into an absolute host path.

Filesystem words run as work drivers on the calling fiber, because every step is
short and bounded. Atomic publication fails on a host without atomic no-clobber
or exchange rename instead of checking and then renaming. Archive extraction is
ECL over the tar parser and the `fs` staging words, so it inherits confinement,
admission, and rollback.

The limit on live path operations is a FIFO counting semaphore
(`filesystem_port.Admission`). The argument that it cannot deadlock:

1. **What is held.** A count of permits in use and a queue of waiting requests,
   under the owner's mutex.
2. **Who holds a permit.** Only host work that runs to completion without
   waiting on another filesystem operation. Open writers, enumerations, and
   stages hold none, and a lock acquisition releases its permit before it waits
   for a contended lock.
3. **Why the invariant holds.** A new request takes a free permit only when the
   queue is empty, and a released permit passes directly to the oldest waiter.
   Because no holder waits on a waiter, every holder releases, and every waiter
   is admitted in order.

A driver releases its permit last, after its bounded cleanup has closed its
descriptors, so a call never finds the limit held only by its predecessor's
queued cleanup.

### 11.8 Network and process ports are SDK descriptors over the common lifecycle

TCP (`extensions/net/net.zig`) and subprocesses (`extensions/proc/proc.zig`) are
statically registered native descriptors that use only the public SDK and run on
`port_service.Resource` with no private lifecycle; each file's header describes
its mechanics. An accepted connection is an independent child that stays
provisional until the claim, so closing the listener cannot close a claimed
connection. A process resource's pipe jobs and supervisor belong to its
execution group, so moving the resource moves the obligation to join them.
Process exit and resource closure are separate terminal facts: exit completes
`wait`, and closure joins every output and returns capacity.

Not every external access creates a port value. Filesystem words that return no
handle run only as drivers, and HTTP requests (`http_service.Owner`) run on
controller threads with the common byte transport and task-scope membership but
create no port value. Only the controller that created an HTTP I/O future awaits
or cancels it, so scheduler cancellation only signals that controller.

## 12. Standard code and native extensions

The interpreter starts with a small trusted core of builtin words and builds
most of its vocabulary as ordinary ECL definitions and modules. Native
extensions add machine code through one narrow binary interface.

### 12.1 Core is built from embedded source and sealed before any ordinary unit runs

The prelude (`src/prelude.ecl`) is ECL source that defines part of core.
`prelude.install` evaluates it during Session construction on the bootstrap
fiber, through the ordinary frame machine, with the core-building capability
(`env.BuildingEnv.corePublisher`) as its storage and with idiom recognition
turned off. `env.BuildingEnv.finish` then seals core, so core's directory never
changes after the Session starts its first unit. Because the prelude runs
through the same machine as user code, there is no second implementation of a
prelude word to keep consistent with the first.
[`agent-guides/embedded-prelude.md`](../agent-guides/embedded-prelude.md) states
the layout of the prelude source.

### 12.2 An embedded module means the same thing from every root

`stdlib.zig` is the compile-time manifest of the standard library. Each
`stdlib.Entry` stores one module in one of three forms: ECL source, a linked
native descriptor, or a builtin word table. Each form publishes an ordinary
module image (§6.6). The observable contract, that embedded modules take
precedence over module search and that their names are reserved, belongs to SPEC
(*Namespaces and names*) and ENVIRONMENT (*Embedded standard library*).

The registrant (§6.5) enforces the reservation. Only the load of an embedded
module runs with the `standard_library` registrant, and every other unit's
attempt to register a reserved name fails in
`machine.Fiber.refuseReservedModule`. The exemption belongs to the load, not to
code that a library word later runs, because a quotation that a library word
applies runs under its caller's registrant. Because no program can replace an
embedded module, a qualified standard-library name resolves to the same module
from every root, so prelude and library bodies can call one another without
depending on who called them.

### 12.3 Each word lives in source, in a builtin, or behind a guarded idiom

A word's implementation is placed by one rule:

1. A word is written in ECL source when compact language logic can express it.
2. A word is a builtin when it needs access to a value's representation or host
   authority that ECL cannot express, or when one fused path serves every input
   the word accepts. The `builtin` form of `stdlib.Entry` exists only for
   authority that the native SDK withholds, such as an allocator or TLS.
3. A phrase of user code is recognized as an idiom (§9.5) when measured bulk
   performance needs a fused path. The generic path remains for every quotation
   that the guard does not match.

A protocol module written in source keeps its effects at one boundary. For
example, the source audit requires that `http.server` call `net.write` only
inside its private word `write-response`, which validates and encodes a whole
response before it writes. Therefore a malformed response stays ordinary data
and never reaches the wire.

### 12.4 One declaration and one effect grammar describe every word

A builtin word is declared once, as an `env.BuiltinWord` that holds its
spelling, documentation, effect text, and primitive, and core builtins and
builtin modules (`env.BuiltinModule`) use the same type.
`env.assertStaticBuiltinModule` rejects, at compile time, a word with empty
documentation or a malformed effect, so an undocumented builtin cannot be built,
and installation publishes the declaration's metadata directly.

`env.EffectLevel` holds the only copy of the effect grammar, and builtin effect
text (`env.validateBuiltinEffect`, at compile time), definition annotations
(`env.EffectGrammar`), and native descriptors (`env.ValidatedEffect.parse`) are
all checked by it, so the three cannot disagree. A nested quotation effect is a
single element of its enclosing effect, so the index of the top-level `--` alone
fixes a word's arity.

### 12.5 A native module is validated completely before any of its bindings is visible

A native module is a descriptor: either a `.eclmod` shared library that module
search finds (§6.7), or a first-party descriptor linked into the binary
(`stdlib.Entry.native`, used by `net.core` and `proc.core`). Both enter the same
bounded loader (`native_module.LoadCursor`), which publishes the module image
only after the whole descriptor is validated and copied and the instance state
is initialized. A failure at any phase publishes nothing.

The result is a module instance (`native_module.ModuleInstance`), and its native
library stays loaded for the rest of the Session. An exported capability is
identified by its module instance and its definition index, and each port kind
by an identity token that validation requires to be unique, so spellings are
only descriptive. An extension can read only its own configuration, because no
extension-facing lookup accepts a module name. ENVIRONMENT (*Native modules*)
states the ABI version, the configuration, and the limits.

### 12.6 A native call is a stack transaction

A native word runs as a work driver, `native_call.Transaction`. Its inputs stay
on the operand stack while the callback runs, its outputs are built in storage
that the transaction owns, and completion replaces the inputs with the outputs.
A failure leaves the operand stack unchanged and unwinds as in §7.9, although
external effects that the callback performed are not reversed. A callback that
holds the `Reschedule` capability may yield, and the transaction holds its
continuation across turns. The header of `native_call.zig` states the ownership
rules.

### 12.7 Seven invariants hold at the native boundary

Resources, exchanges, lanes, and transfers are common to every port (§11), and a
native extension is one adapter of that lifecycle. The native boundary adds or
relies on these seven invariants.

1. **The wire ABI is the extension's only interface to the interpreter.** A
   callback receives an `abi.HostTable` that
   `native_module.ModuleInstance.restrictHostTable` reduces to the capabilities
   the descriptor requested: read-only value views with bounded paths, an output
   builder constrained by the declared effect, and a typed result that requests
   rescheduling. A port value appears only as its kind, and task and address
   values are refused. The SDK under `src/native/` is a separate module root,
   and the source audit (`auditExtensionImports`) rejects any import in
   `extensions/` that reaches an interpreter file. Therefore no interpreter
   internal can become an extension API by accident.
2. **A module instance outlives every allocation, resource, and capability
   charged to it.** Every holder pins the module instance before its first
   allocation and frees what it charged before it releases the pin. Releasing
   the last pin only queues the instance for retirement, which admits no new
   allocation, and only `native_module.ClosingOwner.settle` closes the native
   library, after retirement. Therefore the native-memory account outlives every
   allocation charged to it, and the library's code outlives every callback into
   it. The labelled argument is in the header of `native_module.zig`.
3. **Every adapter follows the lifecycle of §11.3.** The descriptor selects
   controller or cooperative execution for each kind
   (`native_descriptor.PortDefinition`). An operation selector holds a validated
   set of `native_descriptor.OperationChoice` records, one for each resource
   kind, and admission passes the complete choice to the common lifecycle, so it
   cannot combine metadata from two kinds.
4. **Provisional ownership is claimed atomically into the receiving task scope**
   (§11.4).
5. **A terminal fact never changes once it is published** (§11.5). ABI errors
   are translated before they reach the result, and allocation exhaustion stays
   distinct from a domain error through every path that reports it.
6. **Native code never runs ECL.** No callback, controller, or cancellation hook
   can evaluate a quotation or enter the frame machine, because an evaluation
   needs a fiber, a work budget, and a turn, and only the scheduler provides
   those; a re-entrant call from a controller thread would bypass §8 and §10. A
   native controller that needs a value from ECL sends a message and receives
   the response through a reply sender, on the same bounded message and
   cancellation paths as other traffic.
7. **Teardown closes native calls first and native libraries last** (§3.5).

### 12.8 Native code is trusted, and its limits are accounting rather than isolation

Capability negotiation follows the attenuation principle of systems such as
WASI: an extension holds only the authority it requested and was granted, and
host configuration can narrow it. However, a native module is machine code in
the interpreter's process. Opening a shared library runs its initializers before
the descriptor is validated, so every directory that module search uses for
native modules is a trusted-code boundary. Memory ceilings, work quanta,
deadlines, and resource limits bound what a correct extension consumes. They do
not sandbox an incorrect one, and they do not provide process isolation or a
hard termination deadline. Extension correctness is therefore part of the
process's memory-safety boundary.

## 13. Output, console, and the REPL

A program produces output in two ways. Explicit output words write while the
program runs, through the standard stream endpoints (§11.6) and the console.
When a unit ends, the `ecl` command receives a `session.UnitOutcome` and may
render the Session's stack or the unit's error value. ENVIRONMENT, *The `ecl`
command*, states which modes print the final stack.

### 13.1 Rendering uses an explicit worklist, so value depth never reaches the host stack

`print.zig` renders a value through one explicit worklist, so a deeply nested
value cannot overflow the host thread's stack. The canonical style is complete,
fits on one line, and never elides anything, so a value with a readable syntax
reads back as an equal value (SPEC, *Readable representations and display*). The
display style, for the REPL and `io.pp`, may put the rows of a rectangular list
on separate lines, and it replaces a very large list or string with a marker
that states its length before it scans the whole value. The renderer reads
values only through the collection interfaces, which keep the storage alive
while rendering is suspended.

### 13.2 The console is the only code that writes to a terminal

`console.zig` owns every decision that depends on the terminal, and no code
above the console writes to a terminal. This follows the rule that an invariant
belongs to the boundary that owns it: the code that writes the bytes escapes
them for every producer above it.

The console enables only the features that a measured fact supports. A row width
exists only as a `console.Columns` value, and only `console.geometry` creates
one. When the width cannot be measured, the editor falls back to the terminal's
canonical line reader, because a guessed width would let a row wrap and put the
redrawn cursor on the wrong line. The line editor asks for terminal effects with
the closed `console.TerminalAction` enumeration, not with control bytes, so no
caller can compose an escape sequence.

The console holds one mutex per writer, and both writers share one mutex when
output and diagnostics are the same writer. Therefore one call's text is never
interleaved with another call's text. The byte endpoints' FIFO turns (§11.6) sit
above that serialization, and the text words write at the console's level. As a
result, a text write can appear between the chunks of a concurrent byte write,
but never inside one chunk.

### 13.3 The REPL runs the same units as a script

The REPL is a loop in `main.zig` around the same Session that runs scripts: each
physical line is appended to a `reader.PendingSubmission` and run with
`Session.runUnit` exactly as a script runs. The command constructs the line
editor only when standard input is a terminal. Each layer owns one concern: the
line editor (`line_editor.zig`) owns the edit buffer, the cursor, and the
history; the reader owns lexical completeness (§4.1); the Session lists the
visible names for completion; and the console owns every terminal effect. The
editor reaches the Session and the console only through the opaque capabilities
`session.EditorTerminal` and `session.CompletionObserve`, so it holds no pointer
to the Session. Ctrl-C clears the pending submission and keeps the Session, so
stack values, definitions, modules, and history remain for the next line.
ENVIRONMENT, *REPL*, states the user-visible behaviour.

## 14. Verification

### 14.1 Each architectural claim has one strongest proof surface

The table assigns each kind of claim in this document to the check that proves
it most directly.

| Claim | Proof surface |
| --- | --- |
| Closed representations and phase machines | Zig types, opaque factories, `comptime` registries, exhaustive switches, and layout assertions |
| Repository and source-shape rules | The AST-aware source audit over every classified first-party Zig file, and the prelude layout audit |
| Language behaviour | Runtime and CLI tests through `Session`, the executable, native fixtures, and checked snapshots |
| Filesystem confinement | Session tests over temporary directories, with cases for named roots, symlink escape, staging residue, cancellation, and concurrent writers |
| Fast paths cannot be detected by a program | Differential tests that compare idiom recognition with generic execution, and typed leaves with generic spines |
| Bounded work | Safe-point counts, fault-index tests, cancellation cases, memory ceilings, and large public workloads |
| Ownership under failure | Allocation-failure injection, and the OOM gate over an initialized Session |
| Bounded retained memory | Redefinition and reload soaks that measure live memory across many publications |
| Concurrent publication and lifetime | Suites with one worker and with many workers, delayed-reader retention tests, cancellation and reload properties, and TSan on Linux |
| Robustness of the parser, editor, scheduler, and native boundary | Fuzz targets connected to production code, and PTY tests for terminal behaviour that the kernel owns |

The local gate is `zig build precommit`. The procedures for each tier, and for
the OOM, TSan, allocator, fuzz, and PTY checks, are in
[`agent-guides/testing.md`](../agent-guides/testing.md), so the test topology
can change without a change to this document. Performance evidence comes only
from ReleaseSafe or ReleaseFast builds, and `PERFORMANCE.md` records it.

### 14.2 The cross-cutting rules live in the agent guides

The rules that every component shares are stated once, in
[`agent-guides/runtime-architecture.md`](../agent-guides/runtime-architecture.md)
(structural invariants, ownership and capabilities, bounded work, publication
and reclamation, and enforcement) and in
[`agent-guides/engineering.md`](../agent-guides/engineering.md) (where a rule
belongs, and type-system versus audit enforcement).

## 15. Design lineage and further reading

These references place the choices in this document among other implementations.

- Manfred von Thun, [*The Joy Programming
  Language*](https://hypercubed.github.io/joy/html/j00ovr.html), for quotation,
  concatenation, and programs as stack transformations.
- Robert Nystrom, [*Crafting Interpreters: A Map of the
  Territory*](https://craftinginterpreters.com/a-map-of-the-territory.html), for
  the source, AST, bytecode, and machine-code paths that neighbour ecl's direct
  execution of quotations.
- Roberto Ierusalimschy, Luiz Henrique de Figueiredo, and Waldemar Celes, [*The
  Implementation of Lua 5.0*](https://www.lua.org/doc/sblp2005.pdf), for a
  compact account of a register-bytecode VM and its representation tradeoffs.
- John C. Reynolds, [*Definitional Interpreters for Higher-Order Programming
  Languages*](https://homepages.inf.ed.ac.uk/wadler/papers/papers-we-love/reynolds-definitional-interpreters-1972.pdf),
  Matthias Felleisen and Daniel P. Friedman, [*Control Operators, the
  SECD-Machine, and the
  Lambda-Calculus*](https://scholarworks.iu.edu/dspace/items/d85303cb-faee-4396-bf56-b03b35758a47),
  and Jeremy Gibbons, [*Continuation-Passing Style, Defunctionalization,
  Accumulations, and
  Associativity*](https://ora.ox.ac.uk/objects/uuid:6e2d6de6-b01f-4263-bf12-3568bc3d8df0),
  for the path from recursive evaluators through CEK-style machines to
  first-order continuations.
- Alan Bawden and Jonathan Rees, [*Syntactic
  Closures*](https://doi.org/10.1145/62678.62687), and Matthew Flatt, [*Binding
  as Sets of
  Scopes*](https://popl16.sigplan.org/details/POPL-2016-papers/12/Binding-as-Sets-of-Scopes),
  for attaching binding context to syntax and identifiers.
- Philip Wadler, [*A Prettier
  Printer*](https://homepages.inf.ed.ac.uk/wadler/papers/prettier/prettier.pdf),
  for the document algebra that source formatting uses.
- Justin Slepak, Olin Shivers, and Panagiotis Manolios, [*The Semantics of Rank
  Polymorphism*](https://arxiv.org/abs/1907.00509), for a formal account of the
  array-language family whose pervasive operations ecl follows.
- Alex Reinking, Ningning Xie, Leonardo de Moura, and Daan Leijen, [*Perceus:
  Garbage Free Reference Counting with
  Reuse*](https://www.microsoft.com/en-us/research/uploads/prod/2021/06/perceus-pldi21.pdf),
  for precise ownership accounting and reuse under reference counting.
- M. Anton Ertl and David Gregg, [*Optimizing Indirect Branch Prediction
  Accuracy in Virtual Machine
  Interpreters*](https://doi.org/10.1145/780822.781162), for superinstructions
  and the dispatch economics that guarded idioms share.
- Nathaniel J. Smith, [*Notes on Structured
  Concurrency*](https://vorpus.org/blog/notes-on-structured-concurrency-or-go-statement-considered-harmful/),
  for task lifetimes that nest like ordinary control flow.
- Linux kernel documentation, [*What is
  RCU?*](https://www.kernel.org/doc/html/latest/RCU/whatisRCU.html), for the
  separation of publication and removal from later reclamation.
- Erlang/OTP, [*Compilation and Code
  Loading*](https://www.erlang.org/doc/system/code_loading.html), for concurrent
  execution of old and current module code.
- WASI, [*Design
  Principles*](https://github.com/WebAssembly/WASI/blob/main/docs/DesignPrinciples.md),
  for explicit, attenuated host capabilities and the rejection of ambient
  authority.
