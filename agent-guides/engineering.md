# Engineering Boundaries

Read this guide when designing or reviewing an implementation boundary. The
short rules in [`AGENTS.md`](../AGENTS.md) always apply as well.

- Put each cross-cutting rule at the boundary that owns it, so that callers do
  not repeat it. For example, escaping belongs to the sink that writes to the
  terminal, lexical state belongs to the tokenizer that parses source, and the
  cursor/scalar invariant belongs to the single splice that changes bytes. This
  matters because a policy attached to one producer will be missing from the
  next producer, and a postcondition restated in ten operations will be
  forgotten by one of them.
- Enforce a repository rule in the type system first, then in the audit, and
  nowhere else. A source denylist that lists one forbidden identifier is the
  weakest form of enforcement. Instead, pass a capability whose surface lacks
  the operation. Reserve audit checks for what the compiler cannot check, and
  make each check fail closed: first parse the input strictly into a typed
  value. This is necessary because a check that skips the fields it cannot
  read reports success on exactly the inputs it failed to inspect.
- A `pub` struct with a private field type is not encapsulated, because Zig's
  inferred struct literals let external code construct it field by field. Use
  an opaque handle when a representation must come only from its factory.
- A container that returns a slice of its storage and can also grow that
  storage must copy every mutation argument into storage it owns before it
  writes, because a caller may legitimately pass a slice of that same storage
  back in. Put that copying in one shared storage type rather than in each
  container, and fuzz the case where an argument aliases the container's own
  storage. This defect appeared independently in two containers before the
  shared storage type existed.
- Prefer letting the terminal report its own state over modelling that state.
  Character width is data that no in-process property can validate, so keep it
  out of any path where a wrong width breaks correctness rather than
  appearance.
- Declare every `extern "c"` function with the same variadic shape as its C
  prototype. On AArch64, a non-variadic declaration of a variadic function such
  as `ioctl` passes arguments in registers that the callee never reads, and
  this silently corrupts unrelated memory. Prefer the existing `std.c`
  declaration over a local `extern` block.
