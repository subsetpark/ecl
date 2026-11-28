# Runtime Architecture

Read this guide before changing ownership, lifetimes, capabilities, scheduling,
publication, reclamation, or architectural enforcement. The short rules in
[`AGENTS.md`](../AGENTS.md) and the boundaries in
[`engineering.md`](engineering.md) always apply as well.

## Structural invariants

- This application is still in its design phase. When a defect exposes a weak
  boundary in ownership, lifetime, publication, scheduling, or authority,
  revise the representation and the architectural invariant. Do not keep the
  weak boundary by adding a field reorder, an extra assertion, a naming
  convention, a special-case drain, or a source-audit exception.
- Prefer nominal IDs, opaque handles, validated factories, capability values,
  typestate transitions, and tagged unions over correlated raw fields,
  booleans, debug assertions, naming conventions, or comments.
- Where Zig permits it, make these states unrepresentable when they are
  invalid: ownership, publication metadata, environment phase, stack windows,
  and continuation modes. Use `comptime` validation for static registries and
  exhaustive switches for state machines.
- Give each consuming API an explicit ownership contract on both success and
  failure. Transfer ownership through moved or consumed capabilities, or
  through tagged results. A caller must never have to infer whether a failed
  append, publication, or transition kept or destroyed its input.
- Update `design/INTERPRETER.md` when you introduce or revise a structural
  invariant. If the implementation follows an active gameplan, keep the
  gameplan's proof claims consistent with the code while the gameplan is in
  use, but do not add the gameplan to the repository or maintain it there.
  Acceptance must show two things: every producer and every consumer uses the
  new boundary, and the invalid states are unavailable in all build modes.
- Write that update at the altitude of its section. State the invariant and
  the representation that holds it, and describe the mechanism only where the
  section already describes mechanisms. A design document is not a changelog,
  so a reader should not be able to reconstruct the patch series from it.
- Raise a size limit on a representation when a strong type boundary really
  needs the space. Never weaken or compress away the type boundary only to
  stay within a historical frame-size limit. Instead, update the limit and
  explain the new value.

## Ownership, lifetime, and capabilities

- Define one lifetime protocol for provisional and published generations,
  fibers, tasks, task scopes, descendants, drivers, pins, leases, and cursors.
  Do not duplicate assumptions about teardown order between owners, and do not
  use an assertion that a reference count is unique as a substitute for
  proving quiescence, that is, that nothing still uses the object.
- Keep an embedded owner alive until every descendant has propagated its
  release of the parent. Encode these phases as one exhaustive typestate:
  `waiting-for-children`, task-scope teardown, environment teardown, pin
  release, and final destruction. The typestate releases dependents before it
  releases the guards that keep them alive.
- A pin, lease, cursor, handle, or callback-owned value that is released
  through a release domain must not outlive that domain. Shutdown must
  therefore proceed in this order:
  1. Stop the creation of new lifetimes.
  2. Join or adopt the outstanding owners.
  3. Finish their retirement.
  4. Destroy the release domain that issued them.
- Separate inspection, execution, and mutation into distinct nominal
  capabilities. Upgrading from one capability to a stronger one requires a
  distinct authority issued by the owner, and the upgrade consumes the source
  capability. Inspection capabilities return metadata or pinned cursors. They
  never expose raw module roots, mutable directories, ownership factories, or
  an implicit path to greater authority.
- Give callers that face the Session, and registered native callers, only
  opaque facades that express the operation's meaning. Do not expose raw
  aliases of `Env`, `Registry`, a fiber, a module root, a release domain, wake
  control, a queue, or manual advancement when a narrower operation can
  express the contract. A lower-level API is valid only when its caller
  explicitly owns the corresponding lifetime and the root of reclamation.
- Private authority types may appear in signatures, but untrusted callers must
  not be able to construct or obtain their values or factories. Keep private
  runtime primitive bindings unreachable through public dictionaries,
  reflection, shadowing, and higher-order combinators. Grant each trusted
  builtin only the narrow operation that it needs.
- Each root of reclamation creates or owns exactly one opaque host authority,
  and subordinate objects obtain allocator and release-domain access from that
  owner. Bind mutation authority separately to the object that issued it. Use
  opaque or private backing state, so that neither authority can be forged,
  substituted, or retargeted after construction. Never accept a separately
  correlated tuple of allocator, domain, and host, and never rely only on a
  debug assertion or an audit to reject a mismatch in optimized builds.
- State attached to the scheduler may only enqueue or advance bounded
  retirement. Blocking destruction requires host authority derived from the
  owner, and types that a worker can reach must not be able to obtain that
  authority. Releasing the final reference never grants permission to
  traverse a user-sized graph synchronously.
- Make the completion of retirement inseparable from public mutation
  authority. Every public mutation operation, whether blocking or resumable,
  either completes its retirement work or explicitly transfers it, on every
  exit path. Opaque Session APIs must not expose lower-level mutable aliases
  that bypass that postcondition.
- Within a turn, the turn's reader epoch guarantees that what the turn read
  from a published snapshot stays alive. A cursor that holds borrowed
  references to snapshot-owned storage across turns, including a module
  generation's directory, must hold a view of that snapshot for the cursor's
  whole lifetime, or must use a view that its holder keeps for longer.

## Bounded work and scheduling

- Route every user-sized traversal, cleanup, and terminal unwind through
  cursors that charge the owner's `poll.WorkBudget`. When the result size is
  known, allocate the result at its exact size. When the size is unknown, use
  fixed chunks followed by one polled pass that builds the result. Do not use
  storage that relocates or rehashes in paths that can be cancelled.
- Never create a private allowance for a fiber's work. A cursor takes the
  budget that its caller passes in, and it passes the same pointer to the
  cursors it drives. A cursor charges only its own steps, never a hand-off to
  a nested cursor, because otherwise a one-unit budget leaves the nested
  cursor no work at all. A driver reports `stepped` while it has work and the
  budget is not exhausted. It reports `yielded` only when it must wait, or
  when it must not check for cancellation. A cursor that can wait on another
  fiber reports `blocked`, which is distinct from `pending`. The length of a
  turn is the scheduling quantum, so an expensive element charges more units
  instead of capping its driver's turn. The source audit controls who may
  create a budget and who may call `poll.unbounded()`.
- Treat reclamation and terminal cleanup as ordinary resumable scheduler work.
  The release of a final reader, writer, reference, task, or generation may
  detach objects and enqueue work, but it may not hide an unbounded traversal
  inside one scheduler step.
- The cooperative executor and the worker-pool executor use one arbitration
  policy for ready work, cancellation, wait delivery, teardown, and
  retirement. Bound how many consecutive items of each class are serviced, so
  that neither a continuously ready task nor a reclamation backlog can starve
  the other classes, and so that cancellation latency does not grow with the
  size of a whole retired graph.
- A Session whose worker pool has not started, or that is idle, must not
  leave retirement work unprocessed.
  Root completion and every public blocking turn must complete or transfer the
  backlog, even before the worker pool starts and while the only worker is
  busy.
- Treat task-tree registration, publication, and cancellation as one protocol:
  1. Publish stable task state before the spawned task becomes reachable.
  2. Register the task atomically with its tree.
  3. Prevent a cancelled ready task from being dispatched.
  4. Keep cancellation free of allocation.

  A pass over a snapshot of the tree records a mutation epoch, and it restarts
  its count or collection when the tree changes.
- Capture an absolute deadline before the timer starts lazily, and store the
  deadline's precedence in the wait-arbitration state. Completion,
  cancellation, timer insertion, and timer wake each check the same deadline
  again before they commit a winner. A wait that has already expired or is
  already terminal must not start the timer infrastructure.

## Publication and reclamation

- Represent task publication, and any other hand-off in several phases, as
  tagged states. Each variant owns exactly the metadata that is valid in its
  phase. A transition consumes one state and constructs the next. Do not
  coordinate publication with nullable fields and flags.
- Give every lock-free publication of several fields one documented
  happens-before protocol. Publish the initialized payload and count metadata
  before the heads that make them reachable, and capture a generation or
  version before any dependent shape that is derived from it. Readers must
  announce themselves and validate with the same ordering that replacement
  and reclamation use. Use sequential consistency when correctness depends on
  a single total order across independent reader and writer atomics. Weakening
  that ordering requires an explicit proof.
- Shape publishers, directory publishers, and similar snapshot publishers use
  one explicit hand-off between readers and writers. The hand-off prevents
  early reclamation under every interleaving of a final reader and a later
  writer.
- Read terminal task state under the same lock, or in the same tagged
  publication transition, that makes the state terminal. Never infer
  completion from fields that are nullable independently of each other.
- A publication lock protects only validation, the state transition, and O(1)
  detachment. After the lock is released, enqueue typed bounded retirement.
  While a publication lock is held, never allocate for, traverse, destroy, or
  call into the shared release domain.
- After delayed leases are released and bounded retirement has run, the
  remaining retired memory must be bounded by the current or the peak live
  state, not by the total history of publications and reloads. Document any
  bound on retention or backpressure that applies while readers remain, reuse
  fixed retirement records where appropriate, and prove the bound on remaining
  memory with delayed readers and repeated public updates.

## Architectural enforcement

- Recursively enumerate every first-party Zig source file, and require each
  file to have exactly one classification: production or verification. Derive
  all production audits from that complete classification. Never maintain a
  narrower hardcoded subset of source files, because new files can escape it.
- Enforce source-level boundaries primarily with types, opaque state,
  `comptime`, and exhaustive switches. For constraints that Zig cannot
  express, use AST-aware build tooling over every file classified as
  production. Lists of method names, detection of literal loops, comments,
  debug assertions, and behavioral tests do not substitute for a closed type
  or capability boundary.
- Make the audit follow ownership and blocking-destruction boundaries by their
  meaning, including indirect helpers and every spelling of a destructor. It
  must not recognize only selected names or direct loops.
- Treat source-audit output as the authority on classification. Whenever
  classifications, reachability rules, or proof claims change, update
  `design/INTERPRETER.md` and the proof claims of any active plan or
  workstream in the same change. Planning artifacts do not need to be added to
  or kept in the repository.
