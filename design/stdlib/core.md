## Prelude and core

### *%

#### Examples

```ecl
4294967295 4294967295 *%
# => -8589934591
1103515245 4198498305 *% 12345 +% 4294967295 band
# => 1325825702
```

### +

#### Examples

```ecl
1 2 +
# => 3
```

### +%

#### Examples

```ecl
9223372036854775807 1 +%
# => -9223372036854775808
```

### @attempt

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

### @give

#### Examples

```ecl
{address "127.0.0.1" port 0} net.listen
wrap (net.local-address `port at 0 >) @give task.await
# => {ok [1]}
```

### @spawn

#### Examples

```ecl
(40 2 +) @spawn task.await
# => {ok [42]}
```

### at

#### Examples

```ecl
[10 20 30] [2 0] at
# => [30 10]
```

### branch

#### Examples

```ecl
5 3 > ("over") ("under") branch
# => "over"
```

### bytes

#### Examples

```ecl
"hé" bytes
# => [104 195 169]
```

### char

#### Examples

```ecl
955 char
# => \λ
```

### chars

#### Examples

```ecl
`foo chars [104 195 169] chars
# => "foo" "hé"
```

### cmp

#### Examples

```ecl
[1 2] [1 3] cmp [["b" 1]] [["a" 2]] cmp [1] [1 0] cmp
# => -1 1 -1
```

### collect

#### Examples

```ecl
9 (1 2 3 +) collect
# => 9 [1 5]
```

### cond

#### Examples

```ecl
10 20 [(pop 10 =) (pop pop 111) (pop pop 222)] cond
# => 111
```

### cut

#### Examples

```ecl
[0 1 2 3 4 5 6] [0 2 5] cut
# => ([0 1] [2 3 4] [5 6])
"hello world" [6] cut
# => ("world")
```

### each

#### Examples

```ecl
[1 2 3] (dup *) each
# => [1 4 9]

{a 1 b 2} (1 +) each
# => {a 2 b 3}
```

### exports

#### Examples

```ecl
`tar exports
# => (`read `unpack)
```

### effect

#### Examples

```ecl
`+ effect
# => (x y -- z)
```

### first

#### Examples

```ecl
(dup swap) first
# => dup
```

### flip

#### Examples

```ecl
(["a" "long"] ["bc" "d"]) flip
# => (("a" "bc") ("long" "d"))
["ab" "cd"] flip
# => ("ac" "bd")
```

### float

#### Examples

```ecl
"2.5e1" float 3 float
# => 25.0 3.0
```

### fold

#### Examples

```ecl
0 [1 2 3 4] (+) fold
# => 10
```

### grade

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

#### Examples

```ecl
[a b a] group
# => {a [0 2] b [1]}
```

### if

#### Examples

```ecl
5 (0 >) (10 *) (pop 0) if
# => 50
-5 (0 >) (10 *) (pop 0) if
# => 0
```

### in?

#### Examples

```ecl
[2 5] [1 2 3] in?
# => [1 0]
```

### infra

#### Examples

```ecl
[1 2 3] (dup) infra
# => [1 2 3 3]
```

### int

#### Examples

```ecl
"42" int "a" first int
# => 42 97
```

### intern

#### Examples

```ecl
"fresh-name" intern
# => fresh-name
```

### match?

#### Examples

```ecl
[1 2] [1 2] match?
# => 1
```

### pack

#### Examples

```ecl
1 2 3 3 pack
# => [1 2 3]
```

### parse

#### Examples

```ecl
"[1 2]" parse first
# => [1 2]
```

### put

#### Examples

```ecl
[10 20 30] [0 2] 99 put
# => [99 20 99]
```

### range

#### Examples

```ecl
5 range
# => [0 1 2 3 4]
```

### reshape

#### Examples

```ecl
[1 2 3 4] [2 3] reshape
# => ([1 2 3] [4 1 2])
```

### rotate

#### Examples

```ecl
[1 2 3 4 5] 2 rotate
# => [3 4 5 1 2]
```

### scan

#### Examples

```ecl
0 [1 2 3 4] (+) scan
# => [1 3 6 10]
```

### stencil

#### Examples

```ecl
[1 2 3 4] 3 (sum) stencil
# => [6 9]
```

### str

#### Examples

```ecl
"abc" str
# => "\"abc\""
```

### symbol

#### Examples

```ecl
"foo" symbol `foo match?
# => 1
```

### take

#### Examples

```ecl
[1 2 3] 5 take
# => [1 2 3 1 2]
```

### type

#### Examples

```ecl
"abc" type
# => list
```

### unfold

#### Examples

```ecl
0 (5 <) (dup 1 + swap) unfold pair
# => (5 [0 1 2 3 4])
```

### update

#### Examples

```ecl
[1 2 3] [2 0] (10 *) update
# => [10 2 30]
```

### where

#### Examples

```ecl
[0 2 1] where
# => [1 1 2]
```

### windows

#### Examples

```ecl
[1 2 3 4] 3 windows
# => ([1 2 3] [2 3 4])
```

### zip-with

#### Examples

```ecl
[1 2 3] [10 20 30] (+) zip-with
# => [11 22 33]
```

### from-digits

#### Examples

```ecl
[1 0 1] 2 from-digits
# => 5
[[1 0] [0 1] [1 1]] 2 from-digits
# => [5 3]
[1 2 3] [24 60 60] from-digits
# => 3723
```

### iterations

#### Examples

```ecl
1 3 (10 +) iterations
# => [1 11 21 31]
```

### cons

#### Examples

```ecl
4 3 (+) cons apply
# => 7
```

```ecl
`w (dup) cons apply
# => w w
```

### while-values

#### Examples

```ecl
1 (5 <) (1 +) while-values
# => [1 2 3 4 5]
```

### unless

#### Examples

```ecl
5 (0 >) (neg) unless
# => 5
-5 (0 >) (neg) unless
# => 5
```

### when

#### Examples

```ecl
5 (10 >) (pop 10) when
# => 5
15 (10 >) (pop 10) when
# => 10
```

### @each

#### Examples

```ecl
[1 2 3] (10 *) @each
# => [10 20 30]
```

### all?

#### Examples

```ecl
[2 4 6] (2 mod 0 =) all?
# => 1
```

### filter

#### Examples

```ecl
[1 2 3 4] (2 mod 0 =) filter
# => [2 4]
```

### partition

#### Examples

```ecl
[1 2 3 4] (2 mod 0 =) partition pair
# => ([2 4] [1 3])
```

### case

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

### chunk

#### Examples

```ecl
[0 1 2 3 4 5 6] 3 chunk
# => ([0 1 2] [3 4 5] [6])
```

### sum

#### Examples

```ecl
[1 2 3] sum
# => 6
[[1 2] [3 4]] sum
# => [4 6]
[] sum
# => 0
```

### to-digits

#### Examples

```ecl
13 [2 2 2 2] to-digits
# => [1 1 0 1]
3723 [24 60 60] to-digits
# => [1 2 3]
-7 [10 10] to-digits
# => [9 3]
```

### *

#### Examples

```ecl
3 4 *
# => 12
[1 2 3] 10 *
# => [10 20 30]
```

### *file*

#### Examples

Inside a source file, `*file*` returns that file's path; in `-e` evaluation it
returns `"<command>"`:

```ecl
*file*
# => "<command>"
```

### *module*

#### Examples

```ecl
((*module*) `name def) `ex @defm
ex.name
# => ex
```

### -

#### Examples

```ecl
10 3 -
# => 7
[5 6 7] 1 -
# => [4 5 6]
```

### -%

#### Examples

```ecl
-9223372036854775808 1 -%
# => 9223372036854775807
```

### /

#### Examples

```ecl
7 2 /
# => 3.5
1 0 /
# => inf
```

### <

#### Examples

```ecl
2 3 <
# => 1
[1 3 5] 3 <
# => [1 0 0]
```

### <=

#### Examples

```ecl
3 3 <=
# => 1
[1 3 5] 3 <=
# => [1 1 0]
```

### =

#### Examples

```ecl
3 3 =
# => 1
[1 2 3] [1 9 3] =
# => [1 0 1]
```

### >

#### Examples

```ecl
5 3 >
# => 1
[1 3 5] 3 >
# => [0 0 1]
```

### >=

#### Examples

```ecl
3 3 >=
# => 1
[1 3 5] 3 >=
# => [0 1 1]
```

### @defm

#### Examples

```ecl
((2 *) `double def) `math @defm
21 math.double
# => 42
```

### @load

#### Examples

Evaluate another source file in its own unit:

```ecl
"helpers.ecl" @load
```

### @test

#### Examples

Inside a test session (such as `ecl test`), `@test` runs a descriptor from
`tests` and returns a result dictionary:

```ecl
tests first @test
# => {ok []}
```

### above

#### Examples

```ecl
3 4 (+) above
# => 7 3 4
```

### abs

#### Examples

```ecl
[-3 0 4] abs
# => [3 0 4]
```

### and

#### Examples

```ecl
1 0 and
# => 0
[1 1 0] [1 0 1] and
# => [1 0 0]
```

### any?

#### Examples

```ecl
[1 3 4] (2 mod 0 =) any?
# => 1
[1 3 5] (2 mod 0 =) any?
# => 0
```

### append

#### Examples

```ecl
[1 2] 3 append
# => [1 2 3]
```

### apply

#### Examples

```ecl
3 4 (+) apply
# => 7
```

### args

#### Examples

When invoked as `ecl script.ecl alpha beta`, `args` returns the trailing
arguments as a list of strings:

```ecl
args
# => ("alpha" "beta")
```

### assert

#### Examples

```ecl
1 `domain error.new assert
(0 `domain error.new assert) @attempt `err at `kind at
# => domain
```

### at-path

#### Examples

```ecl
{a [10 20 30]} [a 1] at-path
# => 20
{a 1} [] at-path
# => {a 1}
```

### atan2

#### Examples

```ecl
0 1 atan2
# => 0.0
1 1 atan2
# => 0.7853981633974483
```

### band

#### Examples

```ecl
12 10 band
# => 8
```

### below

#### Examples

```ecl
3 4 (+) below
# => 3 4 7
```

### bi

#### Examples

```ecl
[1 2 3 4] (sum) (len) bi /
# => 2.5
```

### bnot

#### Examples

```ecl
0 bnot
# => -1
5 bnot
# => -6
```

### bor

#### Examples

```ecl
12 10 bor
# => 14
```

### both

#### Examples

```ecl
3 4 (dup *) both
# => 9 16
```

### bracket

#### Examples

```ecl
3 10 (1 +) (2 *) bracket
# => 4 20
```

### bsl

#### Examples

```ecl
1 4 bsl
# => 16
```

### bsr

#### Examples

```ecl
16 2 bsr
# => 4
-1 60 bsr
# => 15
```

### bxor

#### Examples

```ecl
12 10 bxor
# => 6
```

### bytes?

#### Examples

```ecl
"hi" bytes bytes?
# => 1
"hi" bytes?
# => 0
```

### case-with

#### Examples

```ecl
{kind ok val 42} [ok (`val at) err (pop 0) (pop pop -1)] (`kind at) case-with
# => 42
{kind other} [ok (`val at) (pop pop -1)] (`kind at) case-with
# => -1
```

### cat

#### Examples

```ecl
[1 2] [3 4] cat
# => [1 2 3 4]
"ec" "l" cat
# => "ecl"
```

### ceil

#### Examples

```ecl
[-1.2 1.2 2.0] ceil
# => [-1 2 2]
```

### clamp

#### Examples

```ecl
[-5 5 15] 0 10 clamp
# => [0 5 10]
```

### cleave

#### Examples

```ecl
[2 4 6] [(first) (last) (len)] cleave
# => 2 6 3
```

### converge

#### Examples

```ecl
10 (2 div) converge
# => 0
```

### converges

#### Examples

```ecl
10 (2 div) converges
# => [10 5 2 1 0]
```

### cos

#### Examples

```ecl
0 cos
# => 1.0
```

### def

#### Examples

```ecl
(dup *) `sq def
5 sq
# => 25
```

### defp

#### Examples

```ecl
((1 +) `inc defp (inc 2 *) `f def) `m @defm
4 m.f
# => 10
```

### del

#### Examples

```ecl
[10 20 30 40] [1 3] del
# => [10 30]
{a 1 b 2} `a del
# => {b 2}
```

### dip

#### Examples

```ecl
2 3 (10 *) dip
# => 20 3
```

### dip-n

#### Examples

```ecl
1 2 3 (10 *) 2 dip-n
# => 10 2 3
```

### dip2

#### Examples

```ecl
1 2 3 (10 *) dip2
# => 10 2 3
```

### distinct

#### Examples

```ecl
[3 1 3 2 1] distinct
# => [3 1 2]
```

### div

#### Examples

```ecl
7 2 div
# => 3
-7 2 div
# => -4
```

### doc

#### Examples

```ecl
`dup doc
# => "Duplicate the top stack value."
```

### drop

#### Examples

```ecl
[1 2 3 4] 2 drop
# => [3 4]
[1 2 3 4] -1 drop
# => [1 2 3]
```

### dup

#### Examples

```ecl
5 dup
# => 5 5
```

### dup2

#### Examples

```ecl
1 2 dup2
# => 1 2 1 2
```

### each-prior

#### Examples

```ecl
[12 13 11] 10 (-) each-prior
# => [-2 -1 2]
```

### empty?

#### Examples

```ecl
[] empty?
# => 1
[1] empty?
# => 0
```

### execute

#### Examples

```ecl
3 4 `+ execute
# => 7
```

### exit

#### Examples

Terminate the process immediately with exit status 0:

```ecl
0 exit
```

### exp

#### Examples

```ecl
0 exp
# => 1.0
```

### fail

#### Examples

```ecl
("bad state" fail) @attempt `err at `kind at
# => user
```

### find

#### Examples

```ecl
[10 20 30] 20 find
# => 1
[10 20 30] 99 find
# => 3
```

### first-where

#### Examples

```ecl
[0 0 1 0 1] first-where
# => 2
[0 0 0] first-where
# => 3
```

### floor

#### Examples

```ecl
[-1.2 1.2 2.0] floor
# => [-2 1 2]
```

### fold1

#### Examples

```ecl
[1 2 3 4] (+) fold1
# => 10
```

### for

#### Examples

```ecl
0 [1 2 3] (+) for
# => 6
```

### getenv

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

### group-columns

#### Examples

```ecl
[[1 2 1] ["a" "b" "a"]] group-columns
# => {(1 "a") [0 2] (2 "b") [1]}
```

### has?

#### Examples

```ecl
[1 2 3] [2 5] has?
# => [1 0]
{a 1 b 2} `a has?
# => 1
```

### helper

#### Examples

```ecl
(0 > `domain error.new assert) helper `positive! def
`positive! see
# Prints: (0 > `domain error.new assert) helper `positive! def
```

### id

#### Examples

```ecl
42 id
# => 42
```

### import

#### Examples

```ecl
`str (`upper) import
"hi" upper
# => "HI"
```

### importp

#### Examples

```ecl
(`str (`upper) importp (upper) `shout def) `m @defm
"hi" m.shout
# => "HI"
```

### last

#### Examples

```ecl
[10 20 30] last
# => 30
```

### len

#### Examples

```ecl
[10 20 30] len
# => 3
"hello" len
# => 5
```

### lex-cmp-with

#### Examples

```ecl
[1 2] [1 3] (cmp) lex-cmp-with
# => -1
[1 2] [1 2 0] (cmp) lex-cmp-with
# => -1
```

### linrec

#### Examples

```ecl
5 (0 =) (pop 1) (dup 1 -) (*) linrec
# => 120
```

### log

#### Examples

```ecl
1 log
# => 0.0
```

### max

#### Examples

```ecl
3 7 max
# => 7
[1 5 3] 4 max
# => [4 5 4]
```

### mean

#### Examples

```ecl
[2 4 6 8] mean
# => 5.0
```

### min

#### Examples

```ecl
3 7 min
# => 3
[1 5 3] 4 min
# => [1 4 3]
```

### mod

#### Examples

```ecl
7 3 mod
# => 1
-7 3 mod
# => 2
```

### module-doc

#### Examples

```ecl
(: "Demo module.") () `demo @defm
`demo module-doc
# => "Demo module."
```

### neg

#### Examples

```ecl
[3 0 -5] neg
# => [-3 0 5]
```

### nip

#### Examples

```ecl
1 2 nip
# => 2
```

### not

#### Examples

```ecl
[0 1] not
# => [1 0]
```

### not=

#### Examples

```ecl
3 4 not=
# => 1
[1 2 3] 2 not=
# => [1 0 1]
```

### of

#### Examples

```ecl
[2 0] [10 20 30] of
# => [30 10]
`b {a 1 b 2} of
# => 2
```

### or

#### Examples

```ecl
0 1 or
# => 1
[0 0 1] [0 1 0] or
# => [0 1 1]
```

### over

#### Examples

```ecl
1 2 over
# => 1 2 1
```

### pair

#### Examples

```ecl
1 2 pair
# => [1 2]
```

### parse-one

#### Examples

```ecl
"[1 2 3]" parse-one
# => [1 2 3]
```

### pop

#### Examples

```ecl
1 2 pop
# => 1
```

### pow

#### Examples

```ecl
2 10 pow
# => 1024.0
```

### product

#### Examples

```ecl
[2 3 4] product
# => 24
[] product
# => 1
```

### qualify

#### Examples

```ecl
`str `upper qualify
# => str.upper
```

### raise

#### Examples

```ecl
(`domain error.new "bad input" error.with-message raise) @attempt `err at `msg at
# => "bad input"
```

### raze

#### Examples

```ecl
[[1 2] [] [3 4]] raze
# => [1 2 3 4]
```

### rest

#### Examples

```ecl
[10 20 30] rest
# => [20 30]
```

### retain

#### Examples

```ecl
10 20 30 [2 0 1] retain
# => 10 10 30
```

### reverse

#### Examples

```ecl
[1 2 3 4] reverse
# => [4 3 2 1]
"abc" reverse
# => "cba"
```

### rolldown

#### Examples

```ecl
1 2 3 rolldown
# => 2 3 1
```

### rollup

#### Examples

```ecl
1 2 3 rollup
# => 3 1 2
```

### round

#### Examples

```ecl
[-1.6 1.4 1.5] round
# => [-2 1 2]
```

### scan1

#### Examples

```ecl
[1 2 3 4] (+) scan1
# => [1 3 6 10]
```

### see

#### Examples

```ecl
(dup *) `sq def
`sq see
# Prints: (dup *) `sq def
```

### set

#### Examples

```ecl
42 `answer set
answer
# => 42
```

### setp

#### Examples

```ecl
(10 `base setp (base +) `add-base def) `m @defm
5 m.add-base
# => 15
```

### shape

#### Examples

```ecl
[[1 2 3] [4 5 6]] shape
# => [2 3]
```

### signum

#### Examples

```ecl
[-5 0 7] signum
# => [-1 0 1]
```

### sin

#### Examples

```ecl
0 sin
# => 0.0
```

### spread

#### Examples

```ecl
1 2 3 [(10 *) (1 +)] spread
# => 1 20 4
```

### sqrt

#### Examples

```ecl
9 sqrt
# => 3.0
[1 4 9] sqrt
# => [1.0 2.0 3.0]
```

### stack

#### Examples

```ecl
10 20 stack
# => 10 20 [10 20]
```

### swap

#### Examples

```ecl
1 2 swap
# => 2 1
```

### test

#### Examples

Define a test inside a module; `ecl test` discovers and runs it:

```ecl
((1 1 + 2 = `fail error.new assert) `adds test) `ex @defm
```

### tests

#### Examples

Inside a test session, `tests` lists every registered test descriptor:

```ecl
tests
# => ({module ex name adds})
```

### times

#### Examples

```ecl
1 4 (2 *) times
# => 16
```

### tri

#### Examples

```ecl
5 (1 -) (dup *) (1 +) tri
# => 4 25 6
```

### unappend

#### Examples

```ecl
[10 20 30] unappend
# => [10 20] 30
```

### uncons

#### Examples

```ecl
[10 20 30] uncons
# => 10 [20 30]
```

### while

#### Examples

```ecl
1 (10 <) (2 *) while
# => 16
```

### words

#### Examples

```ecl
(1 +) `inc def
words
# => (`inc)
```

### wrap

#### Examples

```ecl
42 wrap
# => [42]
```

### zip

#### Examples

```ecl
[1 2 3] ["a" "b" "c"] zip
# => ((1 "a") (2 "b") (3 "c"))
```
