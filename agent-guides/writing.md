# Technical Writing

Read this guide before writing or changing a code comment, a doc comment, an
ECL docstring, or a design document. It applies to every language in the
repository. The short rules in [`AGENTS.md`](../AGENTS.md) always apply as
well.

## The standard

Write explicit, concrete, unambiguous prose that is plain and clear. Remove
what is unnecessary, but do not compress a sentence just because the shorter
version is still grammatical. Write complete sentences. A reader who does not
already know the code must be able to follow the text.

- Give every sentence and clause an explicit subject, and keep the subject
  consistent across related sentences. Do not let "it", "each", "the
  former", or an omitted subject refer across a sentence boundary when more
  than one noun could be meant.
- State logical connections in words: "because", "so", "therefore",
  "unless", "after". Do not let a comma or a semicolon carry a causal link.
- Make the function of every sentence obvious. When a sentence justifies,
  explains, qualifies, or gives an example of the sentence before it, mark
  that with a connective or an adverb: "because", "for example", "however",
  "as a result", "this means that".
- Describe a process or an algorithm sequentially, in the order that data
  or control moves through the system. Use a numbered list, or adverbs and
  connectives such as "first", "second", "then", and "next".
- Use the most common and conventional term for a concept, and use the same
  term every time. A conventional technical concept keeps its technical name:
  write "write-ahead log", "reference count", "compare-and-swap". An ordinary
  action takes the plain word: write "use", not "utilize".
- Do not use a metaphor or an overloaded verb such as "answer", "offer",
  "mint", "borrow", "own up to", or "carry" when a conventional verb exists:
  returns, stores, creates, holds a pointer to, does not free, contains.
- Do not use "see" or "observe" for what a component does, because those
  verbs blur which actor performs which operation. Write the operation:
  "the rotation loads the reader count and finds it nonzero".
- Do not write "is" when you mean "returns" or "raises". Write "`get`
  returns null for a missing key", not "a missing key is null".
- Do not use "name" as a verb. Use refer to, denote, declare, or identify.
- Introduce each key noun where the text first needs it, or use a term from
  the glossary. Do not refer to an event by a noun phrase that the reader
  has not seen defined, such as "a rotation" or "the critical section that
  supersedes a directory". Name the function or field, or describe what
  happens in one plain clause.
- Avoid unnecessary adjectives and deeply nested clauses.

[`GETTING_STARTED.md`](../GETTING_STARTED.md) is the model for the voice. It
defines a term in the sentence that introduces it ("This means that values
have types, but variables don't"), gives the reason with "because", and
shows a concrete example and walks through what happens: "An expression like
`[1] 1 +` will place two values on the stack, then call an operator which
consumes them both and places the value `[2]` onto the stack." Follow the same
habits in comments and design documents. When an example would make a rule
clearer than another sentence would, give the example.

## Project terms

Some concepts belong to this interpreter and have no conventional name, such
as turn, place, root, image, activation, and retirement. Such a term may be
used only if the "Terms" section of
[`design/INTERPRETER.md`](../design/INTERPRETER.md) defines it, and it must
always carry that meaning. When you need a new project term, add it to the
glossary in the same change. When a term in the glossary has a synonym in
the code or the prose, use the glossary's term.

An identifier is not a definition. If a function is called `retire`, a
comment may say "retires" only because the glossary defines retirement.

## Code comments

Doc comments use fixed forms, so that every sentence has a subject:

- A function's doc comment starts with a verb in the third person:
  "Returns…", "Stores…", "Checks…", "Creates…".
- A function that returns a boolean starts with "Whether…".
- A field, a constant, or a type is described by a noun phrase: "The id
  that the next new cell receives."
- State preconditions as requirements: "`raw` must have been issued by this
  table." State ownership on success and on failure.

Inline comments explain why the code does something, or what invariant it
relies on. Do not restate what a well-named line of code already says.

A comment that argues for an invariant, such as a memory-ordering argument,
a lifetime argument, or a proof that work is bounded, uses labelled parts:

1. What the structure holds.
2. Who writes it and who reads it, and under which lock or phase.
3. Why the invariant holds, with the relevant operations as a numbered
   sequence, followed by the case analysis.

`CellContent` in [`src/env.zig`](../src/env.zig) is the worked example.

Implementation narrative belongs in code comments. Do not refer to
milestones, issue numbers, or the history of a change in a comment; describe
the code as it is.

## ECL docstrings

A word's docstring is what `doc` prints and what
[`design/STDLIB.md`](../design/STDLIB.md) renders. It describes what a
program observes: the stack effect, the shapes accepted, the results, the
limits, and the failures. It does not describe the implementation. The rules
above apply, with one change: prefer the language's own vocabulary (the
words used in [`design/SPEC.md`](../design/SPEC.md)) over interpreter terms.

## Design documents

Each design document keeps one altitude. `design/SPEC.md` states observable
contracts. `design/STDLIB.md` states what a program observes of a word.
`design/INTERPRETER.md` states invariants and the representation that
carries them. Write a change at the level of the surrounding section, and do
not transcribe every mechanism, name, or status code. `SPEC.md` and
`STDLIB.md` are generated: edit `design/SPEC.src.md` and the sources that
`zig build stdlib` reads.

## Length

Plain prose is longer than compressed prose, and that is acceptable. Line
budgets for a component count code, not comments.
