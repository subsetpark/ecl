ECL is a programming language designed to be **tacit**, **efficient**, and
**pragmatic**.

```ECL
### module brzo
(: "An implementation of regular expressions via Brzozowski derivatives. 
    Construct a regex with the constructors from `regex`; then pass them 
    and a test string to `matches?` to evaluate.")
(
 `regex (char empty epsilon union concat star) importp
 `test-support (expect) importp

 ### defp left
 (`left at) `left defp

 ### defp right
 (`right at) `right defp
```

## Tacit

Most code written in most programming languages is *applicative*: the core
abstraction is one of applying *functions* to *arguments*. Inside of these
functions, to get anything useful done, we bind these arguments to *names*, and
then execute code which mentions those names.

ECL combines two techniques in order to make it comfortable to write code with
far fewer names:

### Concatenation

ECL is a *concatenative* language: rather than writing out function calls with
their arguments, it represents programs as a series of words, each of which is
applied to the same program state.

```ECL
 ### def nullable?
 (regex -- bool : "Does the regular expression contain epsilon?")
 (dup `type at
  (`empty (pop 0)
   `epsilon (pop 1)
   `char (pop 0)
   `union ((left nullable?) (right nullable?) bi or)
   `concat ((left nullable?) (right nullable?) bi and)
   `star (pop 1)
   (pop 0)) case) `nullable? def

 ### test 'union is nullable'
 (epsilon \x char union [(nullable?)] expect) `'union is nullable' test

 ### test 'concat needs both sides nullable'
 (epsilon \x char concat [(nullable? not)] expect) 
 `'concat needs both sides nullable' test

 ### defp dispatch
 (regex -- s)
 (`type at chars "derive-" swap cat intern) `dispatch defp

 ### def derive
 (regex c -- regex)
 (over dispatch execute) `derive def

 ### def matches?
 (regex string -- bool)
 (swap (derive) fold nullable?) `matches? def
```

### Combinators

ECL includes, and encourages the use of, *combinators*: words which take
*quotations* (unevaluated programs) and apply them in common, useful patterns.
These allow the programmer to express programs as data flowing in a particular
shape, rather than as a series of transformations on a stack.

```ECL
 ### defp derive-char
 (regex c -- regex)
 ((val) dip match? (epsilon) (empty) if) `derive-char defp

 ### defp derive-union
 (regex c -- regex)
 (((left) dip derive) ((right) dip derive) bi union) `derive-union defp

 ### defp derive-concat-base
 (concated c -- base)
 (((left) dip derive) (pop right) bi concat) `derive-concat-base defp

 ### test derive-concat-base
 (\x char \y char concat \x derive-concat-base
  [([left type] at-path `epsilon match?)
   ([right value] at-path \y match?)] expect) `derive-concat-base test
```

## Efficient

ECL is an *array* language. It tries to make as many operations as possible
effective directly over lists of values, as opposed to only on single values.
This in turn allows programs to be written with fewer iteration constructs, and
allows those whole-array operations to be performed more efficiently than if
each value were handled individually.

```ECL
 ### defp left-nullable?
 (regex c -- bool)
 (pop left nullable?) `left-nullable? defp

 ### test left-nullable?
 (epsilon \y char concat \x [(left-nullable?)] expect) `left-nullable? test

 ### defp derive-concat
 (regex c -- regex)
 ((derive-concat-base) (left-nullable?) ((right) dip pair)
  tri
  (derive union) cat when
 ) `derive-concat defp

 ### defp derive-star
 (regex c -- regex)
 (over ((val) dip derive) dip concat) `derive-star defp

 `derive-epsilon `derive-empty ((pop pop empty) swap defp) both
```

## Pragmatic

ECL is designed to support moderately large, maintained codebases---not just
one-off scripts or interactive sessions. This includes deeply integrated,
first-class features like modules and tests.

```ECL
 ### test 'matches "(x|zz)*"'
 (\x char
  \z char \z char concat
  union star
  "xxzzxzzxzzzzxx" matches? {kind test-failure} assert
 ) `'matches "(x|zz)*"' test
) `brzo @defm
```

# Getting ECL

ECL is hosted on Github:

<https://github.com/subsetpark/ecl>
