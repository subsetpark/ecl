# Testing and Verification

Read this guide for every source or test change. The short rules in
[`AGENTS.md`](../AGENTS.md) always apply as well.

## Behavioral test boundaries

- Test externally observable program behavior through runtime or public
  interfaces.
- Never write a unit or integration test that reads or embeds another
  implementation source file only to assert that particular substrings,
  symbols, imports, data structures, or call patterns are present or absent.
- Enforce source-level architecture and style constraints with the compiler, a
  linter, or dedicated build tooling. Do not treat implementation text as test
  behavior.
- Inspect text in a test only when that text is itself a documented program
  input or output, such as parser input, formatter output, or a generated
  artifact contract.
- Do not add test-only accessors that expose a private table, dispatch choice,
  layout, field, or other representation only so that a test can inspect it.
  Enforce static completeness, size, and layout rules with production
  `comptime` validation or with the source audit, and keep runtime tests about
  observable results and errors.
- Never let a test read an ambient resource: standard input, a tty, the
  network, or the wall clock. For example, an in-process test that reads the
  real stdin blocks forever on whatever pipe the test runner inherited, and the
  suite then appears slow rather than hung. When a capability really needs a
  real stream, test it against the built binary through an explicit pipe in
  `test/e2e.zig`. Keep the in-process test on the part that needs no stream,
  such as the mode check, the claim, or the error kind.
- A golden transcript asserts behavior independently of incidental source
  coordinates. `test/reference_snapshots.zig` records errors raised inside
  `src/prelude.ecl`, and the `` `data `` of such an error reports a prelude
  line number. A snapshot that fixed that number would fail after every
  unrelated prelude edit, and the failure would say nothing about the edit.
  Those positions therefore use the transcript's one placeholder, `<^\d+$>`,
  which matches one or more digits (`` `line <^\d+$> ``). The snapshot still
  fails if the field is missing or not numeric. Keep the kind, message, word,
  trace, and source file literal, and use the placeholder only for the
  coordinate.

## Running commands safely

- Run every build, test, or script with standard input closed
  (`< /dev/null`) and under a `timeout` that is shorter than the timeout of
  whatever supervises the run. Closing stdin turns an accidental blocking read
  into an immediate end of file. A timeout that fires later than its
  supervisor's timeout reports nothing about why the run stopped.
- **Read the exit code of the run you care about.** Give that run its own
  command and capture its status immediately:
  `timeout 500 zig build test < /dev/null > run.log 2>&1; code=$?`. Appending
  a `tail`, `head`, or `grep`, or piping into one, replaces the run's status
  with the helper's status. `grep` is the worst of these, because it exits 1
  when it matches nothing. As a result, a clean run reads as a failure, and a
  filtered summary of a *timed-out* run reads as success. For example, a
  `zig build test` that timed out at 900 seconds once ended in `tail`, so its
  status of 124 was never read and the run was recorded as passing.
- **A silent run is not a passing run.** The captured test runner prints
  nothing when every test passes, so an empty log shows that there was no
  failure output, but it says nothing about which tests ran. The fast-core
  tier selects tests by name prefix, so a new test file that nobody added to
  the filter list passes because it never runs. The source audit does not
  detect this until the file is in the audit's manifest. Before you trust a
  new test to pass, prove that it can fail: break its assertion on purpose,
  confirm that the tier reports the failure, and then restore the assertion.
- **Build checks capture their output.** Every test and check Run step in
  `build.zig` goes through `captureCheck`, because a step that inherits stdio
  holds the build runner's global stderr lock for its whole run, and that lock
  once serialized every check in `precommit`. A passing check prints nothing,
  and a failing check reports its stderr. For commands such as `ecl test` and
  `pant` that report failures on stdout, `addCheckCommand` folds stdout into
  stderr. Read the output of `--summary all` to find out what ran. A new check
  that bypasses these helpers runs alone, and a test compile that imports an
  emitted artifact path waits for that artifact to link.

## Test tiers

There are exactly three test tiers, and only the first one is the ordinary
local tier.

- **Local: `zig build precommit`.** It takes roughly 50 seconds after a source
  change and 20 seconds when nothing has changed. It runs these steps:
  1. It lints, when `zlint` is on the PATH.
  2. It checks Zig formatting and the conventions of checked-in ECL source
     (`check-ecl`: canonical formatting, and the rule that a standard module's
     terminal form is `@defm`).
  3. It runs the architecture audit.
  4. It builds the binary.
  5. It semantically analyzes *every* test root with code generation
     suppressed.
  6. It executes the fast core of the suite (the same tests that
     `zig build test-precommit` runs alone).

  Run it before every commit and after every patch in a stack. To iterate
  faster, run `zig build` and test real behavior against
  `./zig-out/bin/ecl`, or run `zig build check` when you only need to know
  whether the tree still compiles.
- **CI: `.github/workflows/ci.yml`.** Pull requests run the Debug precommit
  tier and one complete ReleaseSafe suite. They also run the
  public formatter, native SDK rejection, PTY tests, standalone native
  acceptance, and Linux Valgrind Memcheck over short core, JSON, and native
  CLI paths. Pull requests also run TSan, the idiom differential, and the core
  and surface OOM sweeps, because those gates are the most expensive or the
  least portable to run locally. The two OOM sweeps run as parallel jobs over
  one shared compile. Pushes to master and manual runs add the full Debug
  suite, bounded fuzz campaigns, eight-worker concurrency, and ReleaseFast
  snapshots.

  The Debug build uses one long-lived job, so that its later tiers reuse its
  Zig cache and emitted artifacts. ReleaseSafe instead runs the suite and each
  slow side check (Memcheck, Git snapshots, the benchmark smoke test, and
  eight workers) as parallel lanes. Those side checks build their own
  artifacts anyway, so only the suite lane saves the shared cache, and the
  side lanes restore it read-only.

  The reusable build-type workflow also persists host-mounted Zig local and
  global caches. Their key contains the runner OS, the architecture, the Zig
  and Pantagruel versions, the optimization mode, the ISO week, the scope of
  cooperating jobs, and the commit. A new commit may restore the previous
  cache for the same mode from the same week, and Zig validates the
  content-addressed entries. Zig never evicts stale outputs, so the week in
  the key is what bounds a cache's growth. Only pushes to master save the
  general caches. Pull requests restore master's caches and save nothing,
  except for the OOM producer job, whose cache the sweeps consume within the
  same run.

  Do not run this tier locally. `zig build test` alone takes five minutes
  after a one-line change, and rerunning the matrix by hand only replaces
  CI's evidence with a slower copy of it. Use the authenticated GitHub CLI to
  list, inspect, and manage workflow runs, and do not scrape the Actions
  website or guess run URLs. Start with
  `gh run list --workflow ci.yml --limit <n>`, and inspect a selected run with
  `gh run view <run-id> --log-failed`.
- **Release candidate: `.github/workflows/release-candidate.yml`.** This
  manual workflow runs once against a candidate commit. It runs a superset of
  the pull-request and post-merge matrices, and it adds the OOM sweeps over an
  initialized Session and the complete ReleaseFast suite. The core,
  standard-library, module-search, and host OOM families use independent
  runners and wall-clock budgets. Package policy is tested through the ECL
  acceptance tests of the maintained application. Allocation lifetimes are
  covered at the public module, archive, filesystem, and native boundaries. A
  compile-only producer job publishes one shared ReleaseSafe Zig cache for
  those runners before they start. The producer's cache key uses a separate
  `oom` namespace, so that a parallel general job cannot claim the immutable
  cache key first, and the producer can still restore a general ReleaseSafe
  cache as a fallback. The local entry point for all of these families is
  `zig build test-oom`. The release-candidate workflow is the only workflow
  that exercises every test surface.

Run a single CI gate locally only when you have a specific reason to expect
that gate to fail. For example, a change to scheduler lifetimes calls for
`test-tsan`, and a new allocation site in an initialized Session calls for
`test-oom`. Start from the reason, and then select the gate.

- Do not chain slice steps after `zig build test`. `test-kernels`,
  `test-ports`, and `test-native-runtime` are filtered builds of the same test
  root, and Zig applies filters at compile time. As a result, each slice step
  recompiles that root and reruns tests that `test` already ran. For the same
  reason, keep one optimization mode per local run, because mixing
  `precommit` (Debug) with `-Doptimize=safe` steps compiles every large test
  binary twice.
- The fast-core filter list of the precommit tier is in `build.zig`, next to
  the measurements that justify it. A test that costs more than about one
  second belongs outside the fast core. When you add such a test, either put
  it in a family that is already excluded, or explain in the filter comment
  why the budget grew. Analysis is deliberately separate from execution, so
  that excluding a test from the fast core never excludes it from compiling.
- Reviewers do not rerun the test suites. Running the gates is the
  implementer's job. In addition, a reviewer's rerun measures the shared
  working tree, which changes during patch execution, rather than the change
  under review. Review by reading the diff, and test suspected findings by
  running targeted inputs against `./zig-out/bin/ecl`. Confirm that a finding
  reproduces before you report it. The tests themselves are in scope for
  review like any other code. Check whether the new tests assert the
  contracts that were decided, whether coverage reaches the edge cases that
  the policy specifies, and whether a passing suite would actually catch the
  regression in question.
- Never report a performance measurement from a Debug binary. The default
  `zig build` output uses the DebugAllocator, whose bookkeeping for each
  allocation can be hundreds of times slower on allocation-heavy paths. That
  overhead can produce a convincing but false per-operation defect, with
  clean-looking scaling curves. Rebuild with `-Doptimize=safe` before you time
  anything.

  Release builds strip the CLI's debug information and symbols by default.
  Add `-Dstrip=false` before you profile the binary with `sample` or reproduce
  a crash. The flag changes only what a build emits: it cannot restore symbols
  to a binary that is already stripped, and a rebuild from different source or
  build inputs may not symbolize an existing trace. Therefore, build the exact
  binary under investigation with `-Dstrip=false`, and keep the matching
  unstripped artifact so that you can symbolize a crash trace.

## Allocators, OOM, and ownership in tests

- Keep focused allocation-failure sweeps in the normal suite. Put exhaustive
  coverage of an initialized Session in `src/tests/oom_test.zig`, which
  `zig build test-oom` runs as a whole. `zig build test-oom-core` and
  `zig build test-oom-surfaces` are subsets that can be scheduled
  independently, and `-Doom-filter=<substring>` narrows the surfaces subset to
  one surface family at run time. Every subset uses the same binary, compiled
  with the stable `oom:` prefix. Do not turn a family selector back into a
  compile-time filter, because that prevents runners from reusing the
  artifact. Split logical module and host surfaces so that unrelated snippets
  never become prefixes of one another's ordinal replay, but do not bootstrap
  a separate Session for every word in one module.
- Choose each test's allocator deliberately. `src/tests/test_heap.zig` states
  the policy and lists what each allocator provides. The choice decides which
  assertions are possible at all, and a wrong choice does not fail: the test
  passes, but it has tested less.
  - **Only `checkAllAllocationFailures` probes inject allocation failure.** In
    every ordinary test, each allocation runs once and succeeds.
    Component-level probes are next to their components (`list.zig`,
    `dict.zig`, `env.zig`, `equal.zig`, and the reader, formatter,
    line-editor, registry, and native-validation probes), and none of them
    bootstraps a Session. `oom_test` is the only sweep over a *fully
    initialized* Session. Therefore, a surface that only a live Session can
    reach, such as words, the prelude, modules, the scheduler, reflection, or
    the loader, has no allocation-failure coverage unless a snippet in that
    probe reaches it, however well the behavioral suites cover it.
  - **An `oom_test` snippet must be the smallest program that reaches its
    paths.** The sweep replays a snippet once for each allocation point, so
    its cost is quadratic in how much the snippet allocates, and every snippet
    adds to one shared wall-clock budget. Reach a path with 2 elements,
    because more elements add no new allocation sites. The gate's own baseline
    is over ten minutes regardless, so run it in the background with a
    generous timeout, and do not treat a timeout as evidence about any one
    snippet.
  - **Claims of bounded memory need `DebugAllocator{.enable_memory_limit}`**,
    because it is the only allocator that fills in `total_requested_bytes`.
    Assert a measured difference from a warmed-up baseline, never a fixed
    number, and set `requested_memory_limit` to force a failure at a budget.
    Do not move these tests onto a shared session heap, because the assertion
    then becomes impossible to write.
  - **Every test allocator detects leaks, but leak attribution is opt-in.**
    No test allocator records allocation sites by default, because on macOS
    each stack trace is a DWARF unwind, which makes session bootstrap about 19
    times slower. When you need to find the source of a leak, rerun with
    `-Dalloc-trace-frames=7`. That one build option sets the frame count for
    `std.testing.allocator`, every `DebugAllocator` in the tree, and the Debug
    CLI. It therefore restores attribution everywhere, which matters because
    the leak is never in the suite you predicted.
- A session must own every value it will free, and the compiler does not check
  this. Suppose a test builds a heap value with one allocator and passes it to
  a session backed by another allocator, through `define`, `pushOwned`,
  `publishTop`, or `publishModule`. The program then aborts with "Invalid
  free" deep inside `heap.freePayload`, far from the line at fault. Suites
  that pass only source strings to a session may use the shared session heap.
  Suites that pass in values built by the host must use
  `std.testing.allocator`, because then the values and the session use the
  same allocator.

## TSan

- **`test-tsan` is the only gate that finds scheduler lifetime bugs.** Run it
  for any change that alters *when* modules load, *when* tasks park, or how
  long scheduler objects live, not only for edits to `scheduler.zig`. For
  example, a real use-after-free in `WaitSet.advanceSetup` passed
  `zig build test`, `test-workers` with 1 and 8 workers, and `test-oom`. TSan
  reported it only after a module auto-load inside racing child tasks widened
  the race window. When TSan does crash, isolate the cause with a
  counterfactual run before you claim a cause: remove the suspected trigger
  while the fix is still absent, and check whether the crash goes away.
- **Run Zig 0.16's bundled Linux TSan against glibc.** Alpine and musl are not
  supported. On GitHub-hosted runners, the musl binary leaves several TSan
  libc interceptors unresolved, and it crashes before any ECL test body runs.
  The backtraces confirm this: they reach address zero from
  `___interceptor_sigaltstack`, `___interceptor_sigemptyset`,
  `___interceptor_dl_iterate_phdr`, and `___interceptor_sched_getaffinity`.
  CI therefore runs only the TSan gate in a dedicated Ubuntu container. Do not
  weaken the test runner by disabling each intercepted feature. Counterfactual
  runs that changed ASLR and the Docker seccomp profile also left the crash on
  hosted runners unchanged.
- **Never run `zig build test-tsan` directly on macOS. It runs only under
  Docker, without exception.** Zig 0.16's native arm64 macOS sanitizer runtime
  segfaults *before `main`*. During dyld's initializer phase,
  `libclang_rt.tsan_osx_dynamic.dylib` faults with `EXC_BAD_ACCESS` in the
  call chain `__tsan::InitializePlatform` → `get_dyld_hdr` →
  `dyld_shared_cache_iterate_text_swift`. This was confirmed on Darwin 25.6.0
  on 2026-08-25.

  This failure is unusually misleading, so treat any TSan result from native
  macOS as **no information at all**, never as evidence. The tier exits with
  status 139 and no output, every `--test-filter` fails in the same way, and
  the exit code does not depend on the contents of the working tree. It is
  therefore easy to conclude wrongly that one variant of the code crashes
  because it is defective. Before you interpret *any* TSan crash, run this
  30-second check: pass a filter that matches no test. If the binary still
  segfaults, it is failing during startup, and no test is involved.

  Prefer CI, which runs TSan natively on every pull request. Locally, run TSan
  in Linux under Docker. CI uses Linux/x86_64 with glibc. On Apple silicon,
  however, the Rosetta emulation in Docker Desktop cannot load the x86_64 Zig
  0.17 compiler (`rosetta error: bss_size overflow`). Use QEMU emulation
  instead, or use the Linux/arm64 image with the aarch64 compiler, which runs
  natively. Mount the checkout read-only and keep the caches inside the
  container. Copy the checkout to a writable directory inside the container
  rather than building in the read-only mount, because suites that call
  `std.testing.tmpDir` create their directory under the working directory. A
  read-only `-w /work` therefore aborts them with `ReadOnlyFileSystem` before
  TSan can detect any race.

  Under amd64 emulation, the test step alone takes about 20 minutes. An exit
  status of 124 means that the timeout fired, not that a test failed, so read
  the build summary before the exit code. The `--init` flag is what lets the
  host timeout stop the run. Without `--init`, the shell is the container's
  PID 1, and PID 1 ignores SIGTERM, so the run continues to completion and
  still reports 124.

  For arm64, use `--platform linux/arm64` and the `zig-aarch64-linux-0.17.1`
  tarball (sha256
  `a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795`). Also
  install `llvm-18` and set
  `TSAN_OPTIONS=external_symbolizer_path=/usr/bin/llvm-symbolizer-18`, so that
  reports include symbols. Run one TSan container at a time, because two
  concurrent builds exhaust Docker Desktop's memory and the compiler is
  killed.

  ```sh
  timeout 50m docker run --rm --init --platform linux/amd64 \
    -v "$PWD":/work:ro ubuntu:26.04 bash -euxo pipefail -c '
      export DEBIAN_FRONTEND=noninteractive
      apt-get update
      apt-get install -y --no-install-recommends ca-certificates curl libc6-dev python3 xz-utils
      curl -fsSLo /tmp/zig.tar.xz https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
      echo "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a  /tmp/zig.tar.xz" | sha256sum -c -
      mkdir -p /tmp/zig
      tar -C /tmp/zig --strip-components=1 -xf /tmp/zig.tar.xz
      # Copy sources only; a host .zig-cache can be hundreds of GB and fills the VM disk.
      mkdir -p /build
      tar -C /work --exclude=./.zig-cache --exclude=./zig-out --exclude=./.claude -cf - . | tar -C /build -xf -
      cd /build
      # Zig 0.17 takes the global cache from the environment only.
      ZIG_GLOBAL_CACHE_DIR=/tmp/ecl-global timeout 45m /tmp/zig/zig build \
        --cache-dir /tmp/ecl-cache test-tsan < /dev/null
    '
  ```

## Specialized proof surfaces

- Treat a property that holds only in a model as evidence about the
  specification. A proof about the production implementation requires
  concurrency and reclamation acceptance tests against the real publisher,
  views and cursors, mutation path, and release domain, through public or
  production-connected interfaces.
- For snapshot reclamation, run real readers that repeatedly acquire
  production views, resolve words through them, and release them, while real
  writers publish and the same release domain reclaims. Assert that observable
  values stay stable. After delayed readers release their views and
  retirement finishes, also assert that memory is bounded independently of
  the number of updates. Run that path under TSan, and keep a delayed-reader
  property test with a counting allocator that covers directory histories,
  repeated imports, and publication of distinct modules.
- While you execute an active gameplan, keep its proof traceability exact.
  Every `testMap` row identifies exactly one existing test in its declared
  file, exactly one patch entry that introduces the test, and exactly one that
  implements it. Reject duplicate, stale, missing, or mismatched entries. A
  gameplan remains a planning input, and it creates no requirement to add or
  maintain a repository artifact.
- Exercise every operation of an opaque public capability through its real
  factory, registration, or runtime path, so that Zig analyzes method bodies
  that are reached lazily. A type declaration that compiles without any caller
  does not prove that its public surface works.
- Keep claims about line-editor coverage consistent with the boundary that
  the tests actually exercise. Fuzz the production edit buffer and the
  viewport projection, and query Session completion before the first fiber
  exists. Use the real Debug and ReleaseSafe artifacts under a PTY to test
  redraw, preservation of the raw-mode queue, end-of-file and error handling,
  history, and terminal restoration, because an in-process model cannot prove
  the behavior of compiler code generation or of kernel termios.
