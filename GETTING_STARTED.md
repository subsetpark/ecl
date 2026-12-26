# Introduction

ECL is a programming language that combines the behaviour of the concatenative
language family—stack-oriented value semantics, reverse Polish notation, and
manipulation of program quotations—with the pervasive/conforming operations and
idiom-recognition optimization of the array language family.

The `ecl` interpreter is written in Zig, and has a very simple execution model,
directly interpreting ECL source code as a series of operations on a stack
machine. Despite the very simple structure of its interpreter, ECL has
first-class module and package systems built in for code organization,
distribution, and encapsulation, and optimized typed kernels for array
operations.

# Getting ECL

ECL is hosted at <https://github.com/subsetpark/ecl>. It currently doesn't
provide prebuilt binaries. It's written in Zig; to install it clone the repo
and issue a command like

`zig build --release=fast --prefix ~/.local`

Which will compile the interpreter and copy it into `~/.local/bin`. This
directory is in most users' `PATH`.

To enter the ECL repl, run `ecl`:

```
⊕ ecl
ecl>
```

The REPL will display the current contents of the stack before the prompt.

```ECL
ecl> 10 range (+)
[0 1 2 3 4 5 6 7 8 9] (+)
ecl> fold1
45
ecl>
```

# Concepts

ECL is a dynamic, interpreted language. This means that values have types, but
variables don't; and that code is executed directly by the `ecl` interpreter,
rather than being compiled directly into machine code or into some lower-level
representation.

There are 6 core value types capable of being constructed directly from program
text: 

- int: `1`, `100`, `1_000_000`
- float: `1.0`, `1e10`, `inf`
- symbol: `a`, `hello-world`
- char: `\a`, `\1`, `\u{1000}`
- list: `[1 2 3]`, `(2 4 6)`, `"hello world"`
- dict: `{hello "world"}`

A couple things can be inferred from the above: 

- There is no separate boolean type; the ints `0` and `1` are used for
  _false_ and _true_.
- There is no separate string type; strings are lists of chars. 
- On the other hand, there *is* a char type separate from int: this is
  because ECL strings are utf-8 native and thus strings are lists of
  codepoints---not just numbers.
- Lists can be constructed with either `[]` or `()`; their respective internal
  representations are identical. When printing lists, ECL uses `[]`
  for lists of numbers and `()` for all other lists, but this is just a
    display convention.

All values in ECL are immutable. An expression like `[1] 1 +` will place two
values on the stack, then call an operator which consumes them both and
places the value `[2]` onto the stack; it won't mutate the `[1]`.

dicts are the core associative data structure. They map _keys_ to _values_;
in ECL every value is hashable and thus can be the key of a dict. 

lists are the other core composite data structure. They are ordered
collections of values; like with dicts, a list may contain any value.
lists are not typed and may be heterogeneous (though the representation and
manipulation of a homogeneous list is more efficient than that of a list
that mixes multiple element types). As we've seen, strings are a special type
of list; a list of chars is automatically displayed as a readable string:

```ECL
"hello world"
ecl> 1 100 put
(\h 100 \l \l \o \space \w \o \r \l \d)
```

## Symbols and Quotations

A symbol is an atomic value that acts as a unique identifier. Words in ECL
are invoked by pushing their symbols. In the sample below, after pushing 3 and
5, we push the symbol `swap` onto the stack, which resolves its binding and
invokes the word that swaps the top two elements. Later we push the symbol `+`
to perform addition via the same process.

```ECL
ecl> 3 5 swap 1 +
5 4
```

Because symbols are automatically resolved and executed when they're pushed
onto the stack, we have to *quote* a symbol with `` ` `` if we want the symbol
itself to remain on the stack.

```ECL
ecl> `mockingbird
mockingbird
ecl> type
symbol
```

`type` indicates that the type of `mockingbird` is indeed a symbol. The value
that `type` leaves on the stack, `symbol`, is itself a symbol.

We use quoted symbols to provide the identifiers for binding variables:

```ECL
ecl> 10 `my-constant set
ecl> my-constant
10
```

A word which is not bound in the current environment results in an error:

```ECL
ecl> hotdogs
{kind undefined-word 
 msg "undefined word `hotdogs`" 
 word hotdogs 
 trace (`hotdogs) 
 data {name hotdogs 
       scope session 
       source "<repl>" 
       line 1 
       col 1}}
```

This is why we needed to say `` `my-constant `` (note the `'`) when defining a new
word; simply invoking the word directly would have caused the interpreter to
try to look it up.

Programs in ECL are themselves represented by lists of symbols and literals.
Pushing a list of this kind---known as a *quotation*---places it on the stack
like any other inert value:

```ECL
ecl> 4 (1 +)
4 (1 +)
```

We can then apply that sequence simply by "unwrapping" it, which will put its
elements onto the stack (evaluating them), in order:

```ECL
4 (1 +)
ecl> apply
5
```

Thus the equivalent in ECL to _defining a function_ is to bind a new word to a
quotation; and the equivalent to _calling a function_ is to push that quotation
onto the stack and then unwrap it. Because this is such a common operation,
the binding word `def` will create a binding which automatically unwraps the
quotation it binds when invoked:

```ECL
ecl> (1 +) `inc def
ecl> 4 inc
5
```

## Arrays

There is no standalone _array_ or _matrix_ type. As we've seen, homogeneous
lists of numbers aren't represented with a special type; nor are
multidimensional arrays---they're also just lists of lists:

```ECL
ecl> 10 range [3 3] reshape
([0 1 2]
 [3 4 5]
 [6 7 8])
```

Nevertheless, the core operators in ECL _pervade_ into lists in predictable
ways:

```ECL
ecl> inc
([1 2 3]
 [4 5 6]
 [7 8 9])
```

They also _conform_ given compatible operand shapes. Here the three elements of
the 1-dimensional list map cleanly to the three rows of the 2-dimensional
matrix:

```ECL
ecl> [1 2 3] *
([1 2 3]
 [8 10 12]
 [21 24 27])
```

The automatic application of many words over lists as well as scalars allows
for greater efficiency in syntax and execution, and idiomatic ECL style often
involves modeling a program as a series of whole-array operations, rather
than iterating over values one-by-one.

## Units and Errors

A _unit_ is the basic boundary for execution and error propagation. At the most
basic level, a unit acts like a transaction, protecting the state of the stack
in case an operation inside of it raises an error. The simplest way to observe
unit behaviour is through the REPL, where every line forms a unit: 

```ECL
ecl> 4 5
4 5
ecl> 6 7 0 div
{kind domain 
 msg "kernel arithmetic is outside its domain" 
 word div 
 trace (`div) 
 data {source "<repl>" 
       line 1 
       col 7 
       sites ({source "<repl>" line 1 col 7})}}
ecl>
4 5
ecl>
```

Here we place `4 5` on the stack; we then place `6` on the stack, and in the
same line try dividing `7` by `0`---a domain error. Each input line to
the REPL constructs a new unit, so the failed computation of the second input
can be handled in isolation from the prior state. The error boundary
around the line entry preserves the elements `4 5`, while `6`---which was not
consumed by the division-by-zero---is rolled back. It's worth highlighting that
in the REPL, while the transaction error is displayed to the user, it's not
left on the stack.

In a running program, there's no natural analog to a "REPL line"; instead we
use words that construct units and execute them in isolation, and return the
value to the calling stack. The simplest way to construct a unit is with
`@attempt`:

```ECL
ecl> (7 0 div) @attempt
{
  err {
    kind domain
    msg "kernel arithmetic is outside its domain"
    word div
    trace (`div)
    data {
      source "<repl>"
      line 1
      col 6
      sites ({source "<repl>" line 1 col 6})
    }
  }
}
ecl> type
`dict
```

This is the simplest form of error-handling in ECL: `@attempt` evaluates its
quotation in an isolated unit and then returns a **result** dictionary, which
contains either the final result of the computation, or the first error that
was raised.

We note two differences from the REPL case: first, the resulting error is left
on the stack (we consume it by pushing `type`). Second, the unit is isolated
from the stack below it, so any values it needs from the current stack must be
built into its quotation.[^repl] In the slightly artificial example above, the
attempted program is entirely isolated from the surrounding environment. A
slightly more realistic example pushes `7` to the left side of its quotation
with `cons`, and then attempts that quotation:

```ECL
7
ecl> (0 div) cons @attempt
{
  err {
    kind domain
    msg "kernel arithmetic is outside its domain"
    word div
    trace (`div)
    data {
      source "<repl>"
      line 1
      col 6
      sites ({source "<repl>" line 1 col 6})
    }
  }
}
```

[^repl]: The REPL is a slightly special case: because repl execution is
    strictly sequential, each execution unit can deterministically start on
    the contents of the session stack.

All unit constructors are marked with a `@`.

## Modules

ECL's modules are immutable code images that contain an enclosed set of
bindings. `<module body> <name> @defm` evaluates the body in the context of a
fresh image and then registers it globally under that name. Any bindings in
that module are then available namespaced under the name.

Modules are ECL's core primitive for encapsulation, distribution, and
application structure. There's no special syntax for module construction;
module image bodies are quotations, and @defm (as its name suggests) is a unit
constructor. Here we construct a module with one private constant and two
public words:

```ECL
ecl> ( 10        `scale      setp
..     (scale *) `scale-up   def
..     (scale /) `scale-down def ) `scaling @defm
ecl> 5 scaling.scale-up
50
ecl> 5 scaling.scale-down
50 0.5
ecl> scaling.scale
{kind undefined-word 
 msg "undefined word `scaling.scale`" 
 word scaling.scale 
 trace (`scaling.scale) 
 data {name scaling.scale 
       scope qualified 
       source "<repl>" 
       line 1 
       col 1}}
```

The word @defm performs two actions: 

- It constructs a module by evaluating its quotation. The resulting bindings
  are local to that module. Public bindings are then available from outside the
  module, whereas private ones are only accessible from within it.
- It registers the module under the name provided. At that point the module's
  public bindings are available globally, namespaced under the registration
  name.

## Concurrency

The **task** is the concurrency primitive. The unit constructor `@spawn` executes
its quotation and immediately hands back a `` `task `` value, which can be
evaluated with `task.await`:

```ECL
ecl> (1 2 /) @spawn
<task:7>
ecl> task.await
{ok [0.5]}
ecl>
```

We see that the result of `task.await` is also a result dictionary.

### Message-Passing

Inter-task communication is accomplished via message-passing. Calling
`task.address` on any task handle will return its *address*, and calling
`task.send` on an address will push a message to the *mailbox* at that address. 

Conversely, calling `task.receive` inside of a task will pop a message from the
mailbox. 

Here's a trivial example:

```ECL
ecl> (task.receive wrap "Got {} in mailbox." str.format io.print) @spawn
<task:12>
ecl> task.address 100 task.send
ecl> Got 100 in mailbox.

ecl>
```

Thus we have the scaffolding for communication between long-lived processes.

## Combinators

ECL provides a robust inventory of so-called **combinators**---words which take
one or more quotation and apply them to the stack in predetermined patterns.
That is, combinators don't perform business logic themselves, but provide
access to _shapes_ of business logic that are likely to recur often.

This is both tremendously powerful and necessary. Powerful because once you
learn to recognise them, you'll see these shapes everywhere; necessary because
their alternative is arguably the most unpleasant part of programming in a
concatenative language: a lot of stack-shuffling words, like `dup`, `swap`,
`nip`, and friends. Here's a relatively benign example---taking the arithmetic
mean of a list of numbers:

```ECL
[2 10 20]
ecl> dup sum swap len /
10.666666666666666
```

Two of the five words are dedicated to stack-shuffling: `dup` replicates the
top value on the stack, and after taking the `sum` of that value, `swap` flips
the sum with the other copy of the original list so that we can take its `len`.
At that point, the sum and the length are on the top of the stack in the right
order, so we can push `/` to divide. An alternative, combinatory approach is
this:

```ECL
[2 10 20]
ecl> (sum) (len) bi /
10.666666666666666
```

`bi` has semantics equivalent to `dup f swap g`, but abstracts over the stack
operations and lets the programmer think more directly: "apply two quotations
to the same value", without having to reason about stack state.

## Locals

Here's a third way to write the same program:

```ECL
[2 10 20]
ecl> (|l| l sum l len /) apply
10.666666666666666
```

In this case we have applied a quotation that begins with the form
`|x [y ...]|`. These introduce **local bindings**, which are then mentionable
within the body of the quotation. In the example we bind the list to `l` and
then invoke it twice in the quotation. The locals syntax is translated by the
reader, and stored as ordinary words:

```ECL
ecl> (|l| l sum l len /)
(1 _ll 0 _gl sum 0 _gl len / 1 _dl)
```

The words `_ll`, `_gl`, and `_dl` form a small system for consuming elements on
the top of the stack and binding them to words inside of the current quotation.
As can be seen in the quoted program, bound locals can then be pushed to the
stack wherever they're needed, once again saving the programmer from having to
mentally model stack operations whenever a value needs to be either reused or
deferred until later in a quotation.

### Locals Slots

There is a shorthand for binding stack values to names when the actual names
are less important. The words `.x`, `.y`, `.z` bind the top up-to-three values
without having to be explicitly introduced, giving one more way to express the
same program.

```ECL
ecl> [2 10 20] (.x sum .x len /) apply
10.666666666666666
```

# How to Manage State

Every value in an ECL program is immutable. The ECL equivalent to mutating some
value is to pop it from the stack and push an updated version to the stack in
its place.

Thus, the unit of state in ECL is the unit of concurrency: the *task*, each one
of which has its own stack.

The `agent` module provides utility words, built on top of `task.receive`
and `task.send`, for defining stateful tasks that can communicate via
message-passing. A trivial example: 

```ecl
ecl> (
..    (0 agent.start) `init def
..    ((1 +) agent.send) `inc def
..    ((dup) agent.call) `get def
.. ) `counter @defm
ecl> counter.init `c set
ecl> c counter.inc
ecl> c counter.inc
ecl> c counter.get
2
```

We define a module `counter` which exposes a few words for starting and
communicating with a stateful counter task.

- `init` calls `agent.start` with an initial state, which will push the
  resulting address on the stack;
- `inc` expects an address on the stack and applies `agent.send` with a quotation
  to be applied to the current state;
- `get` expects an address on the stack and applies `agent.call` with a
  quotation. While `agent.send` simply applies the quotation inside the task,
  `agent.call` applies the quotation and then sends back the top value on the
  task stack.

At that point, creating a persistent stateful object is just a matter of
initiating the counter and then assigning the resulting address to a name.

We can then interact with the counter by applying `counter` words to its
address. `inc` mutates the state in the task stack; `get` returns a value to
the caller.
