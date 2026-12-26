{:title "The ECL standard library"
 :slug "stdlib"
 :prefix ["docs"]}

%%%

## Prelude and core

### \*
`( x y -- z )` — Evaluate `x` * `y`.

#### Examples

```ecl
3 4 *
# => 12
[1 2 3] 10 *
# => [10 20 30]
```

### \*%
`( x y -- z )` — Multiply integers modulo 2^64 in two's complement, wrapping where `*` raises `` `overflow ``.

#### Examples

```ecl
4294967295 4294967295 *%
# => -8589934591
1103515245 4198498305 *% 12345 +% 4294967295 band
# => 1325825702
```

### \*file\*
`( -- string )` — Return the source name attached to the currently executing reader-authored occurrence.

#### Examples

Inside a source file, `*file*` returns that file's path; in `-e` evaluation it
returns `"<command>"`:

```ecl
*file*
# => "<command>"
```

### \*module\*
`( -- module-name )` — Return the name of the module whose code is running.

#### Examples

```ecl
((*module*) `name def) `ex @defm
ex.name
# => ex
```

### +
`( x y -- z )` — Evaluate `x` + `y`.

#### Examples

```ecl
1 2 +
# => 3
```

### +%
`( x y -- z )` — Add integers modulo 2^64 in two's complement, wrapping where `+` raises `` `overflow ``.

#### Examples

```ecl
9223372036854775807 1 +%
# => -9223372036854775808
```

### -
`( x y -- z )` — Evaluate `x` - `y`.

#### Examples

```ecl
10 3 -
# => 7
[5 6 7] 1 -
# => [4 5 6]
```

### -%
`( x y -- z )` — Subtract integers modulo 2^64 in two's complement, wrapping where `-` raises `` `overflow ``.

#### Examples

```ecl
-9223372036854775808 1 -%
# => 9223372036854775807
```

### /
`( x y -- z )` — Evaluate `x` / `y`. Any nonzero number / 0 is signed inf; 0 / 0 is `` `domain ``

#### Examples

```ecl
7 2 /
# => 3.5
1 0 /
# => inf
```

### <
`( x y -- bool )` — Evaluate `x` < `y`.

#### Examples

```ecl
2 3 <
# => 1
[1 3 5] 3 <
# => [1 0 0]
```

### <=
`( x y -- bool )` — Evaluate `x` <= `y`.

#### Examples

```ecl
3 3 <=
# => 1
[1 3 5] 3 <=
# => [1 1 0]
```

### =
`( x y -- bool )` — Pervasively evaluate `x` = `y`.

#### Examples

```ecl
3 3 =
# => 1
[1 2 3] [1 9 3] =
# => [1 0 1]
```

### >
`( x y -- bool )` — Evaluate `x` > `y`.

#### Examples

```ecl
5 3 >
# => 1
[1 3 5] 3 >
# => [0 0 1]
```

### >=
`( x y -- bool )` — Evaluate `x` >= `y`.

#### Examples

```ecl
3 3 >=
# => 1
[1 3 5] 3 >=
# => [0 1 1]
```

### @attempt
`( quotation -- result )` — Run the quotation as a new unit on an empty, isolated stack. It will push a result object, containing either `ok <values>` with the successful stack values as a list, or `{err <error dict>}`.

#### Examples

```ecl
(1 2 3 +) @attempt
# => {ok [1 5]}
```

```ecl
(7 0 div) @attempt
# => {
#   err {
#     kind domain
#     msg "kernel arithmetic is outside its domain"
#     word div
#     trace (`div)
#     data {
#       source "<repl>"
#       line 1
#       col 6
#       sites ({source "<repl>" line 1 col 6})
#     }
#   }
# }
```

### @defm
`( body module-name -- )` — Construct a module image and register it under `module-name`. The body is run in a new unit.

#### Examples

```ecl
((2 *) `double def) `math @defm
21 math.double
# => 42
```

### @give
`( ports quotation -- task )` — Create a new task and evaluate `quotation`. The task's stack will be seeded with the contents of `ports`. Every port in `ports` additionally has its ownership transferred to the new task; the port's lifetime is determined by the lifetime of the task that owns it.

#### Examples

```ecl
{address "127.0.0.1" port 0} net.listen
wrap (net.local-address `port at 0 >) @give task.await
# => {ok [1]}
```

### @load
`( path -- )` — Evaluate the source file at `path`. The file is run in a new unit.

#### Examples

Evaluate another source file in its own unit:

```ecl
"helpers.ecl" @load
```

### @spawn
`( quotation -- task )` — Create a new task and evaluate `quotation`.

#### Examples

```ecl
(40 2 +) @spawn task.await
# => {ok [42]}
```

### @test
`( descriptor -- result )` — When in a test session, execute the test described by `descriptor` in a new unit. Returns `{ok (values)}` or `{err error}`.

#### Examples

Inside a test session (such as `ecl test`), `@test` runs a descriptor from
`tests` and returns a result dictionary:

```ecl
tests first @test
# => {ok []}
```

### above
`( ... (q: ... -- ...) -- ... )` — Evaluate `q`, then restore the values it consumed above its results, in their original order.

#### Examples

```ecl
3 4 (+) above
# => 7 3 4
```

### abs
`( x -- y )` — Evaluate the absolute value of `x`.

#### Examples

```ecl
[-3 0 4] abs
# => [3 0 4]
```

### all?
`( list (p: a -- bool) -- bool )` — Return 1 when `p` returns 1 for every element of `list`; otherwise return 0.

#### Examples

```ecl
[2 4 6] (2 mod 0 =) all?
# => 1
```

### and
`( x y -- bool )` — Evaluate boolean `x` and `y`.

#### Examples

```ecl
1 0 and
# => 0
[1 1 0] [1 0 1] and
# => [1 0 0]
```

### any?
`( list (p: a -- bool) -- bool )` — Return 1 when `p` returns 1 for at least one element of `list`; otherwise return 0.

#### Examples

```ecl
[1 3 4] (2 mod 0 =) any?
# => 1
[1 3 5] (2 mod 0 =) any?
# => 0
```

### apply
`( quotation -- ... )` — Run `quotation` on the current stack.

#### Examples

```ecl
3 4 (+) apply
# => 7
```

### args
`( -- arguments )` — The process arguments following the script or source, as a list of strings.

#### Examples

When invoked as `ecl script.ecl alpha beta`, `args` returns the trailing
arguments as a list of strings:

```ecl
args
# => ("alpha" "beta")
```

### assert
`( bool error -- )` — Raise `error` unless `bool` is 1.

#### Examples

```ecl
1 `domain error.new assert
(0 `domain error.new assert) @attempt `err at `kind at
# => domain
```

### at
`( collection key -- value )` — Index a list or look up a dict key. A list pervades over the selector; a dict takes it as one whole key.

#### Examples

```ecl
[10 20 30] [2 0] at
# => [30 10]
```

### at-path
`( ds path -- x )` — Follow `path` through `ds` via `at`; an empty path returns `ds` unchanged.

#### Examples

```ecl
{a [10 20 30]} [a 1] at-path
# => 20
{a 1} [] at-path
# => {a 1}
```

### atan2
`( y x -- z )` — Two-argument arctangent.

#### Examples

```ecl
0 1 atan2
# => 0.0
1 1 atan2
# => 0.7853981633974483
```

### band
`( x y -- z )` — Bitwise and.

#### Examples

```ecl
12 10 band
# => 8
```

### below
`( ... (q: ... -- ...) -- ... )` — Evaluate `q`, then restore the values it consumed below its results, in their original order.

#### Examples

```ecl
3 4 (+) below
# => 3 4 7
```

### bi
`( ... p q -- ... )` — Apply `p` and `q` to the same view of the stack. Push `p`'s results, followed by `q`'s results.

#### Examples

```ecl
[1 2 3 4] (sum) (len) bi /
# => 2.5
```

### bnot
`( x -- y )` — Bitwise not.

#### Examples

```ecl
0 bnot
# => -1
5 bnot
# => -6
```

### bor
`( x y -- z )` — Bitwise or.

#### Examples

```ecl
12 10 bor
# => 14
```

### both
`( x y q -- ... )` — Apply `q` to `x` and `y`.

#### Examples

```ecl
3 4 (dup *) both
# => 9 16
```

### bracket
`( ... p q -- ... )` — Apply `q` to the inputs it takes from the top of the stack and `p` to the inputs it takes from what remains. Push `p`'s results, followed by `q`'s results, in place of everything they consumed.

#### Examples

```ecl
3 10 (1 +) (2 *) bracket
# => 4 20
```

### branch
`( bool then else -- ... )` — Consume `bool`. Evaluate `then` when it is 1, and `else` when it is 0.

#### Examples

```ecl
5 3 > ("over") ("under") branch
# => "over"
```

### bsl
`( x count -- y )` — Shift the bit pattern left by `count` places, truncating bits shifted off the top.

#### Examples

```ecl
1 4 bsl
# => 16
```

### bsr
`( x count -- y )` — Shift the bit pattern right by `count` places, filling zeros from the top.

#### Examples

```ecl
16 2 bsr
# => 4
-1 60 bsr
# => 15
```

### bxor
`( x y -- z )` — Bitwise exclusive or.

#### Examples

```ecl
12 10 bxor
# => 6
```

### bytes
`( value -- bytes )` — Encode a UTF-8 string as a byte list: an integer list whose elements are 0 through 255.

#### Examples

```ecl
"hé" bytes
# => [104 195 169]
```

### bytes?
`( value -- bool )` — Return 1 when the value is a byte list, a list of integers in `0...255` such as `bytes` returns and `stream.write` accepts as one piece, and 0 for anything else, including a string.

#### Examples

```ecl
"hi" bytes bytes?
# => 1
"hi" bytes?
# => 0
```

### cat
`( left right -- list )` — Concatenate `left` and `right`.

#### Examples

```ecl
[1 2] [3 4] cat
# => [1 2 3 4]
"ec" "l" cat
# => "ecl"
```

### ceil
`( x -- integer )` — Round up to the nearest integer.

#### Examples

```ecl
[-1.2 1.2 2.0] ceil
# => [-1 2 2]
```

### char
`( value -- chars )` — Return a char unchanged, or the char with an int's codepoint. A string is returned unchanged, and a list of chars or codepoints becomes the string of those chars. An int or list element outside the Unicode scalar range is `domain`. Unlike `chars`, integers are codepoints, not UTF-8 bytes.

#### Examples

```ecl
955 char
# => \λ
```

### chars
`( value -- string )` — Return a value's text content as a string.

#### Examples

```ecl
`foo chars [104 195 169] chars
# => "foo" "hé"
```

### clamp
`( value lower upper -- bounded )` — Constrain `value` to the inclusive interval between `lower` and `upper`.

#### Examples

```ecl
[-5 5 15] 0 10 clamp
# => [0 5 10]
```

### cleave
`( ... quotations -- ... )` — Apply each quotation in `quotations` to the same view of the stack. Push each quotation's results to the stack in order.

#### Examples

```ecl
[2 4 6] [(first) (last) (len)] cleave
# => 2 6 3
```

### cmp
`( left right -- ordering )` — Return -1 if `left` < `right`, 0 if `left` = `right`, and 1 if `left` > `right`.

#### Examples

```ecl
[1 2] [1 3] cmp [["b" 1]] [["a" 2]] cmp [1] [1 0] cmp
# => -1 1 -1
```

### collect
`( quotation -- list )` — Run `quotation` on an empty stack and return the results as a list.

#### Examples

```ecl
9 (1 2 3 +) collect
# => 9 [1 5]
```

### cond
`( clauses -- ... )` — Evaluate the first action in `clauses` whose predicate is true.

`clauses` consists of an odd number of quotations; every odd quotation (except the last) is a predicate, and is directly followed by its associated action. If no predicate evaluates to true, then evaluate the last quotation (`else`). Each quotation runs against the same view of the stack.

#### Examples

```ecl
10 20 [(pop 10 =) (pop pop 111) (pop pop 222)] cond
# => 111
```

### cons
`( value list -- result )` — Prepend `value` to the left end of `list`.

#### Examples

```ecl
4 3 (+) cons apply
# => 7
```

```ecl
`w (dup) cons apply
# => w w
```

### cos
`( x -- y )` — Evaluate the cosine of `x`.

#### Examples

```ecl
0 cos
# => 1.0
```

### cut
`( list indices -- pieces )` — Split `list` into sublists starting at every element of `indices`.

#### Examples

```ecl
[0 1 2 3 4 5 6] [0 2 5] cut
# => ([0 1] [2 3 4] [5 6])
"hello world" [6] cut
# => ("world")
```

### def
`( ... body name -- )` — Bind `name` to `body` in the current namespace. Optionally, consume an annotation quotation below the body as binding metadata.

#### Examples

```ecl
(dup *) `sq def
5 sq
# => 25
```

### defp
`( ... body name -- )` — Bind `name` to `body` in the current namespace. This is only valid in a module body, and prevents the binding from being accessed outside of the module image. Optionally, consume an annotation quotation below the body as binding metadata.

#### Examples

```ecl
((1 +) `inc defp (inc 2 *) `f def) `m @defm
4 m.f
# => 10
```

### del
`( collection selector -- collection )` — Remove the element at `selector` inside of `collection`. When `collection` is a list, selector behaviour is pervasive; when `collection` is a dict, `selector` is treated as a whole-value key.

#### Examples

```ecl
[10 20 30 40] [1 3] del
# => [10 30]
{a 1 b 2} `a del
# => {b 2}
```

### dip
`( x (q: ... -- ...) -- ... x )` — Run a quotation beneath a protected top stack value: evaluate `q` with `x` removed, then push `x` on top of its results.

#### Examples

```ecl
2 3 (10 *) dip
# => 20 3
```

### dip-n
`( ... (q: ... -- ...) n -- ... )` — Run a quotation beneath the top `n` stack values: evaluate `q` with them removed, then push them back in their original order after its results.

#### Examples

```ecl
1 2 3 (10 *) 2 dip-n
# => 10 2 3
```

### dip2
`( x y (q: ... -- ...) -- ... x y )` — Run `q` beneath `x y`, then push `x y` back in their original order after its results.

#### Examples

```ecl
1 2 3 (10 *) dip2
# => 10 2 3
```

### distinct
`( list -- list )` — Return a list with the first occurrence of each distinct element of `list`, in order.

#### Examples

```ecl
[3 1 3 2 1] distinct
# => [3 1 2]
```

### div
`( x y -- z )` — Evaluate `x` / `y`, with a floored integer result.

#### Examples

```ecl
7 2 div
# => 3
-7 2 div
# => -4
```

### doc
`( name -- string )` — Return the canonical documentation string of `name`.

#### Examples

```ecl
`dup doc
# => "Duplicate the top stack value."
```

### drop
`( list count -- result )` — Remove the first `count` elements of `list`, or the last `count` if `count` is negative.

#### Examples

```ecl
[1 2 3 4] 2 drop
# => [3 4]
[1 2 3 4] -1 drop
# => [1 2 3]
```

### dup
`( x -- x x )` — Duplicate the top stack value.

#### Examples

```ecl
5 dup
# => 5 5
```

### dup2
`( x y -- x y x y )` — Copy the top two stack values onto the top, preserving their order.

#### Examples

```ecl
1 2 dup2
# => 1 2 1 2
```

### each
`( collection (q: a -- b) -- collection )` — Evaluate `q` against every element in `collection`, collecting the results of each application in order in a collection of the same type. When `collection` is a dict, then `a` is a value in `collection`, and it's mapped back to the same key in the result.

#### Examples

```ecl
[1 2 3] (dup *) each
# => [1 4 9]

{a 1 b 2} (1 +) each
# => {a 2 b 3}
```

### each-prior
`( list seed (q: prior current -- result) -- list )` — Apply `q` to each successive pair of elements in `list`, using `seed` as the predecessor of the first element.

#### Examples

```ecl
[12 13 11] 10 (-) each-prior
# => [-2 -1 2]
```

### effect
`( name -- annotation )` — Return the stack effect of `name`, or `()`.

#### Examples

```ecl
`+ effect
# => (x y -- z)
```

### empty?
`( list -- bool )` — Return 1 when `list` has no elements and 0 otherwise.

#### Examples

```ecl
[] empty?
# => 1
[1] empty?
# => 0
```

### execute
`( word -- ... )` — Evaluate a symbol's binding and dispatch.

#### Examples

```ecl
3 4 `+ execute
# => 7
```

### exit
`( status -- )` — Called from the root unit, cancel and quiesce all descendants, then terminate the process with the given status.

#### Examples

Terminate the process immediately with exit status 0:

```ecl
0 exit
```

### exp
`( x -- y )` — Evaluate e ^ `x`.

#### Examples

```ecl
0 exp
# => 1.0
```

### exports
`( module-name -- names )` — Return the public words of a module as a list of symbols in codepoint order.

#### Examples

```ecl
`tar exports
# => (`read `unpack)
```

### filter
`( list (p: a -- count) -- matches )` — Apply `p` to every element of `list`, retaining each element as many times as its returned int.

#### Examples

```ecl
[1 2 3 4] (2 mod 0 =) filter
# => [2 4]
```

### find
`( haystack needle -- index )` — Return the index of the first element of `haystack` for which `needle match?` returns 1, or the list length when no element matches.

#### Examples

```ecl
[10 20 30] 20 find
# => 1
[10 20 30] 99 find
# => 3
```

### first
`( list -- value )` — Return the first element of `list`.

#### Examples

```ecl
(dup swap) first
# => dup
```

### first-where
`( counts -- index )` — For each element `e` at index `i` of `counts`: return the first `i` where `e 0 >`. Return the length of `counts` otherwise.

#### Examples

```ecl
[0 0 1 0 1] first-where
# => 2
[0 0 0] first-where
# => 3
```

### flip
`( vec -- flipped )` — Transpose rectangular vector `vec` along the diagonal.

#### Examples

```ecl
(["a" "long"] ["bc" "d"]) flip
# => (("a" "bc") ("long" "d"))
["ab" "cd"] flip
# => ("ac" "bd")
```

### float
`( value -- float )` — Convert a value to a float, or parse a string representation of a float.

#### Examples

```ecl
"2.5e1" float 3 float
# => 25.0 3.0
```

### floor
`( x -- integer )` — Round down to the nearest integer.

#### Examples

```ecl
[-1.2 1.2 2.0] floor
# => [-2 1 2]
```

### fold
`( accumulator list (acc a -- acc) -- accumulator )` — Reduce left-to-right from the supplied accumulator.

#### Examples

```ecl
0 [1 2 3 4] (+) fold
# => 10
```

### fold1
`( list (acc a -- acc) -- value )` — Reduce a nonempty list left to right from its first element.

#### Examples

```ecl
[1 2 3 4] (+) fold1
# => 10
```

### for
`( ... collection (q: ... a -- ...) -- ... )` — Push each element of `collection` in order, and evaluate `q` on the stack after each push. A dict supplies its values. `q` runs on the whole stack, so the values beneath `collection` can hold running state. `for` does not check what `q` consumes or leaves.

#### Examples

```ecl
0 [1 2 3] (+) for
# => 6
```

### getenv
`( name -- value )` — Return the value of the variable `name` in the process environment.

#### Examples

```ecl
("ECL_MISSING_VAR" getenv) @attempt `err at `kind at
# => io
```

Read a variable that is set in the process environment:

```ecl
"HOME" getenv
# Leaves the value of HOME as a string.
```

### grade
`( collection -- positions )` — Return the positions of `collection` in the ascending order of their elements: indices for a list, and keys for a dict, ordered by their values. The sort is stable, so equal elements keep their original order.

#### Examples

```ecl
[3 1 2] grade
# => [1 2 0]
```

```ecl
[3 1 2] dup grade at
# => [1 2 3]
```

### grade-down
`( collection -- positions )` — Return the positions of `collection` in the descending order of their elements: indices for a list, and keys for a dict, ordered by their values. The sort is stable, so equal elements keep their original order.

#### Examples

```ecl
[1 2 1 2] grade-down
# => [1 3 0 2]
```

A dict is graded by its values and returns its keys. Here `group` maps each
char to the indices of its occurrences, `(len) each` counts them, and the
three most frequent chars come first. `c` and `a` both occur three times, so
they keep the order of their first occurrence:

```ecl
"cabacadcbe" group (len) each grade-down 3 take
# => "cab"
```

### group
`( list -- dict )` — Return a dict from each distinct element of `list` to the ascending list of indices of its occurrences. The keys are in the order of their first occurrence.

#### Examples

```ecl
[a b a] group
# => {a [0 2] b [1]}
```

### group-columns
`( columns -- groups )` — Group rows from a nonempty list of equal-length columns. Keys are whole composite lists; row indices within each group are ascending. Zero rows produces an empty dictionary. An empty column list or ragged columns raises `` `shape ``; non-list columns raise `` `type ``.

#### Examples

```ecl
[[1 2 1] ["a" "b" "a"]] group-columns
# => {(1 "a") [0 2] (2 "b") [1]}
```

### has?
`( haystack needle -- bool )` — `in?` with its operands reversed: return 1 if `haystack` contains `needle`. A list haystack pervades over `needle`; a dict haystack takes `needle` as one whole key.

#### Examples

```ecl
[1 2 3] [2 5] has?
# => [1 0]
{a 1 b 2} `a has?
# => 1
```

### helper
`( quotation -- quotation )` — Mark a quotation read from source as a helper body and return it. A word defined with a helper body reports a failure inside it at the place that called the word, as an assertion does: ``(body) helper `name def``. Every word still appears in `trace`.

#### Examples

```ecl
(0 > `domain error.new assert) helper `positive! def
`positive! see
# Prints: (0 > `domain error.new assert) helper `positive! def
```

### id
`( x -- x )` — Return the top value unchanged. Inside a measured quotation it takes the value from beneath, so `(pop id)` selects the second value.

#### Examples

```ecl
42 id
# => 42
```

### if
`( ... test then else -- ... )` — Evaluate `test` and then restore any consumed elements. If `test` pushes 1, evaluate `then`. If `test` pushes 0, evaluate `else`. The chosen quotation runs on the stack as it was before `test`, without the boolean. To choose by a boolean that is already on the stack, use `branch`.

#### Examples

```ecl
5 (0 >) (10 *) (pop 0) if
# => 50
-5 (0 >) (10 *) (pop 0) if
# => 0
```

### import
`( module-name bindings -- )` — For each value in `bindings`, create a public alias in the current namespace from <value> to <module-name>.<value>.

#### Examples

```ecl
`str (`upper) import
"hi" upper
# => "HI"
```

### importp
`( module-name q -- )` — For each value in `bindings`, create a private alias in the current namespace from <value> to <module-name>.<value>.

#### Examples

```ecl
(`str (`upper) importp (upper) `shout def) `m @defm
"hi" m.shout
# => "HI"
```

### in?
`( needle haystack -- bool )` — Return 1 if `needle` is in `haystack`. A list haystack pervades over `needle`; a dict haystack takes `needle` as one whole key.

#### Examples

```ecl
[2 5] [1 2 3] in?
# => [1 0]
```

### infra
`( list (q: ... -- ...) -- list )` — Evaluate `q` with `list`'s elements as stack, and push the resulting stack as a list.

#### Examples

```ecl
[1 2 3] (dup) infra
# => [1 2 3 3]
```

### int
`( value -- int )` — Convert a value to an int, or parse a string representation of an int.

#### Examples

```ecl
"42" int "a" first int
# => 42 97
```

### intern
`( value -- symbol )` — Given a string, return the symbol with the same spelling. Returns a symbol unchanged. A new valid spelling is added to the intern table. Interned symbols live for the whole process and are never reclaimed, and the table's capacity is fixed, so interning unbounded external input can exhaust it and fail with out-of-memory.

#### Examples

```ecl
"fresh-name" intern
# => fresh-name
```

### last
`( list -- value )` — Return the final element of `list`.

#### Examples

```ecl
[10 20 30] last
# => 30
```

### len
`( list -- count )` — Return the length of `list`.

#### Examples

```ecl
[10 20 30] len
# => 3
"hello" len
# => 5
```

### lex-cmp-with
`( left right (left-element right-element -- order) -- order )` — Compare two lists lexicographically with a comparator that returns −1, 0, or 1. The comparator runs only through the first differing pair; when the shared prefix is equal, the lists are ordered by length.

#### Examples

```ecl
[1 2] [1 3] (cmp) lex-cmp-with
# => -1
[1 2] [1 2 0] (cmp) lex-cmp-with
# => -1
```

### linrec
`( predicate base pre post -- ... )` — Linear recursion. Evaluate `predicate` and then restore any consumed elements. If `predicate` pushes 1, consume the boolean and evaluate `base`. If `predicate` pushes 0, consume the boolean, evaluate `pre`, recurse from `pre`'s resulting stack, then evaluate `post`.

#### Examples

```ecl
5 (0 =) (pop 1) (dup 1 -) (*) linrec
# => 120
```

### log
`( x -- y )` — Evaluate the natural logarithm of `x`.

#### Examples

```ecl
1 log
# => 0.0
```

### match?
`( left right -- bool )` — Compare two whole values for equality.

#### Examples

```ecl
[1 2] [1 2] match?
# => 1
```

### max
`( x y -- z )` — Evaluate the numeric maximum of `x` and `y`.

#### Examples

```ecl
3 7 max
# => 7
[1 5 3] 4 max
# => [4 5 4]
```

### mean
`( list -- mean )` — Return the arithmetic mean of `list`.

#### Examples

```ecl
[2 4 6 8] mean
# => 5.0
```

### min
`( x y -- z )` — Evaluate the numeric minimum of `x` and `y`.

#### Examples

```ecl
3 7 min
# => 3
[1 5 3] 4 min
# => [1 4 3]
```

### mod
`( x y -- z )` — Compute the remainder of floored `x` / `y`, taking the sign of `y`.

#### Examples

```ecl
7 3 mod
# => 1
-7 3 mod
# => 2
```

### module-doc
`( module-name -- string )` — Return the docstring of `module-name`'s current image.

#### Examples

```ecl
(: "Demo module.") () `demo @defm
`demo module-doc
# => "Demo module."
```

### neg
`( x -- y )` — Evaluate -`x`.

#### Examples

```ecl
[3 0 -5] neg
# => [-3 0 5]
```

### nip
`( x y -- y )` — Discard the second value on the stack.

#### Examples

```ecl
1 2 nip
# => 2
```

### not
`( bool -- bool )` — Invert boolean `x`.

#### Examples

```ecl
[0 1] not
# => [1 0]
```

### not=
`( x y -- bool )` — Evaluate `x` != `y`.

#### Examples

```ecl
3 4 not=
# => 1
[1 2 3] 2 not=
# => [1 0 1]
```

### of
`( key collection -- value )` — `at` with its operands reversed: index a list or look up a dict key. A list pervades over the selector; a dict takes it as one whole key.

#### Examples

```ecl
[2 0] [10 20 30] of
# => [30 10]
`b {a 1 b 2} of
# => 2
```

### or
`( x y -- bool )` — Evaluate boolean `x` or `y`.

#### Examples

```ecl
0 1 or
# => 1
[0 0 1] [0 1 0] or
# => [0 1 1]
```

### over
`( x y -- x y x )` — Copy the value beneath the top of the stack onto the top.

#### Examples

```ecl
1 2 over
# => 1 2 1
```

### pack
`( ... n -- list )` — Collect the top `n` values into a list.

#### Examples

```ecl
1 2 3 3 pack
# => [1 2 3]
```

### pair
`( x y -- list )` — Collect `x y` into a two-element list.

#### Examples

```ecl
1 2 pair
# => [1 2]
```

### parse
`( string -- quotation )` — Parse source text into an unevaluated quotation. Reading interns every symbol and word in the string.

#### Examples

```ecl
"[1 2]" parse first
# => [1 2]
```

### partition
`( list (p: a -- bool) -- matches rejects )` — Split `list` into the elements for which `p` returned 1 and those that returned 0.

#### Examples

```ecl
[1 2 3 4] (2 mod 0 =) partition pair
# => ([2 4] [1 3])
```

### pop
`( x -- )` — Discard the top stack value.

#### Examples

```ecl
1 2 pop
# => 1
```

### pow
`( x y -- z )` — Exponentiation.

#### Examples

```ecl
2 10 pow
# => 1024.0
```

### product
`( list -- product )` — Multiply every element of a numeric list; 1 when the list is empty. A nonempty list's product starts from its first element, so a list of rows multiplies to a row.

#### Examples

```ecl
[2 3 4] product
# => 24
[] product
# => 1
```

### put
`( collection selector value -- collection )` — Set the element at `selector` to `value` inside of `collection`. When `collection` is a list, selector behaviour is pervasive; when `collection` is a dict, `selector` is treated as a whole-value key.

#### Examples

```ecl
[10 20 30] [0 2] 99 put
# => [99 20 99]
```

### qualify
`( module-name binding-name -- qualified-word )` — Create a symbol value containing the qualified name `module-name`.`binding-name`.

#### Examples

```ecl
`str `upper qualify
# => str.upper
```

### raise
`( error -- )` — Raise an error from an error dict.

#### Examples

```ecl
(`domain error.new "bad input" error.with-message raise) @attempt `err at `msg at
# => "bad input"
```

### range
`( bound -- list )` — Return the integer range from 0 to `bound`, exclusive.

#### Examples

```ecl
5 range
# => [0 1 2 3 4]
```

### raze
`( list -- list )` — Flatten `list` one level.

#### Examples

```ecl
[[1 2] [] [3 4]] raze
# => [1 2 3 4]
```

### reshape
`( list new-shape -- vec )` — Flatten `list` and reflow it such that `vec shape new-shape match?`

#### Examples

```ecl
[1 2 3 4] [2 3] reshape
# => ([1 2 3] [4 1 2])
```

### rest
`( list -- result )` — Return all but the first element of `list`.

#### Examples

```ecl
[10 20 30] rest
# => [20 30]
```

### retain
`( ... counts -- ... )` — Keep each of the values beneath `counts` as many times as its count, in order: the first count applies to the deepest of them, and the values consumed are as many as `counts` holds. The stack form of `where at`.

#### Examples

```ecl
10 20 30 [2 0 1] retain
# => 10 10 30
```

### reverse
`( list -- result )` — Return `list` with its elements in reverse order.

#### Examples

```ecl
[1 2 3 4] reverse
# => [4 3 2 1]
"abc" reverse
# => "cba"
```

### rolldown
`( x y z -- y z x )` — Rotate the top three stack values downward.

#### Examples

```ecl
1 2 3 rolldown
# => 2 3 1
```

### rollup
`( x y z -- z x y )` — Rotate the top three stack values upward.

#### Examples

```ecl
1 2 3 rollup
# => 3 1 2
```

### rotate
`( list count -- rotated )` — Shift the elements of `list` to the left by `count` places, wrapping the first `count` elements to the end.

#### Examples

```ecl
[1 2 3 4 5] 2 rotate
# => [3 4 5 1 2]
```

### round
`( x -- integer )` — Round to the nearest integer.

#### Examples

```ecl
[-1.6 1.4 1.5] round
# => [-2 1 2]
```

### scan
`( accumulator list (acc a -- acc) -- list )` — Reduce left-to-right from the supplied accumulator. Return a list of the state of the accumulator after each reduction.

#### Examples

```ecl
0 [1 2 3 4] (+) scan
# => [1 3 6 10]
```

### see
`( name -- )` — Print source that recreates `name`'s binding: its combined annotation, when present, its body, `helper` when the body is a helper body, and the `def` or `defp` that binds it. A name that an import created prints as that `import` or `importp`. A builtin or native word has no source body, so it prints its annotation followed by a placeholder.

#### Examples

```ecl
(dup *) `sq def
`sq see
# Prints: (dup *) `sq def
```

### shape
`( vec -- shape )` — Given a rectangular n-dimensional vector `vec`, return a list of `n` elements, where each element is the length of `vec` along the associated dimension.

#### Examples

```ecl
[[1 2 3] [4 5 6]] shape
# => [2 3]
```

### signum
`( number -- sign )` — Return −1, 0, or 1 according to the sign of `number`.

#### Examples

```ecl
[-5 0 7] signum
# => [-1 0 1]
```

### sin
`( x -- y )` — Evaluate the sine of `x`.

#### Examples

```ecl
0 sin
# => 0.0
```

### spread
`( ... quotations -- ... )` — Apply each quotation in `quotations` to its own inputs: the last takes what it needs from the top of the stack, the one before it from what remains, and so on. Push every quotation's results in the order of the quotations, in place of everything they consumed. The quotations run last to first.

#### Examples

```ecl
1 2 3 [(10 *) (1 +)] spread
# => 1 20 4
```

### sqrt
`( x -- y )` — Square root.

#### Examples

```ecl
9 sqrt
# => 3.0
[1 4 9] sqrt
# => [1.0 2.0 3.0]
```

### stack
Copy the operand stack into a bottom-to-top list while leaving every original value in place.

#### Examples

```ecl
10 20 stack
# => 10 20 [10 20]
```

### stencil
`( list width (q: window -- result) -- list )` — Apply `q` to each overlapping window of a positive int width, left-to-right.

#### Examples

```ecl
[1 2 3 4] 3 (sum) stencil
# => [6 9]
```

### str
`( value -- string )` — Render `value` as a string.

#### Examples

```ecl
"abc" str
# => "\"abc\""
```

### sum
`( list -- total )` — Add every element of a numeric list; 0 when the list is empty. A nonempty list's total starts from its first element: a list of rows sums to a row, and a sum of negative zeros is `-0.0`.

#### Examples

```ecl
[1 2 3] sum
# => 6
[[1 2] [3 4]] sum
# => [4 6]
[] sum
# => 0
```

### swap
`( x y -- y x )` — Exchange the top two stack values.

#### Examples

```ecl
1 2 swap
# => 2 1
```

### symbol
`( value -- symbol )` — Given a string, return the symbol with the same spelling. Returns a symbol unchanged.

#### Examples

```ecl
"foo" symbol `foo match?
# => 1
```

### take
`( list count -- result )` — Return a list containing the first `count` elements of `list`, or the last `count` elements if `count` is negative. If `list len 0 >`, cycle the elements of `list`.

#### Examples

```ecl
[1 2 3] 5 take
# => [1 2 3 1 2]
```

### test
`( ... body name -- )` — Create a test binding of `name` to `body` in the module's namespace. The binding is only visible when run in a test session. A test descriptor for the program will be returned when `tests` is run inside the test session.

#### Examples

Define a test inside a module; `ecl test` discovers and runs it:

```ecl
((1 1 + 2 = `fail error.new assert) `adds test) `ex @defm
```

### tests
`( -- descriptors )` — When in a test session, return a list of test descriptors for every test defined by all currently-registered modules, sorted by (module, test name). Each dictionary contains symbol fields `` `module `` and `` `name `` plus optional declared `` `effect `` and `` `doc ``.

#### Examples

Inside a test session, `tests` lists every registered test descriptor:

```ecl
tests
# => ({module ex name adds})
```

### times
`( n quotation -- ... )` — Evaluate `quotation` `n` times.

#### Examples

```ecl
1 4 (2 *) times
# => 16
```

### tri
`( ... p q r -- ... )` — Apply `p`, `q`, `r` to the same view of the stack. Push `p`'s results, followed by `q`'s results, followed by `r`'s.

#### Examples

```ecl
5 (1 -) (dup *) (1 +) tri
# => 4 25 6
```

### type
`( value -- type )` — Return the value's kind as a symbol: one of `int`, `float`, `char`, `symbol`, `list`, `dict`, `task`, `port`, or `address`.

#### Examples

```ecl
"abc" type
# => list
```

### uncons
`( list -- first rest )` — Split a nonempty `list` into its first element and remaining elements.

#### Examples

```ecl
[10 20 30] uncons
# => 10 [20 30]
```

### unfold
`( state (predicate: state -- bool) (step: state -- state item) -- state list )` — Evaluate `predicate`; when it returns 0, return the current state and all generated items. When it returns 1, evaluate `step`, pushing `item` to `list`, and continue from the returned state.

#### Examples

```ecl
0 (5 <) (dup 1 + swap) unfold pair
# => (5 [0 1 2 3 4])
```

### unless
`( ... test else -- ... )` — Evaluate `test` and then restore any consumed elements. Evaluate `else` when `test` pushes 0.

#### Examples

```ecl
5 (0 >) (neg) unless
# => 5
-5 (0 >) (neg) unless
# => 5
```

### update
`( collection selector (q: value -- value) -- collection )` — Apply `q` at the selected positions. A list collection's selector pervades with the same nested shape as `at` and is processed left to right, so repeated indices observe earlier updates. A dictionary selector is one whole-value key.

#### Examples

```ecl
[1 2 3] [2 0] (10 *) update
# => [10 2 30]
```

### when
`( ... test then -- ... )` — Evaluate `test` and then restore any consumed elements. Evaluate `then` when `test` pushes 1.

#### Examples

```ecl
5 (10 >) (pop 10) when
# => 5
15 (10 >) (pop 10) when
# => 10
```

### where
`( counts -- indices )` — For each element `e` at index `i` of `counts`: collect `e` copies of `i` into a list.

#### Examples

```ecl
[0 2 1] where
# => [1 1 2]
```

### while
`( cond body -- ... )` — Evaluate `cond` and then restore any consumed elements. If `cond` pushes 1, consume the boolean, evaluate `body` in place and loop. If `cond` pushes 0, consume the boolean and exit.

#### Examples

```ecl
1 (10 <) (2 *) while
# => 16
```

### while-values
`( value (p: state -- bool) (step: state -- state) -- list )` — Construct a list containing `value` and successive states through the first state for which `p` is false.

#### Examples

```ecl
1 (5 <) (1 +) while-values
# => [1 2 3 4 5]
```

### windows
`( list width -- sublists )` — Generate every contiguous subsequence of `list` of width `width`.

#### Examples

```ecl
[1 2 3 4] 3 windows
# => ([1 2 3] [2 3 4])
```

### words
`( -- names )` — Return the words defined in the current namespace, public and private, as a list of symbols in codepoint order. In the session, the list contains the session's definitions and imports. In a module's code, the list contains that module's definitions and imports. The list does not contain core's words, which `` `core exports `` returns.

#### Examples

```ecl
(1 +) `inc def
words
# => (`inc)
```

### wrap
`( value -- list )` — Wrap `value` in a list.

#### Examples

```ecl
42 wrap
# => [42]
```

### zip-with
`( left right (q: a b -- c) -- list )` — Conform `left` and `right`, and apply `q` to an element from each side, collecting the results in a list.

#### Examples

```ecl
[1 2 3] [10 20 30] (+) zip-with
# => [11 22 33]
```

### @each
`( list (q: a -- b) -- results )` — Concurrently apply `q` to each element of `list`, each application in a fresh unit.

#### Examples

```ecl
[1 2 3] (10 *) @each
# => [10 20 30]
```

### append
`( list value -- list )` — Push `value` to the end of `list`.

#### Examples

```ecl
[1 2] 3 append
# => [1 2 3]
```

### chunk
`( list size -- pieces )` — Split `list` into consecutive `size`-width pieces, possibly including fewer than `size` elements in the last piece.

#### Examples

```ecl
[0 1 2 3 4 5 6] 3 chunk
# => ([0 1 2] [3 4 5] [6])
```

### converges
`( value (q: a -- a) -- list )` — Construct a list containing `value` and the results of successive applications of `q`, until the result matches either `value` or the immediately preceding result.

#### Examples

```ecl
10 (2 div) converges
# => [10 5 2 1 0]
```

### fail
`( msg -- )` — Raise an error with the shape `{kind user msg msg}`.

#### Examples

```ecl
("bad state" fail) @attempt `err at `kind at
# => user
```

### iterations
`( value count (q: a -- a) -- list )` — Construct a list containing `value` and the results of `count` successive applications of `q`.

#### Examples

```ecl
1 3 (10 +) iterations
# => [1 11 21 31]
```

### parse-one
`( string -- x )` — Parse source text describing exactly one form.

#### Examples

```ecl
"[1 2 3]" parse-one
# => [1 2 3]
```

### scan1
`( list (q: acc a -- acc) -- list )` — Fold `q` over `list`, using the first element of `list` as the accumulator and returning a list of each successive accumulator value.

#### Examples

```ecl
[1 2 3 4] (+) scan1
# => [1 3 6 10]
```

### set
`( ... value name -- )` — Bind `name` to `value` in the current namespace. Accepts an optional annotation below `value` as metadata on the binding.

#### Examples

```ecl
42 `answer set
answer
# => 42
```

### setp
`( ... value name -- )` — Inside of a module, bind `name` to `value` only within that module.

#### Examples

```ecl
(10 `base setp (base +) `add-base def) `m @defm
5 m.add-base
# => 15
```

### to-digits
`( value radices -- digits )` — Split a value into one digit per radix, most significant first, by floor division, so every digit lies from zero below its radix even for negative values. A value beyond the radices' capacity keeps only its low digits. Values pervade.

#### Examples

```ecl
13 [2 2 2 2] to-digits
# => [1 1 0 1]
3723 [24 60 60] to-digits
# => [1 2 3]
-7 [10 10] to-digits
# => [9 3]
```

### unappend
`( list -- initial last )` — Split `list` into its initial elements and last element.

#### Examples

```ecl
[10 20 30] unappend
# => [10 20] 30
```

### zip
`( left right -- pairs )` — Pair corresponding elements of conforming `left` and `right`.

#### Examples

```ecl
[1 2 3] ["a" "b" "c"] zip
# => ((1 "a") (2 "b") (3 "c"))
```

### case
`( x clauses -- ... )` — Given a flat list of `case q` clauses, apply the first `q` whose `case` matches `x`.

`clauses` should be shaped:

```
   [case1 q1
    case2 q2
    ...
    else]
```

Where `caseN` is a value to be compared against `x` with `match?`, and `qN` is the quotation to apply for the first case that matches. A matching action is called with `x` consumed.

`else` is obligatory and is applied when no case matches, with `x` still on the stack.

#### Examples

```ecl
3 [1 ("one") 3 ("three") ("other")] case
# => "three"
```

The else quotation receives the unmatched subject:

```ecl
5 [1 (10) 3 (30) (100 *)] case
# => 500
```

### converge
`( x (q: a -- a) -- y )` — Return the last value before repeated application of `q` to `x` reaches a fixed point or matches `x`.

#### Examples

```ecl
10 (2 div) converge
# => 0
```

### from-digits
`( digits base -- value )` — Combine digits, most significant first, into a value. The base is one integer for every position, or a list of radices with one per digit, as in mixed-radix time; the first radix has no effect. Digits pervade: a list of equal-length digit lists, one per position, gives one value per column.

#### Examples

```ecl
[1 0 1] 2 from-digits
# => 5
[[1 0] [0 1] [1 1]] 2 from-digits
# => [5 3]
[1 2 3] [24 60 60] from-digits
# => 3723
```

### case-with
`( x clauses (key: x -- k) -- ... )` — Like `case`, but match the clause keys against the result of applying `key` to `x`. A matched action runs with `x` on the stack; the else action runs with `x` and the unmatched key on the stack.

#### Examples

```ecl
{kind ok val 42} [ok (`val at) err (pop 0) (pop pop -1)] (`kind at) case-with
# => 42
{kind other} [ok (`val at) (pop pop -1)] (`kind at) case-with
# => -1
```

## agent

An agent is a stateful task that evaluates quotations it receives and responds with the top operand on its stack.

To spawn a new agent, apply `agent.start` to some initial value. Quotations sent to the resulting address via `agent.send` will be applied to the state. Sending a quotation via `call` or `call-for` will apply the quotation, wait for a response, and then push the response onto the calling stack.

#### Examples

An ambient random generator:

```ecl
[0 0] agent.start `rng set
rng (5 rand.int) agent.call
# => 0
```

### send
`( address quotation -- )` — Apply `quotation` to the agent's stack in a unit.

#### Examples

```ecl
0 agent.start `c set
c (5 +) agent.send
c (dup) agent.call
# => 5
```

### call
`( address quotation -- result )` — Apply `quotation` to the agent's stack in a unit and return the top value. Errors are re-raised.

#### Examples

```ecl
[0 0] agent.start `g set
g (100 rand.int) agent.call g (100 rand.int) agent.call pair
# => [35 0]
[7 0] agent.start `g set
(g (1 0 div) agent.call) @attempt `err at `kind at g (dup) agent.call pair
# => (`domain [7 0])
```

### call-for
`( address quotation milliseconds -- result )` — Apply `quotation` to the agent's stack in a unit and wait up to `milliseconds` for the response. Errors are re-raised.

#### Examples

```ecl
0 agent.start `c set
c (1 + dup) 1000 agent.call-for
# => 1
```

### serve
Turn the current task into an agent whose state is the current stack, then serve until cancelled: receive a message, apply its quotation to the state as a unit, and optionally reply.

#### Examples

Spawn `agent.serve` directly to keep a task handle while holding the initial
stack as state:

```ecl
(10 agent.serve) @spawn
dup task.address (5 + dup) agent.call
swap task.cancel
# => 15
```

### start
`( state -- address )` — Spawn a task initialized with `state` and return its address.

#### Examples

```ecl
0 agent.start `c set
c (1 + dup) agent.call
# => 1
```

## clock

Time from the scheduler's clock. `now`, `elapsed`, and `sleep` read the single monotonic clock that the session's scheduler owns, so a program's instants, its sleeps, and every `task.await-for` deadline agree on the current time. `unix` reads the process realtime clock, which is always available to command-line programs.

Every quantity is a whole number of milliseconds. A monotonic instant is the one-key dictionary `{monotonic ms}`, counted from the start of the session. A wall timestamp is `{unix ms}`, counted from 1970-01-01T00:00:00Z. The key identifies the clock, so an instant passed to a `time` word, or a timestamp passed to `elapsed`, raises `` `type ``. A monotonic instant has no meaning in another session and has no date. Wall time may jump, so it is not suitable for scheduling.

### elapsed
`( instant -- milliseconds )` — Return the monotonic milliseconds from an instant that `now` produced to the present. Any value other than `{monotonic int}` raises `` `type ``.

#### Examples

```ecl
clock.now clock.elapsed 0 >=
# => 1
```

### now
`( -- instant )` — Read the monotonic clock as `{monotonic ms}`. Successive reads never decrease. The first read in a new session returns a value close to `{monotonic 0}`.

#### Examples

```ecl
clock.now `monotonic has?
# => 1
```

### sleep
`( milliseconds -- )` — Park the calling unit until the monotonic clock has advanced by `milliseconds`, a nonnegative integer, and then continue without pushing anything. The unit holds no worker while it is parked, so other runnable work proceeds even on a pool with one worker. The deadline is computed once, before any timer state is created, and a duration of `0` has already expired at that point: the unit yields to the scheduler and resumes on its next turn without starting the timer thread. Cancellation, before or after the timer is registered, wakes the unit with `` `cancelled `` and removes its timer entry. A negative duration raises `` `domain ``, a value that is not an integer raises `` `type ``, and a duration whose deadline lies beyond any instant the clock can report raises `` `overflow ``. All three fail before anything is registered.

#### Examples

```ecl
clock.now `start set 250 clock.sleep start clock.elapsed 250 >=
# => 1
```

### unix
`( -- timestamp )` — Read the process realtime clock as `{unix ms}`. Convert with the `time` module. Wall time can jump and must not be used for scheduling deadlines.

#### Examples

```ecl
clock.unix time.to-unix 0 >
# => 1
```

## csv

RFC 4180 comma-separated values. `parse` splits text into rows of string fields and `emit` renders rows back; neither converts a field. Convert a column with `dict.evolve` over parsed rows.

### parse
`( input -- rows )` — Split RFC 4180 comma-separated content into rows of string fields. Input is a string or a list of UTF-8 bytes. Accept CRLF or LF records, quoted commas and newlines, doubled-quote escapes, and a final record with no terminator. Preserve blank records and empty fields.

#### Examples

```ecl
"1,a\n2,\"b,c\"" csv.parse
# => (("1" "a") ("2" "b,c"))

"id,name\n1,Ada\n2,Bob" csv.parse table.from-header-rows {"id" ((int) each)} dict.evolve
# => {"id" [1 2] "name" ("Ada" "Bob")}
```

### emit
`( rows -- text )` — Render rows of string fields as canonical, CRLF-terminated RFC 4180 text, quoting any fields with commas, quotes, carriage returns, or newlines.

#### Examples

```ecl
(("a,b" "c") ("say \"hi\"" "")) csv.emit
# => "\"a,b\",c\u{d}\n\"say \"\"hi\"\"\",\u{d}\n"
```

## dict

Operations on the primitive dict type.

### associate
`( key value -- dict )` — Build a one-entry dictionary associating `key` with `value`.

#### Examples

```ecl
`args ["inspect" "alpha"] dict.associate
# => {args ("inspect" "alpha")}
```

### at
`( dict keys -- values )` — Return a list indexing into `dict` for each element of `keys`.

#### Examples

```ecl
{a 1 b 2 c 3} [c a] dict.at
# => (3 1)
```

### at-or
`( dict keys default -- values )` — Return a list indexing into `dict` for each element of `keys`, replacing any missing keys with `default`.

#### Examples

```ecl
{a 1 b 2} [a z] 0 dict.at-or
# => (1 0)
```

### del
`( dict keys -- dict )` — Return a dictionary containing the entries in `dict`, less those corresponding to `keys`.

#### Examples

```ecl
{a 1 b 2 c 3} [a c] dict.del
# => {b 2}
```

### from-keys
`( keys value -- dict )` — Construct a dictionary mapping each element of `keys` to `value`.

#### Examples

```ecl
[a b c] 0 dict.from-keys
# => {a 0 b 0 c 0}
```

### from-kvs
`( kvs -- dict )` — Build a dictionary from a list of key-values arranged like `[k v k v ...]`.

#### Examples

```ecl
[a 1 b 2] dict.from-kvs
# => {a 1 b 2}
```

### from-pairs
`( pairs -- dict )` — Construct a dictionary from a list of `[key value]` pairs.

#### Examples

```ecl
[[a 1] [b 2]] dict.from-pairs
# => {a 1 b 2}
```

### get
`( dict key default -- value )` — Return the value in `dict` at `key`, or `default` if `key` isn't present.

#### Examples

```ecl
{a 1 b 2} `a 0 dict.get
# => 1
{a 1 b 2} `z 0 dict.get
# => 0
```

### has?
`( dict keys -- bools )` — Test each element of `keys` for membership in `dict`.

#### Examples

```ecl
{a 1 b 2} [a z] dict.has?
# => [1 0]
```

### keys
`( dict -- keys )` — Return a list of the keys in `dict`.

#### Examples

```ecl
{a 1 b 2} dict.keys
# => (`a `b)
```

### keys-exactly?
`( candidate declared -- bool )` — Return 1 when a dictionary has exactly the declared keys in any order, 0 otherwise.

#### Examples

```ecl
{a 1 b 2} [b a] dict.keys-exactly?
# => 1
{a 1} [a b] dict.keys-exactly?
# => 0
```

### merge
`( left right -- dict )` — Merge `left` and `right`. For a key present in both `left` and `right`, `dict` contains the value from `right`.

#### Examples

```ecl
{a 1 b 2} {b 20 c 30} dict.merge
# => {a 1 b 20 c 30}
```

### merge-with
`( left right (q: key left-value right-value -- value) -- dict )` — Merge `left` and `right`, resolving key collisions with `q`.

#### Examples

```ecl
{a 1 b 2} {b 20 c 30} (rolldown pop +) dict.merge-with
# => {a 1 b 22 c 30}
```

### of
`( keys dict -- values )` — Return a list indexing into `dict` for each element of `keys`.

#### Examples

```ecl
[c a] {a 1 b 2 c 3} dict.of
# => (3 1)
```

### pairs
`( dict -- pairs )` — Return the entries of `dict` as a list of `[key value]` pairs, in `dict.keys` order.

#### Examples

```ecl
{a 1 b 2} dict.pairs
# => ((`a 1) (`b 2))
```

### put
`( dict key value -- dict )` — Return `dict` with `key` associated with `value`.

#### Examples

```ecl
{a 1} `b 2 dict.put
# => {a 1 b 2}
```

### reject
`( dict (p: key value -- bool) -- dict )` — Apply `p` to every entry of `dict` and discard the entries for which it returns 1.

#### Examples

```ecl
{a 1 b 2 c 3} (swap pop 2 >) dict.reject
# => {a 1 b 2}
```

### size
`( dict -- count )` — Return the number of keys in `dict`.

#### Examples

```ecl
{a 1 b 2 c 3} dict.size
# => 3
```

### split
`( dict keys -- selected rejected )` — Partition `dict` by `keys`, returning dictionary with every selected key followed by the remainder dictionary.

#### Examples

```ecl
{a 1 b 2} [b] dict.split pair
# => ({b 2} {a 1})
```

### take
`( dict keys -- dict )` — Return a dictionary containing only the entries in `dict` corresponding to `keys`, in the order of `keys`. A key that occurs more than once in `keys` takes the position of its first occurrence, and a key absent from `dict` is skipped.

#### Examples

```ecl
{a 1 b 2 c 3} [c a] dict.take
# => {c 3 a 1}
```

A graded key list sorts a dictionary by its values:

```ecl
{a 3 b 1 c 2} dup grade dict.take
# => {b 1 c 2 a 3}
```

### update
`( dict keys (q: value -- value) -- updated )` — Return `dict` where `q` has been applied to the values corresponding to each key in `keys`.

#### Examples

```ecl
{a 1 b 2 c 3} [a c] (10 *) dict.update
# => {a 10 b 2 c 30}
```

### update-or
`( dict key default quotation -- dict )` — If `key` is in `dict`, apply `quotation` to its value. Otherwise, map `key` to `default`.

#### Examples

```ecl
{a 1} `a 0 (10 +) dict.update-or
# => {a 11}
{a 1} `b 0 (10 +) dict.update-or
# => {a 1 b 0}
```

### vals
`( dict -- values )` — Return a list of the `values` in `dict`.

#### Examples

```ecl
{a 1 b 2} dict.vals
# => [1 2]
```

### zip
`( keys values -- dict )` — Build a dictionary from key and value lists of equal length.

#### Examples

```ecl
[a b] [1 2] dict.zip
# => {a 1 b 2}
```

### evolve
`( dict spec -- dict )` — Apply each `( value -- value )` quotation in `spec` to the value under the same key in `dict`. A key of `spec` missing from `dict` is `` `domain ``.

#### Examples

```ecl
{a 1 b 2} {a (10 *) b (1 +)} dict.evolve
# => {a 10 b 3}
```

### filter
`( dict (p: key value -- bool) -- dict )` — Apply `p` to every entry of `dict` and retain the entries for which it returns 1.

#### Examples

```ecl
{a 1 b 2 c 3} (swap pop 2 >=) dict.filter
# => {b 2 c 3}
```

### in?
`( keys dict -- bools )` — Test each element of `keys` for membership in `dict`.

#### Examples

```ecl
[a z] {a 1 b 2} dict.in?
# => [1 0]
```

### map
`( dict (q: key value -- value) -- dict )` — Construct a dict from `dict`, applying `q` to each `key value` entry and assigning the result to `key`.

#### Examples

```ecl
{a 1 b 2} (swap pop 10 *) dict.map
# => {a 10 b 20}
```

## error

Words for manipulating the conventional `error` dict.

### new
`( kind -- error )` — Build the error dictionary `{kind kind}` from a kind symbol.

#### Examples

```ecl
`io error.new
# => {kind io}
```

### valid?
`( value -- bool )` — Return 1 when a value satisfies the error dictionary schema that `raise` enforces: a required symbol `` `kind `` and well-typed optional `` `msg ``, `` `word ``, `` `trace ``, and `` `data `` fields. Extra fields are allowed.

#### Examples

```ecl
`io error.new error.valid?
# => 1
{msg "no kind"} error.valid?
# => 0
```

### kind-in?
`( error kinds -- bool )` — Return 1 when `error`'s kind occurs in `kinds`.

#### Examples

```ecl
`io error.new [io timeout] error.kind-in?
# => 1
`domain error.new [io timeout] error.kind-in?
# => 0
```

### kind?
`( error kind -- bool )` — Return 1 when `error` has the given kind symbol.

#### Examples

```ecl
`io error.new `io error.kind?
# => 1
`io error.new `domain error.kind?
# => 0
```

### with-data
`( error data -- error )` — Validate both dictionaries and return the error with `` `data `` set to `data`.

#### Examples

```ecl
`domain error.new {limit 10} error.with-data
# => {kind domain data {limit 10}}
```

### with-message
`( error message -- error )` — Return `error` with its `` `msg `` field set to `message`.

#### Examples

```ecl
`io error.new "unavailable" error.with-message
# => {kind io msg "unavailable"}
```

## fs

Filesystem words take a root and a `path` string. The root is a symbol that refers to a filesystem root, or a directory resource. The command line provides `` `cwd `` for the startup working directory, and an application may open other host directories explicitly. Every filesystem operation is available on every root, subject to operating-system permissions and runtime limits.

A path is a UTF-8 slash path in the canonical grammar. The path `.` denotes the root itself. Every other path is one or more nonempty components separated by exactly one `/`. No component may be `.` or `..` or contain NUL, and a path has no leading, trailing, or repeated separator. Backslash is an ordinary filename character. These words never normalize a path, so normalize it with `path.normalize` and check the result with `path.valid-relative?` first. The words that act on a child entry (`create-*`, `replace-*`, `mkdir`, `rename`, `remove-file`, `remove-dir`) reject `.`.

A path is resolved relative to the root's open directory handle. An intermediate symlink is followed only while its target stays within the root. Resolution refuses an absolute target, a relative target that would climb above the root, more than 40 followed links, and more than 64 KiB of expanded resolver input. `child-dir`, `open-list`, `open-reader`, `read-bytes`, `read-text`, `stat`, `list`, and the source side of `copy` follow a final link under the same rule, and every other word acts on the final entry itself. Containment is never checked by comparing path prefixes.

A failure of a word that takes a path carries a data dictionary. The dictionary holds `` `operation `` (the word's own symbol); `` `root `` and `` `path `` (or, for `copy`, `` `source-root ``, `` `source-path ``, `` `destination-root ``, and `` `destination-path ``); and a `` `reason `` symbol from this closed list: `` `invalid-path ``, `` `unknown-root ``, `` `not-found ``, `` `already-exists ``, `` `not-directory ``, `` `is-directory ``, `` `not-regular ``, `` `not-empty ``, `` `symlink-loop ``, `` `symlink-escape ``, `` `invalid-utf8 ``, `` `limit ``, `` `access-denied ``, `` `read-only ``, `` `no-space ``, `` `busy ``, `` `cross-device ``, `` `unsupported ``, `` `changed ``, or `` `io ``. The error kind is `` `type `` for a value of the wrong kind or a byte-list element outside `0..255`, `` `domain `` for a malformed path or an unknown root, `` `overflow `` for a configured limit, `` `cancelled `` for cancellation, and `` `io `` for filesystem state and host failures. Host error names never appear in the data.

The transfer limit (1 GiB by default) bounds reads, writes, and copies, and they proceed in 64 KiB steps. An entry count (100,000) and the total bytes of the names (64 MiB) bound a listing. A session runs at most 64 path operations at once. Further operations wait in arrival order, and the wait can be cancelled. Operations on an open writer, cursor, or stage, and the wait for a contended lock, do not hold one of those 64 permits. A mutation writes the complete contents into a private sibling entry and then publishes them with one atomic namespace operation, so a failure or cancellation before the commit leaves the destination unchanged. The staged contents are flushed to the device before publication, so a crash after the commit cannot leave an empty file under the final name. The durability of directory entries, ownership, timestamps, and extended attributes are not promised. A created file uses the host's ordinary creation mode under the process umask, a replaced file keeps its permission bits, and a copy receives the source's permission bits under the umask.

### child-dir
`( root path -- directory )` — Open a directory beneath an existing root as a separate directory resource. Resolution, including a final symlink, is confined to that root. The new directory becomes the containment boundary for paths beneath it. Closing an ordinary parent directory resource does not close the child. However, a child of a stage, and every further descendant, closes when the stage is sealed or closed, even after ownership of the child has been transferred to another task. `.` opens the root itself.

#### Examples

```ecl
`cwd "src" fs.child-dir `src set
src "." fs.list
# Leaves the sorted directory entries of src/.
src port.close
```

### commit-dir
`( stage -- )` — Seal the stage: reject further operations on it, close its descendant resources, and wait for the operations already accepted. Then atomically publish the stage at the destination, which must be absent. If any entry exists at the destination, `commit-dir` fails with `` `io `` and leaves that entry unchanged. After a failure, the sealed stage remains, and `port.close` removes it and waits for cleanup. On success, `commit-dir` waits until the descriptors are closed, and the published tree stays in place even if the task is cancelled afterward. The publication is atomic in the namespace, but the durability of directory entries across a host crash is not promised.

#### Examples

Stage files in a private sibling directory and publish the directory atomically:

```ecl
`cwd "build" fs.stage-dir `stage set
stage "index.html" "<h1>Hello</h1>" fs.create-text
stage fs.commit-dir
```

### commit-file
`( writer -- )` — Stop accepting appends, flush the completed stream to the device, and atomically publish it at the destination, which must still be absent. Publication and cancellation do not overlap. On success, `commit-file` waits until the writer's cleanup has finished. On failure, the writer keeps its unpublished staged contents until `port.close` or the end of its task scope cleans them up. After the word has been permitted to publish, it does not need to allocate.

#### Examples

Stream chunks into a staged writer and publish the file atomically:

```ecl
`cwd "out.txt" fs.open-writer `w set
w "hello " bytes fs.write-chunk
w "world\n" bytes fs.write-chunk
w fs.commit-file
```

### copy
`( source-root source-path destination-root destination-path -- )` — Copy a regular file to a destination entry that does not exist yet. A final link at the source is followed within the source root, and the two roots may differ. The copy is staged and then published atomically, and it never replaces an existing entry. An existing destination of any kind fails with `` `io `` and reason `` `already-exists ``. A source that is not a regular file fails with `` `io `` and reason `` `not-regular `` or `` `is-directory ``. The copy keeps the source file's permissions.

#### Examples

Copy a regular file to an absent destination:

```ecl
`cwd "a.txt" `cwd "b.txt" fs.copy
```

### create-bytes
`( root path bytes -- )` — Atomically create a regular file that contains exactly `bytes`; the file must not exist yet. Every element of `bytes` is validated before anything is created on the filesystem. An existing regular file, directory, symlink (including a dangling one), or other entry fails with `` `io `` and reason `` `already-exists ``; a missing parent fails with `` `io `` and reason `` `not-found ``.

#### Examples

```ecl
`cwd "data.bin" [1 2 3] fs.create-bytes
```

### create-text
`( root path string -- )` — Atomically create an absent regular file holding the string as UTF-8, with the same collision contract as `create-bytes`.

#### Examples

```ecl
`cwd "hello.txt" "hello\n" fs.create-text
```

### exists?
`( root path -- bool )` — Return 1 when the final entry exists, and 0 when it is definitely absent. A final link is not followed, so a dangling link returns 1. A malformed path, an unknown root, denied access, a traversal failure such as a missing or escaping intermediate component, and a host failure raise an error instead of returning 0.

#### Examples

```ecl
`cwd "README.md" fs.exists?
# => 1
`cwd "missing.txt" fs.exists?
# => 0
```

### list
`( root path -- entries )` — Follow the path to a directory, and return its children as `{name string kind file}`, `{name string kind directory}`, `{name string kind symlink}`, or `{name string kind other}` dictionaries. Each child is classified without following it, `.` and `..` are excluded, and the children are sorted by the Unicode scalar order of `` `name ``. A child name that is not valid UTF-8, an entry that vanishes or cannot be classified, or a listing that exceeds a limit fails the whole listing, so no child is ever omitted silently.

#### Examples

```ecl
`cwd "." fs.list
# Leaves a sorted list of {name string kind symbol} entries.
```

### lock
`( root path -- lock )` — Acquire an exclusive advisory lock on a regular file, and create an empty file if `path` does not exist. Existing contents are kept. A final symlink, or an entry that is not a regular file, is rejected. While another holder has the lock, the task parks between attempts, and the wait can be cancelled. The returned port holds the lock until `port.close`, or until the task scope that owns it exits. A lock is not a directory resource. The lock file remains after the lock is released. Applications that coordinate through the lock must keep its directory entry in place, because replacing or deleting the file creates a different lock. An advisory lock coordinates only the applications that use it, and it does not prevent other access to the file.

#### Examples

Acquire an exclusive advisory lock and release it with `port.close`:

```ecl
`cwd "app.lock" fs.lock
# Perform coordinated work while the lock is held.
port.close
```

### lstat
`( root path -- metadata )` — Describe the final entry without following it: `{kind file size n}` for a regular file, `{kind directory}`, `{kind symlink}`, or `{kind other}`. An absent entry fails with `` `io `` and reason `` `not-found ``.

#### Examples

Describe an entry without following a final symlink:

```ecl
`cwd "README.md" fs.lstat
# Leaves {kind file size n}.
```

### mkdir
`( root path -- )` — Create one directory, which must not exist yet, beneath an existing parent. `mkdir` does not create missing parents. An existing entry of any kind fails with `` `io `` and reason `` `already-exists ``.

#### Examples

Create one absent directory beneath an existing parent:

```ecl
`cwd "output" fs.mkdir
```

### mkdirs
`( root path -- )` — Create every missing directory on `path`, including the final one. Existing directories are kept, including directories reached through a symlink within the root. `.` does nothing. Every component is resolved by the ordinary confined resolution. After a failure or cancellation, the directories created before that point may remain.

#### Examples

Create every missing directory along a relative path:

```ecl
`cwd "output/a/b" fs.mkdirs
```

### next-entry
`( cursor -- entry )` — Return the next entry as a `{name string kind symbol}` dictionary, or `{}` after the last entry; every later call also returns `{}`. The kinds are `` `file ``, `` `directory ``, `` `symlink ``, and `` `other ``. The `.` and `..` entries are omitted, and a symlink is described without following it. Names must be valid UTF-8. The host filesystem decides the order of the entries and whether concurrent changes to the directory are visible, because the cursor does not take a snapshot of the directory. Concurrent calls receive distinct entries, although they may complete out of order. Each result keeps its name after later calls and after the cursor closes. A closed cursor raises `` `io ``. The cursor does not load the whole directory, and the total limits of `list` do not apply, so a caller can stop and close the cursor at any entry.

#### Examples

Read entries one at a time from a directory cursor until `{}`:

```ecl
`cwd "." fs.open-list `cur set
cur fs.next-entry
cur port.close
# Leaves {name string kind symbol}, or {} when empty.
```

### open-dir
`( host-path -- directory )` — Open the directory at an absolute host path, subject to operating-system permissions, and return it as a directory resource that the calling task scope owns. Host symlinks may be followed while this root is opened. A relative path is rejected. `port.close` closes the resource and waits for cleanup, and the exit of the task scope does the same. A directory that is closing rejects new operations with `` `io ``. Closing first waits until the operations already accepted have released the descriptors they hold, and then it waits for the backend's cleanup.

#### Examples

```ecl
host.cwd fs.open-dir `root set
root "README.md" fs.exists?
root port.close
# => 1
```

### open-list
`( root path -- cursor )` — Open a cursor that enumerates a directory within the root one entry at a time. The calling task scope owns the cursor. The cursor is a port resource, and it is not a directory root. The cursor holds its directory descriptor until `port.close`, or until its task scope exits. A cursor opened through a stage, or through a descendant of a stage, also closes when the stage is sealed.

#### Examples

```ecl
`cwd "." fs.open-list `cur set
cur fs.next-entry
cur port.close
# Leaves the first {name string kind symbol} entry, or {}.
```

### open-reader
`( root path -- stream )` — Open a regular file, following a final link within the root, and return it as a readable byte stream for `stream.read`, `stream.read-line`, `stream.read-all`, and the `io` readers. The file has no size limit, because the stream is read one chunk at a time. The calling task scope owns the file. `port.close` closes the file before the task scope ends and waits for cleanup. A read after the file has been closed in either way raises `` `io ``. A directory fails with reason `` `is-directory ``, and an object that is not a regular file fails with reason `` `not-regular ``.

#### Examples

```ecl
`cwd "README.md" fs.open-reader `r set
r io.read-line
r port.close
# Leaves the first line of README.md, including its newline.
```

### open-writer
`( root path -- writer )` — Open a writer that stages the contents of a regular file at `path`, which must not exist yet. The parent directory must exist, and `.` is rejected. A writer is not a directory resource. The writer keeps its root alive until its cleanup has finished. A writer opened through a stage stays dependent on that stage even after the writer is transferred to another task. Closing a writer that has not been committed removes its staged contents and creates nothing at the destination.

#### Examples

```ecl
`cwd "out.txt" fs.open-writer `w set
w "hello\n" bytes fs.write-chunk
w fs.commit-file
```

### publish-bytes
`( root path bytes -- )` — Atomically publish complete file contents: create the destination if it does not exist, or replace it if it does. An entry that exists before staging must be a regular file; a symlink, a directory, or another entry fails with reason `` `not-regular ``. The published file keeps the permissions of the file it replaces, or it uses the host defaults when it is created. Publication replaces the final directory entry without following it. When several publications run concurrently, each one succeeds, and the last commit determines the contents. A directory that appears at the destination in the meantime causes a failure. A failed operation leaves its destination unchanged, and cancellation before the commit removes the staged contents. Cancellation after the commit does not undo the publication. The new contents become visible atomically, but the durability of directory entries across a crash is not promised.

#### Examples

Create or atomically replace a regular file with exact bytes:

```ecl
`cwd "state.bin" [1 2 3] fs.publish-bytes
```

### publish-text
`( root path string -- )` — Publish UTF-8 text under the `publish-bytes` contract.

#### Examples

Create or atomically replace a regular file with UTF-8 text:

```ecl
`cwd "state.txt" "ready\n" fs.publish-text
```

### read-bytes
`( root path -- bytes )` — Read one regular file, following a final link within the root, and return its exact bytes as an integer list. The word reads as many bytes as the file had when it was opened. If the file grows or shrinks during the read, the word fails with `` `io `` and reason `` `changed ``. A directory fails with `` `io `` and reason `` `is-directory ``; an object that is not a regular file fails with `` `io `` and reason `` `not-regular ``; a file larger than the transfer limit raises `` `overflow ``.

#### Examples

```ecl
`cwd "data.bin" fs.read-bytes
# Leaves the file's bytes as a list of integers in 0...255.
```

### read-text
`( root path -- string )` — Read one regular file as `read-bytes` does, and decode it as UTF-8. Invalid UTF-8 fails with `` `io `` and reason `` `invalid-utf8 ``.

#### Examples

```ecl
`cwd "hello.txt" fs.read-text
# Leaves the file's UTF-8 contents as a string.
```

### remove-dir
`( root path -- )` — Remove one empty directory without following a final link. A nonempty directory fails with `` `io `` and reason `` `not-empty ``; a file or symlink fails with `` `io `` and reason `` `not-directory ``.

#### Examples

Remove an empty directory:

```ecl
`cwd "empty-dir" fs.remove-dir
```

### remove-file
`( root path -- )` — Remove one non-directory entry, including a symlink itself, without following it. A directory fails with `` `io `` and reason `` `is-directory ``.

#### Examples

Remove a regular file or symlink:

```ecl
`cwd "temp.txt" fs.remove-file
```

### remove-tree
`( root path -- )` — Remove a directory and all of its contents. The final entry must be a directory, and `.` is rejected. A symlink inside the tree is removed, and its target is not followed. The removal proceeds in steps and can be cancelled. After a failure, partly removed contents may remain under temporary entry names. The removal uses a bounded number of descriptors, and it does not allocate after it has opened the selected directory.

#### Examples

Remove a directory and all of its contents:

```ecl
`cwd "output" fs.remove-tree
```

### rename
`( root source-path destination-path -- )` — Rename an entry within one root, without replacing an existing entry. The source may be a regular file, a symlink, or a directory, and it is not followed. An existing destination fails with `` `io `` and reason `` `already-exists ``. A destination on another device fails with `` `io `` and reason `` `cross-device ``; `rename` does not fall back to a copy.

#### Examples

Rename an entry within the same root without overwriting an existing target:

```ecl
`cwd "old.txt" "new.txt" fs.rename
```

### replace-bytes
`( root path bytes -- )` — Atomically replace an existing regular file with exactly `bytes`. The final entry, checked without following a symlink, must be a regular file. An absent entry fails with `` `io `` and reason `` `not-found ``, and a symlink, directory, or other entry fails with `` `io `` and reason `` `not-regular ``. The replacement is a new inode, published by an atomic exchange. `replace-bytes` never creates a file that does not exist.

#### Examples

Atomically replace an existing regular file with exact bytes:

```ecl
`cwd "data.bin" [4 5 6] fs.replace-bytes
```

### replace-text
`( root path string -- )` — Replace an existing regular file with UTF-8 text under the `replace-bytes` contract.

#### Examples

Atomically replace an existing regular file with UTF-8 text:

```ecl
`cwd "hello.txt" "updated\n" fs.replace-text
```

### stage-dir
`( root destination -- stage )` — Create a private sibling directory of `destination`, and return it as a directory resource that the calling task scope owns. The parent of `destination` must exist. Filesystem words accept the stage as a root. `port.close`, or the exit of the task scope, closes the stage's descendant resources, removes the staged tree recursively, and waits for both to finish; nothing is published at the destination. The staging directory uses mode `0700` under the process umask.

#### Examples

```ecl
`cwd "release" fs.stage-dir `stage set
stage "manifest.txt" "v1\n" fs.create-text
stage fs.commit-dir
```

### stat
`( root path -- metadata )` — Follow the path, including a final link within the root, and describe the object reached with the same shapes as `lstat`. A dangling link fails with `` `io `` and reason `` `not-found ``.

#### Examples

Follow a final symlink within the root and describe the target:

```ecl
`cwd "README.md" fs.stat
# Leaves {kind file size n}.
```

### write-chunk
`( writer bytes -- )` — Append at most 65536 integer bytes to the writer's staged contents. The transfer limit (1 GiB by default) applies to the whole stream, including earlier chunks. If an append fails or is cancelled after the writer has accepted it, the writer can no longer publish its partial contents. A validation failure before the writer accepts the append does not have this effect.

#### Examples

```ecl
`cwd "out.txt" fs.open-writer `w set
w "part 1\n" bytes fs.write-chunk
w "part 2\n" bytes fs.write-chunk
w fs.commit-file
```

## gzip

Gzip decompression that is safe against hostile input. Binary payloads are ordinary lists of integers in `0...255`.

### decompress
`( bytes -- bytes )` — Decompress one gzip member and return its payload. The payload is limited to 1,073,741,824 bytes. Malformed gzip data, trailing input, a size or checksum that disagrees with the footer, a payload over the limit, or an element that is not an integer in `0...255` raises `` `domain ``; an input that is not a list raises `` `type ``.

#### Examples

```ecl
[31 139 8 0 0 0 0 0 0 255 75 76 74 6 0 194 65 36 53 3 0 0 0] gzip.decompress
# => [97 98 99]
```

### decompress-within
`( bytes maximum -- bytes )` — Decompress like `decompress`, but limit the payload to `maximum` bytes, which may be at most 1,073,741,824. The size that the footer declares is checked against `maximum` before any output is allocated, so a small archive cannot use more than `maximum` bytes. A `maximum` that is negative or over 1,073,741,824 raises `` `domain ``; a `maximum` that is not an integer raises `` `type ``.

#### Examples

```ecl
[31 139 8 0 0 0 0 0 0 255 75 76 74 6 0 194 65 36 53 3 0 0 0] 16 gzip.decompress-within
# => [97 98 99]
```

## hash

Exact content digests. Binary payloads are ordinary lists of integers in `0...255`.

### sha256
`( bytes -- lowercase-hex )` — Return the SHA-256 digest of an integer byte list. Every element must be an integer in `0..255`. A string is not a byte list, and it is not converted.

#### Examples

```ecl
[1 2 3 4] hash.sha256
# => "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"
```

## host

Read-only metadata about the host process: its startup directory and the path of the running executable.

### cwd
`( -- path )` — Return the absolute startup directory, which the host recorded when the session started.

#### Examples

```ecl
host.cwd path.absolute?
# => 1
```

### executable
`( -- path )` — Return the absolute path to the currently executing ecl binary.

#### Examples

```ecl
host.executable path.absolute?
# => 1
```

## http

A request yields while it waits for network I/O, even under cooperative scheduling with one worker. Each call has one 30-second deadline on the monotonic clock, and the deadline covers preparation, redirects, transfer, and building the response. When the deadline expires, the call raises `` `timeout ``, and when the task is cancelled, the call raises `` `cancelled ``. In neither case does it return a partial response.

The session's internal configuration sets these defaults: 16 live requests; a 16 KiB target URL; a 16 MiB outbound body; 64 MiB for the encoded inbound body and 64 MiB for the decoded inbound body; and 64 KiB and 256 occurrences for the supplied request headers, and the same for the received response headers. Header byte counts include the framing of each field line. Received whitespace is counted before it is normalized, and repeated fields are counted before duplicates are removed. All responses in a redirect chain count against the same inbound limits, and the body limits also apply to chunked and compressed transfers. For each request, the response transport holds at most 64 KiB, and the backend uses at most 16 MiB of scratch memory. A request keeps its admission permit until its response has been built and its cleanup has finished. A request that exceeds a limit raises `` `overflow `` with the target URL in the error data, and an allocation failure raises `OutOfMemory`. The configuration is internal, so no request field or command-line option changes it.

### send
`( request -- response )` — Send a complete `http.request` value, and return `{status int, headers dict, body bytes}`. The string fields `` `method `` and `` `target `` (a URL) are required. The optional fields are:

-- `` `headers ``: each value is sent once, in list order. -- `` `body ``: sent exactly as given, and only for POST, PUT, or PATCH. -- `` `follow-redirects `` (default 1): when 1, `send` follows the `Location` of a 3xx response up to three times; when 0, it returns the 3xx response.

The request headers are sent only to the origin that the request names. A redirect to another scheme, host, or port drops them, and a redirect from HTTPS to HTTP fails. A POST, PUT, or PATCH request is never redirected, so its 3xx response is returned.

#### Examples

Send an HTTP `GET` request and read the status code and UTF-8 body:

```ecl
"GET" "https://example.com/" http.request.new
http.send
(`status at) (`body at chars) bi
# Leaves status (for example 200) and the decoded response body.
```

## http.request

Words that build and read partial or complete request dictionaries. The recognized fields are `` `method ``, `` `target ``, `` `path ``, `` `query ``, `` `headers ``, `` `body ``, `` `peer ``, `` `params ``, and `` `follow-redirects ``, and every field is optional. `http.server` handlers receive every field except `` `params `` and `` `follow-redirects ``: `http.server.route` may add `` `params ``, and only `http.send` reads `` `follow-redirects ``. The words here build an outbound request, read an absent `` `headers ``, `` `query ``, or `` `body `` as its empty default, and return updated copies; they never change the original. A word given a malformed request dictionary, or a name that is not a string, raises `` `type ``.

### new
`( method target -- request )` — Return an outbound request with the method, the target URL, `{}` headers, and `[]` body, ready for `http.send`. The `` `path ``, `` `query ``, and `` `peer `` fields describe a received request, so only `http.server` sets them. A method or target that is not a string raises `` `type ``.

#### Examples

```ecl
"GET" "https://example.com" http.request.new
# => {method "GET" target "https://example.com" headers {} body ()}
```

### query
`( request -- params )` — Parse the request's `` `query `` string, such as `"a=1&b=%2Fx&c"`, into a dictionary from string keys to string values, such as `{"a" "1" "b" "/x" "c" ""}`. The string is split into `&`-separated pairs, and each pair is split at its first `=`. A pair without `=` maps its key to `""`, empty pieces are ignored, and a later duplicate key replaces an earlier one. `%XX` escapes are decoded in keys and values, and the decoded text must be valid UTF-8; `+` is left as it is. An empty query returns `{}`. A `%` that is not followed by two hexadecimal digits, or a decoded key or value that is not valid UTF-8, raises `` `domain ``. A value that is not a request raises `` `type ``.

#### Examples

```ecl
{query "a=1&b=%2Fx&c"} http.request.query
# => {"a" "1" "b" "/x" "c" ""}
```

### valid?
`( value -- bool )` — Return 1 for a partial or complete request dictionary that contains only recognized fields: string `` `method ``, `` `target ``, `` `path ``, `` `query ``, and `` `peer ``; a `` `headers `` dictionary from ASCII-lowercased string names to lists of strings; a byte-list `` `body ``; a `` `params `` dictionary from string names to string values; and a 0 or 1 `` `follow-redirects ``. Every field is optional. Return 0 for any other value; `valid?` never raises.

#### Examples

```ecl
"GET" "https://example.com" http.request.new http.request.valid?
# => 1
42 http.request.valid?
# => 0
```

### header
`( request name -- values )` — Return the list of values of a header, matching the name regardless of letter case, or `()` when the header is absent. A value that is not a request, or a name that is not a string, raises `` `type ``.

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"Accept" "text/plain" http.request.with-header
"accept" http.request.header
# => ("text/plain")
```

### param
`( request name -- value )` — Return the route parameter that `http.server.route` bound under the name. A request without that parameter raises `` `domain ``. A value that is not a request, or a name that is not a string, raises `` `type ``.

#### Examples

```ecl
"GET" "/users/42" http.request.new
"id" "42" http.request.with-param
"id" http.request.param
# => "42"
```

### text
`( request -- string )` — Return the body decoded as UTF-8 text. A body that is not valid UTF-8 raises `` `domain ``, as `chars` does.

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"hello" http.request.with-body
http.request.text
# => "hello"
```

### with-body
`( request body -- request )` — Return the request with a new body: a byte list as given, or a string encoded as UTF-8. A value of another kind raises `` `type ``.

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"hello" http.request.with-body `body at
# => [104 101 108 108 111]
```

### with-header
`( request name value -- request )` — Return the request with a value added under the ASCII-lowercased header name. The value is a string or a list of strings, and it is appended to the values already there. A name that is not a string, or a value of another kind, raises `` `type ``.

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"X-Id" "7" http.request.with-header `headers at
# => {"x-id" ("7")}
```

### with-param
`( request name value -- request )` — Return the request with a route parameter bound under the name, as `http.server.route` does. A name or value that is not a string raises `` `type ``.

#### Examples

```ecl
"GET" "/users/42" http.request.new
"id" "42" http.request.with-param `params at
# => {"id" "42"}
```

### header?
`( request name -- bool )` — Return 1 when the request carries the header under any letter case.

#### Examples

```ecl
"GET" "https://example.com" http.request.new
"Accept" "text/plain" http.request.with-header
"accept" http.request.header?
# => 1
```

### json
`( request -- value )` — Return the body parsed as JSON. The word applies `chars` and then `json.parse`, so a body that is not UTF-8 or not JSON fails as those words fail.

#### Examples

```ecl
"POST" "https://example.com" http.request.new
"{\"n\":1}" http.request.with-body
http.request.json
# => {"n" 1}
```

## http.response

Words for the response dictionary `{status headers body}`, which `http.send` returns and which an `http.server` handler leaves. The words build a response, read its headers by name regardless of letter case, classify its status, and return updated copies. `valid?` accepts every well-shaped value. The wire rules that a server enforces (no 1xx status, reserved header names, no CR or LF) are checked by `http.server.render-response`. A word given a value that is not a response dictionary, a status outside `100...599`, or a name that is not a string raises `` `type ``.

### redirect
`( location -- response )` — Return a 302 response with `{"location" (location)}` as its headers and an empty body. A location that is not a string raises `` `type ``.

#### Examples

```ecl
"/login" http.response.redirect
# => {status 302 headers {"location" ("/login")} body ""}
```

### json
`( status value -- response )` — Return a response whose body is the value rendered with `json.emit` and whose headers are `{"content-type" ("application/json")}`. An invalid status raises `` `type ``, and a value that `json.emit` rejects fails as `json.emit` does.

#### Examples

```ecl
200 {"ok" true} http.response.json
# => {status 200 headers {"content-type" ("application/json")} body "{\"ok\":true}"}
```

### new
`( status -- response )` — Return `{status status headers {} body ""}`. A status outside `100...599` raises `` `type ``.

#### Examples

```ecl
204 http.response.new
# => {status 204 headers {} body ""}
```

### text
`( status string -- response )` — Return a response with the string as its body and `{"content-type" ("text/plain; charset=utf-8")}` as its headers. An invalid status, or a body that is not a string, raises `` `type ``.

#### Examples

```ecl
200 "hello" http.response.text
# => {status 200 headers {"content-type" ("text/plain; charset=utf-8")} body "hello"}
```

### not-found
`( -- response )` — Return 404 "not found" text.

#### Examples

```ecl
http.response.not-found
# => {status 404 headers {"content-type" ("text/plain; charset=utf-8")} body "not found"}
```

### valid?
`( value -- bool )` — Return 1 for a response dictionary: exactly `` `status ``, `` `headers ``, and `` `body ``, with an integer status in `100...599`, a headers dictionary from string names to a string or a list of strings, and a string or byte-list body. Return 0 for any other value; `valid?` never raises.

#### Examples

```ecl
200 http.response.new http.response.valid?
# => 1
{} http.response.valid?
# => 0
```

### class
`( response -- class )` — Return the status class: 2 for 200...299, 4 for 400...499, and so on.

#### Examples

```ecl
200 http.response.new http.response.class
# => 2
404 http.response.new http.response.class
# => 4
```

### header
`( response name -- values )` — Return every value of a header as a list, matching the name regardless of letter case; a string value counts as one value. Return `()` when the header is absent. A value that is not a response, or a name that is not a string, raises `` `type ``.

#### Examples

```ecl
200 "ok" http.response.text "Content-Type" http.response.header
# => ("text/plain; charset=utf-8")
```

### with-body
`( response body -- response )` — Return the response with a new string or byte-list body. A value of another kind raises `` `type ``.

#### Examples

```ecl
200 http.response.new "ok" http.response.with-body `body at
# => "ok"
```

### with-header
`( response name value -- response )` — Return the response with a value added under the header name exactly as given. The value is a string or a list of strings, and it is appended to any values already under that name; an existing string value, even the empty string, counts as one value. A name that is not a string, or a value of another kind, raises `` `type ``.

#### Examples

```ecl
200 http.response.new "X-Id" "7" http.response.with-header `headers at
# => {"X-Id" ("7")}
```

### with-headers
`( response headers -- response )` — Return the response with a headers dictionary merged over its own; a name on the right replaces the same name on the left exactly. A value that is not a dictionary from string names to header values raises `` `type ``.

#### Examples

```ecl
200 http.response.new {"X-A" "1" "X-B" "2"} http.response.with-headers `headers at
# => {"X-A" "1" "X-B" "2"}
```

### with-status
`( response status -- response )` — Return the response with a new status. An invalid status raises `` `type ``.

#### Examples

```ecl
200 http.response.new 201 http.response.with-status `status at
# => 201
```

### header?
`( response name -- bool )` — Return 1 when the response carries the header under any letter case.

#### Examples

```ecl
200 "ok" http.response.text "Content-Type" http.response.header?
# => 1
```

### ok?
`( response -- bool )` — Return 1 for a status in 200...299.

#### Examples

```ecl
200 http.response.new http.response.ok?
# => 1
404 http.response.new http.response.ok?
# => 0
```

## http.server

HTTP/1.1 serving over `net` connections, written in ECL. The module has no authority of its own: `@serve` takes a listener that the program already obtained through `net.listen`, so a program that cannot bind cannot serve, and every socket operation is one of the `net` words. The parsers, the response renderer, and `route` take and return ordinary values and never use a connection, so they can be used and tested without a socket. Requests and responses are the dictionaries `http.request` and `http.response` build and read.

A request is the dictionary `{method target path query headers body peer}`:

- `` `method `` and `` `target `` are the first two tokens of the request line, as strings;
- `` `path `` and `` `query `` are the target split at the first `?`, undecoded; `` `query `` is `""` when the target has no `?`;
- `` `headers `` is a dictionary from ASCII-lowercased header name to the list of its trimmed values in arrival order, so a repeated header keeps every value;
- `` `body `` is the exact byte list `Content-Length` specifies, `[]` when the request has none; and
- `` `peer `` is the peer's `address:port` formatted from `net.peer-address`, with an IPv6 address in brackets.

A response is the dictionary `{status headers body}` with exactly those keys: an integer status in `200...599`, since interim 1xx responses are not served, with an empty body when the status is 204, 205, or 304; a headers dictionary whose keys are strings and whose values are a string or a list of strings, written once per value in the given order and with the name as given; and a body that is a string, written as UTF-8, or a byte list. The names `content-length`, `connection`, and `transfer-encoding` are reserved in any letter case: the server writes `Content-Length` and `Connection: close` itself, and a response that contains one of them raises `` `domain ``. Header names must be nonempty HTTP tokens, and values may not contain CR, LF, NUL, or a control character other than tab, so a value built from request data cannot split the response.

Framing is HTTP/1.1 with `Content-Length` bodies only. The server responds to an HTTP/1.0 request in the same way, and only an HTTP/1.1 request must contain one `Host` header. The response to a HEAD request has the handler's status and headers and no body. The server responds to any `Transfer-Encoding` header with 411, and to a version other than `HTTP/1.1` or `HTTP/1.0` with 505. There is no keep-alive: every response contains `Connection: close`, and the connection is closed after the response has been written. TLS, chunked bodies, pipelining, and upgrades are the responsibility of a proxy in front of the server.

The `@serve` configuration is a dictionary whose keys are all optional; `{}` is valid. Each limit is an integer greater than zero.

- `` `max-header-bytes `` (default `32768`): the most bytes accepted before the CRLFCRLF that ends the head; more bytes receive a 431 response.
- `` `max-body-bytes `` (default `1048576`): the largest `Content-Length` accepted; a larger one receives a 413 response before any body byte is read.
- `` `max-in-flight `` (default `128`): the number of acceptor children, each handling one connection at a time.
- `` `read-timeout-ms `` (default `10000`): the deadline for reading one whole request, head and body; when it expires, the server responds with 408.
- `` `on-failure `` (default `(str io.eprint)`): a quotation `( error -- )` applied to the error dictionary of every request that receives a 500 response; a failure of the quotation itself is discarded.

When the server cannot serve a request, it responds with a minimal `text/plain` response that has one of the statuses below, and then it closes the connection:

- 400: a malformed request line; a header line without `:` or beginning with space or tab (obsolete folding); an HTTP/1.1 request without exactly one `Host` header of the form `uri-host [":" port]`; non-UTF-8 bytes in the head; a `Content-Length` that is not a digit string or whose repeated values differ; end of stream after some bytes arrived but before the head or the body is complete.
- 408: `` `read-timeout-ms `` elapses while the request is being read.
- 411: any `Transfer-Encoding` header.
- 413: `Content-Length` exceeds `` `max-body-bytes ``.
- 431: `` `max-header-bytes `` is exceeded before the head ends.
- 500: the handler fails, leaves other than exactly one value, or leaves a response `render-response` rejects.
- 505: a version other than `HTTP/1.1` or `HTTP/1.0`.

A peer that connects and closes without sending a byte, or that resets or otherwise fails during the read or the write, is closed silently: nothing is written and `` `on-failure `` is not applied.

The handler is a quotation with the contract `( request -- response )`. For each request, the server applies it as `[request] handler @attempt` in a fresh unit, so a handler's failure is data to the server, and the caller's stack never crosses the boundary. A successful handler leaves exactly one value, and `render-response` must accept that value. Any other outcome (a raised error, an empty or multi-valued result, or a malformed response) produces a 500 response, and the server applies the `` `on-failure `` quotation to the error dictionary. For a wrong result count, the error is a `` `contract `` error that reports the count. The serving unit and every other request in flight are unaffected. Every response the server writes, whether it is the handler's or the server's own, is validated in full before any byte is written.

`@serve` serves up to `` `max-in-flight `` connections at a time, each in a child unit that owns its connection, so a connection is closed on every path. Beyond that bound, and at the host's live-connection maximum, further connections wait in the kernel backlog.

`@serve` does not return. The serving unit ends only in two cases: when it is cancelled, and `@serve` raises `` `cancelled ``; or when an acceptor's `net.accept` fails, and `@serve` raises that error. An abortive close of the listener, such as `port.close`, cancels an accept in progress, while `port.shutdown` may instead make it raise `` `io `` for the closed backend. An accept that begins after the listener has closed raises `` `io ``. In either case, the ordinary task scope rules cancel every acceptor, reader, and handler child and wait for them, and every connection those children own is closed. The listener itself is not changed: `@serve` never calls `port.shutdown` on the listener it was given. The caller closes the listener explicitly or through its own task scope, and it may serve the listener again.

#### Examples

```ecl
{address "127.0.0.1" port 8080} net.listen `l def

([["GET" "/health" (pop 200 "ok" http.response.text)]
  ["GET" "/users/:id" ("id" http.request.param 200 swap http.response.text)]]
 http.server.route)
`handler def

l {read-timeout-ms 5000} (handler) http.server.@serve
```

### content-length
`( headers -- length )` — Return the request body length specified by a headers dictionary as `parse-headers` builds it: `0` when `content-length` is absent, otherwise the integer every occurrence spells, leading zeros allowed, so `{"content-length" ("5")}` returns 5. A value that is not a nonempty string of decimal digits, or repeated values that differ, raise `` `domain `` with `` `data {status 400} ``. A value too large for a 64-bit integer exceeds every body limit, so it raises `` `domain `` with `` `data {status 413} ``. A value that is not a dictionary raises `` `type ``.

#### Examples

```ecl
{"content-length" ("12")} http.server.content-length
# => 12
{} http.server.content-length
# => 0
```

### parse-headers
`( lines -- headers )` — Fold a list of header-line strings into a dictionary from ASCII-lowercased name to the list of its values in arrival order, so `("Host: a" "host: b")` yields `{"host" ("a" "b")}`. The name is the text before the first `:`, and the value is the rest with surrounding ASCII whitespace removed. `()` returns `{}`. A line that has no `:`, has an empty name or a name that contains whitespace, or begins with a space or tab (obsolete line folding) raises `` `domain `` with `` `data {status 400} ``. A value that is not a list, or a line that is not a string, raises `` `type ``.

#### Examples

```ecl
("Host: example.com" "X-Tag: a" "x-tag: b") http.server.parse-headers
# => {"host" ("example.com") "x-tag" ("a" "b")}
```

### parse-request-line
`( line -- request-line )` — Parse a request line such as `"GET /users?id=42 HTTP/1.1"` into `{method target path query version}`: three space-separated tokens, with `` `path `` and `` `query `` the target split at its first `?`, undecoded, and `` `query `` `""` when there is no `?`. Any other token count raises `` `domain `` with `` `data {status 400} ``, and a version other than `HTTP/1.1` or `HTTP/1.0` raises `` `domain `` with `` `data {status 505} ``. A value that is not a string raises `` `type ``.

#### Examples

```ecl
"GET /a?b=1 HTTP/1.1" http.server.parse-request-line
# => {method "GET" target "/a?b=1" path "/a" query "b=1" version "HTTP/1.1"}
```

### route
`( request routes -- response )` — Dispatch a request over a list of `[method pattern handler]` rows. The method is a string compared exactly against the request's `` `method ``. A pattern is a slash path such as `"/users/:id"` whose segments must equal the request's `` `path `` segments one for one, except that a segment beginning with `:` binds any nonempty path segment under its name in a string dictionary. The first row whose pattern and method both match has the request, with `` `params `` set to that dictionary, passed to its handler, which is applied inline with the contract `( request -- response )`. Middleware is composition: wrap the handler quotation with `cat`.

When some pattern matches but no matching row's method does, the result is `405 "method not allowed" text` with an `allow` header joining the matching rows' methods with `,`; when no pattern matches, the result is `http.response.not-found`. Every row is checked before any comparison: a routes value that is not a list raises `` `type ``; a row that is not a list of three elements raises `` `shape ``; and a method or pattern that is not a string, or a handler that is not a quotation, raises `` `type ``.

#### Examples

```ecl
{method "GET" path "/users/42"}
[["GET" "/users/:id" ("id" http.request.param 200 swap http.response.text)]]
http.server.route
# => {status 200 headers {"content-type" ("text/plain; charset=utf-8")} body "42"}
```

### render-response
`( response -- bytes )` — Validate a response dictionary in full and return the exact bytes the server writes for it: `HTTP/1.1 <status> <reason>` CRLF, one `name: value` line per header value in the given order with the name as given, so `{"set-cookie" ("a=1" "b=2")}` writes two lines, `Content-Length: <n>` CRLF (omitted for 204 and 304, whose length is not the empty body's), `Connection: close` CRLF, CRLF, then the body bytes, a string written as UTF-8. The reason phrase comes from a fixed table covering 200, 201, 204, 301, 302, 304, 400, 401, 403, 404, 405, 408, 411, 413, 431, 500, 503, and 505 and is empty for any other status, with the space before it always written. Every byte the server writes has passed this word.

A value that is not a dictionary raises `` `type ``. Each of the following raises `` `domain ``: keys other than exactly `` `status ``, `` `headers ``, and `` `body ``; a status that is not an integer in `200...599`, since interim 1xx responses are not served; a nonempty body with status 204, 205, or 304; a headers value that is not a dictionary; a header name that is not a nonempty string of HTTP token characters; a header value that is neither a string nor a list of strings, or that contains CR, LF, NUL, or a control character other than tab; a header whose lowercased name is `content-length`, `connection`, or `transfer-encoding`; and a body that is neither a string nor a list of integers in `0...255`.

#### Examples

```ecl
{status 200 headers {"set-cookie" ("a=1" "b=2")} body "ok"}
http.server.render-response chars
# => "HTTP/1.1 200 OK\u{d}\nset-cookie: a=1\u{d}\nset-cookie: b=2\u{d}\nContent-Length: 2\u{d}\nConnection: close\u{d}\n\u{d}\nok"
```

### @serve
`( listener config (handler: request -- response) -- )` — *Unit constructor*, the handler's effect enforced per request. Serve HTTP/1.1 requests from a `net` listener until the unit ends: accept in a loop and give each connection to a child unit that owns it. The child frames one request under the read deadline, applies the handler as `[request] handler @attempt` in a fresh unit, writes its single response with `Content-Length` and `Connection: close`, and closes the connection.

The request is the dictionary `{method target path query headers body peer}`: `` `method `` and `` `target `` are the request-line tokens; `` `path `` and `` `query `` are the target split at the first `?`, undecoded, with `` `query `` `""` when absent; `` `headers `` maps each ASCII-lowercased header name to the list of its trimmed values in arrival order; `` `body `` is the exact `Content-Length` byte list, `[]` when there is none; `` `peer `` is the peer's `address:port`, an IPv6 address in brackets. The response is the dictionary `{status headers body}` that `render-response` accepts; every byte written to a connection has passed `render-response`.

The configuration is a dictionary whose keys are all optional, so `{}` is valid. Each limit is an int greater than zero.
- `` `max-header-bytes `` (32768): the most head bytes accepted before the CRLFCRLF terminator; more bytes receive a 431 response.
- `` `max-body-bytes `` (1048576): the largest `Content-Length` accepted; a larger one receives a 413 response before any body byte is read.
- `` `max-in-flight `` (128): the most connections served at once; accepting waits until one finishes.
- `` `read-timeout-ms `` (10000): the deadline for reading one whole request; when it expires, the server responds with 408.
- `` `on-failure `` (`(str io.eprint)`): a `( error -- )` quotation applied to the error of every request that receives a 500 response; a failure of the quotation itself is discarded.

The response to a HEAD request has the handler's status and headers and no body. When the server cannot serve a request, it sends a minimal `text/plain` response and closes the connection: 400 for a malformed request line or header, an HTTP/1.1 request without exactly one well-formed Host header, non-UTF-8 head bytes, a bad `Content-Length`, or end of stream after some bytes; 411 for any `Transfer-Encoding`; 505 for a version other than HTTP/1.1 or HTTP/1.0; 431 and 413 for the size limits; 408 for the deadline; 500 when the handler fails, leaves other than one value, or leaves a response that `render-response` rejects, in which case `` `on-failure `` receives the error. The connection to a peer that sends nothing before closing, or that resets during the request, is closed silently.

The arguments are validated completely before any request is accepted. A listener that is not a port, a configuration that is not a dictionary, a handler that is not a quotation, a limit that is not an integer, or an `` `on-failure `` that is not a quotation raises `` `type ``. An unknown configuration key, or a limit that is not greater than zero, raises `` `domain ``. The word raises `` `cancelled `` when the serving unit is cancelled, and it re-raises an acceptor's `` `io `` failure of `net.accept`. Closing the listener ends an accept in progress with `` `io `` or `` `cancelled ``, and an accept that begins after closure raises `` `io ``. The task scope rules cancel every child and wait for it, and every connection a child owns is closed with that child. `@serve` never closes the listener; the caller closes it.

#### Examples

Serve requests from a listener until the enclosing unit ends or is cancelled:

```ecl
{address "127.0.0.1" port 8080} net.listen
{read-timeout-ms 5000}
(pop 200 "ok" http.response.text)
http.server.@serve
```

## io

Text over byte streams. Every word here that touches a stream encodes or decodes UTF-8 at that boundary, through `bytes` and `chars`; the console conveniences are the same words applied to `stream.out` and `stream.err`.

### debug
`( value label -- value )` — Print `label`, `": "`, and the value's pretty-printed representation plus newline, leaving the value on the stack.

#### Examples

```ecl
42 "n" io.debug
# Prints: n: 42
# => 42
```

### eprint
`( string -- )` — Write a string followed by a newline to standard error.

#### Examples

```ecl
"warning: retrying" io.eprint
# Writes "warning: retrying\n" to stderr.
```

### inspect
`( value -- value )` — Pretty-print a value while leaving it on the stack.

#### Examples

```ecl
[1 2 3] io.inspect
# Prints: [1 2 3]
# => [1 2 3]
```

### pp
`( value -- )` — Print any value and a newline as a diagnostic display. A string or list longer than 256 elements prints as an elision marker with its length, and a matrix prints one row per line.

#### Examples

```ecl
{a 1 b 2} io.pp
# Prints: {a 1 b 2}
```

### prin
`( string -- )` — Write a string to standard output without adding a newline.

#### Examples

```ecl
"a" io.prin "b" io.prin
# Writes "ab" to stdout with no trailing newline.
```

### print
`( string -- )` — Write a string followed by a newline to standard output.

#### Examples

```ecl
"hello" io.print
# Writes "hello\n" to stdout.
```

### read
`( stream -- string )` — Read a byte endpoint to EOF and decode it as UTF-8.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.read swap port.close
# Leaves the full UTF-8 contents of notes.txt.
```

### read-line
`( stream -- string )` — Read one line of UTF-8 text through its newline, newline included.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.read-line swap port.close
# Leaves the first line of notes.txt, including its trailing newline.
```

### stack
`( -- )` — Print each value in the currently visible operand window as a bottom-up indexed display block.

#### Examples

```ecl
10 20 io.stack
# Prints:
# [0] 10
# [1] 20
# => 10 20
```

### write
`( stream chardata -- )` — Encode string or list of strings `chardata` as UTF-8 and write it to a byte endpoint.

#### Examples

```ecl
stream.out "hello" io.write
# Writes "hello" to stdout without adding a newline.
```

### lines
`( stream -- strings )` — Read a byte endpoint to EOF and split the decoded text at every newline.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader dup io.lines swap port.close
# Leaves the lines of notes.txt as a list of strings.
```

### stdin
`( -- string )` — Read all of stdin as text.

#### Examples

Read all of standard input as a UTF-8 string:

```ecl
io.stdin
# Leaves the full contents of stdin.
```

### write-line
`( stream string -- )` — Encode `string` as UTF-8 and write it followed by a newline.

#### Examples

```ecl
stream.out "hello" io.write-line
# Writes "hello\n" to stdout.
```

## json

RFC 8259 JSON. `parse` reads JSON text into ECL values, and `emit` renders a value as JSON text.

### emit
`( value -- text )` — Render an ECL value as RFC 8259 JSON. Dict keys must be strings or symbols. The only symbols that may appear as values are `` `null ``, `` `true ``, and `` `false ``.

#### Examples

```ecl
{"a" (1 null true)} json.emit
# => "{\"a\":[1,null,true]}"
```

### parse
`( text -- value )` — Parse RFC 8259 JSON. Objects become string-keyed dicts, arrays become lists, in-range integral numbers become ints, and other numbers become floats. JSON null and booleans become the ordinary symbols `` `null ``, `` `true ``, and `` `false ``.

#### Examples

```ecl
"{\"a\":[1,null]}" json.parse
# => {"a" (1 `null)}
```

## net

TCP listeners and connections. A program may request any local IP literal and any port number, subject to operating-system restrictions and runtime resource limits. Port number zero requests an ephemeral port. Names are never resolved. An IPv4-mapped IPv6 literal is normalized to IPv4. Binding uses address reuse, so a closed connection in `TIME_WAIT` does not prevent binding the address again. However, two live listeners cannot hold the same address and port.

An accept occupies its operation lane, which serves accepts in the order they arrive, until it completes or is cancelled. Address queries use a separate control lane.

A task scope owns each listener and each connection. Keeping a port value or sending it to another task shares its use; only `@give` transfers ownership. A newly accepted connection remains provisionally owned by its exchange until `port.result` transfers it to the receiving task scope. If that transfer fails, the exchange keeps provisional ownership, and closing the unclaimed exchange closes the connection. An accepted connection is independent of its listener, and it stays open after the listener closes. When a task scope closes, it aborts its resources and waits until their socket cleanup has finished, even if copies of the port values are stored elsewhere.

A listener takes a connection from the kernel backlog only while an accept is active and connection capacity is available. When the connection capacity is full, an accept parks until a connection closes, and a waiting accept does not hold a connection permit. The resource's operation capacity also bounds how many operations may be admitted, and further callers park. Competing accepts receive distinct connections; a connection is never delivered to more than one of them. A peer that aborts before it is accepted is skipped. The runtime does not retry a failed operation or reopen a failed resource.

The byte endpoints carry exact integer bytes in `0...255`, and they do not decode text. Only one read may be pending on an endpoint at a time. Writes are performed in the order they begin, and each call's bytes stay contiguous while the bounded queue makes writers wait. `port.finish` on `net.output` rejects new writers. After the accepted writes and the queued bytes have been sent, it sends the end of output, and the input direction remains readable. Framing, TLS, encoding, and protocol limits are the responsibility of libraries. To apply a deadline, combine tasks with `task.await-for`, cancellation, and waiting for the task to finish.

### accept
`( listener -- connection )` — Wait for a peer, and claim the accepted connection for the calling task scope. An accepted connection remains usable after its listener closes. When the host connection capacity is full, `accept` waits until one closes. Competing accepts receive distinct connections. A value that is not a listener raises `` `type ``. An abortive close of the listener, such as `port.close`, cancels the accepts in progress; `port.shutdown` may instead make them raise `` `io `` for the closed backend. A new call after the listener has closed raises `` `io ``. Socket or buffer exhaustion and host failures raise `` `io ``. Cancelling an accept closes any connection that the exchange still owns provisionally, so no connection is lost before delivery. A completed exchange keeps its own result and its own cleanup, independently of the listener.

#### Examples

Accept one incoming TCP connection and close both the connection and listener:

```ecl
{address "127.0.0.1" port 8080} net.listen
dup net.accept
port.shutdown
port.shutdown
```

### input
`( connection -- stream )` — Return the connection's receiving direction as a readable byte stream for `stream.read`, `stream.read-line`, `stream.read-all`, and the `io` readers. Each call returns a new borrowed endpoint value for the same socket. A line reader's read-ahead belongs to the endpoint value, so read all lines through one value. The stream closes with the connection.

#### Examples

Read all UTF-8 text sent by a peer through the connection's input stream:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c net.input io.read
c port.shutdown
l port.shutdown
```

### listen
`( config -- listener )` — Bind a TCP listener. The configuration has exactly these two symbol-keyed fields, and neither has a default:
- `` `address ``: an IPv4 or IPv6 literal string without IPv6 brackets, such as `"127.0.0.1"`, `"::1"`, `"0.0.0.0"`, or `"::"`.
- `` `port ``: an integer in `0...65535`, such as `8080`; `0` requests an ephemeral port.

A loopback address accepts local connections. The wildcard addresses `"0.0.0.0"` and `"::"` bind the available interfaces of their address family, subject to operating-system restrictions. Hostnames are not resolved, so do not use a hostname such as `"localhost"`, a URL, or an address with an embedded port. Backlog and buffer capacities are runtime limits, not configuration fields. After binding port 0, read the assigned port with `net.local-address`.

The returned listener is already listening, and the calling task scope owns it. Use `net.accept` to accept connections. `port.shutdown` on a listener closes its socket and stops accepting, and the accepts already in progress end with `` `io `` or `` `cancelled ``. `port.shutdown` on a connection delivers the accepted writes to the kernel before it closes the socket, which does not prove that the peer received them. `port.close` closes abortively, and closing again has no effect. A configuration that is not a dictionary, or a field of the wrong type, raises `` `type ``. A missing or unknown field, an invalid literal or port, or exhausted listener capacity raises `` `domain ``. The structured-value limits of `port` also apply. A host bind or listen failure raises `` `io ``. A configuration failure includes the requested address, port, and reason where they are available; a controller or lifecycle failure reports the ordinary error kind and message.

This module provides listeners and accepted TCP connections, and it has no word for outbound connections. TCP is a byte stream: a read can return fewer bytes than requested, or combine data from several writes by the peer. Supply framing in the application, and assemble complete UTF-8 sequences before calling `chars`. For a write-side half-close that keeps the connection readable, use `dup net.output port.finish`.

#### Examples

Bind an ephemeral port and read back the assigned address:

```ecl
{address "127.0.0.1" port 0} net.listen
dup net.local-address
swap port.shutdown
# Leaves {address "127.0.0.1" port n}, where n is the assigned port.
```

A one-connection greeting server, which blocks until a peer connects. The
first `port.shutdown` delivers the queued bytes and closes the connection, and
the second `port.shutdown` closes the listener.

```ecl
{address "127.0.0.1" port 8080} net.listen
dup net.accept
dup "hello\n" bytes net.write
port.shutdown
port.shutdown
```

### local-address
`( resource -- address )` — Return `{address string port int}` for an open listener or connection. An IPv4 address is dotted-quad text, and an IPv6 address is RFC 5952 text without brackets. A listener bound to port 0 reports its assigned port. A connection accepted through a wildcard listener reports its actual local address. A resource of the wrong kind raises `` `type ``; a closed resource or a backend failure raises `` `io ``.

#### Examples

```ecl
{address "127.0.0.1" port 0} net.listen
dup net.local-address `address at
swap port.shutdown
# => "127.0.0.1"
```

### output
`( connection -- stream )` — Return the connection's sending direction as a writable byte stream for `stream.write` and `port.finish`. Finishing the stream sends the end of output after the accepted writes have been sent, and the input direction stays readable. Each call returns a new borrowed endpoint value for the same socket, and the stream closes with the connection.

#### Examples

Write a response and send TCP half-close while keeping the input side open:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c net.output dup "ok\n" io.write port.finish
c port.shutdown
l port.shutdown
```

### peer-address
`( connection -- address )` — Return the peer's address of an open connection, in the same `{address string port int}` shape and canonical text as `net.local-address`. A listener has no peer. A value that is not a connection raises `` `type ``; a closed connection or a backend failure raises `` `io ``.

#### Examples

Inspect the connected peer's `{address string port int}` dictionary:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept dup net.peer-address swap port.shutdown
l port.shutdown
```

### read
`( connection max -- bytes )` — Read at most `max` bytes, where `max` is a positive integer. The host receive capacity also limits the read. The read parks when no data is ready. A short read is normal and does not mark a message boundary. The result is a list of integers in `0...255`, or `[]` only at the end of input, and every later read also returns `[]`. A value of the wrong kind, or a `max` that is not an integer, raises `` `type ``; a `max` that is not positive raises `` `domain ``; an overlapping read raises `` `contract ``. Bytes already buffered are returned before a transport failure raises `` `io ``. An abortive close may discard buffered bytes. No text is decoded, so use `chars` only on complete UTF-8 sequences.

#### Examples

Read up to 1024 raw bytes from an accepted connection:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c 1024 net.read
c port.shutdown
l port.shutdown
```

### write
`( connection bytes -- )` — Queue `bytes`, a complete list of integers in `0...255`, for sending. Writes are served in the order they begin, and a write parks while the bounded queue is full. Each call's bytes stay contiguous, but TCP does not preserve message boundaries. Convert a string explicitly with `bytes`. A value that is not a list, or a string, raises `` `type ``; an element outside `0...255` raises `` `domain ``; finished output, a closed connection, a peer reset, or another transport failure raises `` `io ``. When `write` returns, the bytes have been accepted. That is separate from delivery, from the end of output, and from resource cleanup, and it does not prove that the peer received them. To send the end of output and keep reading input, use `net.output port.finish`.

#### Examples

Queue raw UTF-8 bytes on an accepted connection:

```ecl
{address "127.0.0.1" port 8080} net.listen `l set
l net.accept `c set
c "hello\n" bytes net.write
c port.shutdown
l port.shutdown
```

## path

Lexical operations over slash-separated path strings. Every argument and result is a string of Unicode scalar values; the separator is always `/`, and no word reads the filesystem, consults the working directory, follows links, or applies drive-letter, backslash, case-folding, or Unicode-normalization rules. Normalization is lexical: it never proves that a path stays within a directory, which is why `fs` accepts only the canonical grammar and enforces containment at its directory handles.

### absolute?
`( path -- bool )` — Return 1 exactly when the path begins with `/`.

#### Examples

```ecl
"/a/b" path.absolute?
# => 1
"a/b" path.absolute?
# => 0
```

### extension
`( path -- extension )` — Return the suffix beginning at the final dot of the last element, including the dot, or the empty string when that element has no dot: `.gz` for `x/y.tar.gz`, `.bashrc` for `.bashrc`, and `.` for `a.`.

#### Examples

```ecl
"x/y.tar.gz" path.extension
# => ".gz"
"README" path.extension
# => ""
```

### relative?
`( path -- bool )` — Return 1 when the path does not begin with `/`: the complement of `absolute?`.

#### Examples

```ecl
"a/b" path.relative?
# => 1
"/a/b" path.relative?
# => 0
```

### valid-relative?
`( path -- bool )` — Return 1 when the string is a canonical relative path accepted by `fs`: `.` alone, or nonempty components separated by single slashes with no `.`, `..`, or NUL component and no leading or trailing slash. This predicate never normalizes; normalize first when accepting untrusted text.

#### Examples

```ecl
"a/b.txt" path.valid-relative?
# => 1
"../a" path.valid-relative?
# => 0
```

### basename
`( path -- name )` — Return the last element after trailing slashes are removed: `/` for a path of only slashes and `.` for an empty path.

#### Examples

```ecl
"/a/b/c.ecl" path.basename
# => "c.ecl"
"/a/b/" path.basename
# => "b"
```

### normalize
`( path -- path )` — Lexically clean a slash path: collapse repeated separators and `.` components, resolve each `..` against a preceding component, keep leading `..` components in a relative path, clamp an absolute path at `/`, and return `.` for an empty result. Absolute paths remain absolute and relative paths remain relative.

#### Examples

```ecl
"a/./b/../c//d" path.normalize
# => "a/c/d"
"/../a/b" path.normalize
# => "/a/b"
```

### components
`( path -- components )` — Normalize the path and return its non-separator components as a list of strings. `.` and `/` yield an empty list; retained leading `..` components remain; absoluteness is observable only through `absolute?`.

#### Examples

```ecl
"/a/b/c" path.components
# => ("a" "b" "c")
"a/../b" path.components
# => ("b")
```

### dirname
`( path -- path )` — Return the normalized directory portion before the last slash, or `.` when the path has no slash. `dirname` of `/a` is `/`.

#### Examples

```ecl
"/a/b/c.ecl" path.dirname
# => "/a/b"
"file.ecl" path.dirname
# => "."
```

### join
`( segments -- path )` — Join a list of string segments with `/` and normalize the result. Empty segments are ignored; an empty or all-empty list yields `.`. A value that is not a list, or a member that is not a string, raises `` `type ``.

#### Examples

```ecl
["a" "b" "c.ecl"] path.join
# => "a/b/c.ecl"
["/a" "../b"] path.join
# => "/b"
```

## port

Words that open host resources and run operations on them. A library exports its factories, operation selectors, and endpoint selectors as opaque `` `port `` values in ordinary bindings. Each lookup of the same binding returns the same port value. A selector belongs to the module instance that issued it and to one resource kind. Using a selector with a resource of another kind, or using the wrong kind of port where a selector is expected, raises `` `type ``. Factories and selectors are borrowed: no task scope owns them, so `@give` cannot transfer them.

An exchange is an opaque `` `port `` value for one running operation, and a task scope owns it. An exchange outlives the invocation that created it. Keeping the exchange value or sending it to another task shares its use; only `@give` transfers its ownership. When the owning task scope exits, the exchange aborts its outstanding work, and the exit waits until the exchange's cancellation cleanup has finished.

A result or a message may contain new child resources. Those children remain provisionally owned until `port.result` or `port.receive` succeeds. A successful claim transfers all of the attached children to the receiving task scope at once. If that transfer fails, the result or message keeps its children, and their owners do not change. Discarding an unclaimed result or a queued message closes its provisional children, and the exchange's cleanup waits until those children have been destroyed. A port that already had an owner before it was attached shares its use and keeps its owner. Each child declares whether it depends on the parent that issued it. Closing a parent closes its dependent children and waits for them, even after `@give` has moved them. An independent child remains usable in the task scope that received it. A closed child remains an opaque value that keeps its identity.

For a TCP listener, `port.shutdown` closes the listener. For a TCP connection, `port.shutdown` first delivers the writes that the connection has accepted, and then it closes the socket. A connection that a listener accepted remains open when the listener closes. `port.close` may discard connection bytes that are still queued. Both words wait until the socket's cleanup has finished. For a process, `port.shutdown` requests termination of the process group, escalating as the host's policy specifies, and `port.close` requests that the process group be killed at once. Both words wait until the process cleanup has finished, including any pipe transfer that is blocked. A process wait exchange that has completed remains observable after the resource closes, but a new wait operation requires an open resource.

`port.await` and `port.result` raise `` `cancelled `` for a cancelled exchange. Observing an exchange does not consume its result. An operation that produces only stream output has `[]` as its result. Finishing input, reaching the end of output, completion, and cleanup are four separate events. When an operation is cancelled while it runs, its operation lane becomes free only after the controller acknowledges the cancellation and returns. A controller that cannot restore a reusable state closes its resource.

An endpoint belongs either to a resource or to one exchange. An endpoint of a resource keeps its direction and its buffered data after an exchange completes. Finishing that endpoint, or closing its resource, ends that direction. A message may contain a sender, which the recipient uses to reply to a request from the resource's backend. Such a sender permits only its own direction. The issuing library's protocol defines request identifiers, notifications, and the order of responses. An endpoint keeps the identity of its source, and `@give` cannot transfer an endpoint separately from its source. An endpoint selector of another resource kind, or a read or write in the wrong direction, raises `` `type ``. An endpoint that its source does not permit raises `` `domain ``. A program can read buffered output before the terminal failure is raised. After a read returns the end of input, every later read also returns the end of input, even if the exchange later fails or the resource is cleaned up. When the consumer of an input exits early, the writers that are blocked on that input wake and raise `` `io ``. Waiting for completion does not drain the outputs, so a program that streams independent outputs must drain them concurrently when the operation needs that in order to make progress.

`port.call` is written in ECL from the other words of this module. It closes the exchange before it returns the result or re-raises the exchange's terminal error, and it does not change the resource's owner.

A configuration or an initial request may contain integers, floats, characters, symbols, lists, dictionaries, and ports. An executable word, a task, or a module anywhere inside the value raises `` `type ``. Each value is limited to 64 KiB of scalar and text bytes, 4,096 nodes, and 16 port occurrences. A value that exceeds a limit raises `` `overflow `` before the resource is initialized or the operation is accepted. Including an existing resource in a request shares its use and does not transfer its ownership.

Messages and terminal results have the same limits as requests. By default, each endpoint holds at most 16 messages, and all endpoints of a resource share a budget of 1 MiB of message bytes. A message that a controller holds keeps its reserved capacity until the controller forwards it, returns it as a result, or discards it, so the controller can forward a message even when the shared budget is full. A message larger than the resource's whole byte budget raises `` `overflow ``. When the budget is only temporarily full, the sender parks until capacity is available. Receivers compete for messages: each message goes to one receiver and is not broadcast. If the event for a message cannot be constructed, the message stays queued. A receiver whose task scope has begun closing cannot consume a message or a result: the claim raises `` `cancelled `` and does not consume the message or result. An abortive close, by `port.close` or by the owning task scope exiting, discards queued messages and unclaimed results, and a later claim of a discarded successful result raises `` `io ``. Reading completion can be repeated. A port that already existed before it was placed in a message shares its use and keeps its owner.

#### Operations

| Word | Effect | Contract |
|---|---|---|
| `port.open` | `( factory config -- resource )` | Initialize a resource and transfer it to the calling task scope. If initialization fails, the word waits until the resource's cleanup has finished before it raises. |
| `port.begin` | `( resource operation request -- exchange )` | Begin a registered operation on its declared operation lane, which serves operations in the order they arrive. The word parks while the lane's capacity is full. |
| `port.call` | `( resource operation request -- value )` | Begin an operation, claim its result, and close the exchange. Use it only when the operation needs no streaming input or output. |
| `port.endpoint` | `( source selector -- endpoint )` | Return a borrowed endpoint for one direction. The resource must support the endpoint, or the exchange's operation must permit it. Registered byte endpoints and message endpoints are supported, and a byte endpoint is a stream for the `stream` words. |
| `port.send` | `( sender message -- )` | Queue one complete structured message: the whole message is queued, or none of it is. The word parks while the queue is full. An empty value is a valid message. |
| `port.receive` | `( receiver -- event )` | Return `{kind message value value}` or `{kind eof}`. A receive that overlaps another receive on the same endpoint raises `` `contract ``. |
| `port.finish` | `( endpoint -- )` | Finish a writable byte endpoint or a message sender. After the accepted writes or sends are delivered, its reader reads the end of input or receives `{kind eof}`. Finishing it again has no effect, and a later write or send raises `` `io ``. |
| `port.await` | `( exchange -- )` | Wait for successful completion, or raise the terminal error. The word may be repeated, and it does not drain output. |
| `port.result` | `( exchange -- value )` | Wait, and claim the terminal result. A result can be claimed once; a later claim of a successful result raises `` `contract ``. |
| `port.cancel` | `( exchange -- )` | Request cancellation; requesting it again has no effect. Completion can still be awaited, and it happens only after the controller returns. |
| `port.shutdown` | `( resource -- )` | Stop accepting new operations, perform the kind's registered graceful shutdown, and wait until cleanup has finished. A resource whose kind has no graceful shutdown raises `` `domain ``. A repeated call has the same outcome. |
| `port.close` | `( resource-or-exchange -- )` | Abort, and wait until cleanup has finished. Closing any resource or exchange again has no effect. |

### await
`( exchange -- )` — Wait until `exchange` completes, without consuming its result or draining its output.

#### Examples

Wait for an exchange to finish without claiming its result:

```ecl
resource operation request port.begin `ex set
ex port.await
ex port.close
```

### begin
`( resource operation request -- exchange )` — Begin the operation that `operation` selects on `resource`, with `request` as its parameters, and return the exchange. `request` must fit the structured-value limits.

#### Examples

Start an asynchronous port operation and claim its result later:

```ecl
resource operation request port.begin `ex set
ex port.result
ex port.close
```

### call
`( resource operation request -- value )` — Begin an operation, claim its result, and close the exchange. The exchange is closed before `call` returns the result or re-raises the exchange's error. Use `call` only when the operation needs no streaming input or output.

#### Examples

Run a single request/response port operation and close its exchange
automatically:

```ecl
resource operation request port.call
```

### cancel
`( exchange -- )` — Request cancellation of `exchange`. The exchange's completion can still be awaited afterward.

#### Examples

Request cancellation of a running exchange and wait for cleanup:

```ecl
resource operation request port.begin `ex set
ex port.cancel
ex port.close
```

### close
`( resource-or-exchange -- )` — Abort a resource or an exchange, and wait until its cleanup has finished. Closing it again has no effect.

#### Examples

Abort and clean up a port resource immediately:

```ecl
{address "127.0.0.1" port 0} net.listen
port.close
```

### endpoint
`( source selector -- endpoint )` — Return the endpoint of `source` that `selector` selects. The endpoint is borrowed from `source` and permits only the operations of its direction. A source that does not support the endpoint raises `` `domain ``.

#### Examples

Borrow a directional endpoint from a resource or exchange using a library
selector:

```ecl
resource selector port.endpoint
```

### finish
`( endpoint -- )` — Finish a writable endpoint. After the writes or sends that it has already accepted are delivered, a byte reader reads the end of input and a message receiver receives `{kind eof}`. Finishing the endpoint again has no effect, and a later write or send raises `` `io ``.

#### Examples

Signal end-of-input on a process's stdin pipe so the child sees EOF:

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hi" bytes proc.write
p proc.stdin port.finish
p 64 proc.read-stdout chars
p port.close
# => "hi"
```

### open
`( factory config -- resource )` — Initialize a resource of the factory's registered kind from `config`. The calling task scope owns the resource.

#### Examples

Initialize a resource from a library's factory port and configuration:

```ecl
factory config port.open `res set
res port.close
```

### receive
`( receiver -- event )` — Receive the next message as `{kind message value value}`, or `{kind eof}`. Only one receiver may wait on an endpoint at a time; a second receiver raises `` `contract ``.

#### Examples

Receive the next structured message event (`{kind message value v}` or
`{kind eof}`) from a message receiver endpoint:

```ecl
receiver port.receive
```

### result
`( exchange -- value )` — Wait until `exchange` completes, and claim its result. A result can be claimed only once; a later claim raises `` `contract ``.

#### Examples

Wait for an exchange to finish and claim its terminal result once:

```ecl
resource operation request port.begin `ex set
ex port.result
ex port.close
```

### send
`( sender message -- )` — Queue `message` on `sender` as one message: the whole message is queued, or none of it is. An empty value is a valid message. `message` must fit the structured-value limits.

#### Examples

Queue one complete structured message on a message sender endpoint:

```ecl
sender {kind ping} port.send
```

### shutdown
`( resource -- )` — Shut `resource` down gracefully, as its kind specifies, and wait until its cleanup has finished. A resource whose kind has no graceful shutdown raises `` `domain ``.

#### Examples

Gracefully shut down a TCP listener and wait for cleanup:

```ecl
{address "127.0.0.1" port 0} net.listen
port.shutdown
```

## proc

Subprocess ports. The number of live processes, the queue sizes, and the capture sizes are bounded. Creating a process is an ordinary standard-library operation, and the operating system decides whether the program may run a given executable.

`proc.spawn` creates a process resource, subject to the structured-value limits of `port` and to the process limits. The resource supports the words of this module and the lifecycle words of `port`.

`proc.wait` runs on its own operation lane, which serves waits in the order they arrive. `proc.terminate` and `proc.kill` share a separate control lane, and they do not wait for the process to exit. Cancelling a wait leaves the process running. When the process exits, the resource stays open for further operations. Closing the resource prevents new operations and waits until the backend's cleanup has finished.

`proc.stdin`, `proc.stdout`, and `proc.stderr` return the process's byte streams as borrowed endpoints. The stdin endpoint permits writing and finishing, so `stream.write` and `port.finish` work on it. The stdout and stderr endpoints permit reading, so `stream.read`, `stream.read-line`, `stream.read-all`, and the `io` readers work on them. Because an endpoint is borrowed, `port.close` on it raises `` `type ``; close the resource instead. The endpoints follow the same rules for bytes, end of input, and single readers as the corresponding process words. Finishing stdin delivers the bytes already accepted and then closes that direction. Finishing stdin again has no effect, and every later write, including an empty write, is rejected. An endpoint permits its operations but does not own the resource, and `@give` cannot transfer it.

A spawn specification is a dictionary whose keys are symbols. Its only fields are `` `executable `` (required), `` `args ``, `` `cwd ``, and `` `env ``. The nested environment dictionary uses **string** keys.

Paths, arguments, and environment strings cannot contain NUL. Environment names must be nonempty and contain no `=`. The child inherits nothing from the interpreter's environment: its environment is exactly `` `env ``, and a specification without `` `env `` starts the child with an empty environment. Forward a host variable explicitly with `getenv`, for example `{} "HOME" dup getenv put`. There is no shell-command form, no expansion, and no `PATH` search, so spaces and shell metacharacters in an argument are passed literally. An unknown field or a missing `` `executable `` raises `` `domain ``. A key that is not a symbol, or a field of the wrong type, raises `` `type ``. An invalid field value raises `` `domain ``. The specification is validated before the process is created.

Prefer `proc.run` when the output fits a known bound. With `proc.spawn`, a program must feed stdin and drain **both** output pipes concurrently when the pipes can fill. A child may wait for the end of stdin before it exits, so finish stdin with `proc.stdin port.finish` after feeding it. `proc.wait` does not drain output, so a program that waits before it drains can deadlock on a full pipe. One read may split a text character or an application message across chunks. Close the resource with `port.close` after use, because waiting for exit does not close it.

Bytes are ordinary lists of integers in `0...255`. Process streams do not decode Unicode. A process resource is an opaque `` `port `` value that prints as `<port:N>`. It does not expose the process id, and it cannot be passed through JSON. Native words can read its opaque identity and forward it.

#### Spawn specification

| Field | Value | Required / default |
| --- | --- | --- |
| `` `executable `` | Absolute executable path string; no `PATH` lookup | Required |
| `` `args `` | List of argument strings, excluding the executable name | `[]` |
| `` `cwd `` | Absolute directory path string without `.` or `..` components | Startup working directory |
| `` `env `` | String-to-string dictionary, for example `{"LANG" "C"}` | `{}`; the child's complete environment |

#### Examples

On a POSIX host with `/bin/cat`, capture a byte-exact round trip:

```ecl
{executable "/bin/cat" stdin [104 101 108 108 111 10]} proc.run
# {term {kind exited code 0} stdout [104 101 108 108 111 10] stderr []}
```

A fuller specification adds arguments, a working directory, and environment:

```ecl
{executable "/bin/echo"
 `args ["hello world"]
 `cwd "/tmp"
 `env {"LANG" "C"}
 `stdout-limit 4096
 `stderr-limit 4096
 `timeout-ms 1000} proc.run
`stdout at chars
# "hello world\n"
```

These examples require the executables and directory they use to exist, and the
host to permit the requested paths and capture bounds. Use `bytes` to encode
text for stdin and `chars` to decode complete UTF-8 output. Arbitrary process
output may not be valid UTF-8.

### kill
`( resource -- )` — Request forced termination of the process group, and arrange for the direct child to be reaped. `kill` does not wait for exit. Calling `kill` again has no further effect, and it is safe after the process has exited on its own, as long as the resource is open. Use `proc.wait` to wait for termination, and `port.close` to close the resource and wait for cleanup.

#### Examples

Force-terminate a running child process group and wait for its status:

```ecl
{executable "/bin/sleep" args ("10")} proc.spawn `p set
p proc.kill
p proc.wait `kind at
p port.close
# => signaled
```

### spawn
`( spec -- resource )` — Start the executable that `spec` specifies, with pipes for stdin, stdout, and stderr, and return the process resource. `spec` is a symbol-keyed dictionary:
- `` `executable ``, required: an absolute path string.
- `` `args ``: a list of argument strings, default `[]`; it excludes the executable name.
- `` `cwd ``: an absolute path string without `.` or `..` components, default the host-configured starting directory.
- `` `env ``: a string-to-string dictionary that is the child's complete environment, default `{}`. Nothing is inherited; forward host variables explicitly with `getenv`.

Strings must not contain NUL, and environment names must be nonempty and contain no `=`. There is no shell expansion and no `PATH` search. An unknown field, an invalid value, or denied authority raises `` `domain ``; a field of the wrong type raises `` `type ``; a launch failure raises `` `io ``.

The child, its process group, its pipe tasks, and its membership in the calling task scope are all established before `spawn` returns the port. The calling task scope owns the live child. When that task scope closes, it signals the process group and waits until the child is reaped, even if a copy of the port value is stored elsewhere. Returning or storing the port does not change its owner. Only `@give` changes the owner, and the unit that receives the port kills the process group when that unit ends. Use `proc.run` for bounded capture, or drain both output streams concurrently.

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hi" bytes proc.write
p proc.stdin port.finish
p proc.stdout io.read
p proc.wait pop
p port.close
# => "hi"
```

### stderr
`( resource -- stream )` — Return the process's stderr as a readable byte endpoint. It follows the same rules as `stdout`.

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo err >&2")} proc.spawn `p set
p proc.stderr io.read
p proc.wait pop
p port.close
# => "err\n"
```

### stdin
`( resource -- stream )` — Return the process's stdin as a writable byte endpoint for `stream.write` and `port.finish`. Each call returns a new borrowed endpoint value for the same pipe. The pipe closes with the process resource, so `port.close` on the endpoint raises `` `type ``.

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p proc.stdin dup "hi" io.write port.finish
p proc.stdout io.read
p proc.wait pop
p port.close
# => "hi"
```

### stdout
`( resource -- stream )` — Return the process's stdout as a readable byte endpoint for `stream.read`, `stream.read-line`, `stream.read-all`, and the `io` readers. Each call returns a new borrowed endpoint value for the same pipe. A line reader's read-ahead belongs to the endpoint value, so read all lines through one value. Drain stderr concurrently when it can fill, or use `proc.run` to capture both streams.

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo out")} proc.spawn `p set
p proc.stdout io.read
p proc.wait pop
p port.close
# => "out\n"
```

### terminate
`( resource -- )` — Request ordinary termination of the process group, and return without waiting for exit. During cleanup, the termination escalates to forced termination when needed. Calling `terminate` again has no further effect, and it is safe after the process has exited on its own, as long as the resource is open. Use `proc.wait` to wait for termination, and `port.close` to close the resource and wait for cleanup.

#### Examples

Request ordinary termination of a child process group and wait for exit:

```ecl
{executable "/bin/sleep" args ("10")} proc.spawn `p set
p proc.terminate
p proc.wait `kind at
p port.close
# => signaled
```

### wait
`( resource -- termination )` — Park until the direct child terminates, and return its termination as one of these dictionaries:
- `{kind exited code n}`;
- `{kind signaled signal n}`;
- `{kind stopped signal n}`; or
- `{kind unknown status n}`.

`wait` does not drain stdout or stderr. Every waiter, and every later call, receives the same dictionary. A nonzero exit code is ordinary termination data, not an ECL error. A pipe failure raises `` `io ``. Full output pipes can prevent the child from exiting, so drain both pipes concurrently or use `proc.run`. `wait` requires an open resource. After the resource closes, a program can await a wait exchange that completed earlier, but it cannot begin another wait. `wait` leaves the resource open; use `port.close` to close it and wait for cleanup.

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p proc.stdin port.finish
p proc.wait
p port.close
# => {kind exited code 0}
```

### read-stderr
`( resource max -- bytes )` — Read at most `max` bytes from stderr, where `max` is a positive integer. The read parks when no data is ready. The result is a list of integers in `0...255`, and it may be shorter than `max`. The result `[]` means the end of output, and every later read also returns `[]`. A `max` that is not an integer raises `` `type ``, and a `max` that is not positive raises `` `domain ``. Only one stderr read may be pending at a time, so an overlapping read raises `` `contract ``. A pipe failure raises `` `io ``. Drain stdout concurrently when it can fill, or use `proc.run` to capture both streams.

#### Examples

```ecl
{executable "/bin/sh" args ("-c" "echo err >&2")} proc.spawn `p set
p 64 proc.read-stderr chars
p proc.wait pop
p port.close
# => "err\n"
```

### read-stdout
`( resource max -- bytes )` — Read at most `max` bytes from stdout, where `max` is a positive integer. The read parks when no data is ready. The result is a list of integers in `0...255`, and it may be shorter than `max`. The result `[]` means the end of output, and every later read also returns `[]`. A `max` that is not an integer raises `` `type ``, and a `max` that is not positive raises `` `domain ``. Only one stdout read may be pending at a time, so an overlapping read raises `` `contract ``. A pipe failure raises `` `io ``. Use `chars` to decode UTF-8. Drain stderr concurrently when it can fill, or use `proc.run` to capture both streams.

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hi" bytes proc.write
p proc.stdin port.finish
p 64 proc.read-stdout chars
p proc.wait pop
p port.close
# => "hi"
```

### write
`( resource bytes -- )` — Queue `bytes`, a list of integers in `0...255`, for the process's stdin. The write parks while the bounded queue is full. Convert text with `bytes`. Concurrent calls are served in the order in which they reach the scheduler, and each call's bytes stay contiguous. A value that is not a list raises `` `type ``; an element outside `0...255` raises `` `domain ``; a write to a finished, closed, or broken stdin raises `` `io ``. When `write` returns, the bytes have been accepted, but they may not all have reached the child yet. Drain stdout and stderr concurrently to avoid a pipe deadlock.

#### Examples

```ecl
{executable "/bin/cat"} proc.spawn `p set
p "hello" bytes proc.write
p proc.stdin port.finish
p 64 proc.read-stdout chars
p proc.wait pop
p port.close
# => "hello"
```

### run
`( spec -- result )` — Run a process to completion and return `{term termination stdout stdout-bytes stderr stderr-bytes}`. `run` spawns the process through the ordinary port controller, writes all of stdin while it drains stdout and stderr concurrently, waits until the direct child is reaped, and waits for cleanup. `spec` takes the `proc.spawn` fields, under the same rules for paths, strings, and host authority, plus these optional run-only fields, which `proc.spawn` rejects:
- `` `stdin ``: a list of integer bytes in `0...255`, default `[]`; convert a string with `bytes`.
- `` `stdout-limit ``: a nonnegative integer maximum of total captured stdout bytes, default the host stdout capture maximum.
- `` `stderr-limit ``: a nonnegative integer maximum of total captured stderr bytes, default the host stderr capture maximum.
- `` `timeout-ms ``: a nonnegative integer deadline in milliseconds that covers spawning and execution. Without it, the process has no deadline, but cancellation still applies.

Each capture limit must be no larger than its host maximum, and a limit of zero permits only empty output on that stream. Stdin is finished after it is written, even when `` `stdin `` is omitted. The result always contains all three keys: `` `term `` has the `proc.wait` shape, and `` `stdout `` and `` `stderr `` are byte lists, which are empty when nothing was captured. A nonzero exit code is returned as data, so inspect `` `term `` to decide whether the command succeeded, and decode output explicitly with `chars`.

When a capture exceeds its limit, `run` kills and cleans up the process, and then raises `` `overflow ``. When the deadline expires, `run` does the same and then raises `` `timeout ``. When the task is cancelled, `run` raises `` `cancelled ``, also after cleanup has finished. A field of the wrong type raises `` `type ``; an invalid value or denied authority raises `` `domain ``; a failure to spawn, a pipe failure, broken input, or a failure to reap raises `` `io ``. The deadline covers the child task that opens and runs the process. Each output collector enforces its own limit, and a collector that fails cancels the remaining work and waits for the resource's cleanup. Writing stdin successfully does not mean that the pipe has delivered the bytes, so a pipe that breaks later still fails the run.

#### Examples

```ecl
{executable "/bin/cat"} `stdin "hello" bytes put proc.run
`stdout at chars
# => "hello"
```

## rand

Explicit-state pseudorandom draws are pure except for `entropy`; see [Randomness](SPEC.md#randomness). The state is `[key counter]`, and every draw returns the advanced state alongside its result. An ambient generator is an agent holding that state: ``[0 0] agent.start `rng set`` then `rng (5 rand.int) agent.call`.

### deal
`( state count pool -- state results )` — Draw `count` distinct ints in `[0, pool)` without replacement.

#### Examples

```ecl
[7 0] 3 10 rand.deal pair
# => ([7 3] [7 0 4])
```

### entropy
`( -- key )` — Read one int from the host CSPRNG.

#### Examples

Seed a generator state from host entropy:

```ecl
rand.entropy 0 pair
# Leaves [key 0], where key is drawn from the host CSPRNG.
```

### float
`( state -- state result )` — Draw one uniform float in `[0, 1)`.

#### Examples

```ecl
[0 0] rand.float pair
# => ([0 1] 0.8833108082136426)
```

### int
`( state bound -- state result )` — Draw one unbiased uniform int in `[0, bound)`.

#### Examples

```ecl
[0 0] 100 rand.int pair
# => ([0 1] 35)
```

### ints
`( state count bound -- state results )` — Draw `count` uniform ints in `[0, bound)`, advancing the state by `count`.

#### Examples

```ecl
[7 0] 4 6 rand.ints pair
# => ([7 4] [3 0 0 3])
```

### shuffle
`( state values -- state values )` — Return a uniformly selected permutation of `values`.

#### Examples

```ecl
[7 0] [10 20 30 40] rand.shuffle pair
# => ([7 4] [40 20 30 10])
```

## result

Operations on the conventional `result` dict.

### err
`( error -- result )` — Wrap `error` in an unsuccessful result dict.

#### Examples

```ecl
`io error.new result.err
# => {err {kind io}}
```

### ok
`( values -- result )` — Wrap `values` in a successful result dict.

#### Examples

```ecl
[1 2] result.ok
# => {ok [1 2]}
```

### either
`( result on-ok on-err -- ... )` — If `result` is successful, apply `on-ok` to its values. Otherwise, apply `on-err` to its error.

#### Examples

```ecl
{kind io} result.err (first) (`kind at) result.either
# => io
```

### err?
`( result -- bool )` — Return 1 when a result is unsuccessful.

#### Examples

```ecl
`io error.new result.err result.err?
# => 1
[1] result.ok result.err?
# => 0
```

### map
`( result quotation -- result )` — If `result` is successful, then apply `quotation` to its values in a new unit and return a new result. Otherwise return `result` unchanged.

#### Examples

```ecl
[2 3] result.ok (+) result.map
# => {ok [5]}
```

### map-err
`( result (q: error -- error) -- result )` — If `result` is successful, return it unchanged. Otherwise apply `q` to its error and return a new unsuccessful result.

#### Examples

```ecl
`io error.new result.err ("retry" error.with-message) result.map-err
# => {err {kind io msg "retry"}}
```

### ok?
`( result -- bool )` — Return 1 when a result is successful.

#### Examples

```ecl
[1] result.ok result.ok?
# => 1
`io error.new result.err result.ok?
# => 0
```

### or-default
`( result default -- value )` — If `result` is successful, extract the success values; otherwise return `default`.

#### Examples

```ecl
[42] result.ok [0] result.or-default
# => [42]
`io error.new result.err [0] result.or-default
# => [0]
```

### or-raise
`( result -- values )` — If `result` is successful, extract the success values; otherwise raise its error.

#### Examples

```ecl
[42] result.ok result.or-raise
# => [42]
```

### recover
`( result quotation -- result )` — If `result` is successful, return it unchanged. Otherwise apply `quotation` to its error and return a new result.

#### Examples

```ecl
`io error.new result.err (pop 0) result.recover
# => {ok [0]}
```

### all
`( results -- result )` — Return the leftmost unsuccessful element of `results`, or a successful result containing the success values of all of `results`.

#### Examples

```ecl
({ok [1]} {ok [2]}) result.all
# => {ok ([1] [2])}
({ok [1]} {err {kind io}}) result.all
# => {err {kind io}}
```

### partition
`( results -- successes errors )` — Partition results into success lists and error dicts, both in input order, without re-raising.

#### Examples

```ecl
({ok [1]} {err {kind io}} {ok [2]}) result.partition pair
# => (([1] [2]) ({kind io}))
```

### recover-kinds
`( result kinds quotation -- result )` — Recover an unsuccessful result only when its kind is in `kinds`. Return every other result unchanged.

#### Examples

```ecl
{kind io} result.err [io timeout] (pop 99 wrap) result.recover-kinds
# => {ok ([99])}
```

## source

Inert inspection of ECL source: what a source declares, found by the reader's discovery rule without evaluating it.

### declarations
`( quotation -- list )` — Inspect parsed source without executing it, and return the symbols that immediately precede top-level `@defm` words, in source order. Duplicate names are kept, and each name is reported as it is spelled, without checking the namespace or export rules. Computed names, and declarations inside quotations, lists, dictionaries, strings, or comments, are ignored.

#### Examples

```ecl
"() `example @defm" parse source.declarations
# => (`example)
```

## str

Operations on strings.

### format
`( values template -- string )` — Interpolate positional `{}` placeholders. Strings are rendered verbatim; other values are rendered with `str`. Use `{{` and `}}` to emit literal braces.

#### Examples

```ecl
["Ada" 2] "name={} n={}" str.format
# => "name=Ada n=2"
```

### join
`( strings separator -- string )` — Join `strings` with `separator`.

#### Examples

```ecl
["a" "b" "c"] "-" str.join
# => "a-b-c"
```

### split
`( string separator -- parts )` — Split `string` at every occurrence of `separator`. When `separator` is "", `parts` is a list of single-codepoint strings.

#### Examples

```ecl
"a,b,c" "," str.split
# => ("a" "b" "c")
```

### str?
`( value -- bool )` — Return 1 when `value` is a list of chars.

#### Examples

```ecl
"abc" str.str?
# => 1
[97 98 99] str.str?
# => 0
```

### lower
`( string -- string )` — Lowercase the ASCII codepoints in `string`.

#### Examples

```ecl
"Hello, Wörld!" str.lower
# => "hello, wörld!"
```

### trim
`( string -- string )` — Remove ASCII whitespace from both ends of a string.

#### Examples

```ecl
"  hello  " str.trim
# => "hello"
```

### trim-left
`( string -- string )` — Remove leading ASCII whitespace.

#### Examples

```ecl
"  hello  " str.trim-left
# => "hello  "
```

### trim-right
`( string -- string )` — Remove trailing ASCII whitespace.

#### Examples

```ecl
"  hello  " str.trim-right
# => "  hello"
```

### upper
`( string -- string )` — Uppercase the ASCII codepoints in `string`.

#### Examples

```ecl
"Hello, wörld!" str.upper
# => "HELLO, WöRLD!"
```

### contains?
`( string needle -- bool )` — Return 1 when `needle` occurs anywhere in `string`. Return 1 if `needle` is "".

#### Examples

```ecl
"hello" "ell" str.contains?
# => 1
```

### ends?
`( string suffix -- bool )` — Return 1 when `string` ends with `suffix`.

#### Examples

```ecl
"main.ecl" ".ecl" str.ends?
# => 1
"main.ecl" ".zig" str.ends?
# => 0
```

### index-of
`( string needle -- index )` — Return the index of `needle`'s first occurrence in `string`, or the length of `string` when `needle` does not occur. Return 0 when `needle` is "".

#### Examples

```ecl
"banana" "na" str.index-of
# => 2
"banana" "xy" str.index-of
# => 6
```

### repeat
`( string count -- string )` — Concatenate `count` copies of `string`.

#### Examples

```ecl
"ab" 3 str.repeat
# => "ababab"
```

### replace
`( string needle replacement -- string )` — Replace every occurrence of `needle` in `string`. An empty needle inserts the replacement between adjacent codepoints.

#### Examples

```ecl
"a-b-c" "-" "+" str.replace
# => "a+b+c"
```

### starts?
`( string prefix -- bool )` — Return 1 when `string` starts with `prefix`.

#### Examples

```ecl
"hello" "he" str.starts?
# => 1
"hello" "lo" str.starts?
# => 0
```

### pad-left
`( string width pad -- string )` — Add leading copies of the char `pad` until `string` reaches `width`; return a longer string unchanged.

#### Examples

```ecl
"42" 5 \0 str.pad-left
# => "00042"
```

### pad-right
`( string width pad -- string )` — Add trailing copies of the char `pad` until `string` reaches `width`; return a longer string unchanged.

#### Examples

```ecl
"hi" 5 \. str.pad-right
# => "hi..."
```

## stream

Byte streams. A stream is a byte endpoint. The standard streams, a file opened with `fs.open-reader`, the process pipes that `proc.stdin`, `proc.stdout`, and `proc.stderr` return, and the two directions of a connection are all streams, and every word in this module works on each of them. The words in `stream` do not decode or encode text; the `io` module does that. Both `read` and `read-line` may leave bytes read ahead with the stream value, so a program that reads lines must keep the value that it reads them through.

### err
`( -- stream )` — Return the standard error stream.

#### Examples

```ecl
stream.err "error\n" bytes stream.write
# Writes "error\n" to stderr.
```

### in
`( -- stream )` — Return the standard input stream.

#### Examples

Read all available bytes from standard input:

```ecl
stream.in stream.read-all
# Leaves all bytes read from stdin.
```

### out
`( -- stream )` — Return the standard output stream.

#### Examples

```ecl
stream.out "hello\n" bytes stream.write
# Writes "hello\n" to stdout.
```

### read
`( stream max -- bytes )` — Read at most `max` bytes from `stream`. The read parks until data is available or the stream reaches the end of input.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r 16 stream.read
r port.close
# Leaves at most 16 bytes from notes.txt.
```

### read-all
`( stream -- bytes )` — Read to the end of input and return every byte as one list. A later `read-all` on the same stream returns `[]`. `read-all` raises the same errors as `read`.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r stream.read-all
r port.close
# Leaves every byte of notes.txt.
```

### read-line
`( stream -- bytes )` — Read through the next newline and return those bytes, including \n.

#### Examples

```ecl
`cwd "notes.txt" fs.open-reader `r set
r stream.read-line chars
r port.close
# Leaves the first line of notes.txt, including its trailing newline.
```

### write
`( stream data -- )` — Write bytes. `data` is a list of integer bytes in `0...255`, or a list of such lists. The lists are written contiguously and in order, so a program that assembles output from pieces does not need to join them first. A string raises `` `type ``; use `io.write` to encode and write text. A byte element outside `0...255` raises `` `domain ``. A write to a finished stream, or a transport failure, raises `` `io ``.

#### Examples

Write a byte list, or a list of byte lists contiguously without joining them:

```ecl
stream.out "hello " bytes "world\n" bytes pair stream.write
# Writes "hello world\n" to stdout.
```

## table

A table is any dict whose values are lists of equal length.

The `table.` words model such a value as a table where the column names are the keys, the values are the columns, and a row is an indexing into each column for some index.

### at
`( table indices -- table )` — Gather the rows of `table` at `indices`, as `at` gathers a list. A list of indices selects and reorders rows; a list of index lists, such as `group-by`'s values, makes each column a list of slices, one per index list.

#### Examples

```ecl
{"name" ("Ada" "Lin" "Bo") "score" [20 10 30]} dup "score" at grade table.at
# => {"name" ("Lin" "Ada" "Bo") "score" [10 20 30]}

{"name" ("Ada" "Lin") "score" [10 20]} [1 0] where table.at
# => {"name" ("Ada") "score" [10]}
```

Gathering `group-by`'s index lists makes each column a list of per-group
slices. The first cell of each key slice is that group's key, and reducing
each value slice aggregates it:

```ecl
{"region" ["east" "west" "east"] "amount" [10 20 30]} dup ["region"] table.group-by
dict.vals table.at
# => {"region" (("east" "east") ("west")) "amount" ([10 30] [20])}

dup ["region"] table.select ((first) each) each
"total" rolldown "amount" at (sum) each table.with-column
# => {"region" ("east" "west") "total" [40 20]}
```

### rename
`( table mapping -- table )` — Rename columns in `table` mapping names to their replacements in `mapping`.

#### Examples

```ecl
{"a" [1 2] "b" [3 4]} {"a" "x"} table.rename
# => {"x" [1 2] "b" [3 4]}
```

### select
`( table names -- table )` — Select the columns `names`.

#### Examples

```ecl
{"name" ("Ada" "Lin") "score" [10 20]} ("score") table.select
# => {"score" [10 20]}
```

### table?
`( candidate -- bool )` — Return 1 when `candidate` is a table, and 0 otherwise.

#### Examples

```ecl
{"a" [1 2] "b" [3 4]} table.table?
# => 1
{"a" [1 2] "b" [3]} table.table?
# => 0
```

### from-rows
`( names rows -- table )` — Construct a table with columns `names` and rows `rows`.

#### Examples

```ecl
["name" "score"] [("Ada" 10) ("Lin" 20)] table.from-rows
# => {"name" ("Ada" "Lin") "score" [10 20]}
```

### with-column
`( table name column -- table )` — Update table with the column name `name` and data `column`. If `name` is already present, it will be replaced.

#### Examples

```ecl
{"a" [1 2]} "b" [10 20] table.with-column
# => {"a" [1 2] "b" [10 20]}
```

### from-header-rows
`( rows -- table )` — Construct a table from `rows`, where the first row contains the column names and the remaining rows are data.

#### Examples

```ecl
[("name" "score") ("Ada" 10) ("Lin" 20)] table.from-header-rows
# => {"name" ("Ada" "Lin") "score" [10 20]}
```

### from-records
`( records -- table )` — Construct a table from a list of dicts. The keys of the first element of `records` are used as the columns.

#### Examples

```ecl
[{"name" "Ada" "score" 10} {"name" "Lin" "score" 20}] table.from-records
# => {"name" ("Ada" "Lin") "score" [10 20]}
```

### group-by
`( table names -- groups )` — Group row indices in `table` by `names`.

#### Examples

```ecl
{"region" ["east" "west" "east"] "amount" [10 20 30]} ["region"] table.group-by
# => {"east" [0 2] "west" [1]}
```

### header-rows
`( table -- rows )` — Return `table`'s rows in order, prepended by a row of column names.

#### Examples

```ecl
{"name" ("Ada" "Lin") "score" [10 20]} table.header-rows
# => (("name" "score") ("Ada" 10) ("Lin" 20))
```

### records
`( table -- records )` — Return one dict per row.

#### Examples

```ecl
{"name" ("Ada" "Lin") "score" [10 20]} table.records
# => ({"name" "Ada" "score" 10} {"name" "Lin" "score" 20})
```

### rows
`( table -- rows )` — Return `table`'s rows in order.

#### Examples

```ecl
{"name" ("Ada" "Lin") "score" [10 20]} table.rows
# => (("Ada" 10) ("Lin" 20))
```

### inner-join
`( left right pairs -- table )` — Return the stable inner equijoin for `[left-name right-name]` key pairs. Duplicate keys expand to the full many-to-many product in left-row then right-row order, and no key pairs give the cross product. The result contains every left column and the right non-key columns; colliding non-key names are `` `domain ``.

#### Examples

```ecl
{"id" [1 2] "name" ("Ada" "Lin")} {"id" [2 3] "score" [90 80]} [["id" "id"]] table.inner-join
# => {"id" [2] "name" ("Lin") "score" [90]}
```

### left-join-with
`( left right pairs fill -- table )` — Return the stable left equijoin, using fill values for unmatched rows. `fill` is a dictionary keyed by column name that must hold a value for every appended right column.

#### Examples

```ecl
{"id" [1 2] "name" ("Ada" "Lin")} {"id" [2] "score" [90]} [["id" "id"]] {"score" 0} table.left-join-with
# => {"id" [1 2] "name" ("Ada" "Lin") "score" [0 90]}
```

## tar

Tar reading and extraction that are safe against hostile input. Binary payloads are ordinary lists of integers in `0...255`, and a compressed archive must pass through [`gzip`](#gzip) first. `unpack` validates the whole archive before it changes the filesystem, and then it publishes the members through the [`fs`](#fs) staging words.

### read
`( bytes -- members )` — Validate a tar byte list with the same parser and limits for hostile input that `unpack` relies on, and return its members in archive order as `{path string kind symbol bytes list}` dictionaries. `read` writes nothing to the filesystem. The kinds are `` `file `` and `` `directory ``, and a directory's bytes are `[]`. An unsafe, linked, special, duplicate, malformed, or over-limit member, or an element that is not an integer in `0...255`, raises `` `domain ``; an input that is not a list raises `` `type ``.

#### Examples

Inspect the validated members of a tar archive without writing to disk:

```ecl
`cwd "archive.tar" fs.read-bytes tar.read
# Leaves ({path "hello.txt" kind file bytes [104 101 108 108 111 10]} ...).
```

### unpack
`( root destination bytes -- regular-file-paths )` — Validate a tar byte list and unpack it atomically at `destination`, which must not exist yet. `destination` is a canonical relative path under a filesystem root or a directory resource. Return the normalized paths of the regular files, in archive order.

#### Examples

Unpack a tar archive atomically into an absent directory and return the
extracted regular file paths:

```ecl
`cwd "unpacked" `cwd "archive.tar" fs.read-bytes tar.unpack
# Leaves ("hello.txt" ...).
```

## task

Task handles are created by the core unit constructors `@spawn` and `@give`. A handle observes a task's lifetime and result. `task.address` derives the task's address, which reaches only its mailbox, and `task.self` is the executing task's own. Use `(task.await) each` to collect results in input order without cancelling siblings or re-raising task errors.

Request and reply is a composition over `send` and `receive`: spawn a helper task, send its address with the request, and await the helper, whose result is the reply. `task.await-for` bounds the exchange.

#### Examples

Request and reply:

```ecl
(|a v| (task.receive) @spawn dup task.address {} `value v put `from rolldown put a swap task.send task.await `ok at first) `ask def
(task.receive dup `from at swap `value at 1 + task.send) @spawn task.address 41 ask
# => 42
```

### address
`( task -- address )` — The address of `task`'s mailbox.

#### Examples

```ecl
(task.receive 1 +) @spawn dup task.address 41 task.send task.await
# => {ok [42]}
```

### await
`( task -- result )` — Park until `task` completes; return a result value containing the completed task's stack.

#### Examples

```ecl
(20 22 +) @spawn task.await
# => {ok [42]}
```

### await-any
`( tasks -- index result )` — Park until the first task in `tasks` completes and return its result.

#### Examples

```ecl
((50 clock.sleep 1) @spawn (2) @spawn) collect task.await-any pair
# => (1 {ok [2]})
```

### await-for
`( task milliseconds -- result )` — Await a task with a nonnegative int deadline; expiry returns `{err {kind timeout}}` without cancelling the task.

#### Examples

```ecl
(100 clock.sleep) @spawn 5 task.await-for `err at `kind at
# => timeout
```

### cancel
`( task -- )` — Request cancellation of `task`; its result becomes `{err {kind cancelled …}}`.

#### Examples

```ecl
(1000 clock.sleep) @spawn dup task.cancel task.await `err at `kind at
# => cancelled
```

### cancel-self
`( -- )` — Request cancellation of the current task.

#### Examples

```ecl
(task.cancel-self 100 clock.sleep) @spawn task.await `err at `kind at
# => cancelled
```

### pending
`( -- tasks )` — Push all pending descendant tasks.

#### Examples

```ecl
(1000 clock.sleep) @spawn `t set
task.pending len
t task.cancel
# => 1
```

### receive
`( -- value )` — Pop the oldest message from the current task's mailbox, parking if the mailbox is empty.

#### Examples

```ecl
(task.receive 2 *) @spawn dup task.address 21 task.send task.await
# => {ok [42]}
```

### receive-for
`( milliseconds -- result )` — `task.receive` with a nonnegative int deadline: `{ok value}`, or `{err {kind timeout}}`.

#### Examples

```ecl
(5 task.receive-for `err at `kind at) @spawn task.await
# => {ok (`timeout)}
```

### self
`( -- address )` — The address of the current task's mailbox.

#### Examples

```ecl
(task.self 99 task.send task.receive) @spawn task.await
# => {ok [99]}
```

### send
`( address value -- )` — Push a value to the mailbox at `address`. Any value may be sent except one containing a task handle, which is `` `type ``. If the mailbox is full, park until a message is received from it.

#### Examples

```ecl
(task.receive 1 +) @spawn dup task.address 41 task.send task.await
# => {ok [42]}
```

## test.default

The bundled test runner, written in ordinary ECL on top of the `tests` and `@test` words, which exist only in a test session. A project may replace it with any public qualified runner word. The host supplies only the discovery of the test catalog, protected invocation, and dispatch from the root.

### run
`( -- )` — Discover every module's tests and invoke them sequentially, printing one `ok` or `FAIL` line to stderr for every result. Exit with status code 1 if any test failed.

#### Examples

Inside a test session (such as `ecl test`), `test.default.run` executes every
discovered module test and reports results to stderr:

```ecl
test.default.run
```

## time

Pure UTC time over the millisecond timestamps `clock.unix` produces. Every word accepts and returns whole milliseconds; a timestamp is `{unix ms}` and nothing else — a `{monotonic ms}` instant, an untagged int, a float payload, or a dictionary with any other key is `` `type ``. Arithmetic is checked: leaving the int millisecond range is `` `overflow ``. Calendar words use the proleptic Gregorian calendar with no leap seconds, so Unix time here is the POSIX count in which every day has exactly 86,400,000 milliseconds. The representable range runs from `-292275055-05-16T16:47:04.192` through `292278994-08-17T07:12:55.807`.

### add
`( timestamp milliseconds -- timestamp )` — Shift a timestamp by a signed integer millisecond duration.

#### Examples

```ecl
0 time.from-unix 5 time.minutes time.add time.format
# => "1970-01-01T00:05:00.000Z"
```

### cmp
`( left right -- ordering )` — Three-way compare two timestamps as −1, 0, or 1. Whole-value `match?` also compares timestamps; `<` and `=` do not.

#### Examples

```ecl
1000 time.from-unix 2000 time.from-unix time.cmp
# => -1
```

### days
`( n -- milliseconds )` — Convert `n` whole days of 86,400 seconds to milliseconds.

#### Examples

```ecl
2 time.days
# => 172800000
```

### diff
`( later earlier -- milliseconds )` — Return `later` minus `earlier` in signed milliseconds.

#### Examples

```ecl
5000 time.from-unix 1500 time.from-unix time.diff
# => 3500
```

### format
`( timestamp -- string )` — Render a timestamp as `YYYY-MM-DDTHH:MM:SS.mmmZ`: always UTC, always three fractional digits, so `format` then `parse` returns the same timestamp and `parse` then `format` returns the same text for every string in that shape. A year outside 0000 through 9999 cannot be written in four digits and is `` `domain ``.

#### Examples

```ecl
0 time.from-unix time.format
# => "1970-01-01T00:00:00.000Z"
```

### from-unix
`( milliseconds -- timestamp )` — Tag an integer Unix millisecond count as `{unix milliseconds}`. Negative counts denote instants before 1970.

#### Examples

```ecl
1000 time.from-unix
# => {unix 1000}
```

### from-utc
`( fields -- timestamp )` — Build a timestamp from a dictionary of int UTC calendar fields. `` `year ``, `` `month ``, and `` `day `` are required; `` `hour ``, `` `minute ``, `` `second ``, and `` `millisecond `` default to 0; `` `weekday `` is optional and must agree with the date. Any other key is `` `domain ``; a non-symbol key or non-int value is `` `type ``. Month is 1 through 12, day is 1 through the month's length in that year, hour 0 through 23, minute and second 0 through 59, and millisecond 0 through 999; anything else is `` `domain ``. `to-utc` output round-trips exactly.

#### Examples

```ecl
{year 2000 month 2 day 29} time.from-utc time.format
# => "2000-02-29T00:00:00.000Z"
```

### hours
`( n -- milliseconds )` — Convert `n` whole hours to milliseconds.

#### Examples

```ecl
2 time.hours
# => 7200000
```

### minutes
`( n -- milliseconds )` — Convert `n` whole minutes to milliseconds.

#### Examples

```ecl
5 time.minutes
# => 300000
```

### parse
`( text -- timestamp )` — Parse an RFC 3339 `date-time`, converting any offset to UTC: `YYYY-MM-DDTHH:MM:SS`, an optional fraction, then `Z` or a numeric `±HH:MM` offset that is subtracted to reach UTC. The whole text may be at most 35 characters, so a fraction holds one to fourteen digits before `Z` or one to nine before a numeric offset; longer text is `` `parse ``. `T` and `Z` may be lower case. The first three fractional digits are kept and the rest are discarded, so `"…:00.1239Z"` and `"…:00.123Z"` parse alike. Text outside the grammar, such as a space separator, a missing designator, trailing characters, a non-ASCII scalar, or an empty fraction, is `` `parse ``; a well-formed field outside its range, including second `60`, is `` `domain ``.

#### Examples

```ecl
"2024-02-29T12:34:56.789+05:30" time.parse time.format
# => "2024-02-29T07:04:56.789Z"
```

### seconds
`( n -- milliseconds )` — Convert `n` whole seconds to milliseconds.

#### Examples

```ecl
30 time.seconds
# => 30000
```

### to-unix
`( timestamp -- milliseconds )` — Return the integer Unix millisecond count inside a timestamp.

#### Examples

```ecl
"1970-01-01T00:00:01.000Z" time.parse time.to-unix
# => 1000
```

### to-utc
`( timestamp -- fields )` — Decompose a timestamp into the UTC calendar fields `{year month day hour minute second millisecond weekday}`, all ints. `` `weekday `` counts from Monday as 0 through Sunday as 6. Years before 1 are negative in astronomical numbering: year 0 is 1 BC and is a leap year.

#### Examples

```ecl
951782400000 time.from-unix time.to-utc
# => {year 2000 month 2 day 29 hour 0 minute 0 second 0 millisecond 0 weekday 1}
```
